import Foundation

func runAtlasSignatureTests(_ check: (Bool, String) -> Void) {
    let direct = """
    Could you send the specifications for a shredder?

    Best regards,
    Jordan Reed | Plant Technical Manager
    Northfield Equipment, Inc.
    Work Cell: +1 (202) 555-0132
    www.northfield.example

    On Monday, Alex wrote:
    Kind regards,
    Old Vendor LLC
    Phone: +1 (202) 555-0175
    """
    let proposal = AtlasIntake.parse(direct, subject: "Inquiry", from: "Jordan Reed <jordan@northfield.example>")
    check(proposal.inquiry.company == "Northfield Equipment, Inc." && proposal.inquiry.jobTitle == "Plant Technical Manager", "direct signature prefills company and role")
    check(proposal.inquiry.phone == "+1 (202) 555-0132" && proposal.inquiry.website == "https://www.northfield.example", "direct signature prefills phone and website")
    check(proposal.signature?.values[.title]?.evidence == "Jordan Reed | Plant Technical Manager", "original matching line is exposed")
    check(proposal.inquiry.email == "jordan@northfield.example", "signature does not change the From address")
    let forward = AtlasIntake.parse("For your reference\nBegin forwarded message:\nRegards,\nOther Company LLC", from: "sender@northfield.example")
    check(forward.signature == nil, "forwarded signature never used")
    let mismatch = AtlasIntake.parse(direct, from: "jordan@northfield.example", replyTo: "buyer@different.example")
    check(mismatch.signature == nil && mismatch.inquiry.email == "buyer@different.example", "no signature attached to different Reply-To identity")
    let form = AtlasIntake.parse("""
    Name: Buyer
    Company: Real Buyer
    Email: buyer@another.example
    Your message: Please quote a machine.
    This form submitted at: https://www.rumtoo.com/contact/
    Best regards,
    Relay Service LLC
    Phone: +1 (202) 555-0109
    """, from: "no-reply@forms.example", replyTo: "buyer@another.example")
    check(form.inquiry.company == "Real Buyer" && form.signature == nil && form.inquiry.phone == nil, "form relay footer does not populate the customer")
    let text = "Thanks,\n公司：北方机械有限公司\n职位：采购经理\n电话：+86 21 5555 0123"
    let labelled = AtlasIntake.parse(text, subject: "询价", from: "buyer@northfield.example")
    check(labelled.inquiry.company == "北方机械有限公司" && labelled.inquiry.jobTitle == "采购经理", "labelled non-English signature parsed")
    var existing = proposal.inquiry
    existing.company = "Verified Company"
    existing.jobTitle = "Verified Role"
    proposal.signature?.fillBlanks(in: &existing)
    check(existing.company == "Verified Company" && existing.jobTitle == "Verified Role", "existing verified values are never overwritten")
    let notSignature = AtlasIntake.parse("Please ask your Sales Manager about the quote.", from: "sender@northfield.example")
    check(notSignature.signature == nil, "not a signature without a closing boundary")
}
