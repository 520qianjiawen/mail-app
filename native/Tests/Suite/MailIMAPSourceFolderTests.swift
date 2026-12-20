import Foundation

@MainActor func runMailIMAPSourceFolderTests(_ require: (Bool, String) -> Void) {
    let origin = URL(string: "imaps://mail.example.test")!
    let source = MailFolder(id: "22", name: "Projects", path: "/Projects", type: "Projects")
    let inbox = MailFolder(id: "33", name: "Inbox", path: "/Inbox", type: "INBOX")
    let row = MailMessage(accountID: "profile", remoteID: "1", folderID: source.id, id: "10",
                          origin: origin, subject: "", sender: "", preview: "", date: Date(),
                          attachment: true, unread: false)
    var context = MailboxSession(accountID: row.accountID, remoteID: row.remoteID, email: "owner@example.test",
                                 origin: origin, folders: [inbox, source], addresses: [])
    func rejected(_ context: MailboxSession) -> Bool {
        do {
            _ = try AppState.imapSourceFolder(for: row, in: context)
            return false
        } catch {
            return (error as? MailFailure) == .folder
        }
    }

    require((try? AppState.imapSourceFolder(for: row, in: context)) == source, "IMAP reads use the source folder's exact server name")
    context.folders = [inbox]
    require(context.inbox != nil && rejected(context), "IMAP reads never substitute INBOX for a missing source folder")
    context.folders = [inbox, MailFolder(id: source.id, name: source.name, path: source.path, type: "")]
    require(rejected(context), "an unavailable IMAP mailbox name cannot fall through to INBOX")
    let anotherAccount = MailboxSession(accountID: "other-profile", remoteID: row.remoteID, email: "other@example.test",
                                       origin: origin, folders: [source], addresses: [])
    require(rejected(anotherAccount), "the same IMAP folder ID in another account is not the source folder")
    let zohoFolder = MailFolder(id: "123", name: "Trash", path: "/Trash", type: "")
    let zoho = MailboxSession(accountID: "a", remoteID: "1", email: "owner@example.test",
                              origin: URL(string: "https://mail.zoho.com")!, folders: [zohoFolder], addresses: [])
    let request = try? MailAPI.emptyFolderUpdate(id: "123", context: zoho)
    require(request?.path == "folders/123" && request?.body == ["mode": "emptyFolder"],
            "Zoho empty-folder operation uses the official folder update resource and mode")
    require((try? MailAPI.emptyFolderUpdate(id: "456", context: zoho)) == nil, "Zoho empty-folder rejects a missing folder")
    do {
        try MailAPI.validateExpectedAttachments(["attachments": []], message: row, metadata: [:])
        require(false, "Known attachments cannot quietly become an empty manifest")
    } catch {
        require((error as? MailFailure) == .response, "Known attachments cannot quietly become an empty manifest")
    }
}
