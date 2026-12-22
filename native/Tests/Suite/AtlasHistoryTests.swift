import Foundation

func runAtlasHistoryTests(_ check: (Bool, String) -> Void) throws {
    let fromBuyer = "buyer@processor.example"
    let own: Set<String> = ["sales@machine.example"]
    let now = Date(timeIntervalSinceReferenceDate: 900000)
    func wrapped(_ id: String, _ account: String, subject: String, from: String = "buyer@processor.example",
                 to: String = "sales@machine.example", body: String = "Can you quote a PET recycling shredder?",
                 date: Date = Date(timeIntervalSinceReferenceDate: 900000)) -> MailDetail {
        let m = MailMessage(accountID: account, remoteID: "100", folderID: "10", id: id, origin: URL(string:"https://mail.zoho.com")!,
                            subject: subject,sender: from,preview: body,date: date,attachment:false,unread:true)
        return MailDetail(message:m,from:from,to:to,cc:"",replyTo:"",html:"<p>"+body+"</p>",attachments:[],inline:[])
    }
    var data = AtlasData()
    data.configuration.productKeywords = ["recycl", "shredd", "granulat", "pelleti", "crusher"]
    for id in ["a","b"] {
        data.configuration.setIncluded(true, accountID:id)
        data.configuration.setAutoIntake(true, accountID:id, now:now.addingTimeInterval(-10))
    }
    let a = wrapped("1","a",subject:"RFQ PET shredder")
    let b = wrapped("1","b",subject:"RFQ PET shredder")
    let reply = wrapped("2","a",subject:"Re: RFQ PET shredder",from:"sales@machine.example",to:fromBuyer,date:now.addingTimeInterval(12))
    let unrelated = wrapped("3","a",subject:"Re: RFQ PET shredder",from:"sales@machine.example",to:"other@processor.example")
    let newsletter = wrapped("4","a",subject:"Recycling quotation newsletter",body:"Subscribe to our recycling newsletter")
    let ambiguous = wrapped("5","a",subject:"Hello",body:"Hello there")
    let before = wrapped("6","a",subject:"Separate recycling shredder RFQ",date:now.addingTimeInterval(-20))
    func entry(_ d: MailDetail) -> AtlasHistoryIntake.Entry? {
        AtlasHistoryIntake.entry(d, own:own, sent:false, config:data.configuration)
    }
    check(AtlasHistoryIntake.candidate(a.message), "equipment RFQ is a candidate")
    check(!AtlasHistoryIntake.candidate(newsletter.message), "newsletter excluded")
    check(entry(ambiguous)?.strong == false, "ordinary mail not auto-filed")
    let rows=[a,b,reply,unrelated,newsletter,ambiguous].compactMap(entry)
    try AtlasHistoryIntake.merge(rows, into:&data, automatic:false)
    check(data.inquiries.count == 2 && Set(data.inquiries.map(\.contactID)).count == 2, "same contact stays separate across mailboxes")
    check(data.links.count == 3 && data.links.first(where:{$0.key == reply.message.key})?.inquiry == data.links.first(where:{$0.key == a.message.key})?.inquiry, "sent response links only to matching account and customer")
    try AtlasHistoryIntake.merge(rows, into:&data, automatic:false)
    check(data.links.count == 3, "rerun is idempotent")
    let firstID = data.links.first(where: { $0.key == a.message.key })?.inquiry
    let otherID = data.links.first(where: { $0.key == b.message.key })?.inquiry
    check(data.inquiries.first { $0.id == firstID }?.stage == .followup &&
          data.inquiries.first { $0.id == otherID }?.stage == .fresh, "only verified replied mailbox advances")
    if let firstID, let i = data.inquiries.firstIndex(where: { $0.id == firstID }) {
        data.inquiries[i].stage = .quoted
        data.reconcileRepliedLinks([a.message.key])
        check(data.inquiries[i].stage == .quoted, "reply reconciliation never downgrades a sales stage")
    }

    let older = [before].compactMap(entry)
    try AtlasHistoryIntake.merge(older, into:&data, automatic:true)
    check(data.links.count == 3, "new-mail automation never backscans older mail")
    try AtlasHistoryIntake.merge(older, into:&data, automatic:false)
    check(data.links.count == 4, "explicit historical import can store older inquiry")

    let quote = wrapped("10", "a", subject:"Quote request: conveyor for a recycling line")
    let question = wrapped("11","a",subject:"Question about plastic recycling machines",
                           body:"Could you send us an overview of your machines?")
    let explicit = wrapped("12","a",subject:"PET crusher options",body:"Could you send us pricing for a PET crusher?")
    let bodyOnly = wrapped("13","a",subject:"Equipment project",body:"Can you quote a recycling granulator?")
    let vendor = wrapped("14","a",subject:"Quotation: granulator",body:"We manufacture recycling granulators and would like to introduce our product.")
    let noise = wrapped("15","a",subject:"Monthly supplier update", from:"no-reply@processor.example",body:"Could you send pricing for a PET crusher?")
    let quoted = wrapped("16","a",subject:"PET crusher",body:"Thanks.<blockquote>Can you quote a recycling granulator?</blockquote>")
    let unrelatedReply = wrapped("17","a",subject:"Re: RFQ for another crusher",body:"Testing a reply with no existing inquiry.")
    let first = wrapped("18","a",subject:"Project Omega",body:"Can you quote a recycling granulator?")
    let weakReply = wrapped("19","a",subject:"Re: Project Omega",body:"Here are our answers.",date:now.addingTimeInterval(100))
    let wrongAccount = wrapped("20","b",subject:"Re: Project Omega",body:"Can you quote a recycling granulator?")
    let wrongContact = wrapped("21","a",subject:"Re: Project Omega",from:"other@processor.example",body:"Can you quote a recycling granulator?")
    let differentTopic = wrapped("22","a",subject:"Updated drawings",body:"Thanks, attached.",date:now.addingTimeInterval(120))
    var rfcFirst = first, rfcReply = differentTopic
    rfcFirst.rfcMessageID = "<first@processor.example>"
    rfcReply.rfcInReplyTo = "<first@processor.example>"
    var headerReply = wrapped("23","a",subject:"Looking for a new shredder",body:"Can you quote a recycling shredder?")
    headerReply.rfcInReplyTo = "<unknown@processor.example>"

    let customKeywords = data.configuration.activeProductKeywords
    check(AtlasHistoryIntake.candidate(quote.message, productKeywords: customKeywords), "quote request passes the live intake shortlist")
    check(AtlasHistoryIntake.candidate(question.message, productKeywords: customKeywords) && entry(question)?.strong == false,
          "general equipment question is eligible for review rather than lost or automatically filed")
    check(!AtlasHistoryIntake.candidate(question.message),
          "without configured industry keywords, recycling-specific terms are not hardcoded")
    check(AtlasHistoryIntake.candidate(explicit.message, productKeywords: customKeywords) && entry(explicit)?.strong == true,
          "explicit purchase request can be detected in the current body")
    check(AtlasHistoryIntake.candidate(bodyOnly.message, productKeywords: customKeywords) && entry(bodyOnly)?.strong == true,
          "specific equipment request in body works with generic subject")
    let foamInquiry = wrapped("28", "a", subject: "Foam offer", body: "We are looking for custom-shaped EVA foam parts.")
    check(AtlasHistoryIntake.candidate(foamInquiry.message, productKeywords: ["eva foam"]) &&
          !AtlasHistoryIntake.candidate(foamInquiry.message, productKeywords: customKeywords),
          "custom non-recycling product keywords shortlist matching inquiries")
    check(entry(vendor)?.strong == false && !AtlasHistoryIntake.candidate(noise.message),
          "sales pitches and no-reply senders do not create customer inquiries")
    check(entry(quoted)?.strong == false, "quoted text alone cannot create an inquiry")
    check(AtlasHistoryIntake.candidate(weakReply.message, knownTopics:["project omega"]) &&
          !AtlasHistoryIntake.candidate(weakReply.message),
          "matching inbox topic queues a short reply with no RFQ keywords")
    let renamed = wrapped("24","a",subject:"Re: Updated drawings",body:"See attachment.")
    check(AtlasHistoryIntake.candidate(renamed.message, knownContacts: [fromBuyer]) &&
          !AtlasHistoryIntake.candidate(renamed.message, knownContacts: ["other@processor.example"]),
          "a possible follow-up with changed subject is shortlisted only in the matching contact account")
    let headerOnly = wrapped("25","a",subject:"Equipment project",body:"",date:now)
    check(!AtlasHistoryIntake.candidate(headerOnly.message) &&
          AtlasHistoryIntake.needsBodyPreview(headerOnly.message, now: now) &&
          !AtlasHistoryIntake.needsBodyPreview(headerOnly.message, now: now.addingTimeInterval(86_401)),
          "header-only inbox mail receives a bounded body fallback")
    var parentHint = differentTopic.message
    parentHint.imapReplyHeader = "<first@processor.example>"
    check(AtlasHistoryIntake.candidate(parentHint, knownParents:["<first@processor.example>"]) &&
          !AtlasHistoryIntake.candidate(parentHint, knownParents:["<other@processor.example>"]),
          "known RFC parent survives a changed subject in the inbox shortlist")
    let originalInquiryCount = data.inquiries.count
    try AtlasHistoryIntake.merge([quote, question, explicit, bodyOnly, vendor, noise, quoted, unrelatedReply, rfcFirst,
                                   weakReply, wrongAccount, wrongContact, rfcReply, headerReply].compactMap(entry),
                                 into:&data, automatic:true)
    let omega = data.links.first { $0.key == first.message.key }?.inquiry
    check(data.inquiries.count == originalInquiryCount + 4, "only strong new requests create inquiries")
    check(omega != nil && data.links.first { $0.key == weakReply.message.key }?.inquiry == omega &&
          data.links.first { $0.key == differentTopic.message.key }?.inquiry == omega,
          "same customer reply links by topic or RFC parent in the original inbox")
    check(data.inquiries.first { $0.id == omega }?.created == first.message.date,
          "follow-up does not change the original inquiry receipt time")
    check(!data.links.contains { [unrelatedReply, wrongAccount, wrongContact, headerReply].map(\.message.key).contains($0.key) },
          "unknown replies, different customer and different account never make duplicate inquiries")

    let generalRFQ = wrapped("26", "a", subject: "Quote request", body: "Please send us a quote for 5000 pcs nitrile gloves.")
    check(AtlasHistoryIntake.candidate(generalRFQ.message) && entry(generalRFQ)?.strong == true,
          "explicit direct RFQ without recycling keywords auto-files")
    let baseForm = wrapped("27", "a", subject: "New Form Submission", from: "WordPress <no-reply@newsite.example>",
                           body: "Name: Alex\nEmail: alex@buyer.example\nSubject: Bulk order\nMessage: Need pricing")
    let unlistedForm = MailDetail(message: baseForm.message, from: baseForm.from, to: baseForm.to, cc: "",
                                  replyTo: "alex@buyer.example",
                                  html: "<p>Name: Alex</p><p>Email: alex@buyer.example</p><p>Subject: Bulk order</p><p>Message: Need pricing</p>",
                                  attachments: [], inline: [])
    check(AtlasHistoryIntake.candidate(unlistedForm.message) && entry(unlistedForm)?.strong == true,
          "clean form submission from unlisted domain with matching Reply-To auto-files")
}
