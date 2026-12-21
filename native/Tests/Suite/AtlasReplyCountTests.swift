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

    let first = UUID(), existing = UUID(), other = UUID(), ambiguous = UUID()
    let earlier = start.addingTimeInterval(-3600)
    let conversation: [AtlasSentReply] = [
        .init(account: "a", date: sent.addingTimeInterval(60), identifiers: ["second"], parentIDs: ["<first@test>"]),
        .init(account: "a", date: sent, identifiers: ["rfc:<first@test>"], sourceKeys: ["new"]),
        .init(account: "a", date: sent, identifiers: ["remote:1"], sourceKeys: ["old"]),
        .init(account: "a", date: earlier, identifiers: ["history"], sourceKeys: ["old"]),
        .init(account: "b", date: sent, identifiers: ["remote:1"], sourceKeys: ["other"]),
        .init(account: "b", date: sent, identifiers: ["invalid"], sourceKeys: ["new"]),
        .init(account: "a", date: sent, identifiers: ["ambiguous"], threadID: "shared")
    ]
    let links: [String: [String: Set<UUID>]] = ["a": ["new": [first], "old": [existing], "ambiguous": [ambiguous]], "b": ["other": [other]]]
    let buckets = AtlasReplyBuckets.classify(conversation, today: day, links: links, originals: [:],
                                             threads: ["a": ["shared": ["old", "ambiguous"]]])
    check(buckets.inquiryIDs(account: "a", followup: false) == [first], "one first reply per inquiry; prior-day replies do not count as first today")
    check(buckets.inquiryIDs(account: "a", followup: true) == [existing, first], "both next-day follow-ups and a second same-day reply are follow-ups")
    check(buckets.inquiryIDs(account: "b", followup: false) == [other], "account filter cannot inherit another mailbox's message key")
    check(buckets.inquiryIDs(account: "", followup: false) == [first, other], "all accounts combine first replies without counting ambiguous thread matches")
    let crossAccount: [AtlasSentReply] = [
        .init(account: "a", date: earlier, identifiers: ["1"], sourceKeys: ["old"]),
        .init(account: "b", date: sent, identifiers: ["1"], parentIDs: ["<old@test>"])
    ]
    let cross = AtlasReplyBuckets.classify(crossAccount, today: day, links: ["a": ["old": [existing]], "b": ["other-mail": [existing]]],
                                          originals: ["b": ["<old@test>": ["other-mail"]]], threads: [:])
    check(cross.inquiryIDs(account: "b", followup: true) == [existing] && cross.inquiryIDs(account: "a", followup: true).isEmpty,
          "an inquiry already replied to in another linked mailbox is a follow-up in the sending mailbox")
    let copies = AtlasSentReply.unique([
        .init(account: "a", date: earlier, identifiers: ["recent:duplicate"]),
        .init(account: "a", date: sent, identifiers: ["recent:duplicate"], sourceKeys: ["old"])
    ], in: DateInterval(start: earlier, end: day.end), through: sent)
    check(copies.count == 1 && copies.first?.date == earlier, "a duplicate seen across midnight cannot create a second reply")
    let startup = AtlasReplyMetricLabels(replyCount: nil, inquiries: 0, followups: 0, checking: true, partial: false)
    check(startup.replies == "统计中" && startup.inquiries == "统计中" && startup.followups == "统计中",
          "startup does not show blank reply cards or pretend follow-ups are zero")
    let progressive = AtlasReplyMetricLabels(replyCount: 4, inquiries: 2, followups: 1, checking: true, partial: true)
    check(progressive.replies == "≥4" && progressive.inquiries == "2" && progressive.followups == "≥1",
          "confirmed replies and follow-ups are visible while other accounts are still checking")
    let failed = AtlasReplyMetricLabels(replyCount: 0, inquiries: 0, followups: 2, checking: false, partial: true)
    check(failed.replies == "待核对" && failed.inquiries == "待核对" && failed.followups == "≥2",
          "partial failure does not imply zero and does not hide known follow-up tasks")
    let complete = AtlasReplyMetricLabels(replyCount: 0, inquiries: 0, followups: 0, checking: false, partial: false)
    check(complete.replies == "0" && complete.inquiries == "0" && complete.followups == "0",
          "fully checked empty results are explicit zeroes")
    let earlierRefresh = AtlasReplySnapshot(day: day, replies: unique, checkedAccounts: ["a"],
                                            expectedAccounts: ["a", "b"], buckets: buckets)
    let newPartial = AtlasReplySnapshot(day: day, replies: [], checkedAccounts: [],
                                       expectedAccounts: ["a", "b"], buckets: .init())
    let resetDay = AtlasReplySnapshot(day: DateInterval(start: day.end, duration: 86400), replies: [], checkedAccounts: [],
                                      expectedAccounts: ["a", "b"], buckets: .init())
    check(!newPartial.shouldPublish(over: earlierRefresh) && newPartial.shouldPublish(over: nil) &&
            resetDay.shouldPublish(over: earlierRefresh), "refresh retains known counts but never carries yesterday's numbers forward")

}
