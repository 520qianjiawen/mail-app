import Foundation

func runAtlasReplyCountTests(_ check: (Bool, String) -> Void) {
    let iso = ISO8601DateFormatter()
    let beijingMidnight = iso.date(from: "2026-12-21T16:00:00Z")!
    let beijingTomorrow = iso.date(from: "2026-12-22T16:00:00Z")!
    let sampleNow = beijingMidnight.addingTimeInterval(3_600)
    let window = AtlasBeijing.day(for: sampleNow)
    check(AtlasBeijing.shortDate(beijingMidnight.addingTimeInterval(-1)) == "2026/12/21" && AtlasBeijing.shortDate(beijingMidnight) == "2026/12/22", "CRM date labels use the same Beijing day boundary as metrics")
    check(window.start == beijingMidnight && window.end == beijingTomorrow, "CRM business day starts at UTC+8 midnight independently of device zone")
    check(AtlasBeijing.isPending(received: beijingMidnight, active: true, replied: false, todayOnly: true, now: sampleNow), "today intake includes exact midnight")
    check(!AtlasBeijing.isPending(received: beijingMidnight.addingTimeInterval(-1), active: true, replied: false, todayOnly: true, now: sampleNow), "yesterday received stays out of today's intake")
    check(AtlasBeijing.isPending(received: beijingMidnight.addingTimeInterval(-1), active: true, replied: false, todayOnly: false, now: sampleNow), "yesterday pending stays in all-date pending view")
    check(!AtlasBeijing.isPending(received: beijingMidnight, active: true, replied: true, todayOnly: true, now: sampleNow), "confirmed send immediately removes an inquiry from today intake")
    check(!AtlasBeijing.isPending(received: beijingMidnight, active: false, replied: false, todayOnly: true, now: sampleNow), "archived or closed inquiry excluded")
    check(!AtlasBeijing.isPending(received: nil, active: true, replied: false, todayOnly: true, now: sampleNow), "manual inquiry without verified receipt not counted")
    check(!AtlasBeijing.isPending(received: sampleNow.addingTimeInterval(1), active: true, replied: false, todayOnly: true, now: sampleNow), "future timestamps are excluded until that instant")
    check(!AtlasBeijing.includes(beijingTomorrow, on: window, through: beijingTomorrow), "next midnight belongs only to the new day")
    check(AtlasBeijing.isRecentUnreplied(received: sampleNow.addingTimeInterval(-86_400), active: true, replied: false, now: sampleNow), "rolling 24h window includes exact 24h boundary across midnight")
    check(!AtlasBeijing.isRecentUnreplied(received: sampleNow.addingTimeInterval(-86_401), active: true, replied: false, now: sampleNow), "older than 24h excluded from rolling 24h window")
    check(!AtlasBeijing.isRecentUnreplied(received: sampleNow.addingTimeInterval(-600), active: true, replied: true, now: sampleNow), "replied inquiry excluded from rolling 24h unreplied count")
    check(AtlasBeijing.isRecentUnreplied(received: sampleNow.addingTimeInterval(60), active: true, replied: false, now: sampleNow), "minor server clock skew within 5 minutes still counted")
    check(AtlasBeijing.shortDateTime(beijingMidnight) == "12/22 00:00", "recent email timestamp formats in Beijing time")
    check(AtlasBeijing.elapsedRecentText(since: sampleNow.addingTimeInterval(-45), now: sampleNow) == "刚刚", "recent elapsed under one minute shows 刚刚")
    check(AtlasBeijing.elapsedRecentText(since: sampleNow.addingTimeInterval(-7200), now: sampleNow) == "2 小时前", "recent elapsed formats hours")
    check(AtlasBeijing.isAutomatedNoise(subject: "[Preview] Report Domain: energycle.com Submitter: enterprise.protection.outlook.com", from: "dmarcreport@microsoft.com", sender: "dmarcreport@microsoft.com"), "DMARC reports excluded from recent unreplied emails")
    check(AtlasBeijing.isAutomatedNoise(subject: "Report domain: zoho.com Submitter: zohomail.com", from: "noreply-dmarc@zoho.com", sender: "noreply-dmarc@zoho.com"), "zoho DMARC reports excluded")
    check(AtlasBeijing.isAutomatedNoise(subject: "Undelivered Mail Returned to Sender", from: "mailer-daemon@mail.zoho.com", sender: "mailer-daemon@mail.zoho.com"), "bounce notices excluded")
    check(!AtlasBeijing.isAutomatedNoise(subject: "Foam offer", from: "bram@roxxi.nl", sender: "Bram"), "real direct inquiry email is not automated noise")
    check(!AtlasBeijing.isAutomatedNoise(subject: "Question about plastic recycling machines", from: "viletafaavela@gmail.com", sender: "Vileta"), "unlinked recycling inquiry is not automated noise")
    check(!AtlasBeijing.isAutomatedNoise(subject: "[Eliane dos Santos] New Form Submission", from: "recyclingmachine@outlook.be", sender: "Energycle"), "form submission relay is not automated noise")
    check(!AtlasBeijing.isAutomatedNoise(subject: "Pricing request", from: "john.bounce@company.com", sender: "John"), "human address containing bounce after dot is not excluded")
    check(AtlasBeijing.isReplyTimestamp(sampleNow, after: sampleNow.addingTimeInterval(-3600)), "later sent reply marks received email replied")
    check(!AtlasBeijing.isReplyTimestamp(sampleNow.addingTimeInterval(-3600), after: sampleNow), "older sent reply does not mark newer email replied")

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
                                             threads: ["a": ["shared": ["old", "ambiguous"]]],
                                             verifiedFirst: [first: start, other: start], verifiedThrough: day.end)
    check(buckets.inquiryIDs(account: "a", followup: false) == [first], "one first reply per inquiry; prior-day replies do not count as first today")
    check(buckets.inquiryIDs(account: "a", followup: true) == [existing, first], "both next-day follow-ups and a second same-day reply are follow-ups")
    check(buckets.inquiryIDs(account: "b", followup: false) == [other], "account filter cannot inherit another mailbox's message key")
    check(buckets.inquiryIDs(account: "", followup: false) == [first, other], "all accounts combine first replies without counting ambiguous thread matches")
    let crossAccount: [AtlasSentReply] = [
        .init(account: "a", date: earlier, identifiers: ["1"], sourceKeys: ["old"]),
        .init(account: "b", date: sent, identifiers: ["1"], parentIDs: ["<old@test>"])
    ]
    let cross = AtlasReplyBuckets.classify(crossAccount, today: day, links: ["a": ["old": [existing]], "b": ["other-mail": [existing]]],
                                          originals: ["b": ["<old@test>": ["other-mail"]]], threads: [:],
                                          verifiedFirst: [:], verifiedThrough: .distantPast)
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

    let unknownFirst = AtlasReplyBuckets.classify(conversation, today: day, links: links, originals: [:],
                                                  threads: [:], verifiedFirst: [:], verifiedThrough: .distantPast)
    check(unknownFirst.inquiryIDs(account: "", followup: false).isEmpty &&
          unknownFirst.unverifiedFirstIDs(account: "a") == [first] &&
          unknownFirst.inquiryIDs(account: "a", followup: true) == [existing, first],
          "unverified earlier history is not first reply; an observed later reply remains a follow-up")
    let eligible = AtlasReplyEvidence.verifiableFirstDates([first: start, existing: earlier], day: day, through: sent)
    check(eligible == [first: start], "only inquiries opened within proven history can be confirmed first replies")
    let pendingLabels = AtlasReplyMetricLabels(replyCount: 4, inquiries: 0, followups: 1, checking: false, partial: false, unverifiedFirst: 2)
    check(pendingLabels.inquiries == "待核对" && pendingLabels.replies == "4", "a complete mail total and incomplete first-reply history remain distinct")
    let priorEvidence = AtlasReplyEvidence(day: day, lifetime: 1, expectedAccounts: ["a","b"],
                                           observed: rows, historical: [conversation[3]], unknownLocalAccounts: [],
                                           firstVerifiedThrough: sent)
    let newer = AtlasSentReply(account: "b", date: sent.addingTimeInterval(30), identifiers: ["latest"], sourceKeys: ["other"])
    let partialEvidence = AtlasReplyEvidence(day: day, lifetime: 1, expectedAccounts: ["a","b"],
                                             observed: [newer], historical: [], unknownLocalAccounts: [])
    let kept = partialEvidence.retaining(priorEvidence.normalized(through: sent).evidence, checked: ["b"], valid: ["a","b"])
    check(kept.observed.filter { $0.account == "b" } == [newer] && kept.normalized(through: newer.date).replies.count == 3,
          "partial refresh retains today's failed mailbox evidence and replaces successful mailbox evidence")
    check(kept.firstVerifiedThrough == sent && kept.historical.count == 1,
          "confirmed historical evidence and its coverage survive an incomplete refresh")
    let before = kept.normalized(through: sent)
    let after = kept.normalized(through: newer.date)
    check(!before.replies.contains(newer) && !before.linked.contains(newer) &&
          after.replies.contains(newer) && after.linked.contains(newer),
          "in-flight new reply has a shared visibility cutoff for total and classification")
    let proofBuckets = AtlasReplyBuckets.classify(after.linked, today: day, links: links, originals: [:],
                                                 threads: [:], verifiedFirst: [other: start], verifiedThrough: sent)
    check(proofBuckets.inquiryIDs(account: "b", followup: false).isEmpty &&
          proofBuckets.unverifiedFirstIDs(account: "b") == [other], "older coverage cannot make a newly observed later reply a proven first")
    let reset = AtlasReplyEvidence(day: DateInterval(start: day.end, duration: 86400), lifetime: 1,
                                   expectedAccounts: ["a","b"], observed: [], historical: [], unknownLocalAccounts: [])
    let changedIdentity = AtlasReplyEvidence(day: day, lifetime: 2, expectedAccounts: ["a","b"],
                                             observed: [], historical: [], unknownLocalAccounts: [])
    check(reset.retaining(priorEvidence, checked: [], valid: ["a","b"]).observed.isEmpty &&
          changedIdentity.retaining(priorEvidence, checked: [], valid: ["a","b"]).observed.isEmpty,
          "retained counts do not cross midnight or a synchronization lifetime boundary")
    let priorCopy = AtlasSentReply(account: "a", date: earlier, identifiers: ["same-copy"], sourceKeys: ["old"])
    let nextDayCopy = AtlasSentReply(account: "a", date: sent, identifiers: ["same-copy"], sourceKeys: ["old"])
    let acrossMidnight = AtlasReplyEvidence(day: day, lifetime: 1, expectedAccounts: ["a"],
                                           observed: [nextDayCopy], historical: [priorCopy], unknownLocalAccounts: [])
        .normalized(through: sent)
    check(acrossMidnight.replies.isEmpty && acrossMidnight.linked.count == 1,
          "a historical copy is excluded from today's mail total as well as today's inquiry buckets")

    // Form-inquiry reply sent as a new email (no In-Reply-To / References) matches by buyer email.
    let formInquiry = UUID()
    let formReplies: [AtlasSentReply] = [
        .init(account: "a", date: sent, identifiers: ["local:form-1"], recipients: ["buyer@example.com"]),
        .init(account: "a", date: sent.addingTimeInterval(120), identifiers: ["local:form-2"], recipients: ["buyer@example.com"])
    ]
    let formBuckets = AtlasReplyBuckets.classify(
        formReplies, today: day, links: [:], originals: [:], threads: [:],
        verifiedFirst: [formInquiry: start], verifiedThrough: day.end,
        recipientInquiries: ["a": ["buyer@example.com": [.init(id: formInquiry, created: start)]]]
    )
    check(formBuckets.inquiryIDs(account: "a", followup: false) == [formInquiry],
          "headerless form-inquiry reply counts as today's first reply via buyer email")
    check(formBuckets.inquiryIDs(account: "a", followup: true) == [formInquiry],
          "second headerless reply to same buyer counts as today's follow-up")
}
