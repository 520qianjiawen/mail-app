import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct AtlasIntake: Identifiable, Sendable {
    static let sources = ["energycle.com", "rumtoo.com", "recyclemachine.net"]
    static let direct = "直接邮件", unknown = "来源待确认"
    var id = UUID()
    var inquiry = AtlasInquiry()
    var key: String?, account: String?, stableID: String?
    var originalSubject = "", submissionURL = ""
    var date = Date()
    var candidates: [String] = []
    var conflict = false
    var signature: AtlasSignature?

    static func safeAddress(_ input: String) -> String? {
        let a = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MailAddresses.validated(a) == [a], !a.isEmpty,
              let local = a.split(separator: "@").first?.lowercased(),
              !local.hasPrefix("no-reply"), !local.hasPrefix("noreply"),
              !local.hasPrefix("mailer-daemon") else { return nil }
        return a
    }

    static func read(_ detail: MailDetail) -> Self {
        // Drop quote blocks before rendering text; malformed HTML never runs.
        let html = String(detail.html.prefix(160_000))
        let clean: String
        if let root = MailHTML.parsed(html)?.rootElement() {
            func removeQuotes(_ element: XMLNode) {
                for child in element.children ?? [] {
                    if let node = child as? XMLElement,
                       node.name?.caseInsensitiveCompare("blockquote") == .orderedSame ||
                       node.attribute(forName: "data-ml-quote") != nil ||
                       (node.attribute(forName: "class")?.stringValue ?? "").lowercased().contains("gmail_quote") {
                        node.detach()
                    } else { removeQuotes(child) }
                }
            }
            removeQuotes(root)
            clean = MailHTML.plainText(root.xmlString)
        } else { clean = MailHTML.plainText(html) }
        var result = parse(clean, subject: detail.message.subject, from: detail.from, replyTo: detail.replyTo)
        let message = detail.message
        result.key = message.key
        result.account = message.accountID
        // For IMAP UIDs are scoped to a folder and UIDVALIDITY. RFC-ID is only
        // used with matching sender and subject to avoid conflating variants.
        let rfc = detail.rfcMessageID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if message.imapUIDValidity == nil, !rfc.isEmpty {
            result.stableID = "rfc:\(message.remoteID):\(rfc):\(detail.from):\(message.subject)"
        } else {
            result.stableID = message.key
        }
        result.date = message.date
        return result
    }

    static func parse(_ text: String, subject: String = "", from: String = "", replyTo: String = "") -> Self {
        var proposal = Self()
        var fields: [String: [String]] = [:]
        let labels: [(String, String)] = [
            ("name", #"name|nome|nom|nombre|이름|الاسم|姓名"#),
            ("company", #"company(?: name|/organization)?|nome da empresa|nom de la société|nombre de la empresa|회사(?:명|/기관)?|اسم الشركة|公司(?:名称|名)?|firma"#),
            ("email", #"e[ -]?mail(?: address)?|business email|correo electrónico|이메일|비즈니스 이메일|البريد الإلكتروني|邮箱"#),
            ("subject", #"subject|assunto|asunto|sujet|betreff|موضوع|제목|主题"#),
            ("body", #"your message|message|tu mensaje|sua mensagem|رسالتك|문의 내용|nachricht|留言|您的留言"#),
            ("source", #"this form (?:was )?submitted at|submitted at|submission (?:url|page)|este formulario se envió en|formulário enviado em|ce formulaire a été envoyé à l'adresse suivante|هذا النموذج تم تقديمه في|提交页面"#)
        ]
        let rules = labels.compactMap { key, labels in
            (try? NSRegularExpression(pattern: "^(?:\(labels))(?:\\s*[:：]\\s*|\\t+)(.+)$", options: .caseInsensitive)).map { (key,$0) }
        }
        var fresh: [String] = []
        for input in text.prefix(45_000).split(whereSeparator: \.isNewline) {
            let line = input.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix(">") || line.range(of: #"^(?:-{2,}\s*(?:original|forwarded)|on .+ wrote:|visitor information\b)"#, options: [.regularExpression, .caseInsensitive]) != nil { break }
            fresh.append(line)
            for (key, rule) in rules {
                if let match = rule.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                   let range = Range(match.range(at: 1), in: line) {
                    fields[key, default: []].append(String(line[range]).trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
        }
        let form = fields["source"] != nil || (fields["email"] != nil &&
            (fields["body"] != nil || (senderLooksAutomated(from) && fields["company"] != nil)))
        let reply = MailAddresses.extract(replyTo).compactMap(safeAddress)
        let customer = fields["email", default: []].flatMap(MailAddresses.extract).compactMap(safeAddress)
        let sender = MailAddresses.extract(from).compactMap(safeAddress)
        let addresses = form ? customer + reply : (replyTo.isEmpty ? sender : reply)
        var seen = Set<String>()
        proposal.candidates = addresses.filter { seen.insert($0.lowercased()).inserted }
        proposal.conflict = proposal.candidates.count > 1
        proposal.inquiry.email = proposal.candidates.count == 1 ? proposal.candidates[0] : ""
        proposal.inquiry.name = form ? String((fields["name"]?.first ?? "").prefix(160)) : ""
        proposal.inquiry.company = form ? String((fields["company"]?.first ?? "").prefix(220)) : ""
        proposal.inquiry.title = String((form ? fields["subject"]?.first ?? subject : subject).prefix(300))
        proposal.originalSubject = subject
        proposal.inquiry.source = form ? unknown : (from.isEmpty ? unknown : direct)
        if let sites = fields["source"], Set(sites).count == 1, let raw = sites.first,
           let range = raw.range(of: #"https?://[^\s>)\]]+"#, options: [.regularExpression, .caseInsensitive]),
           let url = URLComponents(string: String(raw[range])), let host = url.host?.lowercased(),
           url.user == nil, url.password == nil {
            proposal.submissionURL = String(raw[range].prefix(1500))
            proposal.inquiry.source = sources.first { host == $0 || host.hasSuffix("." + $0) } ?? unknown
        }
        let body = fresh.joined(separator: "\n")
        // A site's outgoing footer can belong to its relay, not the buyer.
        // Do not use any signature to select an address or resolve a conflict.
        if !form, !proposal.conflict, let senderAddress = sender.first,
           sender.count == 1, let recipient = proposal.candidates.first,
           recipient.caseInsensitiveCompare(senderAddress) == .orderedSame,
           let signature = AtlasSignature.extract(body) {
            proposal.signature = signature
            signature.fillBlanks(in: &proposal.inquiry)
        }
        if let capacity = body.range(of: #"\b[0-9]+(?:\.[0-9]+)?\s*kg\s*/\s*h\b"#, options: [.regularExpression, .caseInsensitive]) {
            proposal.inquiry.capacity = String(body[capacity])
        }
        if body.localizedCaseInsensitiveContains("PET bottle") { proposal.inquiry.material = "PET bottles" }
        if body.localizedCaseInsensitiveContains("pre-washer") { proposal.inquiry.equipment = "PET bottle pre-washer" }
        return proposal
    }
    private static func senderLooksAutomated(_ from: String) -> Bool {
        let value = from.lowercased()
        return ["no-reply", "noreply", "webform", "wordpress", "form notification", "website forms"].contains { value.contains($0) }
    }
    func link(to item: AtlasInquiry, source: String) -> AtlasLink? {
        guard let key, let account, let stableID else { return nil }
        return AtlasLink(key: key, account: account, stableID: stableID, inquiry: item.id,
                         source: source, url: submissionURL, subject: originalSubject, date: date)
    }

    static func reply(for item: AtlasInquiry) -> (String,String) {
        let title = item.title.replacingOccurrences(of: #"^(?:\s*re\s*:\s*)+"#, with: "", options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: .newlines).joined(separator: " ")
        var q = [String]()
        if item.website.isEmpty { q.append("Could you share your company website?") }
        if item.kind.isEmpty { q.append("Are you the end user or sourcing this equipment for a customer?") }
        if item.photos.isEmpty { q.append("Could you share a photo or short video of the actual material?") }
        if item.material.isEmpty { q.append("What material will you be processing?") }
        if item.feed.isEmpty { q.append("What are the typical and maximum feed dimensions?") }
        if item.capacity.isEmpty { q.append("What throughput do you need in kg/h?") }
        if item.output.isEmpty { q.append("What output size or condition do you need?") }
        let greeting = item.name.isEmpty ? "Hello," : "Hi \(item.name),"
        let known = [item.equipment, item.capacity].filter { !$0.isEmpty }.joined(separator: ", ")
        let intro = known.isEmpty ? "Thank you for your inquiry." : "Thank you for sharing your requirements (\(known))."
        return ("RE: " + title, ([greeting, intro] + Array(q.prefix(3))).joined(separator: "\n\n"))
    }
}
