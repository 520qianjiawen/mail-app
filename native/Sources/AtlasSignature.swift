import Foundation

/// Local, deliberately conservative extraction. No field is a sender identity,
/// and the raw signature is used only for the transient review UI.
struct AtlasSignature: Sendable {
    enum Field: String, CaseIterable, Identifiable, Sendable {
        case company = "公司", title = "职位", website = "官网", phone = "电话 / WhatsApp"
        var id: String { rawValue }
    }

    struct Value: Sendable {
        let text: String
        let evidence: String
    }

    let values: [Field: Value]

    func fillBlanks(in inquiry: inout AtlasInquiry) {
        if inquiry.company.isEmpty, let value = values[.company] { inquiry.company = value.text }
        if (inquiry.jobTitle ?? "").isEmpty, let value = values[.title] { inquiry.jobTitle = value.text }
        if inquiry.website.isEmpty, let value = values[.website] { inquiry.website = value.text }
        if (inquiry.phone ?? "").isEmpty, let value = values[.phone] { inquiry.phone = value.text }
    }

    static func value(_ field: Field, in row: AtlasInquiry) -> String {
        switch field {
        case .company: return row.company
        case .title: return row.jobTitle ?? ""
        case .website: return row.website
        case .phone: return row.phone ?? ""
        }
    }

    static func extract(_ text: String) -> Self? {
        let lines = text.prefix(45000).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let current = Array(lines.prefix { !historyMarker($0) })
        guard let anchor = current.indices.reversed().first(where: { closeLine(current[$0]) }) else { return nil }
        let trailing = Array(current.dropFirst(anchor + 1).filter { !$0.isEmpty }.prefix(12))
        guard !trailing.isEmpty else { return nil }
        var found: [Field: Value] = [:]
        func set(_ field: Field, _ value: String, on line: String) {
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if found[field] == nil, (2...180).contains(clean.count), clean.rangeOfCharacter(from: .controlCharacters) == nil {
                found[field] = Value(text: clean, evidence: String(line.prefix(240)))
            }
        }
        for line in trailing {
            if match(line, #"^\s*(?:confidentiality notice|confidential|免责声明|sent from my|enviado desde mi|please consider the environment|unsubscribe)\b"#) != nil { break }
            guard line.count <= 270 else { continue }
            if let company = capture(line, #"^(?:company|organisation|organization|empresa|société|firma|公司(?:名称)?|회사)\s*[:：]\s*(.+)$"#) {
                set(.company, company, on: line)
            }
            if let role = capture(line, #"^(?:job title|title|position|role|cargo|poste|职位|职务|직책)\s*[:：]\s*(.+)$"#) {
                set(.title, role, on: line)
            }
            if let number = extractPhone(from: line) { set(.phone, number, on: line) }

            let pieces = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            for piece in pieces {
                if let number = extractPhone(from: piece) { set(.phone, number, on: line) }
                if let u = match(piece, #"(?:https?://|www\.)[a-z0-9][a-z0-9.\-]+\.[a-z]{2,}(?:/[^\s|<>]*)?"#) {
                    let hostString = u.lowercased().hasPrefix("www.") ? "https://\(u)" : u
                    if let url = URLComponents(string: hostString), let host = url.host, host.contains("."),
                       !host.lowercased().hasSuffix("linkedin.com"), !host.lowercased().hasSuffix("facebook.com"),
                       !host.lowercased().hasSuffix("instagram.com"), url.user == nil, url.password == nil,
                       !piece.contains("@"),
                       let site = URLComponents(string: "\(url.scheme ?? "https")://\(host)")?.url?.absoluteString {
                        set(.website, site, on: line)
                    }
                }
                if piece.count <= 90, !piece.contains("@"), !piece.contains(":"), !piece.contains("。"), !piece.contains("?") {
                    if match(piece, #"(?:\b(?:inc\.?|llc|ltd\.?|limited|corp\.?|corporation|gmbh|ag|s\.?r\.?l\.?|s\.?a\.?|pty(?:\s+ltd)?)|有限公司|股份公司|株式会社|주식회사)[,.\s]*$"#) != nil,
                       piece.split(separator: " ").count > 1 || piece.contains("公司") || piece.contains("株式会社") {
                        set(.company, piece, on: line)
                    } else if match(piece, #"(?:\b(?:manager|director|president|engineer|specialist|coordinator|coordinadora?|supervisor|officer|founder|owner|lead|ceo|cfo|cto|head of|gerente|diretor|directeur|responsable|ingeniero|leiter|comprador[a]?|buyer)\b|经理|总监|董事|工程师|负责人|팀장|대표)"#) != nil,
                              piece.split(separator: " ").count <= 9 {
                        set(.title, piece, on: line)
                    }
                }
            }
        }
        return found.isEmpty ? nil : Self(values: found)
    }

    static func historyMarker(_ line: String) -> Bool {
        line.hasPrefix(">") || match(line, #"^(?:[-_]{2,}\s*(?:original|forwarded|转发|原始)|begin forwarded message\b|on .+ wrote:|le .+ a écrit\s*:|el .+ escribió\s*:|am .+ schrieb .+:|(?:from|de|von|da|van|发件人|寄件者)\s*[:：].*(@|<)|visitor information\b)"#) != nil
    }

    private static let singleClosePattern = #"^(?:--|(?:best(?: regards| wishes)?|kind(?:est)? regards|warm(?:est)? regards|regards|rgds|br|sincerely|cordially|thank you|many thanks|thanks(?: again| (?:&|and) regards)?|cheers|cordialement|saludos(?: cordiales)?|un saludo|atte\.?|atentamente|mit freundlichen grüßen|mit freundlichem gruß|viele grüße|mfg|cumprimentos|saudações|obrigad[oa]|grazie|cordiali saluti|saygılarıml?a?|groeten|met vriendelijke groet|敬上|谨上|此致(?:敬礼)?|顺祝商祺|祝好|谢谢|감사합니다)[,，.。!！:：\s]*)$"#

    private static func closeLine(_ line: String) -> Bool {
        if match(line, singleClosePattern) != nil { return true }
        guard line.contains("/"), line.count <= 80, !line.contains("@"), !line.contains("://") else { return false }
        let parts = line.components(separatedBy: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard parts.count >= 2, parts.count <= 4, parts.allSatisfy({ $0.count <= 32 }) else { return false }
        return parts.contains { match($0, singleClosePattern) != nil }
    }

    private static let phoneLabelWords = #"(?:tel(?:ephone|efone|éfono|efon)?|tél\.?|phone|ph\.?|office(?:\s+phone)?|direct|office|work\s+cell|cell(?:ular)?|cel\.?|mob(?:ile|il)?|handy|port\.?|whats\s*app|wpp|wa|电话|手机|微信|联系电话|연락처)"#
    private static let phoneNumberCore = #"(\+?[0-9(][0-9+().\s-]{6,27}(?:(?:x|ext\.?)\s*[0-9]{1,6})?)"#
    private static let labelledPhonePattern = #"^(?:"# + phoneLabelWords + #"(?:\s*(?:[/&,]|and)\s*"# + phoneLabelWords + #")*\s*[:：.\s-]+\s*|[tmpc]\s*[:：.]\s*)"# + phoneNumberCore + #"\s*$"#
    private static let trailingLabelPhonePattern = #"^"# + phoneNumberCore + #"\s*(?:/|\(|-|·|\s)+\s*(?:whats\s*app|wpp|wa|mobile|cell)\)?\s*$"#
    private static let whatsappLinkPattern = #"(?:wa\.me/|api\.whatsapp\.com/send\?(?:[^&\s]*&)*phone=)(\+?[0-9]{7,15})"#

    static func extractPhone(from input: String) -> String? {
        let line = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.count <= 180 else { return nil }
        if let number = capture(line, labelledPhonePattern) ?? capture(line, trailingLabelPhonePattern) {
            let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
            if (7...19).contains(trimmed.filter(\.isNumber).count) { return trimmed }
        }
        if let wa = capture(line, whatsappLinkPattern) {
            let digits = wa.filter(\.isNumber)
            if (7...15).contains(digits.count) { return wa.hasPrefix("+") ? wa : "+" + digits }
        }
        return nil
    }

    private static func match(_ line: String, _ pattern: String) -> String? {
        line.range(of: pattern, options: .caseInsensitive.union(.regularExpression)).map { String(line[$0]) }
    }

    private static func capture(_ line: String, _ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let result = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(result.range(at: 1), in: line) else { return nil }
        return String(line[range])
    }
}
