import Foundation

@MainActor func runMailDeliveryStatusTests(_ require: (Bool, String) -> Void) {
    func raw(_ report: String, original: String = "<original@example.test>", mime: String = "message/delivery-status", encoding: String = "7bit", author: String = "mailer-daemon@mail.zoho.com") -> String {
        let body = encoding == "base64" ? Data(report.utf8).base64EncodedString() : report
        return "From: \(author)\r\nContent-Type: multipart/report; report-type=delivery-status; boundary=\"dsn\"\r\n\r\n--dsn\r\nContent-Type: \(mime)\r\nContent-Transfer-Encoding: \(encoding)\r\n\r\n\(body)\r\n--dsn\r\nContent-Type: message/rfc822\r\n\r\nMessage-ID: \(original)\r\nFrom: owner@example.test\r\nTo: customer@example.test\r\n\r\nOriginal body\r\n--dsn--\r\n"
    }
    let report = "Reporting-MTA: dns; mx.zohomail.com\n\nFinal-Recipient: rfc822; customer@example.test\nAction: failed\nStatus: 5.7.1\nDiagnostic-Code: smtp; 550 blocked\n\nFinal-Recipient: rfc822; second@example.test\nAction: delayed\nStatus: 4.2.0\nDiagnostic-Code: smtp; 450 deferred"
    let failures = MailDeliveryParser.parse(raw(report))
    require(failures.count == 1 && failures.first?.recipient == "customer@example.test" && failures.first?.originalID == "<original@example.test>", "DSN matches attached original ID and only the failed recipient")
    require(MailDeliveryParser.parse(raw(report, encoding: "base64")) == failures, "base64 delivery status decodes")
    require(MailDeliveryParser.parse(raw(report).replacingOccurrences(of: "dsn", with: "dsn--")) == failures, "MIME boundary ending in hyphens is not mistaken for its closing delimiter")
    require(MailDeliveryParser.parse(raw(report).replacingOccurrences(of: "Content-Type: message/rfc822", with: "Content-Type: text/rfc822").replacingOccurrences(of: "Message-ID: <original", with: " Message-ID: <original")) == failures,
            "Zoho text/rfc822 returned headers with leading spaces preserve exact original ID")
    require(MailDeliveryParser.parse(raw(report, mime: "text/plain")) == failures, "Zoho human-readable delivery fields are supported")
    require(MailDeliveryParser.parse(raw(report.replacingOccurrences(of: "5.7.1", with: "550"), mime: "text/plain")) == failures, "Zoho legacy status550 is supported")
    require(MailDeliveryParser.parse(raw(report, author: "customer@example.test")).isEmpty, "ordinary forwarded complaint is not a delivery report")
    require(MailDeliveryParser.parse(raw(report, original: "invalid")).isEmpty, "no original Message-ID means no guessed association")
    require(MailDeliveryParser.parse(raw(report).replacingOccurrences(of: "--dsn--", with: "")).isEmpty, "truncated MIME is not accepted")
    require(MailDeliveryParser.parse(raw(report.replacingOccurrences(of: "Action: failed", with: "Action: delayed"))).isEmpty, "temporary delivery delay never becomes a failure")
    require(MailDeliveryParser.parse(raw(report.replacingOccurrences(of: "Status: 5.7.1", with: "Status: 4.2.0"))).isEmpty, "temporary status does not become permanent failure")
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = MailDeliveryStore(directory: directory)
    let origin = URL(string: "https://mail.zoho.com")!
    let record = MailDeliveryRecord(accountID: "A", remoteID: "100", origin: origin, bounceKey: "A:1", date: Date(), failures: failures)
    do { try store.save(record); try store.save(record) } catch { require(false, "delivery store writes"); return }
    let reopened = MailDeliveryStore(directory: directory)
    require(reopened.records.count == 1, "delivery evidence persists and duplicate sync is idempotent")
    func detail(_ account: String = "A", host: URL? = nil, id: String = "<original@example.test>", to: String = "customer@example.test") -> MailDetail {
        let m = MailMessage(accountID: account, remoteID: "100", folderID: "600", id: "700", origin: host ?? origin, subject: "same subject", sender: "owner@example.test", preview: "", date: Date(), attachment: false, unread: false)
        return MailDetail(message: m, from: "owner@example.test", to: to, cc: "", replyTo: "", html: "", attachments: [], inline: [], rfcMessageID: id)
    }
    require(reopened.failures(for: detail()) == failures, "exact original message displays delivery failure after restart")
    require(reopened.failures(for: detail("B")).isEmpty, "delivery status never crosses accounts")
    require(reopened.failures(for: detail(host: URL(string: "https://mail.zoho.eu")!)).isEmpty, "delivery status never crosses origins")
    require(reopened.failures(for: detail(id: "<other@example.test>")).isEmpty, "same subject cannot transfer a failure to another message")
    require(reopened.failures(for: detail(to: "other@example.test")).isEmpty, "recipient mismatch cannot transfer a failure")
    if let path = ProcessInfo.processInfo.environment["MAIL_LITE_DELIVERY_FIXTURE"] {
        let actual = (try? String(contentsOfFile: path, encoding: .utf8)).map(MailDeliveryParser.parse) ?? []
        require(actual.count == 1 && actual[0].diagnostic.contains("blocked"), "actual exported Zoho550 report resolves exactly one original-message recipient failure")
    }
}
