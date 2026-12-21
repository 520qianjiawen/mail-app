import Foundation

func runAtlasReplyCountTests(_ check: (Bool, String) -> Void) {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let sent = start.addingTimeInterval(3600)
    let day = DateInterval(start: start, duration: 86400)
    let rows: [AtlasSentReply] = [
        .init(account: "a", date: sent, identifiers: ["local:1","rfc:<a@test>"], sourceKeys: ["inquiry-a"]),
        .init(account: "a", date: sent, identifiers: ["rfc:<a@test>","remote:1"], parentIDs: ["<p@test>"]),
        .init(account: "a", date: sent, identifiers: ["remote:1"], threadID: "thread"),
        .init(account: "a", date: sent, identifiers: ["remote:2"], sourceKeys: ["inquiry-a"]),
        .init(account: "b", date: sent, identifiers: ["remote:1"]),
        .init(account: "a", date: start.addingTimeInterval(-1), identifiers: ["yesterday"]),
        .init(account: "a", date: day.end, identifiers: ["tomorrow"]),
        .init(account: "a", date: sent.addingTimeInterval(30), identifiers: ["future"])
    ]
    let unique = AtlasSentReply.unique(rows, in: day, through: sent)
    check(unique.count == 3, "daily replies de-duplicate SMTP/IMAP views, not separate emails or accounts")
    let merged = unique.first { $0.identifiers.contains("remote:1") && $0.account == "a" }
    check(merged?.sourceKeys == ["inquiry-a"] && merged?.parentIDs == ["<p@test>"] &&
          merged?.threadID == "thread", "reply aliases preserve verified CRM linkage")
    check(unique.filter { $0.sourceKeys.contains("inquiry-a") }.count == 2, "two replies to one inquiry remain two emails")
    check(AtlasSentReply.ids("  <first@example.org>\r\n <second@example.org> body") == ["<first@example.org>", "<second@example.org>"],
          "extract exact message IDs only")
    check(AtlasSentReply.ids("Re: not evidence") == [], "subject or conversation activity is not reply evidence")
}
