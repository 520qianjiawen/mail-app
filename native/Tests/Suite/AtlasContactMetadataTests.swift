import Foundation

func runAtlasContactMetadataTests(_ check: (Bool, String) -> Void) {
    let text = """
    Name
    Marie Dubois
    Company Name
    Plastic Materials
    E-mail
    marie@buyer.example
    Country
    France
    This form submitted at
    https://www.energycle.com/contact-us/
    Visitor information
    IP address: 8.8.8.8
    """
    let parsed = AtlasIntake.parse(text, subject:"[Marie Dubois] New Form Submission", from:"forms@energycle.com", replyTo:"marie@buyer.example")
    check(parsed.inquiry.name == "Marie Dubois" && parsed.inquiry.country == "France" && parsed.inquiry.email == "marie@buyer.example", "split form labels populate client and country")
    check(AtlasIntake.formSubjectName("New Form Submission [محمد حرب]") == "محمد حرب", "Arabic form name survives")
    check(AtlasIntake.formSubjectName("Re: [Marie Dubois] New Form Submission") == nil, "reply title is not a form name")
    check(AtlasIntake.visitorAddress(text) == "8.8.8.8", "explicit public visitor IP")
    check(AtlasIntake.visitorAddress("IP address: 8.8.8.8") == nil, "generic body IP without visitor provenance ignored")
    check(AtlasIntake.visitorAddress("Visitor information\nIP address: 192.168.0.1") == nil, "private visitor IP skipped")
    check(AtlasIntake.visitorAddress("Visitor information\nIP address: 8.8.8.8\nVisitor IP: 1.1.1.1") == nil, "conflicting visitor IPs skipped")
    check(AtlasIntake.visitorAddress("----- Forwarded message -----\nVisitor information\nIP address: 8.8.8.8") == nil, "forwarded visitor IP skipped")

    check(AtlasCountryBadge.flag("美国") == "🇺🇸" && AtlasCountryBadge.flag("意大利") == "🇮🇹", "localized country flags")
    check(AtlasCountryBadge.flag("France") == "🇫🇷" && AtlasCountryBadge.flag("jp") == "🇯🇵", "country names and codes")
    check(AtlasCountryBadge.flag("") == nil && AtlasCountryBadge.flag("Not a country") == nil && AtlasCountryBadge.flag("ZZ") == nil, "unmapped regions have no flag")
    let direct = AtlasIntake.parse("Please advise.\nRegards,\nCustomer Name\nExample Trading LLC", subject: "Quote", from: "Customer Name <buyer@example.com>")
    check(direct.inquiry.company == "Example Trading LLC", "read direct buyer signature")
    let formBody = "Name: Customer Name\nEmail: buyer@example.com\nYour message: Can you quote?\nRegards,\nCustomer Name\nExample Trading LLC\nThis form submitted at: https://www.energycle.com/contact-us/\nRegards,\nWebsite Team LLC"
    let signedForm = AtlasIntake.parse(formBody, subject: "New Form Submission", from: "forms@energycle.com", replyTo: "buyer@example.com")
    check(signedForm.inquiry.company == "Example Trading LLC", "read buyer signature inside form message only")
    let preferredForm = AtlasIntake.parse("Company Name: Explicit Company\n" + formBody, subject: "New Form Submission", from: "forms@energycle.com", replyTo: "buyer@example.com")
    check(preferredForm.inquiry.company == "Explicit Company", "form company takes precedence")
    let relayOnly = AtlasIntake.parse(formBody.replacingOccurrences(of: "\nExample Trading LLC", with: ""), subject: "New Form Submission", from: "forms@energycle.com", replyTo: "buyer@example.com")
    check(relayOnly.inquiry.company.isEmpty, "ignore form relay footer")

    let old = AtlasInquiry(company: "Example Trading LLC", name: "Casey Buyer", email: "casey@example.com",
                           country: "美国", title: "PET trial", source: "energycle.com",
                           countryIsEstimated: true, jobTitle: "Director", phone: "+1 5550100", created: Date(timeIntervalSince1970: 10))
    let latest = AtlasInquiry(name: "18199583-1", email: "Casey@Example.com", country: "US",
                              title: "[Casey Buyer] New Form Submission", source: "rumtoo.com",
                              created: Date(timeIntervalSince1970: 20))
    let similarCompany = AtlasInquiry(company: "Example Trading LLC", email: "another@example.com", title: "New Inquiry")
    let unknown = AtlasInquiry(name: "0123-123", title: "New inquiry")
    let unknownOther = AtlasInquiry(title: "New inquiry")
    var db = AtlasData()
    db.inquiries = [old, latest, similarCompany, unknown, unknownOther]
    db.links = [.init(key: "uid-old", account: "mailbox-one", stableID: "old", inquiry: old.id, source: old.source, url: "", subject: old.title, date: old.created),
                .init(key: "uid-new", account: "mailbox-two", stableID: "new", inquiry: latest.id, source: latest.source, url: "", subject: latest.title, date: latest.created)]
    let index = AtlasCRMIndex(db)
    let cards = index.directory(db.inquiries, query: "")
    let matches = index.directory(db.inquiries, query: "casey trading")
    check(cards.count == 4, "directory groups case-insensitive identical addresses only; distinct companies and unidentified contacts do not merge")
    check(matches.count == 1 && matches.first?.inquiries.map(\.id) == [latest.id, old.id], "directory search spans contact fields and keeps both projects")
    check(matches.first?.name == "Casey Buyer" && matches.first?.companies == ["Example Trading LLC"], "customer name and company are separate and older populated values are visible")
    check(matches.first?.regions.count == 1 && matches.first?.regions.first?.countryIsEstimated != true, "same country shown once, verified value preferred")
    check(matches.first?.titles == ["Director"] && matches.first?.phones == ["+1 5550100"], "signature title and phone reached the customer card")
    check(unknown.displayName.isEmpty && latest.displayName == "Casey Buyer", "numeric identifiers not shown as the person's name")
    check(index.scoped(db.inquiries, account: "mailbox-one", source: "", country: "United States", since: nil).map(\.id) == [old.id], "mailbox and normalized country filters intersect")
    check(index.scoped(db.inquiries, account: "", source: "rumtoo.com", country: "", since: Date(timeIntervalSince1970: 15)).map(\.id) == [latest.id], "source and date filters intersect")
    check(index.matches("casey director", row: old), "shared inquiry search includes signature title")
    check(db.links.count == 2 && db.inquiries.count == 5 && old.contactID != latest.contactID, "directory grouping changes no original message, inquiry or customer identifier")

    var toEnrich = AtlasInquiry(company: "Manual company", email: "CASEY@EXAMPLE.COM", country: "France", jobTitle: "Manual title")
    var signatureCandidate = old
    signatureCandidate.website = "https://buyer.example"
    toEnrich.fillCRMContactBlanks(from: signatureCandidate, companiesOnly: false, signaturesOnly: true)
    check(toEnrich.jobTitle == "Manual title" && toEnrich.company == "Manual company" && toEnrich.country == "France" && toEnrich.name.isEmpty,
          "signature-only backfill preserves existing data and leaves other fields alone")
    check(toEnrich.website == signatureCandidate.website && toEnrich.phone == signatureCandidate.phone, "signature contact details persist in CRM")
    var other = AtlasInquiry(email: "other@example.com")
    other.fillCRMContactBlanks(from: signatureCandidate, companiesOnly: false, signaturesOnly: true)
    check(other.phone == nil && other.website.isEmpty, "never backfill from a mismatched sender")
}
