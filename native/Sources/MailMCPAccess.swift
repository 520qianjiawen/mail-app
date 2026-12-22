import Foundation
import CryptoKit

enum MailMCPAccess {
    static func validToken(_ token: String) -> Bool {
        (32...128).contains(token.utf8.count) && token.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func permitsNativeClient(origin: String?, host: String?, port: Int) -> Bool {
        guard origin == nil, let host else { return false }
        return host == "127.0.0.1:\(port)" || host.lowercased() == "localhost:\(port)"
    }

    static func verifier(for token: String) -> String? {
        guard validToken(token) else { return nil }
        return SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func validVerifier(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isAuthorized(verifier expected: String, authorization: String?) -> Bool {
        guard validVerifier(expected), let authorization, authorization.hasPrefix("Bearer "),
              let calculated = verifier(for: String(authorization.dropFirst(7))) else { return false }
        let supplied = Array(calculated.utf8)
        let stored = Array(expected.utf8)
        guard supplied.count == stored.count else { return false }
        var difference: UInt8 = 0
        for i in stored.indices { difference |= stored[i] ^ supplied[i] }
        return difference == 0
    }

    static func isAuthorized(verifiers: [String], authorization: String?) -> Bool {
        verifiers.contains { isAuthorized(verifier: $0, authorization: authorization) }
    }
}

struct MCPAttachmentStore {
    var root = FileManager.default.temporaryDirectory.appendingPathComponent("atlas-mail-mcp-private-v1", isDirectory: true)
    var limit = 10
    var maxBytes = 25 * 1024 * 1024
    var ttl: TimeInterval = 15 * 60
    private let fm = FileManager.default

    private var entries: [(url: URL, created: Date)] {
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return [] }
        return (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]))?.compactMap { path -> (url: URL, created: Date)? in
            guard UUID(uuidString: path.lastPathComponent) != nil else { return nil }
            let created = try? path.resourceValues(forKeys: [.creationDateKey]).creationDate
            return (path, created ?? .distantPast)
        }.sorted { $0.created < $1.created } ?? []
    }

    func purgeExpired(now: Date = Date()) {
        for entry in entries where now.timeIntervalSince(entry.created) >= ttl { try? fm.removeItem(at: entry.url) }
    }

    func purgeAll() {
        for entry in entries { try? fm.removeItem(at: entry.url) }
    }

    func save(data: Data, name: String) -> String? {
        guard limit > 0, data.count <= maxBytes else { return nil }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let values = try root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else { return nil }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            purgeExpired()
            let live = entries
            for entry in live.prefix(max(0, live.count - limit + 1)) { try fm.removeItem(at: entry.url) }
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let base = (name as NSString).lastPathComponent
                .replacingOccurrences(of: "[^A-Za-z0-9._\\-\\u{4e00}-\\u{9fff} ]", with: "_", options: .regularExpression)
            let safeName = base.isEmpty || base == "." || base == ".." ? "attachment.bin" : String(base.prefix(75))
            let file = folder.appendingPathComponent(safeName, isDirectory: false)
            try data.write(to: file, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file.path
        } catch {
            try? fm.removeItem(at: folder)
            return nil
        }
    }
}
