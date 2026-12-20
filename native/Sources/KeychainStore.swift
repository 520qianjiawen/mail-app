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
    private var cache: [String: [String: Data]]?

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
        return ensureLoadedLocked()[service]?[account]
    }

    func loadAll(service: String) -> [String: Data] {
        lock.lock()
        defer { lock.unlock() }
        return ensureLoadedLocked()[service] ?? [:]
    }

    @discardableResult
    func save(_ data: Data, service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var store = ensureLoadedLocked()
        var bucket = store[service] ?? [:]
        bucket[account] = data
        store[service] = bucket
        guard persistLocked(store) else { return false }
        cache = store
        return true
    }

    @discardableResult
    func delete(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var store = ensureLoadedLocked()
        guard var bucket = store[service] else { return true }
        bucket.removeValue(forKey: account)
        if bucket.isEmpty {
            store.removeValue(forKey: service)
        } else {
            store[service] = bucket
        }
        guard persistLocked(store) else { return false }
        cache = store
        return true
    }

    // MARK: - Private

    private func ensureLoadedLocked() -> [String: [String: Data]] {
        if let cache { return cache }
        var loaded: [String: [String: Data]] = [:]
        if let key = readKeyLocked(),
           let ciphertext = try? Data(contentsOf: vaultURL),
           let box = try? AES.GCM.SealedBox(combined: ciphertext),
           let plaintext = try? AES.GCM.open(box, using: key),
           let decoded = try? JSONDecoder().decode([String: [String: Data]].self, from: plaintext) {
            loaded = decoded
        }
        cache = loaded
        return loaded
    }

    private func readKeyLocked() -> SymmetricKey? {
        guard let raw = try? Data(contentsOf: keyURL), raw.count == 32 else { return nil }
        return SymmetricKey(data: raw)
    }

    private func loadOrCreateKeyLocked() -> SymmetricKey? {
        if let existing = readKeyLocked() { return existing }
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let key = SymmetricKey(size: .bits256)
            let raw = key.withUnsafeBytes { Data($0) }
            try raw.write(to: keyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            return key
        } catch {
            return nil
        }
    }

    private func persistLocked(_ store: [String: [String: Data]]) -> Bool {
        guard let key = loadOrCreateKeyLocked() else { return false }
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let plaintext = try JSONEncoder().encode(store)
            let sealed = try AES.GCM.seal(plaintext, using: key)
            guard let combined = sealed.combined else { return false }
            try combined.write(to: vaultURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultURL.path)
            return true
        } catch {
            return false
        }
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
