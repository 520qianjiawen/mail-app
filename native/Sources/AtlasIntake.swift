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
    var visitorIP: String?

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
        if result.inquiry.name.isEmpty, !result.conflict, !result.inquiry.email.isEmpty,
           !senderLooksAutomated(detail.from), !senderLooksAutomated(message.sender),
           MailAddresses.extract(detail.from).first?.caseInsensitiveCompare(result.inquiry.email) == .orderedSame,
           !message.sender.contains("@"),
           let fallbackName = personName(message.sender) {
            result.inquiry.name = fallbackName
        }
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
        let visitor = visitorAddress(clean)
        let origin = detail.sourceIP?.candidates.first(where: {
            ["x-originating-ip", "x-sender-ip"].contains($0.field.lowercased())
        })?.address
        result.visitorIP = visitor ?? origin
        if result.inquiry.country.isEmpty, !result.conflict, !result.inquiry.email.isEmpty {
            if let address = result.visitorIP, let country = offlineCountry(for: address) {
                result.inquiry.country = country
                result.inquiry.countryIsEstimated = true
            } else if let inferred = inferCountryFromContact(email: result.inquiry.email, website: result.inquiry.website, phone: result.inquiry.phone) {
                result.inquiry.country = inferred
                result.inquiry.countryIsEstimated = true
            }
        }
        return result
    }

    static func parse(_ text: String, subject: String = "", from: String = "", replyTo: String = "") -> Self {
        var proposal = Self()
        var fields: [String: [String]] = [:]
        let labels: [(String, String)] = [
            ("name", #"(?:your |full |contact |first |last |sender )?name|contact person|your full name|nome(?: completo)?|seu nome|nom(?: complet)?|votre nom|nombre(?: completo)?|tu nombre|ihr name|il tuo nome|jméno|imię i nazwisko|nume|ваше имя|имя|adınız|ad soyad|이름|الاسم|اسم|姓名|联系人|客户姓名"#),
            ("company", #"company(?: name|/organization)?|nome da empresa|nom de la société|nombre de la empresa|회사(?:명|/기관)?|اسم الشركة|公司(?:名称|名)?|firma"#),
            ("country", #"country(?:/region| or region| of installation)?|destination country|pa[ií]s(?: de destino)?|pays(?: de destination)?|land|paese|kraj|země|țară|국가|국가/지역|الدولة|البلد|国家(?:或地区|/地区)?|所在国家|目的国"#),
            ("email", #"(?:your |business |work |contact )?e[ -]?mail(?: address)?|adresse e[ -]?mail|courriel|votre e[ -]?mail|e-mail-adresse|indirizzo e[ -]?mail|endereço de e[ -]?mail|correo(?: electrónico)?|이메일|비즈니스 이메일|البريد الإلكتروني|邮箱"#),
            ("subject", #"your subject|inquiry subject|subject|objet|oggetto|assunto|asunto|sujet|betreff|temat|onderwerp|الموضوع|موضوع|제목|件名|询盘主题|主题"#),
            ("body", #"your message|message|tu mensaje|sua mensagem|رسالتك|문의 내용|nachricht|留言|您的留言"#),
            ("source", #"this form (?:was )?submitted at|submitted at|submission (?:url|page)|este formulario se envió en|formulário enviado em|ce formulaire a été envoyé à l'adresse suivante|dieses formular wurde gesendet|questo modulo è stato inviato|هذا النموذج تم تقديمه في|提交页面"#)
        ]
        let rules = labels.compactMap { key, labels in
            (try? NSRegularExpression(pattern: "^(?:\(labels))(?:\\s*[:：]\\s*|\\t+)(.+)$", options: .caseInsensitive)).map { (key,$0) }
        }
        let standalone = labels.compactMap { key, names in
            (try? NSRegularExpression(pattern: "^(?:\(names))\\s*[:：]?$", options: .caseInsensitive)).map { (key,$0) }
        }
        var pendingField: String?
        var fresh: [String] = []
        for input in text.prefix(45_000).split(whereSeparator: \.isNewline) {
            let line = input.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix(">") || line.range(of: #"^(?:-{2,}\s*(?:original|forwarded)|on .+ wrote:|visitor information\b)"#, options: [.regularExpression, .caseInsensitive]) != nil { break }
            fresh.append(line)
            let lineRange = NSRange(line.startIndex..., in: line)
            if let field = standalone.first(where: { $0.1.firstMatch(in: line, range: lineRange) != nil }) {
                pendingField = field.0
                continue
            }
            var inlineField = false
            for (key, rule) in rules {
                if let match = rule.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                   let range = Range(match.range(at: 1), in: line) {
                    let val = String(line[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty { fields[key, default: []].append(val) }
                    inlineField = true
                }
            }
            if !inlineField, let pendingField { fields[pendingField, default: []].append(line) }
            pendingField = nil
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
        if !proposal.conflict, !proposal.inquiry.email.isEmpty {
            if form {
                proposal.inquiry.name = personName(fields["name"]?.first ?? "") ?? formSubjectName(subject) ?? ""
            } else if sender.count == 1, sender[0].caseInsensitiveCompare(proposal.inquiry.email) == .orderedSame,
                      let delimiter = from.firstIndex(of: "<") {
                proposal.inquiry.name = personName(String(from[..<delimiter])) ?? ""
            }
        }
        if let values = fields["country"], let first = values.first, Set(values).count == 1,
           first.count <= 72 && first.range(of: #"^[\p{L}\p{M}][\p{L}\p{M} .,’'()/&-]*$"#, options: .regularExpression) != nil {
            proposal.inquiry.country = first
        }
        proposal.inquiry.company = form ? String((fields["company"]?.first ?? "").prefix(220)) : ""
        let formSubject = fields["subject"]?.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        proposal.inquiry.title = String((form ? (formSubject ?? subject) : subject).prefix(300))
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
        // Only inspect the customer's own message field, never the relay footer.
        // Require an unambiguous form address and a recognized site boundary.
        if form, sources.contains(proposal.inquiry.source), !proposal.conflict, !proposal.inquiry.email.isEmpty,
           proposal.inquiry.company.isEmpty,
           let start = fresh.firstIndex(where: { line in
               line.range(of: #"^(?:your message|message|tu mensaje|sua mensagem|رسالتك|문의 내용|nachricht|留言|您的留言)(?:\s*[:：]\s*|\t+|$)"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
           }),
           let end = fresh.indices.dropFirst(start + 1).first(where: { i in
               let line = fresh[i]
               let range = NSRange(line.startIndex..., in: line)
               return rules.contains { $0.0 == "source" && $0.1.firstMatch(in: line, range: range) != nil }
                   || standalone.contains { $0.0 == "source" && $0.1.firstMatch(in: line, range: range) != nil }
           }) {
            var message = Array(fresh[(start + 1)..<end])
            if let inline = fresh[start].firstIndex(where: { $0 == ":" || $0 == "：" || $0 == "\t" }) {
                message.insert(String(fresh[start][fresh[start].index(after: inline)...]), at: 0)
            }
            if let company = AtlasSignature.extract(message.joined(separator: "\n"))?.values[.company]?.text {
                proposal.inquiry.company = company
            }
        }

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
    private static let offlineCountryDB: MailIPDatabase? = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mail Lite/Native/ip-location/QQWry.Dat")
        return (try? Data(contentsOf: url, options: .mappedIfSafe)).flatMap { try? MailIPDatabase(data: $0) }
    }()
    private static let offlineIPv6CountryDB: MailIPv6CountryDatabase? = {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "ipv6-country", withExtension: "bin"),
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Mail Lite/Native/ip-location/ipv6-country.bin")
        ]
        for url in candidates.compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url, options: .mappedIfSafe),
               let db = MailIPv6CountryDatabase(data: data) {
                return db
            }
        }
        return nil
    }()
    static func visitorAddress(_ text: String) -> String? {
        let allLines = text.components(separatedBy: .newlines)
        let lines: [String] = allLines.count <= 800 ? allLines : Array(allLines.prefix(650)) + Array(allLines.suffix(150))
        var found = Set<String>()
        let ipLabel = #"(?:visitor|user|remote|client|sender)?\s*ip(?:\s*address)?|访客\s*IP(?:地址)?|ip\s*地址|adresse\s+ip|direcci[oó]n\s+ip|endere[cç]o\s+ip|ip-adresse|indirizzo\s+ip|عنوان\s+ip|ip\s*주소|ip-адрес|ip\s+adresi"#
        let inlinePattern = #"(?i)^\s*(?:"# + ipLabel + #")\s*[:：\t]\s*([^\s,;]+)"#
        let standalonePattern = #"(?i)^\s*(?:"# + ipLabel + #")\s*[:：]?\s*$"#
        guard let inlineRe = try? NSRegularExpression(pattern: inlinePattern),
              let standaloneRe = try? NSRegularExpression(pattern: standalonePattern) else { return nil }
        let trimSet = CharacterSet(charactersIn: "[]()<>.,;\"'")
        var expectingIP = false
        for input in lines {
            let line = input.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix(">") || line.range(of: #"(?i)^(?:-{2,}\s*(?:original|forwarded)|on .+ wrote:|begin forwarded message)"#, options: .regularExpression) != nil { break }
            let range = NSRange(line.startIndex..., in: line)
            if expectingIP {
                expectingIP = false
                let token = line.split(whereSeparator: { $0.isWhitespace }).first.map { String($0).trimmingCharacters(in: trimSet) } ?? ""
                if let ip = MailSourceIP.publicAddress(token) {
                    found.insert(ip)
                    continue
                }
            }
            if let m = inlineRe.firstMatch(in: line, range: range),
               let r = Range(m.range(at: 1), in: line) {
                let token = String(line[r]).trimmingCharacters(in: trimSet)
                if let ip = MailSourceIP.publicAddress(token) { found.insert(ip) }
                continue
            }
            if standaloneRe.firstMatch(in: line, range: range) != nil {
                expectingIP = true
            }
        }
        return found.count == 1 ? found.first : nil
    }

    static func offlineCountry(for ip: String) -> String? {
        if ip.contains(":") { return offlineIPv6CountryDB?.country(ip) }
        return offlineCountryDB?.country(ip)
    }

    private static let unambiguousCountryTLDs: [String: String] = [
        "uk": "GB", "de": "DE", "fr": "FR", "it": "IT", "es": "ES", "pt": "PT",
        "nl": "NL", "be": "BE", "ch": "CH", "at": "AT", "se": "SE", "no": "NO",
        "dk": "DK", "fi": "FI", "pl": "PL", "cz": "CZ", "hu": "HU", "ro": "RO",
        "bg": "BG", "gr": "GR", "ie": "IE", "hr": "HR", "sk": "SK", "si": "SI",
        "lt": "LT", "lv": "LV", "ee": "EE", "rs": "RS", "ru": "RU", "ua": "UA",
        "tr": "TR", "il": "IL", "sa": "SA", "ae": "AE", "qa": "QA", "kw": "KW",
        "om": "OM", "bh": "BH", "jo": "JO", "eg": "EG", "za": "ZA", "ng": "NG",
        "ke": "KE", "ma": "MA", "tn": "TN", "dz": "DZ", "gh": "GH", "in": "IN",
        "pk": "PK", "bd": "BD", "lk": "LK", "jp": "JP", "kr": "KR", "tw": "TW",
        "hk": "HK", "sg": "SG", "my": "MY", "th": "TH", "vn": "VN", "id": "ID",
        "ph": "PH", "au": "AU", "nz": "NZ", "ca": "CA", "mx": "MX", "br": "BR",
        "ar": "AR", "cl": "CL", "pe": "PE", "ec": "EC", "uy": "UY", "py": "PY",
        "bo": "BO", "ve": "VE", "cr": "CR", "pa": "PA", "gt": "GT", "do": "DO",
        "cn": "CN"
    ]

    static func countryFromHost(_ host: String) -> String? {
        let cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = cleaned.split(separator: ".").map(String.init)
        guard parts.count >= 2, let tld = parts.last, let code = unambiguousCountryTLDs[tld] else { return nil }
        return Locale(identifier: "zh_CN").localizedString(forRegionCode: code)
    }

    static func countryFromEmailDomain(_ email: String) -> String? {
        guard let safe = safeAddress(email), let domain = safe.split(separator: "@").last.map(String.init) else { return nil }
        return countryFromHost(domain)
    }

    static func countryFromWebsite(_ website: String) -> String? {
        let trimmed = website.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let host = URLComponents(string: withScheme)?.host else { return nil }
        return countryFromHost(host)
    }

    private static let phoneCallingCodes: [(prefix: String, region: String)] = [
        ("971", "AE"), ("966", "SA"), ("974", "QA"), ("965", "KW"), ("968", "OM"), ("973", "BH"),
        ("962", "JO"), ("972", "IL"), ("970", "PS"), ("880", "BD"), ("886", "TW"), ("852", "HK"),
        ("853", "MO"), ("351", "PT"), ("353", "IE"), ("358", "FI"), ("359", "BG"), ("380", "UA"),
        ("381", "RS"), ("385", "HR"), ("386", "SI"), ("420", "CZ"), ("421", "SK"), ("370", "LT"),
        ("371", "LV"), ("372", "EE"), ("212", "MA"), ("213", "DZ"), ("216", "TN"), ("233", "GH"),
        ("234", "NG"), ("254", "KE"), ("593", "EC"), ("595", "PY"), ("598", "UY"), ("591", "BO"),
        ("506", "CR"), ("507", "PA"), ("502", "GT"),
        ("86", "CN"), ("44", "GB"), ("49", "DE"), ("33", "FR"), ("39", "IT"), ("34", "ES"),
        ("31", "NL"), ("32", "BE"), ("41", "CH"), ("43", "AT"), ("46", "SE"), ("47", "NO"),
        ("45", "DK"), ("48", "PL"), ("36", "HU"), ("40", "RO"), ("30", "GR"), ("90", "TR"),
        ("20", "EG"), ("27", "ZA"), ("91", "IN"), ("92", "PK"), ("94", "LK"), ("81", "JP"),
        ("82", "KR"), ("65", "SG"), ("60", "MY"), ("66", "TH"), ("84", "VN"), ("62", "ID"),
        ("63", "PH"), ("61", "AU"), ("64", "NZ"), ("52", "MX"), ("55", "BR"), ("54", "AR"),
        ("56", "CL"), ("51", "PE"), ("57", "CO"), ("58", "VE")
    ]

    static func countryFromPhone(_ phone: String?) -> String? {
        guard let raw = phone?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard raw.hasPrefix("+") || raw.hasPrefix("00") else { return nil }
        let digits = raw.filter(\.isNumber)
        let normalized = raw.hasPrefix("00") ? String(digits.dropFirst(2)) : digits
        guard normalized.count >= 8 else { return nil }
        for entry in phoneCallingCodes where normalized.hasPrefix(entry.prefix) {
            return Locale(identifier: "zh_CN").localizedString(forRegionCode: entry.region)
        }
        return nil
    }

    static func inferCountryFromContact(email: String, website: String, phone: String?) -> String? {
        countryFromEmailDomain(email) ?? countryFromWebsite(website) ?? countryFromPhone(phone)
    }

    static func personName(_ input: String) -> String? {
        let stripped = input.replacingOccurrences(of: #"\s*[\(\[（][^\)\]）]{1,60}[\)\]）]\s*$"#, with: "", options: .regularExpression)
        let value = stripped.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "“”\"'")))
        guard (2...100).contains(value.count),
              value.range(of: #"^[\p{L}\p{M}][\p{L}\p{M} .,’'·-]*$"#, options: .regularExpression) != nil,
              !["customer", "contact", "sales", "support", "website", "enquiry", "inquiry", "admin", "info"].contains(value.lowercased())
        else { return nil }
        return value
    }

    static func isGenericFormTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return trimmed.range(of: #"(?i)^(?:\[[^\[\]]+\]\s*)?(?:new\s+)?(?:form|contact)\s+(?:submission|notification|inquiry)(?:\s*\[[^\[\]]+\])?$"#, options: .regularExpression) != nil
    }

    static func formSubjectName(_ subject: String) -> String? {
        let pattern = #"(?i)^\s*(?:\[([^\[\]]{2,100})\]\s*new form submission|new form submission\s*\[([^\[\]]{2,100})\])\s*$"#
        guard let rule = try? NSRegularExpression(pattern: pattern),
              let match = rule.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) else { return nil }
        for i in 1..<match.numberOfRanges {
            if let r = Range(match.range(at: i), in: subject), let name = personName(String(subject[r])) { return name }
        }
        return nil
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
