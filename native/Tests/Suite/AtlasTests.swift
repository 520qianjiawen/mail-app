import Foundation

func runAtlasTests(_ check: (Bool, String) -> Void) async {
    let text = """
    Name: Lina Park
    Company: Northfield Materials
    Email: lina@buyer.example
    Subject: PET bottle pre-washer
    Your message: We need a single pre-washer for PET bottles, 500 kg/h.
    This form submitted at: https://www.rumtoo.com/contact/
    Visitor information
    Email: tracker@outside.example
    """
    let fixtureSources = ["rumtoo.com"]
    let proposal = AtlasIntake.parse(text, from: "no-reply@forms.example", replyTo: "lina@buyer.example", knownSources: fixtureSources)
    let row = proposal.inquiry
    check(row.name == "Lina Park" && row.company == "Northfield Materials" && row.email == "lina@buyer.example", "real form customer, not notification sender")
    check(row.source == "rumtoo.com" && row.capacity == "500 kg/h" && row.material == "PET bottles", "explicit source and supplied specs recognized")
    let mismatch = AtlasIntake.parse(text, from: "no-reply@forms.example", replyTo: "other@buyer.example", knownSources: fixtureSources)
    check(mismatch.conflict && mismatch.inquiry.email.isEmpty, "reply address conflict has no preselected recipient")
    let falseDomain = AtlasIntake.parse(text.replacingOccurrences(of: "www.rumtoo.com", with: "rumtoo.com.outside.example"), knownSources: fixtureSources)
    check(falseDomain.inquiry.source == AtlasIntake.unknown, "domain suffix confusion rejected")
    let quote = AtlasIntake.parse("A question about machinery.\n> This form submitted at: https://www.rumtoo.com/\n> Email: old@buyer.example", from: "new@buyer.example", knownSources: fixtureSources)
    check(quote.inquiry.source == AtlasIntake.direct && quote.inquiry.email == "new@buyer.example", "quoted form is not attributed to new email")
    check(AtlasIntake.safeAddress("no-reply@forms.example") == nil && AtlasIntake.safeAddress("a@b.example\nbcc: c@d.example") == nil, "robot and invalid multi-line address rejected")
    let (subject, body) = AtlasIntake.reply(for: row)
    check(subject == "RE: PET bottle pre-washer" && body.contains("photo or short video") && !body.contains("What throughput"), "draft asks for missing data only")
    var second = row
    second.id = UUID(); second.title = "HDPE pipe shredder"
    let independent = second
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("atlas-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("crm.sqlite")
    let store = AtlasStore(url: url)
    let touch = AtlasLink(key: "first", account: "account-a", stableID: "rfc-id", inquiry: row.id, source: row.source,
                          url: proposal.submissionURL, subject: "Website inquiry", date: Date())
    let moved = AtlasLink(key: "moved", account: "account-a", stableID: "rfc-id", inquiry: row.id, source: row.source,
                          url: proposal.submissionURL, subject: "Website inquiry", date: Date())
    let cross = AtlasLink(key: "next", account: "account-b", stableID: "rfc-id", inquiry: row.id, source: "energycle.com",
                          url: "https://energycle.com/contact/", subject: "Website inquiry", date: Date())
    do {
        let blank = try await store.snapshot()
        check(blank.inquiries.isEmpty, "production schema starts empty")
        _ = try await store.write { try $0.save(row, link: touch, existingOnly: false) }
        do {
            _ = try await store.write { try $0.save(row, link: moved, existingOnly: true) }
            check(false, "same account stable ID deduplicated")
        } catch AtlasError.duplicate { check(true, "same account stable ID deduplicated") }
        _ = try await store.write {
            try $0.save(row, link: cross, existingOnly: true)
            try $0.save(independent, link: nil, existingOnly: false)
            $0.followups.append(.init(inquiry: row.id, title: "Ask for samples"))
            $0.followups.append(.init(inquiry: row.id, title: "Check throughput"))
        }
        let reloaded = try await AtlasStore(url: url).snapshot()
        check(reloaded.inquiries.count == 2 && Set(reloaded.inquiries.map(\.contactID)).count == 1, "one client may have two independent projects")
        check(reloaded.links.count == 2 && Set(reloaded.sources(row)) == ["rumtoo.com", "energycle.com"], "multi-source linkage persists after reopening")
        check(reloaded.dueTasks(now: Date()).count == 2, "individual task count is not collapsed into project count")
        let archived = try await store.write { $0.inquiries[0].archived = true }
        check(archived.dueTasks(now: Date()).isEmpty && archived.followups.count == 2, "archived inquiry suppresses reminders without losing tasks")
        var quote = AtlasQuote(inquiry: independent.id)
        quote.buyer = "Northfield Materials"
        quote.seller = "Example Equipment"
        quote.delivery = "8 weeks"
        quote.payment = "By agreement"
        quote.lines = [
            .init(equipment: "Machine", quantity: 2, unitPrice: Decimal(string: "1250.50")!),
            .init(equipment: "Option", quantity: 1, unitPrice: 300)
        ]
        let v1 = quote
        check(v1.total == Decimal(2801), "two lines use exact Decimal arithmetic")
        let saved = try await store.write { try $0.saveQuote(v1) }
        check(saved.quotes.first?.sentAt == nil && saved.inquiry(independent.id)?.stage == .fresh, "saving a quote is not sending it")
        _ = try await store.write { try $0.markQuoteSentExternally(v1.id, at: Date()) }
        let marked = try await store.write { try $0.markQuoteSentExternally(v1.id, at: Date()) }
        check(marked.inquiry(independent.id)?.stage == .quoted &&
              marked.history.filter({ $0.text.hasPrefix("人工确认外部发送") }).count == 1, "manual send confirmation is idempotent")
        do {
            _ = try await store.write { try $0.saveQuote(v1) }
            check(false, "sent version cannot be edited")
        } catch AtlasError.invalid { check(true, "sent version cannot be edited") }
        quote.id = UUID()
        quote.version = 2
        quote.lines[0].unitPrice = 1000
        let v2 = quote
        let revised = try await store.write { try $0.saveQuote(v2) }
        check(revised.quotes.first(where: { $0.version == 1 })?.total == Decimal(2801) &&
              revised.quotes.first(where: { $0.version == 2 })?.total == Decimal(2300), "V2 leaves V1 price untouched")
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        check(perms?.intValue == 0o600, "CRM database is private to local user")
    } catch {
        check(false, "unexpected CRM test error \(error)")
    }
}
