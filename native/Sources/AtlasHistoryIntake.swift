import Foundation

enum AtlasHistoryIntake {
    static let leads = #"(?i)\b(?:rfq|enquir(?:y|ies)|inquir(?:y|ies)|quot(?:e|ation)|pricing|request for proposal|price request|anfrage|demande de devis|solicitud de cotizaci[oó]n|pedido de cota[cç][aã]o|richiesta di preventivo|zapytanie ofertowe)\b|询盘|询价|报价|견적|استفسار"#
    static let equipment = #"(?i)recycl|shredd|granulat|pelleti[sz]|extrud|crusher|pulveri|baler|sorter|washing line|drying|flotation|tritur|recyclag|recykling|破碎|造粒|回收|재활용"#
    static let forms = #"(?i)form (?:submission|notification)|(?:new|contact) (?:form|submission)|wpforms|wordpress|website inquiry|表单"#
    static let excluded = #"(?i)newsletter|unsubscribe|automatic reply|auto.reply|out of office|delivery status|undeliverable|password reset|verification code|payment receipt|order confirmation|mailer.daemon|postmaster@|自动回复|退信|验证码"#
    static func contains(_ pattern: String, _ value: String) -> Bool { value.range(of: pattern, options: .regularExpression) != nil }
    static func topic(_ subject: String) -> String {
        subject.replacingOccurrences(of: #"(?i)^(?:\s*(?:re|fw|fwd|aw|ré|sv|wg|答复|回复)\s*[:：])+\s*"#, with: "", options: .regularExpression)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier:"en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    static func candidate(_ message: MailMessage) -> Bool {
        let title = message.subject
        guard !contains(excluded, title + " " + message.sender) else { return false }
        return contains(forms, title + " " + message.sender) ||
            contains(leads, title) ||
            (contains(equipment, title) && contains(leads, String(message.preview.prefix(550))))
    }
    static func addresses(_ raw: String) -> Set<String> {
        Set(MailAddresses.extract(raw).compactMap(AtlasIntake.safeAddress).map { $0.lowercased() })
    }
    struct Entry: Sendable {
        let draft: AtlasIntake
        let message: MailMessage
        let outgoing: Bool
        let contacts: Set<String>
        let strong: Bool
    }
    static func entry(_ detail: MailDetail, own: Set<String>, sent: Bool, config: AtlasConfiguration) -> Entry? {
        let m = detail.message
        let senders = addresses(detail.from)
        var draft = AtlasIntake.read(detail)
        let knownSource = config.category(submission: draft.submissionURL, mailbox: m.accountID, original: "")
        let senderMatchesWebsite = senders.contains { address in
            guard let domain = address.split(separator: "@").last.map(String.init) else { return false }
            return config.category(submission: "https://" + domain, mailbox: m.accountID, original: "") == knownSource
        }
        let trustedForm = !draft.submissionURL.isEmpty && config.sourceNames.contains(knownSource) &&
            (senderMatchesWebsite || (contains(forms, m.subject + " " + detail.from) && addresses(detail.replyTo) == [draft.inquiry.email.lowercased()]))
        let outgoing = sent || (!trustedForm && !own.isDisjoint(with: senders))
        if outgoing {
            let to = addresses(detail.to).subtracting(own)
            guard !to.isEmpty else { return nil }
            return Entry(draft: draft, message: m, outgoing: true, contacts: to, strong: false)
        }
        guard !draft.conflict, let email = AtlasIntake.safeAddress(draft.inquiry.email)?.lowercased(),
              !own.contains(email), !draft.inquiry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !contains(excluded, m.subject + " " + detail.from) else { return nil }
        let contents = String(MailHTML.plainText(String(detail.html.prefix(23000))).prefix(1100))
        let strongDirect = senders == [email] && contains(leads,m.subject + " " + contents)
            && contains(equipment,m.subject + " " + contents)
        draft.inquiry.source = config.category(submission: draft.submissionURL, mailbox: m.accountID, original: draft.inquiry.source)
        return Entry(draft: draft, message: m, outgoing: false, contacts: [email], strong: trustedForm || strongDirect)
    }
    static func merge(_ entries: [Entry], into data: inout AtlasData, automatic: Bool) throws {
        var linked = Set(data.links.map(\.key))
        var canonical = Set(data.links.map { $0.account + "\u{1f}" + $0.stableID })
        for entry in entries.sorted(by: { $0.message.date < $1.message.date }) {
            let m = entry.message, account = m.accountID
            guard data.configuration.includes(account), !linked.contains(m.key),
                  let stable = entry.draft.stableID, !canonical.contains(account + "\u{1f}" + stable)
            else { continue }
            if automatic && !data.configuration.allowsAutomatic(account, receivedAt: m.date) { continue }
            let targetTopic = topic(m.subject)
            var candidates = data.inquiries.filter { row in
                entry.contacts.contains(row.email.lowercased()) &&
                data.links.contains { l in
                    l.inquiry == row.id && l.account == account &&
                    abs(l.date.timeIntervalSince(m.date)) <= 180*86400 &&
                    (topic(l.subject) == targetTopic || topic(row.title) == targetTopic)
                }
            }
            // Outgoing replies to form submissions often rewrite the subject away from
            // "[Name] New Form Submission". Fall back to matching the buyer email in the
            // same mailbox when the sent mail is after the inquiry.
            if candidates.isEmpty && entry.outgoing {
                let buyerMatches = data.inquiries.filter { row in
                    !row.archived && entry.contacts.contains(row.email.lowercased()) &&
                    m.date >= row.created.addingTimeInterval(-3600) &&
                    m.date <= row.created.addingTimeInterval(180 * 86400) &&
                    data.links.contains { $0.inquiry == row.id && $0.account == account }
                }
                if buyerMatches.count == 1 {
                    candidates = buyerMatches
                } else if !buyerMatches.isEmpty {
                    for row in buyerMatches where row.stage == .fresh {
                        data.advanceReplied(row.id)
                    }
                }
            }
            if candidates.count == 1, let target = candidates.first,
               let link = entry.draft.link(to: target, source: entry.outgoing ? target.source : entry.draft.inquiry.source) {
                try data.save(target, link: link, existingOnly: true)
                if !entry.outgoing, let index = data.inquiries.firstIndex(where: { $0.id == target.id }) {
                    data.inquiries[index].fillCRMContactBlanks(from: entry.draft.inquiry, companiesOnly: false, signaturesOnly: false)
                }
                if entry.outgoing || m.replied { data.advanceReplied(target.id) }
            } else if candidates.isEmpty && !entry.outgoing && entry.strong {
                var row = entry.draft.inquiry
                row.created = m.date
                // An older match in this account can share the contact card;
                // inquiries and mail links remain per mailbox.
                if let old = data.inquiries.first(where: { r in
                    r.email.caseInsensitiveCompare(row.email) == .orderedSame &&
                        data.links.contains { $0.inquiry == r.id && $0.account == account }
                }) { row.contactID = old.contactID }
                if let link = entry.draft.link(to: row, source: row.source) {
                    try data.save(row, link: link, existingOnly: false)
                    if m.replied { data.advanceReplied(row.id) }
                }
            }
            if data.links.last?.key == m.key {
                linked.insert(m.key); canonical.insert(account + "\u{1f}" + stable)
            }
        }
    }
}

struct AtlasHistoryReport: Codable {
    var phase = "running"
    var accounts = 0
    var folders = 0
    var scanned = 0
    var linked = 0
    var bodyErrors = 0
    var foldersFailed = 0
    var accountsFailed = 0
    var perAccount: [String: Int] = [:]
    var updated = Date()
}
