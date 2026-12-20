import Foundation

func runMailLocalSecretStoreTests(_ require: (Bool, String) -> Void) {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("mail-vault-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? files.removeItem(at: directory) }
    let keyURL = directory.appendingPathComponent(".vault.key")
    let vaultURL = directory.appendingPathComponent("vault.bin")
    let service = "test-mail"
    let original = Data("example-original".utf8)
    let extra = Data("example-extra".utf8)

    do {
        let store = LocalSecretStore(directory: directory)
        require(store.loadAll(service: service).isEmpty && !files.fileExists(atPath: directory.path),
                "reading an unused credential vault does not initialize it")
        require(store.save(original, service: service, account: "first") &&
                store.save(extra, service: "other-service", account: "second"),
                "first save initializes a vault and later saves preserve other credentials")
        require(LocalSecretStore(directory: directory).load(service: service, account: "first") == original,
                "a fresh store reads the existing vault")
        let originalKey = try Data(contentsOf: keyURL)
        let originalVault = try Data(contentsOf: vaultURL)

        let savedKeyURL = directory.appendingPathComponent("fixture-key-backup")
        try files.moveItem(at: keyURL, to: savedKeyURL)
        require(store.load(service: service, account: "first") == nil &&
                !store.save(extra, service: service, account: "third") &&
                !store.delete(service: service, account: "first"),
                "a missing key is an error for updates to an existing vault")
        require(!files.fileExists(atPath: keyURL.path) && (try? Data(contentsOf: vaultURL)) == originalVault,
                "writes after key loss neither create a replacement key nor change the vault")
        try files.moveItem(at: savedKeyURL, to: keyURL)
        require(store.load(service: service, account: "first") == original,
                "the same store can read the vault after the original key is restored")

        let damagedKey = Data("not a key".utf8)
        try damagedKey.write(to: keyURL)
        require(!store.save(extra, service: service, account: "third"), "a malformed key is not replaced")
        require((try? Data(contentsOf: keyURL)) == damagedKey && (try? Data(contentsOf: vaultURL)) == originalVault,
                "a malformed key and its vault stay unchanged")
        try originalKey.write(to: keyURL)

        let damagedVault = Data("not a vault".utf8)
        try damagedVault.write(to: vaultURL)
        require((try? store.loadAllChecked(service: service)) == nil, "credential cleanup distinguishes unreadable vault from empty vault")
        require(!store.save(extra, service: service, account: "third") &&
                !store.delete(service: service, account: "first"),
                "a vault read failure after a successful read still blocks all writes")
        require((try? Data(contentsOf: keyURL)) == originalKey && (try? Data(contentsOf: vaultURL)) == damagedVault,
                "an unreadable vault is preserved byte-for-byte")

        try files.removeItem(at: vaultURL)
        let unavailable = directory.appendingPathComponent("not-mounted")
        try files.createSymbolicLink(at: vaultURL, withDestinationURL: unavailable)
        require(!store.save(extra, service: service, account: "third") &&
                (try? files.destinationOfSymbolicLink(atPath: vaultURL.path)) == unavailable.path,
                "an unavailable vault symlink is not replaced with a new vault")
        try files.removeItem(at: vaultURL)
        try originalVault.write(to: vaultURL)
        require(store.save(extra, service: service, account: "third") &&
                store.delete(service: service, account: "first"),
                "after the vault is restored normal saves and deletions work again")
        require(store.loadAll(service: service) == ["third": extra] &&
                store.load(service: "other-service", account: "second") == extra,
                "recovery and subsequent edits preserve other credentials")
    } catch {
        require(false, "isolated credential vault fixture failed: \(error)")
    }
}
