import Foundation

struct MailDeliveryFailure: Codable, Equatable {
    let originalID: String
    let recipient: String
    let diagnostic: String
}

/// Parse direct DSN parts only; never infer a failure from a subject or a quoted
/// conversation. Neither this parser nor its caller fetches links from mail.
enum MailDeliveryParser {
    static func candidate(_ message: MailMessage) -> Bool {
        MailAddresses.extract(message.fromAddress ?? message.sender).contains {
            let local = $0.split(separator: "@").first?.lowercased()
            return local == "mailer-daemon" || local == "postmaster"
        }
    }
    static func fields(_ text: String) -> [String: String] {
        var values: [String: String] = [:], last = ""
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let colon = line.firstIndex(of: ":"),
               line[..<colon].range(of: "^[A-Za-z][A-Za-z0-9-]*$", options: .regularExpression) != nil {
                last = line[..<colon].lowercased()
                values[last] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            } else if raw.hasPrefix(" ") || raw.hasPrefix("\t"), !last.isEmpty {
                values[last, default: ""] += " " + line
            }
        }
        return values
    }
    static func messageID(_ text: String?) -> String? {
        guard let text else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 998,
              value.range(of: "^<[^<>\\s]+@[^<>\\s]+>$", options: .regularExpression) != nil else { return nil }
        return value
    }
    private static func split(_ raw: String) -> (headers: [String: String], body: String) {
        let value = raw.trimmingCharacters(in: .newlines)
        guard let end = value.range(of: "\n\n") else { return (fields(value), "") }
        return (fields(String(value[..<end.lowerBound])), String(value[end.upperBound...]))
    }
    private static func decoded(_ body: String, headers: [String: String]) -> String? {
        switch headers["content-transfer-encoding"]?.lowercased() ?? "7bit" {
        case "base64":
            return Data(base64Encoded: body.filter { !$0.isWhitespace }).flatMap { String(data: $0, encoding: .utf8) }
        case "quoted-printable":
            return MailOriginalHTML.quotedPrintable(body).flatMap { String(data: $0, encoding: .utf8) }
        case "7bit", "8bit", "binary": return body
        default: return nil
        }
    }
    static func parse(_ raw: String) -> [MailDeliveryFailure] {
        guard raw.utf8.count <= MailOriginalHTML.limit else { return [] }
        let root = split(raw.replacingOccurrences(of: "\r\n", with: "\n"))
        let sender = MailAddresses.extract(root.headers["from"] ?? "")
        guard sender.count == 1, let local = sender[0].split(separator: "@").first?.lowercased(),
              local == "mailer-daemon" || local == "postmaster" else { return [] }
        let type = root.headers["content-type"] ?? ""
        guard type.lowercased().hasPrefix("multipart/"),
              let boundary = MailOriginalHTML.parameter("boundary", in: type), !boundary.isEmpty, boundary.count <= 200 else { return [] }
        var children: [String] = [], lines: [String] = [], inside = false, closed = false
        for line in root.body.components(separatedBy: "\n") {
            let delimiter = line.trimmingCharacters(in: .whitespaces)
            if delimiter == "--" + boundary || delimiter == "--" + boundary + "--" {
                if inside { children.append(lines.joined(separator: "\n")); lines = [] }
                if delimiter == "--" + boundary + "--" { closed = true; break }
                inside = true
            } else if inside { lines.append(line) }
        }
        guard closed, children.count <= 128 else { return [] }
        var originals: [String] = [], reports: [String] = [], fallback: [String] = []
        for child in children {
            let part = split(child), contentType = part.headers["content-type"] ?? "text/plain"
            let mime = contentType.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard let body = decoded(part.body, headers: part.headers) else { continue }
            if mime == "message/delivery-status" { reports.append(body) }
            let filename = MailOriginalHTML.parameter("filename", in: part.headers["content-disposition"] ?? "") ?? MailOriginalHTML.parameter("name", in: contentType) ?? ""
            if ["message/rfc822", "text/rfc822", "text/rfc822-headers"].contains(mime) || filename.lowercased().hasSuffix(".eml") {
                if let id = messageID(split(body).headers["message-id"]) { originals.append(id) }
            } else if mime == "text/plain" { fallback.append(body) }
            else if mime == "text/html" { fallback.append(MailHTML.plainText(body)) }
        }
        guard Set(originals).count == 1, let originalID = originals.first else { return [] }
        // Zoho sometimes renders the DSN fields in a human-readable body.
        // Require its reporting MTA and all per-recipient fields even then.
        if reports.isEmpty {
            reports = fallback.filter { fields($0)["reporting-mta"]?.lowercased().contains("zoho") == true }
        }
        var failures: [MailDeliveryFailure] = []
        for report in reports {
            // Final-Recipient starts each recipient section. Never transfer an
            // action/status from one recipient to another.
            let sections = report.components(separatedBy: "\n")
            var blocks: [String] = [], current: [String] = []
            for line in sections {
                if line.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("final-recipient:") {
                    if !current.isEmpty { blocks.append(current.joined(separator: "\n")) }
                    current = [line]
                } else if !current.isEmpty { current.append(line) }
            }
            if !current.isEmpty { blocks.append(current.joined(separator: "\n")) }
            for block in blocks {
                let values = fields(block)
                guard values["action"]?.lowercased() == "failed",
                      let status = values["status"], status.hasPrefix("5"),
                      let final = values["final-recipient"], let separator = final.firstIndex(of: ";"),
                      let diagnostic = values["diagnostic-code"], !diagnostic.isEmpty else { continue }
                let addresses = MailAddresses.extract(String(final[final.index(after: separator)...]))
                guard addresses.count == 1 else { continue }
                let failure = MailDeliveryFailure(originalID: originalID, recipient: addresses[0].lowercased(), diagnostic: String(diagnostic.prefix(1200)))
                if !failures.contains(failure) { failures.append(failure) }
            }
        }
        return failures
    }
}

struct MailDeliveryRecord: Codable {
    let accountID: String, remoteID: String, origin: URL, bounceKey: String
    let date: Date
    let failures: [MailDeliveryFailure]
}

@MainActor final class MailDeliveryStore {
    private let file: URL
    private(set) var records: [MailDeliveryRecord] = []
    private var readable = true
    init(directory: URL) {
        file = directory.appendingPathComponent("delivery-reports.json")
        if FileManager.default.fileExists(atPath: file.path) {
            do { records = try JSONDecoder().decode([MailDeliveryRecord].self, from: Data(contentsOf: file)) }
            catch { readable = false }
        }
    }
    func contains(_ message: MailMessage) -> Bool { records.contains { $0.bounceKey == message.key && $0.origin == message.origin && $0.remoteID == message.remoteID } }
    func save(_ record: MailDeliveryRecord) throws {
        guard readable else { throw MailFailure.response }
        var next = records.filter { $0.bounceKey != record.bounceKey || $0.origin != record.origin }
        next.append(record)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        records = next
    }
    func failures(for detail: MailDetail) -> [MailDeliveryFailure] {
        guard let id = MailDeliveryParser.messageID(detail.rfcMessageID) else { return [] }
        let recipients = Set(MailAddresses.extract(detail.to + "," + detail.cc + "," + (detail.bcc ?? "")).map { $0.lowercased() })
        var result: [MailDeliveryFailure] = []
        for record in records where record.accountID == detail.message.accountID && record.remoteID == detail.message.remoteID && record.origin == detail.message.origin {
            for failure in record.failures where failure.originalID == id && recipients.contains(failure.recipient) {
                if !result.contains(failure) { result.append(failure) }
            }
        }
        return result
    }
}
