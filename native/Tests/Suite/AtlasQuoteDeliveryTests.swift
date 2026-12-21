import Foundation
import PDFKit

@MainActor
func runAtlasQuoteDeliveryTests(_ check: (Bool, String) -> Void) async {
    let state = AppState(fixture: true)
    let fm = FileManager.default
    defer { _ = state.shutdown(); try? fm.removeItem(at: state.preferences.directory) }
    let account = state.accounts[0]
    let recipient = "customer@example.test", sender = "owner@example.test"
    let origin = URL(string: "https://mail.zoho.com")!
    state.sessions[account.id] = MailboxSession(accountID: account.id, remoteID: "10", email: sender, origin: origin,
        folders: [], addresses: [sender])
    let directory = fm.temporaryDirectory.appendingPathComponent("atlas-quote-test-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: directory) }

    do {
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var inquiry = AtlasInquiry()
        inquiry.email = recipient
        inquiry.title = "PET bottle pre-washer"
        var model = AtlasData()
        try model.save(inquiry, link: nil, existingOnly: false)
        var quote = AtlasQuote(inquiry: inquiry.id)
        quote.buyer = "测试客户"
        quote.seller = "测试设备公司"
        quote.delivery = "6 weeks"
        quote.payment = "By agreement"
        let long = Array(repeating: "配置与规格 Detailed specification 产能 500 kg/h", count: 65).joined(separator: "\n")
        quote.lines = [
            .init(equipment: "预洗机", specification: long, quantity: 2, unitPrice: Decimal(string: "1250.50")!),
            .init(equipment: "选配", specification: "Final option includes spare blades", unitPrice: 300)
        ]
        try model.saveQuote(quote)
        let pdf = try AtlasPDF.make(quote)
        if let document = PDFDocument(data: pdf) {
            check(document.pageCount >= 2, "long quote specs span multiple PDF pages")
            let pages = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }
            check(pages.count == document.pageCount && pages.allSatisfy { $0.contains(quote.number) }, "quote identifier is printed on all pages")
            // PDFKit extracts an underscore on its own baseline. Check a real
            // customer-facing specification and count every long-row line.
            let normalize: (String) -> String = { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
            let normalizedPages = pages.map(normalize)
            let finalPage = normalizedPages.last ?? ""
            check(finalPage.contains("Final option includes spare blades"), "final row survives pagination")
            check(normalizedPages.joined(separator: " ").components(separatedBy: "Detailed specification").count - 1 == 65,
                  "every specification line survives pagination")
            check(finalPage.contains(normalize(quote.formatted(quote.total))), "quote total appears on final page")
        } else { check(false, "native quote renderer returns a readable PDF") }
        let attachment = AtlasQuoteAttachment(quoteID: quote.id, revision: try quote.revision(), pdfDigest: AtlasQuoteAttachment.digest(pdf),
                                              filename: quote.pdfName, recipient: recipient)
        var altered = pdf
        altered[0] ^= 1
        func queue(bytes: Data?, to: String = "customer@example.test") throws -> OutboxItem {
            var job = OutboxItem(accountID: account.id, from: sender, to: to)
            job.atlasQuote = attachment
            job.attachmentManifest = []
            if let bytes {
                let source = directory.appendingPathComponent(attachment.filename)
                try bytes.write(to: source, options: .atomic)
                let copied = URL(fileURLWithPath: try state.outboxStore.importAttachment(source, id: job.id))
                job.attachmentManifest = [try state.outboxStore.attachmentSnapshot(copied)]
            }
            guard state.outboxStore.enqueue(job) else { throw AtlasError.database }
            return job
        }
        let queued = try queue(bytes: pdf)
        check(state.atlasQuoteReceipts().isEmpty && queued.state == "queued", "export and queue do not establish a send")
        state.outboxSendHook = { _ in throw MailFailure.response }
        await state.sendOutbox(queued.id)
        check(state.atlasQuoteReceipts().isEmpty &&
              state.outboxStore.all().first(where: { $0.id == queued.id })?.state == "uncertain",
              "ambiguous provider result cannot record a quote receipt")
        state.outboxSendHook = { _ in }
        let missing = try queue(bytes: nil)
        await state.sendOutbox(missing.id)
        check(state.atlasQuoteReceipts().isEmpty, "quote removed from draft cannot mark version as sent")
        let changed = try queue(bytes: altered)
        await state.sendOutbox(changed.id)
        check(state.atlasQuoteReceipts().isEmpty, "same filename and size with replacement bytes cannot mark version as sent")
        let wrongRecipient = try queue(bytes: pdf, to: "other@example.test")
        await state.sendOutbox(wrongRecipient.id)
        check(state.atlasQuoteReceipts().isEmpty, "transport accepted for different recipient does not mark this quote as sent")
        let success = try queue(bytes: pdf)
        await state.sendOutbox(success.id)
        let reopened = OutboxStore(directory: state.outboxStore.directory)
        let receipts = reopened.all().compactMap(\.verifiedAtlasQuoteReceipt)
        check(receipts.count == 1 && receipts.first?.outboxID == success.id, "only exact attached quote and recipient produce durable receipt")
        guard let receipt = receipts.first else { return }
        var mismatched = model
        var revision = quote; revision.notes = "Edited after draft opened"
        try mismatched.saveQuote(revision)
        let ignored = try mismatched.acknowledgeQuote(receipt)
        check(!ignored && mismatched.quotes.first?.sentAt == nil, "acknowledged older draft does not lock the edited snapshot")
        let applied = try model.acknowledgeQuote(receipt)
        let duplicate = try model.acknowledgeQuote(receipt)
        check(applied && !duplicate && model.quotes.first?.receipt == receipt &&
              model.inquiry(inquiry.id)?.stage == .quoted, "exact receipt updates CRM once")
    } catch {
        check(false, "quote delivery fixture failed: \(error)")
    }
}
