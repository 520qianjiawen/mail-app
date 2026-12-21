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
}
