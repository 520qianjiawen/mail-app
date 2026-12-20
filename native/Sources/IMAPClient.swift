import Foundation
import CryptoKit

enum IMAPClientError: LocalizedError {
    case greeting(String)
    case startTLSUnsupported
    case authFailed(String)
    case commandFailed(String)
    case protocolError(String)
    case trashUnavailable
    case scopedDeleteUnsupported
    case scopedMoveUnsupported
    case mailboxUnavailable
    case sameMailbox
    case invalidMutationUID

    var safeMutationMessage: String? {
        switch self {
        case .trashUnavailable: return "找不到回收站，未删除邮件"
        case .scopedDeleteUnsupported: return "服务器不支持按邮件永久删除，未删除邮件"
        case .scopedMoveUnsupported: return "服务器不支持安全移动，未移动邮件"
        case .mailboxUnavailable: return "找不到邮件文件夹，请刷新后重试"
        case .sameMailbox: return "邮件已在目标文件夹"
        case .invalidMutationUID: return "邮件编号无效，请刷新后重试"
        default: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .greeting(let msg): return "IMAP 握手失败：\(msg)"
        case .startTLSUnsupported: return "IMAP 服务器不支持 STARTTLS"
        case .authFailed(let msg): return "IMAP 登录失败：\(msg)"
        case .commandFailed(let msg): return "IMAP 操作失败：\(msg)"
        case .protocolError(let msg): return "IMAP 协议解析失败：\(msg)"
        case .trashUnavailable, .scopedDeleteUnsupported, .scopedMoveUnsupported,
             .mailboxUnavailable, .sameMailbox, .invalidMutationUID:
            return safeMutationMessage
        }
    }
}

/// Deterministic numeric ID generator for IMAP mailbox names so they satisfy
/// Mail Lite's `Trust.numericID` invariant across cache, view windows, and actions.
enum IMAPFolderID {
    static func make(_ mailboxName: String) -> String {
        let digest = SHA256.hash(data: Data(mailboxName.utf8))
        var value: UInt64 = 0
        for byte in digest.prefix(7) {
            value = (value << 8) | UInt64(byte)
        }
        return String(max(1, value))
    }
}

/// Pure Swift async IMAP4rev1 client built on TLSLineConnection.
/// Supports SSL/TLS (993), STARTTLS (143), Modified UTF-7 folder names,
/// IMAP ID (for 163/126/Yeah), SPECIAL-USE mapping, UID FETCH/SEARCH/STORE/MOVE/APPEND.
final class IMAPConnection {
    private let conn: TLSLineConnection
    private var tagCounter = 0
    private(set) var capabilities: Set<String> = []

    struct Response {
        let status: String // OK / NO / BAD
        let text: String
        let untaggedLines: [String]
        let literals: [Data]
        /// Ordered items preserving exact association between untagged lines and literals.
        let entries: [(line: String, literal: Data?)]
    }

    init(config: IMAPSMTPConfig) throws {
        conn = try TLSLineConnection(
            host: config.imapHost,
            port: config.imapPort,
            implicitTLS: config.imapSecurity == .sslTls,
            timeout: 30
        )
    }

    deinit {
        conn.close()
    }

    func close() {
        conn.close()
    }

    private func nextTag() -> String {
        tagCounter += 1
        return String(format: "A%04d", tagCounter)
    }

    static func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private func readResponse(for tag: String) async throws -> Response {
        var untagged: [String] = []
        var literals: [Data] = []
        var entries: [(String, Data?)] = []

        while true {
            let line = try await conn.readLine()
            if line.hasPrefix("\(tag) ") {
                let rest = String(line.dropFirst(tag.count + 1))
                let status = rest.components(separatedBy: " ").first?.uppercased() ?? "BAD"
                let text = rest.count > status.count ? String(rest.dropFirst(status.count)).trimmingCharacters(in: .whitespaces) : ""
                return Response(status: status, text: text, untaggedLines: untagged, literals: literals, entries: entries)
            }
            if let literalSize = trailingLiteralSize(in: line) {
                let data = try await conn.readExact(literalSize)
                literals.append(data)
                // Read trailing line fragment after literal (usually ")" or flags)
                let tail = try await conn.readLine()
                let combined = line + " " + tail
                untagged.append(combined)
                entries.append((combined, data))
            } else {
                untagged.append(line)
                entries.append((line, nil))
            }
        }
    }

    private func trailingLiteralSize(in line: String) -> Int? {
        guard line.hasSuffix("}"), let open = line.lastIndex(of: "{") else { return nil }
        let numStr = String(line[line.index(after: open)..<line.index(before: line.endIndex)])
            .replacingOccurrences(of: "+", with: "")
        return Int(numStr)
    }

    @discardableResult
    func command(_ body: String) async throws -> Response {
        let tag = nextTag()
        try await conn.writeLine("\(tag) \(body)")
        let resp = try await readResponse(for: tag)
        guard resp.status == "OK" else {
            throw IMAPClientError.commandFailed(resp.text.isEmpty ? resp.status : resp.text)
        }
        return resp
    }

    func connectAndLogin(config: IMAPSMTPConfig, password: String) async throws {
        let greeting = try await conn.readLine()
        guard greeting.hasPrefix("* OK") || greeting.hasPrefix("* PREAUTH") else {
            throw IMAPClientError.greeting(greeting)
        }
        if let capResp = try? await command("CAPABILITY") {
            parseCapabilities(from: capResp)
        }
        if config.imapSecurity == .startTLS {
            guard capabilities.contains("STARTTLS") else {
                throw IMAPClientError.startTLSUnsupported
            }
            _ = try await command("STARTTLS")
            conn.startTLS()
            capabilities.removeAll()
            if let capResp = try? await command("CAPABILITY") {
                parseCapabilities(from: capResp)
            }
        }
        do {
            let loginResp = try await command("LOGIN \(Self.quote(config.effectiveUsername)) \(Self.quote(password))")
            capabilities.removeAll()
            parseCapabilities(from: loginResp)
        } catch {
            throw IMAPClientError.authFailed(error.localizedDescription)
        }
        if let capResp = try? await command("CAPABILITY") {
            parseCapabilities(from: capResp)
        }
        // Send IMAP ID (RFC 2971) — required by NetEase 163/126/Yeah mailboxes
        if capabilities.contains("ID") {
            _ = try? await command("ID (\"name\" \"Mail Lite\" \"version\" \"0.4.86\" \"vendor\" \"Mail Lite\")")
        }
    }

    private func parseCapabilities(from resp: Response) {
        if let tokens = Self.advertisedCapabilities(lines: resp.untaggedLines, taggedText: resp.text) {
            capabilities = tokens
        }
    }

    static func advertisedCapabilities(lines: [String], taggedText: String) -> Set<String>? {
        func tokens(_ text: Substring) -> Set<String> {
            Set(text.uppercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init))
        }
        for line in lines.reversed() where line.uppercased().hasPrefix("* CAPABILITY ") {
            return tokens(line.dropFirst("* CAPABILITY ".count))
        }
        if taggedText.uppercased().hasPrefix("[CAPABILITY "), let close = taggedText.firstIndex(of: "]") {
            return tokens(taggedText[..<close].dropFirst("[CAPABILITY ".count))
        }
        return nil
    }

    func logout() async {
        _ = try? await command("LOGOUT")
        close()
    }

    func append(mailbox: String, flags: String = "\\Seen", data: Data) async throws {
        let tag = nextTag()
        try await conn.writeLine("\(tag) APPEND \(Self.quote(mailbox)) (\(flags)) {\(data.count)}")
        let cont = try await conn.readLine()
        guard cont.hasPrefix("+") else {
            throw IMAPClientError.commandFailed(cont)
        }
        try await conn.write(data)
        try await conn.writeLine("")
        let resp = try await readResponse(for: tag)
        guard resp.status == "OK" else {
            throw IMAPClientError.commandFailed(resp.text)
        }
    }
}

enum IMAPClient {
    // MARK: - Modified UTF-7 decoding/encoding (RFC 3501 §5.1.3)

    static func decodeModifiedUTF7(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var output = ""
        var i = input.startIndex
        while i < input.endIndex {
            if input[i] == "&" {
                let next = input.index(after: i)
                if next < input.endIndex && input[next] == "-" {
                    output.append("&")
                    i = input.index(after: next)
                    continue
                }
                if let dash = input[next...].firstIndex(of: "-") {
                    let b64Part = String(input[next..<dash]).replacingOccurrences(of: ",", with: "/")
                    let rem = b64Part.count % 4
                    let padded = rem == 0 ? b64Part : b64Part + String(repeating: "=", count: 4 - rem)
                    if let data = Data(base64Encoded: padded),
                       let decoded = String(data: data, encoding: .utf16BigEndian) {
                        output.append(decoded)
                        i = input.index(after: dash)
                        continue
                    }
                }
            }
            output.append(input[i])
            i = input.index(after: i)
        }
        return output
    }

    static func encodeModifiedUTF7(_ input: String) -> String {
        var result = ""
        var nonASCII = ""
        func flushNonASCII() {
            guard !nonASCII.isEmpty else { return }
            if let data = nonASCII.data(using: .utf16BigEndian) {
                let b64 = data.base64EncodedString()
                    .replacingOccurrences(of: "/", with: ",")
                    .replacingOccurrences(of: "=", with: "")
                result += "&\(b64)-"
            }
            nonASCII = ""
        }
        for scalar in input.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E {
                flushNonASCII()
                if scalar == "&" {
                    result += "&-"
                } else {
                    result.append(Character(scalar))
                }
            } else {
                nonASCII.append(Character(scalar))
            }
        }
        flushNonASCII()
        return result
    }

    // MARK: - Connection test

    static func testConnection(config: IMAPSMTPConfig, password: String) async throws {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)
        _ = try await client.command("LIST \"\" \"*\"")
        await client.logout()
    }

    // MARK: - Folder discovery & status

    private struct RawMailbox {
        let rawName: String
        let displayName: String
        let flags: Set<String>
    }

    private static func parseListLine(_ line: String) -> RawMailbox? {
        guard line.uppercased().hasPrefix("* LIST ") else { return nil }
        guard let openParen = line.firstIndex(of: "("),
              let closeParen = line[openParen...].firstIndex(of: ")") else { return nil }
        let flagText = String(line[line.index(after: openParen)..<closeParen])
        let flags = Set(flagText.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.map { $0.lowercased() })
        if flags.contains("\\noselect") { return nil }

        var rest = String(line[line.index(after: closeParen)...]).trimmingCharacters(in: .whitespaces)
        // Skip hierarchy delimiter (NIL or "x")
        if rest.uppercased().hasPrefix("NIL ") {
            rest = String(rest.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        } else if rest.hasPrefix("\"") {
            var idx = rest.index(after: rest.startIndex)
            while idx < rest.endIndex {
                if rest[idx] == "\\" {
                    idx = rest.index(after: idx)
                    if idx < rest.endIndex { idx = rest.index(after: idx) }
                } else if rest[idx] == "\"" {
                    idx = rest.index(after: idx)
                    break
                } else {
                    idx = rest.index(after: idx)
                }
            }
            rest = String(rest[idx...]).trimmingCharacters(in: .whitespaces)
        }
        guard !rest.isEmpty else { return nil }
        var rawName = rest
        if rawName.hasPrefix("\"") && rawName.hasSuffix("\"") && rawName.count >= 2 {
            rawName = String(rawName.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        let decoded = decodeModifiedUTF7(rawName)
        return RawMailbox(rawName: rawName, displayName: decoded, flags: flags)
    }

    private static func mapSystemRole(raw: RawMailbox) -> String? {
        let lower = raw.displayName.lowercased()
        let lastComponent = lower.components(separatedBy: CharacterSet(charactersIn: "/.")).last ?? lower
        if raw.rawName.uppercased() == "INBOX" || raw.flags.contains("\\inbox") { return "Inbox" }
        if raw.flags.contains("\\sent") { return "Sent" }
        if raw.flags.contains("\\drafts") { return "Drafts" }
        if raw.flags.contains("\\trash") { return "Trash" }
        if raw.flags.contains("\\junk") { return "Spam" }

        switch lastComponent {
        case "inbox", "收件箱": return "Inbox"
        case "sent", "sent messages", "sent items", "sent mail", "已发送": return "Sent"
        case "drafts", "draft", "草稿", "草稿箱": return "Drafts"
        case "trash", "deleted", "deleted items", "deleted messages", "bin", "已删除", "废纸篓", "回收站": return "Trash"
        case "junk", "spam", "junk e-mail", "junk email", "bulk mail", "垃圾邮件", "广告邮件": return "Spam"
        default: return nil
        }
    }

    static func discover(account: MailAccount, config: IMAPSMTPConfig, password: String) async throws -> MailboxSession {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)

        let listResp = try await client.command("LIST \"\" \"*\"")
        var rawBoxes = listResp.untaggedLines.compactMap(parseListLine)
        if !rawBoxes.contains(where: { $0.rawName.uppercased() == "INBOX" }) {
            rawBoxes.insert(RawMailbox(rawName: "INBOX", displayName: "INBOX", flags: ["\\inbox"]), at: 0)
        }

        var assignedRoles = Set<String>()
        var folders: [MailFolder] = []
        for box in rawBoxes {
            // Skip Gmail "[Gmail]/All Mail" or "[Gmail]" container duplicates if role already assigned
            if box.flags.contains("\\all") { continue }
            var role = mapSystemRole(raw: box)
            if let r = role, assignedRoles.contains(r) {
                role = nil
            } else if let r = role {
                assignedRoles.insert(r)
            }
            let id = IMAPFolderID.make(box.rawName)
            let path: String
            let displayTitle: String
            if let role {
                path = "/\(role)"
                displayTitle = role
            } else {
                let cleanPath = box.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                path = "/" + cleanPath
                displayTitle = cleanPath.components(separatedBy: CharacterSet(charactersIn: "/.")).last ?? cleanPath
            }
            // Store raw IMAP mailbox name in `type` so all subsequent IMAP commands use the exact server name.
            var folder = MailFolder(id: id, name: displayTitle, path: path, type: box.rawName)
            if role == "Inbox" || role == "Drafts" || role == "Spam" {
                if let status = try? await client.command("STATUS \(IMAPConnection.quote(box.rawName)) (MESSAGES UNSEEN)") {
                    for line in status.untaggedLines where line.uppercased().contains("STATUS") {
                        if let unseen = extractNumber(after: "UNSEEN", in: line) { folder.unread = unseen }
                        if let total = extractNumber(after: "MESSAGES", in: line) { folder.total = total }
                    }
                }
            }
            folders.append(folder)
        }

        await client.logout()
        let email = config.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = config.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let identities: [MailSenderIdentity] = displayName.isEmpty
            ? []
            : [MailSenderIdentity(address: email, displayName: displayName)]
        return MailboxSession(
            accountID: account.id,
            remoteID: "1",
            email: email,
            origin: config.originURL,
            folders: folders,
            addresses: [email],
            senderIdentities: identities.isEmpty ? nil : identities
        )
    }

    // MARK: - Fetch message list

    static func fetchMessages(
        account: MailAccount,
        context: MailboxSession,
        folder: MailFolder,
        config: IMAPSMTPConfig,
        password: String,
        start: Int = 1,
        limit: Int = 50,
        filter: Int = 0
    ) async throws -> InboxPage {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)

        let mailbox = folder.type.isEmpty ? "INBOX" : folder.type
        _ = try await client.command("EXAMINE \(IMAPConnection.quote(mailbox))")

        let searchCriteria: String
        switch filter {
        case 1: searchCriteria = "UNSEEN"
        case 3: searchCriteria = "FLAGGED"
        default: searchCriteria = "ALL"
        }

        let searchResp = try await client.command("UID SEARCH \(searchCriteria)")
        var uids: [UInt64] = []
        for line in searchResp.untaggedLines where line.uppercased().hasPrefix("* SEARCH") {
            let parts = line.dropFirst("* SEARCH".count).split(separator: " ")
            for part in parts {
                if let uid = UInt64(part) { uids.append(uid) }
            }
        }
        // Newest first (descending UID order)
        uids.sort(by: >)

        let zeroBasedStart = max(0, start - 1)
        guard zeroBasedStart < uids.count else {
            await client.logout()
            return InboxPage(messages: [], remoteID: context.remoteID, folderID: folder.id, next: start, more: false, email: context.email, mailbox: context)
        }

        let pageEnd = min(uids.count, zeroBasedStart + limit)
        let slice = Array(uids[zeroBasedStart..<pageEnd])
        let uidSet = slice.map(String.init).joined(separator: ",")

        let fetchCmd = "UID FETCH \(uidSet) (UID FLAGS INTERNALDATE BODY.PEEK[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID IN-REPLY-TO REFERENCES CONTENT-TYPE)])"
        let fetchResp = try await client.command(fetchCmd)
        let parsed = parseFetchHeaders(
            entries: fetchResp.entries,
            accountID: account.id,
            remoteID: context.remoteID,
            folderID: folder.id,
            origin: context.origin
        )

        await client.logout()
        let filtered = filter == 2 ? parsed.filter { $0.attachment } : parsed
        return InboxPage(
            messages: filtered.sorted { $0.date > $1.date },
            remoteID: context.remoteID,
            folderID: folder.id,
            next: start + slice.count,
            more: pageEnd < uids.count,
            email: context.email,
            mailbox: context
        )
    }

    // MARK: - Search

    static func search(
        account: MailAccount,
        context: MailboxSession,
        query: String,
        config: IMAPSMTPConfig,
        password: String,
        start: Int = 1,
        limit: Int = 50
    ) async throws -> InboxPage {
        guard let inbox = context.inbox else { throw MailFailure.folder }
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)

        let mailbox = inbox.type.isEmpty ? "INBOX" : inbox.type
        _ = try await client.command("EXAMINE \(IMAPConnection.quote(mailbox))")

        let clean = query.replacingOccurrences(of: "\"", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = IMAPConnection.quote(clean)
        let searchResp: IMAPConnection.Response
        if clean.unicodeScalars.allSatisfy({ $0.value < 128 }) {
            searchResp = try await client.command("UID SEARCH OR OR SUBJECT \(quoted) FROM \(quoted) TEXT \(quoted)")
        } else {
            do {
                searchResp = try await client.command("UID SEARCH CHARSET UTF-8 OR SUBJECT \(quoted) FROM \(quoted)")
            } catch {
                await client.logout()
                return InboxPage(messages: [], remoteID: context.remoteID, folderID: inbox.id, next: start, more: false, email: context.email, mailbox: context)
            }
        }

        var uids: [UInt64] = []
        for line in searchResp.untaggedLines where line.uppercased().hasPrefix("* SEARCH") {
            for part in line.dropFirst("* SEARCH".count).split(separator: " ") {
                if let uid = UInt64(part) { uids.append(uid) }
            }
        }
        uids.sort(by: >)
        let zeroStart = max(0, start - 1)
        guard zeroStart < uids.count else {
            await client.logout()
            return InboxPage(messages: [], remoteID: context.remoteID, folderID: inbox.id, next: start, more: false, email: context.email, mailbox: context)
        }
        let end = min(uids.count, zeroStart + limit)
        let slice = Array(uids[zeroStart..<end])
        let fetchResp = try await client.command("UID FETCH \(slice.map(String.init).joined(separator: ",")) (UID FLAGS INTERNALDATE BODY.PEEK[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID IN-REPLY-TO REFERENCES CONTENT-TYPE)])")
        let messages = parseFetchHeaders(
            entries: fetchResp.entries,
            accountID: account.id,
            remoteID: context.remoteID,
            folderID: inbox.id,
            origin: context.origin
        )
        await client.logout()
        return InboxPage(
            messages: messages.sorted { $0.date > $1.date },
            remoteID: context.remoteID,
            folderID: inbox.id,
            next: start + slice.count,
            more: end < uids.count,
            email: context.email,
            mailbox: context
        )
    }

    // MARK: - Fetch full message detail (MIME)

    static func fetchRawMessage(
        message: MailMessage,
        folder: MailFolder,
        config: IMAPSMTPConfig,
        password: String
    ) async throws -> Data {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)

        let mailbox = folder.type.isEmpty ? "INBOX" : folder.type
        _ = try await client.command("EXAMINE \(IMAPConnection.quote(mailbox))")
        let fetchResp = try await client.command("UID FETCH \(message.id) (BODY.PEEK[])")

        guard let rawData = fetchResp.entries.first(where: { $0.literal != nil })?.literal else {
            await client.logout()
            throw MailFailure.response
        }
        await client.logout()
        return rawData
    }

    static func fetchDetail(
        message: MailMessage,
        folder: MailFolder,
        config: IMAPSMTPConfig,
        password: String
    ) async throws -> (detail: MailDetail, binaries: [String: Data]) {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)

        let mailbox = folder.type.isEmpty ? "INBOX" : folder.type
        _ = try await client.command("EXAMINE \(IMAPConnection.quote(mailbox))")
        let fetchResp = try await client.command("UID FETCH \(message.id) (FLAGS BODY.PEEK[])")

        guard let rawData = fetchResp.entries.first(where: { $0.literal != nil })?.literal else {
            await client.logout()
            throw MailFailure.response
        }
        await client.logout()

        let parsed = MIMECodec.parse(rawData: rawData)
        var binaries: [String: Data] = [:]
        let attachments = parsed.attachments.map { att -> MailAttachment in
            binaries[att.id] = att.data
            return MailAttachment(id: att.id, name: att.name, size: att.data.count, cid: att.cid)
        }
        let inline = parsed.inlineImages.map { img -> MailAttachment in
            binaries[img.id] = img.data
            return MailAttachment(id: img.id, name: img.name, size: img.data.count, cid: img.cid)
        }

        var updatedMessage = message
        if !parsed.plainText.isEmpty && updatedMessage.preview.isEmpty {
            let preview = String(parsed.plainText.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).prefix(200))
            updatedMessage = MailMessage(
                accountID: message.accountID, remoteID: message.remoteID, folderID: message.folderID,
                id: message.id, origin: message.origin, subject: message.subject, sender: message.sender,
                preview: preview, date: message.date, attachment: !attachments.isEmpty || message.attachment,
                unread: message.unread, threadID: message.threadID, threadCount: message.threadCount,
                flag: message.flag, archived: message.archived, pinned: message.pinned,
                snoozedUntil: message.snoozedUntil, labels: message.labels,
                fromAddress: message.fromAddress, status2: message.status2
            )
        }

        var detail = MailDetail(
            message: updatedMessage,
            from: parsed.from.isEmpty ? message.sender : parsed.from,
            to: parsed.to,
            cc: parsed.cc,
            replyTo: parsed.replyTo,
            html: parsed.html,
            attachments: attachments,
            inline: inline
        )
        detail.rfcMessageID = parsed.messageID
        detail.rfcInReplyTo = parsed.inReplyTo
        detail.rfcReferences = parsed.references
        detail.sourceIP = MailSourceIP.parse(parsed.rawHeaderMap)
        detail.replyHeadersChecked = true
        return (detail, binaries)
    }

    // MARK: - Message actions (read/unread/flag/move/trash/spam/delete)

    static func perform(
        action: MailAction,
        messages: [MailMessage],
        context: MailboxSession,
        config: IMAPSMTPConfig,
        password: String
    ) async throws {
        guard !messages.isEmpty else { return }
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)

        let plans = try mutationPlans(
            action: action, messages: messages, context: context, capabilities: client.capabilities
        )
        for plan in plans {
            _ = try await client.command("SELECT \(IMAPConnection.quote(plan.mailbox))")
            for command in plan.commands {
                _ = try await client.command(command)
            }
        }
        await client.logout()
    }

    struct MutationPlan {
        let mailbox: String
        let commands: [String]
    }

    /// Build all plans before mutating any mailbox. Never use mailbox-wide EXPUNGE
    /// or CLOSE for a selection, even on servers without MOVE or UIDPLUS.
    static func mutationPlans(
        action: MailAction, messages: [MailMessage], context: MailboxSession, capabilities: Set<String>
    ) throws -> [MutationPlan] {
        switch action {
        case .pin, .snooze, .label: return []
        default: break
        }
        let rev2 = capabilities.contains("IMAP4REV2")
        let canMove = rev2 || capabilities.contains("MOVE")
        let canExpungeUIDs = rev2 || capabilities.contains("UIDPLUS")
        let folders = context.folders
        func usableMailbox(_ name: String) -> Bool {
            !name.isEmpty && !name.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 })
        }

        return try Dictionary(grouping: messages, by: \.folderID).sorted { $0.key < $1.key }.map { folderID, items in
            guard let source = folders.first(where: { $0.id == folderID }), usableMailbox(source.type) else {
                throw IMAPClientError.mailboxUnavailable
            }
            let ids = try items.map { item -> String in
                guard !item.id.isEmpty, item.id.utf8.allSatisfy({ (48...57).contains($0) }),
                      let uid = UInt32(item.id), uid > 0 else { throw IMAPClientError.invalidMutationUID }
                return String(uid)
            }
            let uidSet = ids.joined(separator: ",")
            let markDeleted = "UID STORE \(uidSet) +FLAGS.SILENT (\\Deleted)"
            let expunge = "UID EXPUNGE \(uidSet)"
            func move(to destination: MailFolder?) throws -> [String] {
                guard let destination, usableMailbox(destination.type) else {
                    throw IMAPClientError.mailboxUnavailable
                }
                guard source.id != destination.id, source.type != destination.type,
                      !(source.type.uppercased() == "INBOX" && destination.type.uppercased() == "INBOX") else {
                    throw IMAPClientError.sameMailbox
                }
                let quoted = IMAPConnection.quote(destination.type)
                if canMove { return ["UID MOVE \(uidSet) \(quoted)"] }
                guard canExpungeUIDs else { throw IMAPClientError.scopedMoveUnsupported }
                return ["UID COPY \(uidSet) \(quoted)", markDeleted, expunge]
            }

            let commands: [String]
            switch action {
            case .read:
                commands = ["UID STORE \(uidSet) +FLAGS.SILENT (\\Seen)"]
            case .unread:
                commands = ["UID STORE \(uidSet) -FLAGS.SILENT (\\Seen)"]
            case .flag(let flag):
                let add = flag != "flag_not_set" && !flag.isEmpty
                commands = ["UID STORE \(uidSet) \(add ? "+" : "-")FLAGS.SILENT (\\Flagged)"]
            case .trash:
                if source.systemName == "Trash" {
                    guard canExpungeUIDs else { throw IMAPClientError.scopedDeleteUnsupported }
                    commands = [markDeleted, expunge]
                } else {
                    guard let trash = folders.first(where: { $0.systemName == "Trash" }), usableMailbox(trash.type) else {
                        throw IMAPClientError.trashUnavailable
                    }
                    commands = try move(to: trash)
                }
            case .spam:
                commands = try move(to: folders.first(where: { $0.systemName == "Spam" }))
            case .notSpam, .unarchive:
                commands = try move(to: context.inbox)
            case .move(let id):
                commands = try move(to: folders.first(where: { $0.id == id }))
            case .archive:
                commands = try move(to: folders.first(where: { $0.name.lowercased() == "archive" || $0.name == "归档" }))
            case .pin, .snooze, .label:
                commands = []
            }
            return MutationPlan(mailbox: source.type, commands: commands)
        }
    }

    // MARK: - Append sent message

    static func appendSent(rawMessage: Data, sentMailbox: String, config: IMAPSMTPConfig, password: String) async {
        do {
            let client = try IMAPConnection(config: config)
            defer { client.close() }
            try await client.connectAndLogin(config: config, password: password)
            try await client.append(mailbox: sentMailbox, flags: "\\Seen", data: rawMessage)
            await client.logout()
        } catch {
            // Best-effort: many providers (Gmail, Zoho, etc.) auto-save sent mail on SMTP submit.
        }
    }

    // MARK: - Folder management

    static func createFolder(name: String, config: IMAPSMTPConfig, password: String) async throws {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)
        _ = try await client.command("CREATE \(IMAPConnection.quote(encodeModifiedUTF7(name)))")
        await client.logout()
    }

    static func renameFolder(oldMailbox: String, newName: String, config: IMAPSMTPConfig, password: String) async throws {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)
        _ = try await client.command("RENAME \(IMAPConnection.quote(oldMailbox)) \(IMAPConnection.quote(encodeModifiedUTF7(newName)))")
        await client.logout()
    }

    static func deleteFolder(mailbox: String, config: IMAPSMTPConfig, password: String) async throws {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)
        _ = try await client.command("DELETE \(IMAPConnection.quote(mailbox))")
        await client.logout()
    }

    static func emptyFolder(mailbox: String, config: IMAPSMTPConfig, password: String) async throws {
        let client = try IMAPConnection(config: config)
        defer { client.close() }
        try await client.connectAndLogin(config: config, password: password)
        _ = try await client.command("SELECT \(IMAPConnection.quote(mailbox))")
        _ = try? await client.command("UID STORE 1:* +FLAGS.SILENT (\\Deleted)")
        _ = try await client.command("EXPUNGE")
        await client.logout()
    }

    // MARK: - FETCH header parsing

    private static func parseFetchHeaders(
        entries: [(line: String, literal: Data?)],
        accountID: String,
        remoteID: String,
        folderID: String,
        origin: URL
    ) -> [MailMessage] {
        var result: [MailMessage] = []
        for entry in entries {
            let line = entry.line
            guard line.uppercased().contains("FETCH"), let literal = entry.literal else { continue }
            guard let uid = extractNumber(after: "UID", in: line) else { continue }

            let flags = extractFlags(in: line)
            let unread = !flags.contains("\\seen")
            let flagged = flags.contains("\\flagged")
            let answered = flags.contains("\\answered")
            let forwarded = flags.contains("$forwarded")

            let headerStr = String(data: literal, encoding: .utf8) ?? String(data: literal, encoding: .isoLatin1) ?? ""
            let headers = MIMECodec.parseHeaders(headerStr).flat

            let rawFrom = MIMECodec.decodeHeader(headers["from"] ?? "")
            let fromAddress = MailAddresses.extract(rawFrom).first
            let senderName = extractDisplayName(from: rawFrom) ?? fromAddress ?? "未知发件人"
            let rawSubject = MIMECodec.decodeHeader(headers["subject"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let subject = rawSubject.isEmpty ? "（无主题）" : rawSubject
            let date = MIMECodec.parseDate(headers["date"]) ?? extractInternalDate(in: line) ?? Date()
            let contentType = (headers["content-type"] ?? "").lowercased()
            let hasAttachment = contentType.contains("multipart/mixed")

            var status2: String? = nil
            if answered && forwarded { status2 = "3" }
            else if answered { status2 = "1" }
            else if forwarded { status2 = "2" }

            var message = MailMessage(
                accountID: accountID,
                remoteID: remoteID,
                folderID: folderID,
                id: String(uid),
                origin: origin,
                subject: subject,
                sender: senderName,
                preview: "",
                date: date,
                attachment: hasAttachment,
                unread: unread
            )
            message.flag = flagged ? "important" : "flag_not_set"
            message.fromAddress = fromAddress
            message.status2 = status2
            result.append(message)
        }
        return result
    }

    private static func extractNumber(after keyword: String, in line: String) -> Int? {
        let pattern = "\\b" + keyword + "\\s+([0-9]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return Int(line[range])
    }

    private static func extractFlags(in line: String) -> Set<String> {
        let pattern = #"FLAGS\s*\(([^)]*)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return [] }
        return Set(line[range].components(separatedBy: .whitespaces).filter { !$0.isEmpty }.map { $0.lowercased() })
    }

    private static func extractInternalDate(in line: String) -> Date? {
        let pattern = #"INTERNALDATE\s+"([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return MIMECodec.parseDate(String(line[range]))
    }

    private static func extractDisplayName(from rawFrom: String) -> String? {
        let trimmed = rawFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lt = trimmed.lastIndex(of: "<") {
            let name = String(trimmed[..<lt]).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            if !name.isEmpty { return name }
        }
        return nil
    }
}
