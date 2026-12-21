import Foundation
import Darwin

struct OutboxAttachment: Codable, Equatable, Sendable {
    let storedName: String
    let byteCount: Int
}

enum OutboxAttachmentError: LocalizedError {
    case unavailable
    var errorDescription: String? { "无法核对发件箱中的附件，邮件未发送。请恢复草稿并重新添加附件。" }
}

enum OutboxOAuthRoute {
    case new, reply(String), forward(String)

    /// One submission per user attempt. A transport error or malformed
    /// acknowledgement can follow delivery and must never select a new route.
    func submit(_ body: [String: Any], to addresses: [String],
                using send: ([String: Any], String?) async throws -> String) async throws -> String {
        var payload = body
        let messageID: String?
        switch self {
        case .new:
            messageID = nil
        case .reply(let id):
            messageID = id
            payload["action"] = "reply"
        case .forward(let id):
            messageID = id
            payload["action"] = "forward"
            payload["forwardAddress"] = addresses.joined(separator: ",")
        }
        return try await send(payload, messageID)
    }
}

/// A durable outbox entry. It is written before any network request so an
/// interrupted send can be reconciled instead of silently repeated.
struct OutboxItem: Codable, Identifiable, Sendable {
    var id: String = UUID().uuidString.lowercased()
    var draftID: String? = nil
    var serverDraft: MailMessage? = nil
    var cloudDraftIDs: [String]? = nil
    var postStarted: Bool? = nil
    var accountID: String
    var from: String
    /// Frozen at compose-send selection, before the editor flush. Missing legacy
    /// values stay bare; later settings changes never rewrite a queued identity.
    var senderDisplayName: String? = nil
    var to: String
    var cc: String = ""
    var bcc: String = ""
    var subject: String = ""
    var html: String = ""
    var replyToMessageID: String? = nil
    var replySource: MailMessage? = nil
    var inReplyTo: String? = nil
    var referencesHeader: String? = nil
    var sentMessageID: String? = nil
    var sentAt: Date? = nil
    var sentRemoteID: String? = nil
    var sentOrigin: URL? = nil
    var forwardOf: MailMessage? = nil
    var archiveAfterSend: MailMessage? = nil
    var forwardAttachmentIDs: [String] = []
    // nil identifies jobs saved before attachment manifests were introduced.
    var attachmentManifest: [OutboxAttachment]? = nil
    var atlasQuote: AtlasQuoteAttachment? = nil
    var atlasQuoteAttachmentVerified: Bool? = nil
    var verifiedAtlasQuoteReceipt: AtlasQuoteReceipt? {
        guard state == "sent", let attachment = atlasQuote, atlasQuoteAttachmentVerified == true,
              let date = sentAt, let messageID = sentMessageID, !messageID.isEmpty,
              sentOrigin != nil, sentRemoteID != nil,
              attachment.matchesEnvelope(to, cc: cc, bcc: bcc, replyByID: replyToMessageID != nil)
        else { return nil }
        return .init(attachment: attachment, outboxID: id, accountID: accountID, messageID: messageID, sentAt: date)
    }
    var receipt: Bool = false
    var trackingEnabled: Bool? = nil
    var priority: Int = 3
    var scheduledAt: Date? = nil
    var createdAt: Date = Date()
    var state: String = "queued"          // queued | sending | sent | failed | uncertain
    var error: String? = nil
    var serverFailure: MailServerRejection? = nil
    var failureStage: String? = nil
    var uploadDiagnostic: MailUploadDiagnostic? = nil
    var sendDiagnostic: MailSendDiagnostic? = nil
    var attempts: Int = 0
    var label: String = ""

    /// Provider IDs are valid only in the original account. RFC reply headers
    /// can travel with a reply sent from a different account.
    func providerReplyID(in context: MailboxSession) -> String? {
        guard let source = replySource, let id = Trust.numericID(replyToMessageID),
              source.id == id, source.accountID == accountID,
              source.accountID == context.accountID, source.remoteID == context.remoteID,
              source.origin == context.origin else { return nil }
        return id
    }

    func providerForwardID(in context: MailboxSession) -> String? {
        guard replyToMessageID == nil, let source = forwardOf, source.accountID == accountID,
              source.accountID == context.accountID, source.remoteID == context.remoteID,
              source.origin == context.origin else { return nil }
        return Trust.numericID(source.id)
    }
}

final class OutboxStore {
    let directory: URL
    private let file: URL
    private let lock = NSLock()
    private var items: [OutboxItem]
    private var unreadable = false
    private(set) var persistenceError: String?

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        file = directory.appendingPathComponent("outbox.json")
        items = []
        if FileManager.default.fileExists(atPath: file.path) {
            do { items = try JSONDecoder().decode([OutboxItem].self, from: Data(contentsOf: file)) }
            catch { unreadable = true; persistenceError = "发件箱无法读取，已暂停发送，请保留本机数据后检查。" }
        }
        if items.contains(where: { $0.state == "sending" }) {
            var recovered = items
            for i in recovered.indices where recovered[i].state == "sending" {
                if recovered[i].postStarted == false {
                    recovered[i].state = "failed"
                    recovered[i].error = "上次发送在提交前中断，邮件未发送，可以重试。"
                } else {
                    recovered[i].state = "uncertain"
                    recovered[i].error = "上次发送被中断，请先在已发送邮件中核对，避免重复发送。"
                }
            }
            _ = commit(recovered)
        }
    }

    func all() -> [OutboxItem] { lock.lock(); defer { lock.unlock() }; return items }

    @discardableResult func enqueue(_ item: OutboxItem) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !items.contains(where: { $0.id == item.id ||
            (item.draftID != nil && $0.draftID == item.draftID && $0.state != "cancelled") }) else { return false }
        return commit(items + [item])
    }

    @discardableResult func save(_ item: OutboxItem) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var next = items
        if let index = next.firstIndex(where: { $0.id == item.id }) { next[index] = item } else { next.append(item) }
        return commit(next)
    }

    @discardableResult func update(_ id: String, _ change: (inout OutboxItem) -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        var next = items; change(&next[index])
        return commit(next)
    }

    @discardableResult func remove(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard commit(items.filter { $0.id != id }) else { return false }
        try? FileManager.default.removeItem(at: folder(id))
        return true
    }

    /// A request in flight cannot be recalled or safely discarded locally.
    @discardableResult func cancel(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let index = items.firstIndex(where: { $0.id == id }),
              ["queued", "failed"].contains(items[index].state) else { return false }
        var next = items; next[index].state = "cancelled"; next[index].error = nil
        return commit(next)
    }

    func releaseAttachments(_ id: String) { try? FileManager.default.removeItem(at: folder(id)) }

    static func attachmentName(_ url: URL) -> String {
        let name = url.lastPathComponent
        guard let separator = name.range(of: "__") else { return name }
        return String(name[separator.upperBound...])
    }

    func folder(_ id: String) -> URL { directory.appendingPathComponent(id, isDirectory: true) }

    func attachmentDirectory(_ id: String) throws -> URL {
        let target = folder(id).appendingPathComponent("attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return target
    }

    /// Copy an attachment next to the queue entry so later edits of the
    /// original file cannot change what is eventually sent.
    func importAttachment(_ source: URL, id: String) throws -> String {
        let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 25 * 1024 * 1024 else { throw MailFailure.response }
        let directory = try attachmentDirectory(id)
        let destination = directory.appendingPathComponent("\(UUID().uuidString.prefix(8))__\(source.lastPathComponent)")
        try FileManager.default.copyItem(at: source, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        return destination.path
    }

    func attachments(_ id: String) -> [URL] {
        let directory = folder(id).appendingPathComponent("attachments", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().map { directory.appendingPathComponent($0) }
    }

    func attachmentSnapshot(_ url: URL) throws -> OutboxAttachment {
        let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, (0...25 * 1024 * 1024).contains(size) else {
            throw OutboxAttachmentError.unavailable
        }
        return OutboxAttachment(storedName: url.lastPathComponent, byteCount: size)
    }

    /// Legacy jobs lacked a manifest. This is for cancelling and recovering an
    /// editable draft only; a recovered job still requires a new user send.
    func legacyAttachmentsForDraftRecovery(_ id: String) throws -> [URL] {
        guard UUID(uuidString: id) != nil else { throw OutboxAttachmentError.unavailable }
        let root = folder(id).appendingPathComponent("attachments", isDirectory: true)
        do {
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let expected = directory.resolvingSymlinksInPath().appendingPathComponent(id)
                .appendingPathComponent("attachments").path
            guard root.resolvingSymlinksInPath().path == expected else { throw OutboxAttachmentError.unavailable }
            for file in files { _ = try attachmentSnapshot(file) }
            return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch let missing as CocoaError where missing.code == .fileReadNoSuchFile || missing.code == .fileNoSuchFile {
            return []
        }
    }

    func verifiedAttachments(_ item: OutboxItem, legacyFiles: [String]?) throws -> [(url: URL, snapshot: OutboxAttachment)] {
        guard UUID(uuidString: item.id) != nil else { throw OutboxAttachmentError.unavailable }
        let root = folder(item.id).appendingPathComponent("attachments", isDirectory: true)
        do {
            let snapshots: [OutboxAttachment]
            if let manifest = item.attachmentManifest {
                snapshots = manifest
            } else {
                // Reconcile older jobs against the original draft rather than
                // interpreting a partial directory listing as a full copy.
                guard let legacyFiles else { throw OutboxAttachmentError.unavailable }
                if legacyFiles.isEmpty { return [] }
                let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                guard files.map(Self.attachmentName).sorted() == legacyFiles.sorted() else {
                    throw OutboxAttachmentError.unavailable
                }
                snapshots = try files.map(attachmentSnapshot).sorted { $0.storedName < $1.storedName }
            }
            guard Set(snapshots.map(\.storedName)).count == snapshots.count else { throw OutboxAttachmentError.unavailable }
            if !snapshots.isEmpty {
                let expected = directory.resolvingSymlinksInPath().appendingPathComponent(item.id)
                    .appendingPathComponent("attachments").path
                guard root.resolvingSymlinksInPath().path == expected else { throw OutboxAttachmentError.unavailable }
            }
            return try snapshots.map { snapshot in
                let name = snapshot.storedName
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                      !name.contains("\u{0}") else { throw OutboxAttachmentError.unavailable }
                let url = root.appendingPathComponent(name)
                guard try attachmentSnapshot(url) == snapshot else { throw OutboxAttachmentError.unavailable }
                return (url, snapshot)
            }
        } catch { throw OutboxAttachmentError.unavailable }
    }

    func readAttachment(_ url: URL, snapshot: OutboxAttachment) throws -> Data {
        do {
            guard try attachmentSnapshot(url) == snapshot else { throw OutboxAttachmentError.unavailable }
            let data = try Data(contentsOf: url)
            guard data.count == snapshot.byteCount else { throw OutboxAttachmentError.unavailable }
            return data
        } catch { throw OutboxAttachmentError.unavailable }
    }

    private func commit(_ next: [OutboxItem]) -> Bool {
        guard !unreadable else { return false }
        let temporary = directory.appendingPathComponent(".outbox-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            let data = try JSONEncoder().encode(next)
            try data.write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            let handle = try FileHandle(forWritingTo: temporary)
            do { try handle.synchronize(); try handle.close() } catch { try? handle.close(); throw error }
            guard rename(temporary.path, file.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            items = next; persistenceError = nil
            return true
        } catch {
            persistenceError = "发件箱保存失败，邮件未开始发送。请检查磁盘空间与目录权限。"
            return false
        }
    }
}
