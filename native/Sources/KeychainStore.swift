import Foundation
import CryptoKit

/// Local encrypted secret store under `~/Library/Application Support/Mail Lite/Native/`.
/// Replaces macOS Keychain calls so ad-hoc signed personal builds never trigger repeated
/// Keychain password prompts on launch or after upgrades.
final class LocalSecretStore: @unchecked Sendable {
    static let shared = LocalSecretStore()

    private let lock = NSLock()
    private let directoryURL: URL
    private let keyURL: URL
    private let vaultURL: URL

    private typealias Records = [String: [String: Data]]

    private enum VaultError: Error {
        case invalidKey, missingKey, sealedDataUnavailable
    }

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mail Lite/Native", isDirectory: true)
        self.directoryURL = base
        self.keyURL = base.appendingPathComponent(".vault.key")
        self.vaultURL = base.appendingPathComponent("vault.bin")
    }

    func load(service: String, account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return (try? readVaultLocked())?.records[service]?[account]
    }

    func loadAll(service: String) -> [String: Data] {
        (try? loadAllChecked(service: service)) ?? [:]
    }

    func loadAllChecked(service: String) throws -> [String: Data] {
        lock.lock()
        defer { lock.unlock() }
        return try readVaultLocked().records[service] ?? [:]
    }

    @discardableResult
    func save(_ data: Data, service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            var recordsAndKey = try readVaultLocked()
            recordsAndKey.records[service, default: [:]][account] = data
            try persistLocked(recordsAndKey.records, key: recordsAndKey.key)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func delete(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            var recordsAndKey = try readVaultLocked()
            guard var bucket = recordsAndKey.records[service], bucket.removeValue(forKey: account) != nil else { return true }
            recordsAndKey.records[service] = bucket.isEmpty ? nil : bucket
            try persistLocked(recordsAndKey.records, key: recordsAndKey.key)
            return true
        } catch {
            return false
        }
    }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A symlink with an unavailable target is still an existing entry.
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil { throw error }
            return nil
        }
    }

    private func readVaultLocked() throws -> (records: Records, key: SymmetricKey?) {
        // Read again before every mutation. Only an absent vault can be initialized;
        // an existing vault that cannot be read must not be replaced.
        let ciphertext = try readIfPresent(vaultURL)
        let key = try readIfPresent(keyURL).map { raw in
            guard raw.count == 32 else { throw VaultError.invalidKey }
            return SymmetricKey(data: raw)
        }
        guard let ciphertext else { return ([:], key) }
        guard let key else { throw VaultError.missingKey }
        let box = try AES.GCM.SealedBox(combined: ciphertext)
        let plaintext = try AES.GCM.open(box, using: key)
        return (try JSONDecoder().decode(Records.self, from: plaintext), key)
    }

    private func persistLocked(_ records: Records, key existingKey: SymmetricKey?) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let key: SymmetricKey
        if let existingKey {
            key = existingKey
        } else {
            key = SymmetricKey(size: .bits256)
            let raw = key.withUnsafeBytes { Data($0) }
            try raw.write(to: keyURL, options: .withoutOverwriting)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        }
        let plaintext = try JSONEncoder().encode(records)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else { throw VaultError.sealedDataUnavailable }
        try combined.write(to: vaultURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultURL.path)
    }
}

/// Stores IMAP/SMTP account passwords in the local encrypted vault (no macOS Keychain prompts).
enum MailAccountKeychain {
    private static let service = "local.mail-lite.native.imap-smtp"

    @discardableResult
    static func savePassword(_ password: String, for accountID: String) -> Bool {
        LocalSecretStore.shared.save(Data(password.utf8), service: service, account: accountID)
    }

    static func password(for accountID: String) -> String? {
        guard let data = LocalSecretStore.shared.load(service: service, account: accountID) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func deletePassword(for accountID: String) -> Bool {
        LocalSecretStore.shared.delete(service: service, account: accountID)
    }
}
