import Foundation

enum AtlasHistoryIntake {
    static let leads = #"(?i)\b(?:rfq|enquir(?:y|ies)|inquir(?:y|ies)|quot(?:e|ation)|pricing|request for proposal|price request|anfrage|demande de devis|solicitud de cotizaci[oó]n|pedido de cota[cç][aã]o|richiesta di preventivo|zapytanie ofertowe)\b|询盘|询价|报价|견적|استفسار"#
    static let forms = #"(?i)form (?:submission|notification)|(?:new|contact) (?:form|submission)|wpforms|wordpress|website inquiry|表单"#
    static let excluded = #"(?i)newsletter|unsubscribe|automatic reply|auto.reply|out of office|delivery status|undeliverable|password reset|verification code|payment receipt|order confirmation|mailer.daemon|postmaster@|自动回复|退信|验证码"#
    static func contains(_ pattern: String, _ value: String) -> Bool { value.range(of: pattern, options: .regularExpression) != nil }
    static func productPattern(for keywords: [String]) -> String? {
        let escaped = keywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 80 }
            .map(NSRegularExpression.escapedPattern(for:))
        guard !escaped.isEmpty else { return nil }
        return "(?i)(?:" + escaped.joined(separator: "|") + ")"
    }
    static func topic(_ subject: String) -> String {
        subject.replacingOccurrences(of: #"(?i)^(?:\s*(?:re|fw|fwd|aw|ré|sv|wg|答复|回复)\s*[:：])+\s*"#, with: "", options: .regularExpression)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier:"en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static let replyPrefix = #"(?i)^\s*(?:re|aw|ré|sv|wg|答复|回复)\s*[:：]"#
    private static let question = #"(?i)\b(?:question(?:s)? about|interested in|looking for|would like to know|could you (?:send|share|provide|tell)|can you (?:send|share|provide|tell)|request for information)\b|想了解|请问|咨询"#
    private static let buyRequest = #"(?i)\b(?:request(?:ing)? a quote|need a quote|looking for a quote|(?:could|can|would) you (?:please )?(?:quote|price)|(?:could|can|would) you (?:please )?(?:send|share|provide).{0,100}\b(?:a quote|quotation|pricing|a proposal|specifications|technical (?:data|specifications))|please (?:quote|send (?:us |me )?(?:a quote|your quote|pricing|your quotation)))\b|请(?:给.{0,20})?报价|想(?:询价|购买)"#
    private static let promotion = #"(?i)\b(?:we (?:manufacture|supply|sell|offer|specialize in)|our (?:products|services) (?:include|can)|we (?:can|would like to) (?:offer|supply|sell|introduce)|link exchange|guest post|seo services)\b"#
    private static let nonLeadSender = #"(?i)\b(?:no[._-]?reply|mailer[._-]?daemon|postmaster)@"#

    static func excludedMessage(_ message: MailMessage) -> Bool {
        contains(excluded, message.subject + " " + message.sender)
    }

    static func candidate(_ message: MailMessage, knownTopics: Set<String> = [], knownContacts: Set<String> = [],
                          knownThread: Bool = false, knownParents: Set<String> = [],
                          productKeywords: [String] = []) -> Bool {
        let title = message.subject
        let preview = String(message.preview.prefix(650))
        guard !excludedMessage(message) else { return false }
        if contains(forms, title + " " + message.sender) { return true }
        guard !contains(nonLeadSender, (message.fromAddress ?? "") + " " + message.sender) else { return false }
        let parents = AtlasSentReply.ids(message.imapReplyHeader).union(AtlasSentReply.ids(message.imapReferenceHeader))
        if !knownParents.isDisjoint(with: parents) || knownThread || (contains(replyPrefix, title) &&
            !knownContacts.isDisjoint(with: addresses(message.fromAddress ?? message.sender))) { return true }
        let subjectTopic = topic(title)
        if !subjectTopic.isEmpty, knownTopics.contains(subjectTopic) { return true }
        let combined = title + " " + preview
        if contains(leads, title) || contains(buyRequest, combined) { return true }
        guard let products = productPattern(for: productKeywords) else { return false }
        return contains(products, combined) && (contains(leads, preview) || contains(question, combined))
    }

    // IMAP's list endpoint supplies headers, not previews. Inspect only
    // recent externally sent mail delivered to the verified inbox.
    static func needsBodyPreview(_ message: MailMessage, now: Date) -> Bool {
        message.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            now.timeIntervalSince(message.date) >= 0 && now.timeIntervalSince(message.date) <= 86_400 &&
            !excludedMessage(message) &&
            !contains(nonLeadSender, (message.fromAddress ?? "") + " " + message.sender)
    }

    private static func currentBody(_ body: String) -> String {
        body.prefix(4200).split(separator: "\n", omittingEmptySubsequences: false).prefix(while: { raw in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return !line.hasPrefix(">") && !contains(
                #"(?i)^(?:-{2,}\s*(?:original|forwarded)|begin forwarded message|on .+ wrote:|from\s*:\s*[^\n]*@|发件人\s*[:：]|原始邮件)"#, line)
        }).joined(separator: "\n")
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
        let isReply: Bool
        let parentIDs: Set<String>
        let trustedForm: Bool
        let suggestsInquiry: Bool
    }
    static func entry(_ detail: MailDetail, own: Set<String>, sent: Bool, config: AtlasConfiguration) -> Entry? {
        let m = detail.message
        let senders = addresses(detail.from)
        let unquoted = AtlasIntake.unquotedBody(detail.html)
        let ownDomains = Set(own.compactMap(AtlasConfiguration.businessDomain(fromEmail:)))
        let knownSourceNames = config.effectiveSourceNames(extraDomains: ownDomains)
        var draft = AtlasIntake.read(detail, unquoted: unquoted, knownSources: knownSourceNames)
        let parentIDs = AtlasSentReply.ids(detail.rfcInReplyTo).union(AtlasSentReply.ids(detail.rfcReferences))
        let isReply = !parentIDs.isEmpty || contains(replyPrefix, m.subject)
        let knownSource = config.category(submission: draft.submissionURL, mailbox: m.accountID, original: "", extraDomains: ownDomains)
        let senderMatchesWebsite = senders.contains { address in
            guard let domain = address.split(separator: "@").last.map(String.init) else { return false }
            return config.category(submission: "https://" + domain, mailbox: m.accountID, original: "", extraDomains: ownDomains) == knownSource
        }
        let trustedForm = !draft.submissionURL.isEmpty && knownSourceNames.contains(knownSource) &&
            (senderMatchesWebsite || (contains(forms, m.subject + " " + detail.from) && addresses(detail.replyTo) == [draft.inquiry.email.lowercased()]))
        let outgoing = sent || (!trustedForm && !own.isDisjoint(with: senders))
        if outgoing {
            let to = addresses(detail.to).subtracting(own)
            guard !to.isEmpty else { return nil }
            return Entry(draft: draft, message: m, outgoing: true, contacts: to, strong: false, isReply: isReply, parentIDs: parentIDs, trustedForm: false, suggestsInquiry: false)
        }
        guard !draft.conflict, let email = AtlasIntake.safeAddress(draft.inquiry.email)?.lowercased(),
              !own.contains(email), !draft.inquiry.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !contains(excluded, m.subject + " " + detail.from) else { return nil }
        let contents = currentBody(unquoted)
        let directSender = senders == [email]
        let request = contains(leads, m.subject) || contains(buyRequest, contents)
        let combined = m.subject + " " + contents
        let promo = contains(promotion, contents)
        let productMatch = productPattern(for: config.activeProductKeywords).map { contains($0, combined) } ?? false
        let suggests = !promo && (request || (productMatch && contains(question, combined)))
        let parsedForm = contains(forms, m.subject + " " + detail.from) &&
            (!draft.submissionURL.isEmpty || addresses(detail.replyTo) == [email])
        let isFormLead = trustedForm || parsedForm
        let strongDirect = directSender && request
            && !promo
            && (contains(leads, m.subject) || !own.isDisjoint(with: addresses(detail.to + " " + detail.cc)))
        draft.inquiry.source = config.category(submission: draft.submissionURL, mailbox: m.accountID, original: draft.inquiry.source, extraDomains: ownDomains)
        return Entry(draft: draft, message: m, outgoing: false, contacts: [email], strong: isFormLead || strongDirect,
                     isReply: isReply, parentIDs: parentIDs, trustedForm: isFormLead,
                     suggestsInquiry: isFormLead || suggests)
    }

    static func rfcID(_ link: AtlasLink) -> String? {
        if let id = link.rfcMessageID { return id }
        guard link.stableID.hasPrefix("rfc:"), let header = link.stableID.dropFirst(4).firstIndex(of: ":") else { return nil }
        let start = link.stableID.index(after: header)
        guard let end = link.stableID[start...].firstIndex(of: ">") else { return nil }
        let value = String(link.stableID[start...end])
        return AtlasSentReply.ids(value).first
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
            let accountLinks = data.links.filter { $0.account == account }
            let contacts = data.inquiries.filter { entry.contacts.contains($0.email.lowercased()) }
            let prior = accountLinks.filter { $0.date <= m.date }
            let exactIDs = Set(prior.filter { link in
                rfcID(link).map { entry.parentIDs.contains($0) } ?? false
            }.map(\.inquiry))
            let topicIDs = Set(accountLinks.filter { l in
                !targetTopic.isEmpty && abs(l.date.timeIntervalSince(m.date)) <= 180*86400 &&
                (!automatic || !entry.isReply || l.date <= m.date) && topic(l.subject) == targetTopic
            }.map(\.inquiry))
            let activeLinks = Set(accountLinks.filter { abs($0.date.timeIntervalSince(m.date)) <= 180*86400 &&
                (!automatic || !entry.isReply || $0.date <= m.date) }.map(\.inquiry))
            var candidates = contacts.filter { row in
                if !exactIDs.isEmpty { return exactIDs.contains(row.id) }
                return topicIDs.contains(row.id) ||
                    (!targetTopic.isEmpty && activeLinks.contains(row.id) && topic(row.title) == targetTopic)
            }
            // Non-inquiry mail from a known contact still needs reply evidence.
            if automatic && !entry.strong && !entry.isReply { candidates = [] }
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
               let link = entry.draft.link(to: target, source: (entry.outgoing || (automatic && entry.isReply)) ? target.source : entry.draft.inquiry.source) {
                try data.save(target, link: link, existingOnly: true)
                if !entry.outgoing, let index = data.inquiries.firstIndex(where: { $0.id == target.id }) {
                    data.inquiries[index].fillCRMContactBlanks(from: entry.draft.inquiry, companiesOnly: false, signaturesOnly: false)
                }
                if entry.outgoing || m.replied { data.advanceReplied(target.id) }
            } else if candidates.isEmpty && !entry.outgoing && entry.strong &&
                        (!automatic || ((!entry.isReply && exactIDs.isEmpty) || entry.trustedForm)) {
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
