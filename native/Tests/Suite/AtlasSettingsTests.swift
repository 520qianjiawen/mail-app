import Foundation

func runAtlasSettingsTests(_ check: (Bool, String) -> Void) async {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let inbox = "fixture-account"
    var configuration = AtlasConfiguration()
    check(configuration.sources.isEmpty && configuration.activeProductKeywords.isEmpty,
          "Fresh configuration contains no hardcoded company domains or industry keywords")
    configuration.sources = [.init(domain: "energycle.com"), .init(domain: "rumtoo.com"), .init(domain: "recyclemachine.net")]
    configuration.productKeywords = [" shredder ", "SHREDDER", "", "EVA foam"]
    check(!configuration.includes(inbox) && !configuration.allowsAutomatic(inbox, receivedAt: now, now: now),
          "Manual and automatic intake both start off for unjoined accounts")
    configuration.setIncluded(true, accountID: inbox)
    configuration.setAutoIntake(true, accountID: inbox, now: now)
    check(configuration.allowsAutomatic(inbox, receivedAt: now, now: now) &&
          !configuration.allowsAutomatic(inbox, receivedAt: now.addingTimeInterval(-1), now: now) &&
          !configuration.allowsAutomatic(inbox, receivedAt: now.addingTimeInterval(1), now: now),
          "Automatic intake admits new and nonfuture mail only")
    configuration.sources[0].aliases = [" OLD-ENERGYCLE.EXAMPLE "]
    configuration.sources[0].accountIDs = [inbox]
    do { configuration = try configuration.validated() }
    catch { check(false, "Valid settings should normalize") }
    check(configuration.category(submission: "https://www.old-energycle.example/contact", mailbox: inbox,
                                 original: AtlasIntake.direct) == "energycle.com",
          "Explicit hostname matches normalized verified alias")
    check(configuration.activeProductKeywords == ["shredder", "EVA foam"],
          "Product keywords trim blanks and deduplicate case-insensitively")
    check(AtlasConfiguration.businessDomain(fromEmail: "sales@acme.com") == "acme.com" &&
          AtlasConfiguration.businessDomain(fromEmail: "user@gmail.com") == nil &&
          AtlasConfiguration.businessDomain(fromEmail: "user@qq.com") == nil,
          "Business domain is derived from corporate mailbox while public webmail is skipped")
    check(configuration.category(submission: "https://www.acme.com/contact/", mailbox: inbox,
                                 original: AtlasIntake.direct, extraDomains: ["acme.com"]) == "acme.com",
          "Unconfigured corporate mailbox domain automatically classifies matching form links")
    check(configuration.category(submission: "https://acme.com.evil.example/form", mailbox: inbox,
                                 original: AtlasIntake.direct, extraDomains: ["acme.com"]) == AtlasIntake.unknown,
          "Lookalike domain never matches derived mailbox domain")
    check(configuration.category(submission: "https://rumtoo.com.attacker.example/form", mailbox: inbox,
                                 original: AtlasIntake.direct) == AtlasIntake.unknown,
          "Lookalike site cannot fall through to mailbox binding")
    check(configuration.category(submission: "https://rumtoo.com/contact", mailbox: inbox,
                                 original: AtlasIntake.direct) == "rumtoo.com",
          "Explicit reviewed hostname outranks mailbox mapping")
    check(configuration.category(submission: "", mailbox: inbox, original: AtlasIntake.direct) == "energycle.com",
          "No form link permits a unique active mailbox mapping")
    configuration.sources[1].accountIDs = [inbox]
    check(configuration.category(submission: "", mailbox: inbox, original: AtlasIntake.direct) == AtlasIntake.unknown,
          "Ambiguous mailbox mapping remains unknown")
    configuration.sources[1].active = false
    check(configuration.category(submission: "https://rumtoo.com/contact", mailbox: inbox,
                                 original: AtlasIntake.direct) == AtlasIntake.unknown,
          "Disabled explicit source is preserved as unknown on new intake")
    var invalid = configuration
    invalid.sources[1].aliases = ["old-energycle.example"]
    do { _ = try invalid.validated(); check(false, "Alias collision should fail") }
    catch AtlasConfigurationError.invalid { check(true, "Alias collision blocked even for an inactive source") }
    catch { check(false, "Unexpected validation failure") }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("atlas-backup-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let database = dir.appendingPathComponent("crm.sqlite")
    let destination = dir.appendingPathComponent("test.atlasbackup")
    let store = AtlasStore(url: database)
    let initial = configuration
    let row = AtlasInquiry(title: "Fixture")
    do {
        let original = try await store.write { data in
            data.configuration = initial
            try data.save(row, link: nil, existingOnly: false)
        }
        let persisted = try await AtlasStore(url: database).snapshot()
        check(original.configuration == persisted.configuration, "Settings persist in the separate CRM database")
        try await store.backup(to: destination)
        let perms = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber
        check(perms?.intValue == 0o600, "Backup permissions restricted to current user")
        do { try await store.backup(to: destination); check(false, "Backup must not overwrite") }
        catch AtlasBackupError.exists { check(true, "Existing backup is never overwritten") }

        let additional = AtlasInquiry(title: "Unsaved-to-first-backup fixture")
        _ = try await store.write { data in
            try data.save(additional, link: nil, existingOnly: false)
        }
        let restored = try await store.restore(from: destination)
        let rollback = try AtlasBackup.read(restored.rollback)
        check(restored.data.inquiries.count == 1 && rollback.data.inquiries.count == 2,
              "Restoring creates a valid pre-replacement rollback backup")
        check(restored.data.configuration.includes(inbox) &&
              restored.data.configuration.mailboxes[inbox]?.autoIntakeSince == nil,
              "Restore keeps joined accounts but automatic reading must be enabled again")

        let bad = dir.appendingPathComponent("bad.atlasbackup")
        try Data("not a backup".utf8).write(to: bad)
        do { _ = try await store.restore(from: bad); check(false, "Broken backup should not restore") }
        catch AtlasBackupError.invalid {
            let current = try await store.snapshot()
            check(current.inquiries.count == 1, "Invalid backup leaves current database unchanged")
        }
        var excluded = configuration
        excluded.setIncluded(false, accountID: inbox)
        check(!excluded.includes(inbox) && excluded.mailboxes[inbox]?.autoIntakeSince == nil,
              "Removing account revokes automatic intake without changing history")

        // Verify Atlas Mail storage directory resolution and one-time legacy migration.
        let freshRoot = dir.appendingPathComponent("fresh-support", isDirectory: true)
        try FileManager.default.createDirectory(at: freshRoot, withIntermediateDirectories: true)
        let freshResolved = AtlasStorage.resolvedDirectory(under: freshRoot)
        check(freshResolved.lastPathComponent == AtlasStorage.currentFolderName,
              "Fresh installs use Atlas Mail data directory")

        let legacyRoot = dir.appendingPathComponent("legacy-support", isDirectory: true)
        let legacyDir = legacyRoot.appendingPathComponent(AtlasStorage.legacyRelativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data("keep-me".utf8).write(to: legacyDir.appendingPathComponent("crm.sqlite"))
        let migrated = AtlasStorage.resolvedDirectory(under: legacyRoot)
        check(migrated.lastPathComponent == AtlasStorage.currentFolderName &&
              !FileManager.default.fileExists(atPath: legacyDir.path) &&
              (try? Data(contentsOf: migrated.appendingPathComponent("crm.sqlite"))) == Data("keep-me".utf8),
              "Legacy Mail Lite/Native directory migrates cleanly into Atlas Mail")

        let bothRoot = dir.appendingPathComponent("both-support", isDirectory: true)
        let bothCurrent = bothRoot.appendingPathComponent(AtlasStorage.currentFolderName, isDirectory: true)
        let bothLegacy = bothRoot.appendingPathComponent(AtlasStorage.legacyRelativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: bothCurrent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bothLegacy, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: bothCurrent.appendingPathComponent("crm.sqlite"))
        try Data("old".utf8).write(to: bothLegacy.appendingPathComponent("crm.sqlite"))
        let kept = AtlasStorage.resolvedDirectory(under: bothRoot)
        check(kept == bothCurrent &&
              (try? Data(contentsOf: bothCurrent.appendingPathComponent("crm.sqlite"))) == Data("new".utf8),
              "Existing Atlas Mail directory is never overwritten by legacy data")
    } catch {
        check(false, "Settings and backup fixture failed: \(String(describing: error))")
    }
}
