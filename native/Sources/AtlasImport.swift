import Foundation
import CryptoKit
#if canImport(FoundationXML)
import FoundationXML
#endif

enum AtlasImport {
    static let maxFiles = 30
    static let maxBytes = 8 * 1024 * 1024
    static let externalAccount = "atlas-external-import"

    struct Entry: Identifiable, Sendable {
        var id = UUID()
        var proposal: AtlasIntake
        var destination: UUID?
        var reviewed = false
        var included = true
        var displayAccount = ""
        var attachmentCount = 0
        var sender = "", recipient = "", replyTo = ""
        var title: String { proposal.inquiry.title }
        var item: AtlasInquiry { proposal.inquiry }
        var valid: Bool {
            reviewed && AtlasIntake.safeAddress(item.email) != nil &&
                !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    enum Invalid: LocalizedError {
        case size, message, review, recipientMismatch
        var errorDescription: String? {
            switch self {
            case .size: return "单封邮件最大为 8 MB，且不能为空。"
            case .message: return "未找到有效邮件头或正文。可改用粘贴正文。"
            case .review: return "请先逐条核对勾选的邮件、客户地址和拟关联项目。"
            case .recipientMismatch: return "关联项目的邮箱与本次确认的客户邮箱不同。"
            }
        }
    }

    static func file(_ url: URL, knownSources: [String] = []) throws -> Entry {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              url.pathExtension.caseInsensitiveCompare("eml") == .orderedSame else { throw Invalid.message }
        guard let size = values.fileSize, size > 0, size <= maxBytes else { throw Invalid.size }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maxBytes {
            guard let part = try handle.read(upToCount: min(maxBytes + 1 - data.count, 65_536)),
                  !part.isEmpty else { break }
            data.append(part)
        }
        return try parseRFC(data, knownSources: knownSources)
    }

    static func paste(_ text: String, knownSources: [String] = []) throws -> Entry {
        guard !text.isEmpty, text.utf8.count <= maxBytes else { throw Invalid.size }
        let data = Data(text.utf8)
        let header = text.prefix(8192).replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n").first ?? ""
        func has(_ names: String) -> Bool {
            header.range(of: "(?m)^(?:\(names)):[^\\n]+", options: [.regularExpression, .caseInsensitive]) != nil
        }
        if has("from|reply-to") && has("date|to|message-id|mime-version|subject") { return try parseRFC(data, knownSources: knownSources) }
        let proposal = AtlasIntake.parse(text, knownSources: knownSources)
        return external(proposal, data: data, subject: proposal.inquiry.title, label: "粘贴邮件")
    }

    static func parseRFC(_ data: Data, knownSources: [String] = []) throws -> Entry {
        guard !data.isEmpty, data.count <= maxBytes else { throw Invalid.size }
        let parsed = MIMECodec.parse(rawData: data)
        guard !parsed.from.isEmpty || !parsed.replyTo.isEmpty, !parsed.html.isEmpty || !parsed.plainText.isEmpty
        else { throw Invalid.message }
        let text = parsed.plainText.isEmpty || parsed.plainText == MailHTML.plainText(parsed.html)
            ? unquotedHTML(parsed.html) : parsed.plainText
        var proposal = AtlasIntake.parse(text, subject: parsed.subject, from: parsed.from, replyTo: parsed.replyTo, knownSources: knownSources)
        proposal.date = parsed.date
        var entry = external(proposal, data: data, subject: parsed.subject, label: "本地 .eml")
        entry.sender = String(parsed.from.prefix(512))
        entry.recipient = String(parsed.to.prefix(512))
        entry.replyTo = String(parsed.replyTo.prefix(512))
        entry.attachmentCount = parsed.attachments.count
        return entry
    }

    private static func unquotedHTML(_ input: String) -> String {
        let html = String(input.prefix(160_000))
        guard let root = MailHTML.parsed(html)?.rootElement() else { return MailHTML.plainText(html) }
        var pending: [XMLNode] = [root]
        while let next = pending.popLast() {
            if let element = next as? XMLElement,
               element.name?.lowercased() == "blockquote" ||
               element.attribute(forName: "data-ml-quote") != nil ||
               element.attribute(forName: "class")?.stringValue?.lowercased().contains("gmail_quote") == true {
                element.detach()
            } else {
                pending.append(contentsOf: next.children ?? [])
            }
        }
        return MailHTML.plainText(root.xmlString)
    }

    private static func external(_ input: AtlasIntake, data: Data, subject: String, label: String) -> Entry {
        var proposal = input
        // Record an exact import identity, not the original file or attachments.
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        proposal.key = "atlas-import:\(digest)"
        proposal.stableID = digest
        proposal.account = externalAccount
        proposal.originalSubject = String(subject.prefix(300))
        return Entry(proposal: proposal, displayAccount: label)
    }

    static func duplicate(_ entry: Entry, links: [AtlasLink]) -> AtlasLink? {
        guard let key = entry.proposal.key, let account = entry.proposal.account, let stableID = entry.proposal.stableID
        else { return nil }
        return links.first { $0.key == key || ($0.account == account && $0.stableID == stableID) }
    }

    static func matching(_ entry: Entry, data: AtlasData) -> [AtlasInquiry] {
        guard let address = AtlasIntake.safeAddress(entry.item.email) else { return [] }
        func score(_ row: AtlasInquiry) -> Int {
            func normal(_ s: String) -> String {
                s.replacingOccurrences(of: #"^(?:\s*(?:re|fwd?)\s*:\s*)+"#, with: "",
                                       options: [.regularExpression, .caseInsensitive]).lowercased()
            }
            return (normal(entry.title) == normal(row.title) ? 4 : 0)
                + (!entry.item.equipment.isEmpty && entry.item.equipment.caseInsensitiveCompare(row.equipment) == .orderedSame ? 2 : 0)
                + (!entry.item.material.isEmpty && entry.item.material.caseInsensitiveCompare(row.material) == .orderedSame ? 1 : 0)
        }
        return data.inquiries.filter { $0.email.caseInsensitiveCompare(address) == .orderedSame }.sorted {
            let a = score($0), b = score($1)
            return a == b ? $0.created > $1.created : a > b
        }
    }

    static func commit(_ entries: [Entry], into data: inout AtlasData) throws {
        let accepted = entries.filter(\.included)
        guard !accepted.isEmpty, accepted.count <= maxFiles, accepted.allSatisfy(\.valid) else { throw Invalid.review }

        var next = data
        for entry in accepted {
            if duplicate(entry, links: next.links) != nil { throw AtlasError.duplicate }
            var row = entry.item
            if let destination = entry.destination {
                guard let target = next.inquiry(destination) else { throw AtlasError.invalid }
                guard !target.email.isEmpty, target.email.caseInsensitiveCompare(row.email) == .orderedSame else {
                    throw Invalid.recipientMismatch
                }
                row.id = target.id
            } else {
                let matches = matching(entry, data: next)
                if let prior = matches.first, Set(matches.map(\.contactID)).count == 1,
                   row.company.isEmpty || prior.company.isEmpty || prior.company.caseInsensitiveCompare(row.company) == .orderedSame {
                    row.contactID = prior.contactID
                }
            }
            guard let link = entry.proposal.link(to: row, source: row.source) else { throw AtlasError.invalid }
            try next.save(row, link: link, existingOnly: entry.destination != nil)
        }
        data = next
    }
}
