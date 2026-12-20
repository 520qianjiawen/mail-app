import Foundation

func runMailIMAPMutationTests(_ require: (Bool, String) -> Void) {
    let inbox = MailFolder(id: "1", name: "Inbox", path: "/Inbox", type: "INBOX")
    let trash = MailFolder(id: "2", name: "Deleted Items", path: "/Trash", type: "Deleted Items", imapSystemRole: "Trash", imapRoleVerified: true)
    let origin = URL(string: "https://example.test")!
    var context = MailboxSession(accountID: "a", remoteID: "1", email: "a@example.test",
                                 origin: origin, folders: [inbox, trash], addresses: [])
    func mail(_ id: String, _ folder: MailFolder) -> MailMessage {
        MailMessage(accountID: "a", remoteID: "1", folderID: folder.id, id: id, origin: origin,
                    subject: "", sender: "", preview: "", date: Date(), attachment: false, unread: false, imapUIDValidity: 6)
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
    var old = target
    old.imapUIDValidity = nil
    require(refused(.read, [old], [], .staleMailbox), "IMAP refuses to mutate legacy rows without a known UIDVALIDITY")
    var reused = target
    reused.imapUIDValidity = 7
    require(old.key != target.key && target.key != reused.key, "IMAP mailbox generations cannot share cached body or attachment identity")
    require(refused(.read, [target, reused], [], .staleMailbox), "IMAP rejects mixed generations in one source mailbox")
    require((try? plan(.read, [target], []).first?.uidValidity) == 6, "IMAP plans carry the selected source generation")
    require(IMAPConnection.mailboxUIDValidity(lines: ["* OK [UIDVALIDITY 67] data"], taggedText: "[READ-WRITE]") == 67,
            "IMAP reads the server's UIDVALIDITY response code")
    require(IMAPConnection.mailboxUIDValidity(lines: ["* OK [UIDVALIDITY 67] data"], taggedText: "[UIDVALIDITY 68]") == nil &&
            IMAPConnection.mailboxUIDValidity(lines: ["* OK UIDVALIDITY 67"], taggedText: "done") == nil,
            "IMAP mixed UIDVALIDITY codes or prose cannot authorize cached operations")
    let boxes = IMAPClient.folders(from: [
        ("* LIST () \"/\" \"Projects/Trash\"", nil),
        ("* LIST () \"/\" \"Trash\"", nil),
        ("* LIST (\\Trash) \"/\" \"Special/Retired\"", nil),
        ("* LIST (\\Archive) \"/\" {14}", Data("Teams/Archived".utf8))
    ])
    require(boxes.first(where: { $0.systemName == "Trash" })?.type == "Special/Retired" &&
            boxes.first(where: { $0.type == "Trash" })?.systemName == nil &&
            boxes.first(where: { $0.type == "Projects/Trash" })?.systemName == nil &&
            boxes.first(where: { $0.systemName == "Archive" })?.type == "Teams/Archived",
            "Server roles win over same-named folders and support LIST literals")
    let inferred = IMAPClient.folders(from: [("* LIST () \"/\" \"Trash\"", nil)])
    if let guessedTrash = inferred.first(where: { $0.systemName == "Trash" }) {
        context.folders = inferred
        require(refused(.trash, [mail("42", guessedTrash)], ["UIDPLUS"], .unsafePurgeFolder),
                "A fallback role is not sufficient authority to permanently delete")
    } else {
        require(false, "Conventional top-level Trash is still visible without server role metadata")
    }
    let from = try? IMAPClient.searchPlan(#"from:"person@example.test""#)
    require(from?.fragments == [#"UID SEARCH FROM "person@example.test""#], "IMAP parses the field instead of searching for the literal from: syntax")
    let chinese = try? IMAPClient.searchPlan("报价")
    require(chinese?.fragments == ["UID SEARCH CHARSET UTF-8 OR OR SUBJECT ", " FROM ", " TEXT ", ""] &&
            chinese?.literals == ["报价", "报价", "报价"], "Non-ASCII search includes the body and uses UTF-8 literals")
    require((try? IMAPClient.searchUIDs(["* ESEARCH (TAG \"A0001\") UID ALL 3:6,9"])) == [9, 6, 5, 4, 3] &&
            (try? IMAPClient.searchUIDs(["* SEARCH 11 8"])) == [11, 8] &&
            (try? IMAPClient.searchUIDs(["* ESEARCH (TAG \"A0002\") UID"])) == [] &&
            (try? IMAPClient.searchUIDs([])) == nil,
            "IMAP handles both SEARCH formats but refuses a missing result")
    let settings = IMAPSMTPConfig(email: "owner@example.test", imapHost: "imap.example.test", smtpHost: "smtp.example.test")
    var replaced = settings; replaced.username = "another@example.test"
    var displayOnly = settings; displayOnly.displayName = "Owner"
    require(!settings.sameIncomingMailbox(as: replaced) && settings.sameIncomingMailbox(as: displayOnly),
            "Editing an IMAP account may not transfer mailbox data to a different login")
}

func runMailIMAPClearTests(_ require: (Bool, String) -> Void) async {
    var commands: [String] = []
    do {
        try await IMAPClient.clearSelectedMailbox { command in
            commands.append(command)
            if command.hasPrefix("UID STORE ") { throw MailFailure.rejected }
            return ["* SEARCH 22"]
        }
        require(false, "Rejected STORE must not report that the folder is empty")
    } catch {
        require(commands.count == 2 && !commands.contains("EXPUNGE"), "IMAP never expunges after rejected flagging")
    }

    commands = []
    do {
        try await IMAPClient.clearSelectedMailbox { command in
            commands.append(command)
            return command == "UID SEARCH ALL" ? ["* SEARCH 22"] : []
        }
        require(false, "Remaining messages are not a successful empty operation")
    } catch {
        require(commands.last == "UID SEARCH ALL" && (error as? IMAPClientError)?.safeMutationMessage == IMAPClientError.notEmpty.safeMutationMessage,
                "IMAP rechecks server state after a nominally successful EXPUNGE")
    }
}
