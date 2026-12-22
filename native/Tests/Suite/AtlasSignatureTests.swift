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

    // Compound Mobile/WhatsApp label (real Argentine inquiry format).
    let diego = AtlasIntake.parse("""
    Please quote a belt conveyor.

    Best regards,
    Ing. Diego Leiva
    IM Industrial SA
    Santa Fe, Argentina
    Mobile/WhatsApp: +54 9 342 6103925
    """, subject: "Quote request", from: "diegol@imindustrial.com.ar")
    check(diego.inquiry.phone == "+54 9 342 6103925", "compound Mobile/WhatsApp label extracted")

    // Multilingual slash-joined closing + Spanish De: history marker must not leak own number.
    let lina = AtlasIntake.parse("""
    Please provide technical specifications.

    Saludos/Kind Regards/Saygılarıml
    Lina Medina
    Coordinadora de Compras
    Cell: (809) 857-2409
    Tel: 809-529-5358 Ext. 203
    Manzana 2B, Naves 13 & 14

    De: Rumtoo <sales@recyclemachine.net>
    Enviado: lunes, 21 de diciembre de 2026 10:48 a. m.
    +1 332 250 1915 / WhatsApp
    """, subject: "RE: Single Shaft Shredder Inquiry", from: "purchases@voidtechdr.com")
    check(lina.inquiry.phone == "(809) 857-2409", "multilingual closing extracts customer cell and stops before De: quote")
    check(lina.inquiry.jobTitle == "Coordinadora de Compras", "Spanish Coordinadora de Compras recognized as title")

    // Pipe-separated, abbreviation, number-first, and wa.me link formats.
    let piped = AtlasIntake.parse("Thanks,\nSales Director | Tel: +44 20 7946 0123 | WhatsApp: +44 7700 900123", from: "buyer@uk.example")
    check(piped.inquiry.phone == "+44 20 7946 0123", "pipe-separated signature phone extracted")
    let abbrev = AtlasIntake.parse("Regards,\nM: +49 170 1234567", from: "buyer@de.example")
    check(abbrev.inquiry.phone == "+49 170 1234567", "M: abbreviation phone extracted")
    let waLink = AtlasIntake.parse("Cheers,\nChat: https://wa.me/5511999999999", from: "buyer@br.example")
    check(waLink.inquiry.phone == "+5511999999999", "wa.me link extracted from signature")
    let numFirst = AtlasIntake.parse("Regards,\n+55 47 99710-6562 / WhatsApp", from: "buyer@br2.example")
    check(numFirst.inquiry.phone == "+55 47 99710-6562", "number-first WhatsApp line extracted")

    // Website form WhatsApp field before submission URL is parsed; relay footer phone stays ignored.
    let formPhone = AtlasIntake.parse("""
    Name: Buyer
    Company: Real Buyer
    Email: buyer@another.example
    WhatsApp: +55 11 98888-7777
    Your message: Please quote a machine.
    This form submitted at: https://www.rumtoo.com/contact/
    Best regards,
    Relay Service LLC
    Phone: +1 (202) 555-0109
    """, from: "no-reply@forms.example", replyTo: "buyer@another.example")
    check(formPhone.inquiry.phone == "+55 11 98888-7777", "form WhatsApp field before source URL extracted without relay footer")
}
