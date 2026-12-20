import Foundation

@MainActor func runMailAccessPolicyTests(_ require: (Bool, String) -> Void) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mail-access-test-\(UUID().uuidString)", isDirectory: true)
    let fm = FileManager.default
    defer { try? fm.removeItem(at: dir) }
    let token = "fixture_" + String(repeating: "a", count: 33)
    require(MailMCPAccess.validToken(token) && !MailMCPAccess.validToken("short"), "MCP validates new access tokens")
    let verifier = MailMCPAccess.verifier(for: token) ?? ""
    require(!MailMCPAccess.isAuthorized(verifier: "", authorization: nil), "empty setting never authenticates a client")
    require(!MailMCPAccess.isAuthorized(verifier: verifier, authorization: nil) &&
            !MailMCPAccess.isAuthorized(verifier: verifier, authorization: "Bearer other") &&
            MailMCPAccess.isAuthorized(verifier: verifier, authorization: "Bearer " + token), "MCP requires the configured bearer")
    require(MailMCPAccess.permitsNativeClient(origin: nil, host: "127.0.0.1:53683", port: 53683) &&
            !MailMCPAccess.permitsNativeClient(origin: "https://example.test", host: "127.0.0.1:53683", port: 53683) &&
            !MailMCPAccess.permitsNativeClient(origin: nil, host: "example.test:53683", port: 53683), "MCP accepts only native clients specifying the loopback host")
    let installed = NativePreferences()
    require(!installed.mcpEnabled && !installed.mcpAllowDrafts && !installed.mcpAllowMutations, "new MCP install closes the service and both optional privileges")
    let old = try! JSONDecoder().decode(NativePreferences.self, from: Data("""
        {"mcpEnabled":true,"mcpAllowDrafts":true,"mcpAllowMutations":true}
        """.utf8))
    require(!old.mcpEnabled && !old.mcpAllowDrafts && !old.mcpAllowMutations, "upgrade from the old policy requires explicit permission again")
    var consent = installed
    consent.mcpEnabled = true
    consent.mcpAllowDrafts = true
    consent.mcpTokenVerifier = verifier
    let encodedConsent = try! JSONEncoder().encode(consent)
    require(!String(decoding: encodedConsent, as: UTF8.self).contains(token), "settings never persist the live MCP bearer")
    require((try? JSONDecoder().decode(NativePreferences.self, from: JSONEncoder().encode(consent)))?.mcpEnabled == true &&
            (try? JSONDecoder().decode(NativePreferences.self, from: JSONEncoder().encode(consent)))?.mcpAllowDrafts == true,
            "explicit choices under the new policy persist across restarts")
    require(ZohoOAuthManager.ambiguousPostStatus(method: "POST", detailedErrors: true, status: 408) &&
            ZohoOAuthManager.ambiguousPostStatus(method: "POST", detailedErrors: true, status: 503) &&
            !ZohoOAuthManager.ambiguousPostStatus(method: "POST", detailedErrors: true, status: 429) &&
            !ZohoOAuthManager.ambiguousPostStatus(method: "GET", detailedErrors: true, status: 503),
            "send POST treats HTTP timeout/server failure as uncertain before error body classification")
    let first = ZohoOAuthCredential(clientID: "app", clientSecret: "fixture", refreshToken: "old", accountID: "123", email: "mail@example.test", region: "zoho.com")
    let refreshed = ZohoOAuthCredential(clientID: "app", clientSecret: "fixture", refreshToken: "new", accountID: "123", email: "Mail@Example.test", region: "zoho.com")
    let other = ZohoOAuthCredential(clientID: "app", clientSecret: "fixture", refreshToken: "new", accountID: "124", email: "mail@example.test", region: "zoho.com")
    let region = ZohoOAuthCredential(clientID: "app", clientSecret: "fixture", refreshToken: "new", accountID: "123", email: "mail@example.test", region: "zoho.eu")
    require(first.isSameMailbox(as: refreshed) && !first.isSameMailbox(as: other) && !first.isSameMailbox(as: region), "reauthorization matches the original Zoho mailbox and data center, not the newly issued secret")
    do {
        let preferences = PreferenceFile(directory: dir)
        require(!preferences.readError && preferences.save(), "absent preferences can be initialized")
        let target = dir.appendingPathComponent("preferences.json")
        let legacy = try JSONSerialization.data(withJSONObject: ["mcpEnabled": true, "mcpToken": token])
        try legacy.write(to: target)
        let upgraded = PreferenceFile(directory: dir)
        let migrated = upgraded.discardLegacyMCPToken()
        let settings = try String(contentsOf: target, encoding: .utf8)
        require(migrated && !upgraded.value.mcpEnabled && !settings.contains(token),
                "migration disables MCP and removes the legacy live bearer")
        let damaged = Data("existing-invalid-settings".utf8)
        try damaged.write(to: target)
        require(!preferences.save() && preferences.readError, "existing preferences newly damaged after load are not overwritten")
        let rebooted = PreferenceFile(directory: dir)
        require(rebooted.readError && !rebooted.save() && (try? Data(contentsOf: target)) == damaged,
                "damaged preference bytes are still intact on restart")

        let temp = MCPAttachmentStore(root: dir.appendingPathComponent("attachment-fixtures"), limit: 1, maxBytes: 8, ttl: 60)
        require(temp.save(data: Data(repeating: 0, count: 9), name: "oversized") == nil, "temporary attachments enforce per-file size")
        let one = temp.save(data: Data("first".utf8), name: "notes.pdf")
        let two = temp.save(data: Data("second".utf8), name: "notes.pdf")
        require(one != nil && two != nil && one != two && !fm.fileExists(atPath: one ?? ""), "retention cap evicts older copies without reusing paths")
        if let two {
            let mode = try fm.attributesOfItem(atPath: two)[.posixPermissions] as? NSNumber
            require(mode?.intValue == 0o600, "temporary attachment file uses owner-only permissions")
            temp.purgeExpired(now: Date().addingTimeInterval(90))
            require(!fm.fileExists(atPath: two), "temporary copies expire")
        }

        let state = AppState(fixture: true)
        defer { try? fm.removeItem(at: state.preferences.directory) }
        let account = state.accounts[0]
        let draft = MailDraft(accountID: account.id, from: "draft@example.test", mode: "new", source: nil)
        try state.draftStore.save(draft)
        state.removeAccount(account)
        require(state.accounts.contains { $0.id == account.id } &&
                state.draftStore.all(accounts: [account.id]).contains { $0.id == draft.id },
                "account removal preserves the account and its unresolved draft")
        try state.draftStore.remove(draft.id)
        require(state.accountRemovalBlocker(account) == nil, "removal can proceed once unsent work is resolved")
    } catch {
        require(false, "isolated privacy/access fixture threw \(error)")
    }
}
