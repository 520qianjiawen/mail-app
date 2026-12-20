import Foundation
import WebKit

/// Zoho webmail endpoints that go beyond listing and reading. Every request is
/// still confined to the account's own authenticated origin. Endpoints that are
/// not covered by public Zoho documentation are marked `experimental`: the UI
/// surfaces a clear failure instead of pretending success.
@MainActor extension MailAPI {

    func messages(context: MailboxSession, folder: MailFolder, labelID: String? = nil,
                  store: WKWebsiteDataStore, browser: WKWebView,
                  start: Int = 1, filter: Int = 0) async throws -> InboxPage {
        guard context.folders.contains(where: { $0.id == folder.id }), Trust.numericID(context.remoteID) != nil else {
            throw MailFailure.folder
        }
        var query = ["folderId": folder.id, "start": String(max(1, start)), "limit": "100",
                     "sortBy": "date", "sortorder": "false",
                     "status": filter == 1 ? "unread" : "all", "includeto": "true"]
        if filter == 2 { query["attachedMails"] = "true" }
        if filter == 3 { query["flaggedMails"] = "true" }
        if filter == 4 { query["includearchive"] = "true" }
        if let labelID { query["labelId"] = labelID }
        let rows = try await listRequest(context, path: "messages/view", query: query, store: store, browser: browser)
        let messages = rows.compactMap { row -> MailMessage? in
            guard let folderID = Trust.numericID(row["folderId"]) else { return nil }
            return MailMessage.parse(row, accountID: context.accountID, remoteID: context.remoteID,
                                     folderID: folderID, origin: context.origin)
        }
        return .init(messages: messages, remoteID: context.remoteID, folderID: folder.id,
                     next: start + rows.count, more: rows.count == 100, email: context.email, mailbox: context)
    }

    // MARK: - Labels

    func oauthLabels(credential: ZohoOAuthCredential) async throws -> [MailLabel] {
        let rows = try await ZohoOAuthManager.shared.listRequest(path: "labels", credential: credential)
        return Self.parseLabels(rows)
    }

    func oauthCreateLabel(name: String, credential: ZohoOAuthCredential) async throws {
        _ = try await ZohoOAuthManager.shared.postJSON(
            path: "labels",
            body: ["labelName": Trust.text(name, limit: 60)],
            credential: credential
        )
    }

    func oauthDeleteLabel(id: String, credential: ZohoOAuthCredential) async throws {
        guard Trust.numericID(id) != nil else { throw MailFailure.folder }
        try await ZohoOAuthManager.shared.deleteRequest(path: "labels/\(id)", credential: credential)
    }

    private static func parseLabels(_ rows: [[String: Any]]) -> [MailLabel] {
        rows.compactMap { row -> MailLabel? in
            guard let id = Trust.numericID(row["labelId"] ?? row["id"]) else { return nil }
            let name = Trust.text(row["labelName"] ?? row["name"] ?? row["displayName"], limit: 60)
            guard !name.isEmpty else { return nil }
            return MailLabel(id: id, name: name, color: Trust.text(row["color"] ?? row["labelColor"], limit: 16))
        }
    }

    func labels(context: MailboxSession, store: WKWebsiteDataStore, browser: WKWebView) async throws -> [MailLabel] {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            return try await oauthLabels(credential: credential)
        }
        guard Trust.numericID(context.remoteID) != nil else { throw MailFailure.response }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/labels")
        guard let rows = try await browserRequest(url, csrf: token, browser: browser) as? [[String: Any]] else {
            throw MailFailure.response
        }
        return Self.parseLabels(rows)
    }

    func createLabel(name: String, context: MailboxSession, store: WKWebsiteDataStore, browser: WKWebView) async throws {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            try await oauthCreateLabel(name: name, credential: credential)
            return
        }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/labels")
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "POST",
                                     body: ["labelName": Trust.text(name, limit: 60)])
    }

    func deleteLabel(id: String, context: MailboxSession, store: WKWebsiteDataStore, browser: WKWebView) async throws {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            try await oauthDeleteLabel(id: id, credential: credential)
            return
        }
        guard Trust.numericID(id) != nil else { throw MailFailure.folder }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/labels/\(id)")
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "DELETE")
    }

    // MARK: - Folders

    func oauthCreateFolder(name: String, parent: String?, credential: ZohoOAuthCredential) async throws {
        var body: [String: Any] = ["folderName": Trust.text(name, limit: 80)]
        if let parent, Trust.numericID(parent) != nil { body["parentFolderId"] = parent }
        _ = try await ZohoOAuthManager.shared.postJSON(path: "folders", body: body, credential: credential)
    }

    func oauthRenameFolder(id: String, name: String, credential: ZohoOAuthCredential) async throws {
        guard Trust.numericID(id) != nil else { throw MailFailure.folder }
        _ = try await ZohoOAuthManager.shared.putJSON(
            path: "folders/\(id)",
            body: ["mode": "rename", "folderName": Trust.text(name, limit: 80)],
            credential: credential
        )
    }

    func oauthDeleteFolder(id: String, context: MailboxSession, credential: ZohoOAuthCredential) async throws {
        guard Trust.numericID(id) != nil, context.folders.contains(where: { $0.id == id }),
              context.folders.first(where: { $0.id == id })?.systemName == nil else { throw MailFailure.folder }
        try await ZohoOAuthManager.shared.deleteRequest(path: "folders/\(id)", credential: credential)
    }

    static func emptyFolderUpdate(id: String, context: MailboxSession) throws -> (path: String, body: [String: String]) {
        guard Trust.numericID(id) != nil, context.folders.contains(where: { $0.id == id }) else { throw MailFailure.folder }
        return ("folders/\(id)", ["mode": "emptyFolder"])
    }

    func oauthEmptyFolder(id: String, context: MailboxSession, credential: ZohoOAuthCredential) async throws {
        let request = try Self.emptyFolderUpdate(id: id, context: context)
        guard credential.accountID == context.remoteID,
              context.origin.host?.lowercased() == "mail.\(credential.region.lowercased())" else { throw MailFailure.auth }
        _ = try await ZohoOAuthManager.shared.putJSON(path: request.path, body: request.body, credential: credential)
    }

    func oauthDeleteForever(_ messages: [MailMessage], context: MailboxSession, credential: ZohoOAuthCredential) async throws {
        guard !messages.isEmpty, messages.allSatisfy({ $0.accountID == context.accountID && $0.remoteID == context.remoteID }),
              messages.allSatisfy({ Trust.numericID($0.id) != nil && Trust.numericID($0.folderID) != nil }) else {
            throw MailFailure.response
        }
        for message in messages {
            try await ZohoOAuthManager.shared.deleteRequest(
                path: "folders/\(message.folderID)/messages/\(message.id)",
                query: ["expunge": "true"],
                credential: credential
            )
        }
    }

    func createFolder(name: String, parent: String?, context: MailboxSession,
                      store: WKWebsiteDataStore, browser: WKWebView) async throws {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            try await oauthCreateFolder(name: name, parent: parent, credential: credential)
            return
        }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/folders")
        var body: [String: Any] = ["folderName": Trust.text(name, limit: 80)]
        if let parent, Trust.numericID(parent) != nil { body["parentFolderId"] = parent }
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "POST", body: body)
    }

    func renameFolder(id: String, name: String, context: MailboxSession,
                      store: WKWebsiteDataStore, browser: WKWebView) async throws {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            try await oauthRenameFolder(id: id, name: name, credential: credential)
            return
        }
        guard Trust.numericID(id) != nil else { throw MailFailure.folder }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/folders/\(id)")
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "PUT",
                                     body: ["mode": "rename", "folderName": Trust.text(name, limit: 80)])
    }

    func deleteFolder(id: String, context: MailboxSession,
                      store: WKWebsiteDataStore, browser: WKWebView) async throws {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            try await oauthDeleteFolder(id: id, context: context, credential: credential)
            return
        }
        guard Trust.numericID(id) != nil, context.folders.contains(where: { $0.id == id }),
              context.folders.first(where: { $0.id == id })?.systemName == nil else { throw MailFailure.folder }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/folders/\(id)")
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "DELETE")
    }

    /// Empty the server Trash/Spam folder. No local message is dropped until
    /// the server confirms the request.
    func emptyFolder(id: String, context: MailboxSession,
                     store: WKWebsiteDataStore, browser: WKWebView) async throws {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            try await oauthEmptyFolder(id: id, context: context, credential: credential)
            return
        }
        let request = try Self.emptyFolderUpdate(id: id, context: context)
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/\(request.path)")
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "PUT", body: request.body)
    }

    /// Permanent delete from Trash/Spam. The caller confirms with the user first.
    func deleteForever(_ messages: [MailMessage], context: MailboxSession,
                       store: WKWebsiteDataStore, browser: WKWebView) async throws {
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            try await oauthDeleteForever(messages, context: context, credential: credential)
            return
        }
        guard !messages.isEmpty, messages.allSatisfy({ $0.accountID == context.accountID && $0.remoteID == context.remoteID }),
              messages.allSatisfy({ Trust.numericID($0.id) != nil && Trust.numericID($0.folderID) != nil }) else {
            throw MailFailure.response
        }
        let token = try await csrf(store, origin: context.origin)
        for message in messages {
            let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/folders/\(message.folderID)/messages/\(message.id)")
                .appending(queryItems: [URLQueryItem(name: "expunge", value: "true")])
            _ = try await browserRequest(url, csrf: token, browser: browser, method: "DELETE")
        }
    }

    // MARK: - Account settings

    func blockSender(_ address: String, context: MailboxSession,
                     store: WKWebsiteDataStore, browser: WKWebView) async throws {
        guard MailAddresses.extract(address).first?.lowercased() == address.lowercased() else { throw MailFailure.response }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/settings/blocklist")
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "POST", body: ["email": address])
    }

    func unblockSender(_ address: String, context: MailboxSession,
                       store: WKWebsiteDataStore, browser: WKWebView) async throws {
        guard MailAddresses.extract(address).first?.lowercased() == address.lowercased() else { throw MailFailure.response }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/settings/blocklist")
            .appending(queryItems: [URLQueryItem(name: "email", value: address)])
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "DELETE")
    }

    func vacation(context: MailboxSession, store: WKWebsiteDataStore, browser: WKWebView) async throws -> [String: Any] {
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/settings/vacation")
        guard let body = try await browserRequest(url, csrf: token, browser: browser) as? [String: Any] else {
            throw MailFailure.response
        }
        return body
    }

    func setVacation(enabled: Bool, message: String, context: MailboxSession,
                     store: WKWebsiteDataStore, browser: WKWebView) async throws {
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/settings/vacation")
        _ = try await browserRequest(url, csrf: token, browser: browser, method: "PUT",
                                     body: ["vacationEnabled": enabled, "message": Trust.text(message, limit: 4000)])
    }

    // MARK: - Contacts (recipient suggestions)

    func contacts(_ search: String, context: MailboxSession,
                  store: WKWebsiteDataStore, browser: WKWebView) async throws -> [String] {
        let value = Trust.text(search, limit: 80)
        guard !value.isEmpty else { return [] }
        let token = try await csrf(store, origin: context.origin)
        let url = context.origin.appendingPathComponent("api/accounts/\(context.remoteID)/contacts")
            .appending(queryItems: [URLQueryItem(name: "search", value: value), URLQueryItem(name: "limit", value: "8")])
        guard let rows = try await browserRequest(url, csrf: token, browser: browser) as? [[String: Any]] else { return [] }
        return rows.flatMap { row in
            MailAddresses.extract(Trust.text(row["email"] ?? row["primaryEmail"], limit: 320))
        }
    }
}
