import Foundation

func runMailIMAPMutationTests(_ require: (Bool, String) -> Void) {
    let inbox = MailFolder(id: "1", name: "Inbox", path: "/Inbox", type: "INBOX")
    let trash = MailFolder(id: "2", name: "Deleted Items", path: "/Trash", type: "Deleted Items")
    let origin = URL(string: "https://example.test")!
    var context = MailboxSession(accountID: "a", remoteID: "1", email: "a@example.test",
                                 origin: origin, folders: [inbox, trash], addresses: [])
    func mail(_ id: String, _ folder: MailFolder) -> MailMessage {
        MailMessage(accountID: "a", remoteID: "1", folderID: folder.id, id: id, origin: origin,
                    subject: "", sender: "", preview: "", date: Date(), attachment: false, unread: false)
    }
    func plan(_ action: MailAction, _ messages: [MailMessage], _ caps: Set<String>) throws -> [IMAPClient.MutationPlan] {
        try IMAPClient.mutationPlans(action: action, messages: messages, context: context, capabilities: caps)
    }
    func refused(_ action: MailAction, _ messages: [MailMessage], _ caps: Set<String>, _ expected: IMAPClientError) -> Bool {
        do { _ = try plan(action, messages, caps); return false }
        catch { return (error as? IMAPClientError)?.safeMutationMessage == expected.safeMutationMessage }
    }
    let target = mail("42", inbox)
    let inTrash = [mail("42", trash), mail("57", trash)]
    let expectedPurge = ["UID STORE 42,57 +FLAGS.SILENT (\\Deleted)", "UID EXPUNGE 42,57"]
    require((try? plan(.trash, inTrash, ["UIDPLUS"]).first?.commands) == expectedPurge, "IMAP purge uses only selected UIDs")
    require((try? plan(.trash, inTrash, ["IMAP4REV2"]).first?.commands) == expectedPurge, "IMAP4rev2 supports scoped purge")
    require(refused(.trash, inTrash, ["MOVE"], .scopedDeleteUnsupported), "IMAP rejects unsafe permanent deletion")
    let expectedMove = ["UID MOVE 42 \"Deleted Items\""]
    require((try? plan(.trash, [target], ["MOVE"]).first?.commands) == expectedMove, "IMAP prefers native MOVE")
    require((try? plan(.trash, [target], ["IMAP4REV2"]).first?.commands) == expectedMove, "IMAP4rev2 supports native MOVE")
    let fallback = ["UID COPY 42 \"Deleted Items\"", "UID STORE 42 +FLAGS.SILENT (\\Deleted)", "UID EXPUNGE 42"]
    require((try? plan(.trash, [target], ["UIDPLUS"]).first?.commands) == fallback, "IMAP fallback never clears the whole folder")
    require(refused(.move("2"), [target], [], .scopedMoveUnsupported), "IMAP refuses unsafe fallback before copying")
    require(refused(.move("1"), [target], ["MOVE"], .sameMailbox), "IMAP refuses moving to the original mailbox")
    require(refused(.trash, [mail("0", inbox)], ["MOVE"], .invalidMutationUID), "IMAP does not emit zero as a UID")
    require(refused(.trash, [mail("42,57", inbox)], ["MOVE"], .invalidMutationUID), "IMAP rejects a set in a single message ID")
    require(refused(.trash, [target, mail("44", trash)], ["MOVE"], .scopedDeleteUnsupported), "IMAP preflights the entire selection")
    context.folders = [inbox]
    require(refused(.trash, [target], ["MOVE", "UIDPLUS"], .trashUnavailable), "IMAP never permanently deletes as a missing-Trash fallback")
    require(IMAPConnection.advertisedCapabilities(lines: ["* CAPABILITY IMAP4rev1 UIDPLUS"], taggedText: "done") == ["IMAP4REV1", "UIDPLUS"], "IMAP parses authoritative capabilities")
    require(IMAPConnection.advertisedCapabilities(lines: [], taggedText: "[CAPABILITY imap4rev2] authenticated") == ["IMAP4REV2"], "IMAP parses authenticated capability response code")
    require(IMAPConnection.advertisedCapabilities(lines: ["* OK MOVE CAPABILITY UIDPLUS"], taggedText: "No CAPABILITY MOVE") == nil, "IMAP ignores prose as capability evidence")
}
