import Foundation

func runAtlasImportTests(_ check: (Bool, String) -> Void) {
    let body = """
    Name: Lina Park
    Company: Northfield Materials
    Email: lina@buyer.example
    Subject: PET bottle pre-washer
    Your message: PET bottles at 500 kg/h
    This form submitted at: https://www.rumtoo.com/contact/
    """
    let raw = """
    From: Website Form <no-reply@forms.example>
    Reply-To: lina@buyer.example
    To: sales@inbox.example
    Subject: Website submission
    Message-ID: <fixture-first@forms.example>
    Date: Tue, 15 Dec 2026 12:00:00 +0000
    MIME-Version: 1.0
    Content-Type: text/plain; charset=utf-8

    \(body)
    """
    do {
        let fixtureSources = ["rumtoo.com", "energycle.com"]
        var first = try AtlasImport.parseRFC(Data(raw.utf8), knownSources: fixtureSources)
        check(first.title == "PET bottle pre-washer" && first.item.name == "Lina Park" &&
              first.item.email == "lina@buyer.example" && first.item.capacity == "500 kg/h" &&
              first.item.source == "rumtoo.com", "EML restores actual customer, subject, capacity and source")
        check(!first.valid && !first.proposal.conflict, "Review required even if the address is unambiguous")
        check(first.sender.contains("no-reply@forms.example") && first.recipient == "sales@inbox.example",
              "System sender and actual mailbox are distinct preview fields")
        let same = try AtlasImport.paste(raw, knownSources: fixtureSources)
        check(first.proposal.account == AtlasImport.externalAccount &&
              first.proposal.key == same.proposal.key, "Raw paste and EML import share exact identity")
        var second = try AtlasImport.paste(body.replacingOccurrences(of: "www.rumtoo.com", with: "energycle.com"), knownSources: fixtureSources)
        check(second.title == first.title && second.item.source == "energycle.com" &&
              second.proposal.key != first.proposal.key, "Cross-site form remains an independent submission")
        second.destination = first.item.id
        first.reviewed = true
        second.reviewed = true
        var db = AtlasData()
        try AtlasImport.commit([first, second], into: &db)
        check(db.inquiries.count == 1 && db.links.count == 2 && db.sources(first.item).count == 2,
              "Batch links two reviewed submissions to the first new project")
        do {
            try AtlasImport.commit([second], into: &db)
            check(false, "Repeated import must throw")
        } catch AtlasError.duplicate { check(db.links.count == 2, "Repeated import leaves the store unchanged") }
        var third = try AtlasImport.paste(body.replacingOccurrences(of: "PET bottle pre-washer", with: "HDPE shredder"))
        third.reviewed = true
        try AtlasImport.commit([third], into: &db)
        check(db.inquiries.count == 2 && db.inquiries[0].contactID == db.inquiries[1].contactID,
              "Same contact can have separate projects")
        let conflict = raw.replacingOccurrences(of: "Reply-To: lina@buyer.example", with: "Reply-To: other@example.net")
        var ambiguous = try AtlasImport.parseRFC(Data(conflict.utf8))
        check(ambiguous.proposal.conflict && ambiguous.item.email.isEmpty && !ambiguous.valid,
              "Form and Reply-To conflict requires explicit recipient selection")
        ambiguous.proposal.inquiry.email = "other@example.net"
        ambiguous.reviewed = true
        ambiguous.destination = first.item.id
        let before = db.links.count
        do {
            try AtlasImport.commit([ambiguous], into: &db)
            check(false, "Cannot associate a different confirmed customer address")
        } catch AtlasImport.Invalid.recipientMismatch {
            check(db.links.count == before, "Wrong-customer link rolls back the batch")
        }
        do {
            _ = try AtlasImport.parseRFC(Data(count: AtlasImport.maxBytes + 1))
            check(false, "Oversized content must be rejected")
        } catch AtlasImport.Invalid.size { check(true, "Oversized MIME is rejected before parsing") }
    } catch {
        check(false, "Synthetic import fixture failed: \(String(describing: error))")
    }
}
