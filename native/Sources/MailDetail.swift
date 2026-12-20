import Foundation

struct MailAttachment: Codable, Sendable {
    let id: String, name: String, size: Int, cid: String
    static func parse(_ row:[String:Any]) -> MailAttachment? {
        guard let id = Trust.numericID(row["attachmentId"]) else { return nil }
        let name = (Trust.text(row["attachmentName"],limit:240) as NSString).lastPathComponent
        return .init(id:id,name:name.isEmpty ? "附件" : name,size:max(0,Int(String(describing:row["attachmentSize"] ?? "0")) ?? 0),cid:Trust.text(row["cid"],limit:500))
    }
}
struct MailDetail: Codable, Sendable {
    var message:MailMessage
    let from:String, to:String, cc:String, replyTo:String, html:String
    let attachments:[MailAttachment], inline:[MailAttachment]
    var bcc:String?=nil
    // Optional for backwards-compatible decoding of old body caches/drafts.
    var replyHeadersChecked:Bool?=nil
    var imageSourceRecovery:String?=nil
    var rfcMessageID:String?=nil
    var rfcReferences:String?=nil
    var rfcInReplyTo:String?=nil
    var sourceIP:MailSourceIP?=nil
    var visibleAttachments: [MailAttachment]
    var replyAddress:String {
        let reply = MailAddresses.extract(replyTo)
        return (reply.isEmpty ? MailAddresses.extract(from) : reply).joined(separator:", ")
    }

    enum CodingKeys: String, CodingKey {
        case message, from, to, cc, replyTo, html, attachments, inline, bcc,
             replyHeadersChecked, imageSourceRecovery, rfcMessageID, rfcReferences,
             rfcInReplyTo, sourceIP, visibleAttachments
    }

    init(message: MailMessage, from: String, to: String, cc: String, replyTo: String, html: String,
         attachments: [MailAttachment], inline: [MailAttachment], bcc: String? = nil,
         replyHeadersChecked: Bool? = nil, imageSourceRecovery: String? = nil,
         rfcMessageID: String? = nil, rfcReferences: String? = nil, rfcInReplyTo: String? = nil,
         sourceIP: MailSourceIP? = nil, visibleAttachments: [MailAttachment]? = nil) {
        self.message = message
        self.from = from
        self.to = to
        self.cc = cc
        self.replyTo = replyTo
        self.html = html
        self.attachments = attachments
        self.inline = inline
        self.bcc = bcc
        self.replyHeadersChecked = replyHeadersChecked
        self.imageSourceRecovery = imageSourceRecovery
        self.rfcMessageID = rfcMessageID
        self.rfcReferences = rfcReferences
        self.rfcInReplyTo = rfcInReplyTo
        self.sourceIP = sourceIP
        self.visibleAttachments = visibleAttachments ?? Self.computeVisibleAttachments(attachments: attachments, inline: inline, html: html)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = try container.decode(MailMessage.self, forKey: .message)
        from = try container.decode(String.self, forKey: .from)
        to = try container.decode(String.self, forKey: .to)
        cc = try container.decode(String.self, forKey: .cc)
        replyTo = try container.decode(String.self, forKey: .replyTo)
        html = try container.decode(String.self, forKey: .html)
        attachments = try container.decode([MailAttachment].self, forKey: .attachments)
        inline = try container.decode([MailAttachment].self, forKey: .inline)
        bcc = try container.decodeIfPresent(String.self, forKey: .bcc)
        replyHeadersChecked = try container.decodeIfPresent(Bool.self, forKey: .replyHeadersChecked)
        imageSourceRecovery = try container.decodeIfPresent(String.self, forKey: .imageSourceRecovery)
        rfcMessageID = try container.decodeIfPresent(String.self, forKey: .rfcMessageID)
        rfcReferences = try container.decodeIfPresent(String.self, forKey: .rfcReferences)
        rfcInReplyTo = try container.decodeIfPresent(String.self, forKey: .rfcInReplyTo)
        sourceIP = try container.decodeIfPresent(MailSourceIP.self, forKey: .sourceIP)
        if let stored = try container.decodeIfPresent([MailAttachment].self, forKey: .visibleAttachments) {
            visibleAttachments = stored
        } else {
            visibleAttachments = Self.computeVisibleAttachments(attachments: attachments, inline: inline, html: html)
        }
    }

    /// Returns normal attachments plus any inline attachments that are not
    /// referenced in the HTML body, so orphaned signature/inline images are not lost.
    static func computeVisibleAttachments(attachments: [MailAttachment], inline: [MailAttachment], html: String) -> [MailAttachment] {
        guard !inline.isEmpty else { return attachments }
        var list = attachments
        var referenced = Set<String>()
        if let root = MailHTML.parsed(html)?.rootElement() {
            var pending: [XMLNode] = [root]
            while let node = pending.popLast() {
                if let element = node as? XMLElement {
                    if ["img", "v:imagedata", "imagedata"].contains(element.name?.lowercased() ?? ""),
                       let raw = MailInlineImageReference.imageSource(from: element),
                       let file = MailInlineImageReference.attachment(for: raw, alt: element.attribute(forName: "alt")?.stringValue, inline: inline) {
                        referenced.insert(file.id)
                    }
                    for raw in [element.attribute(forName: "background")?.stringValue,
                                element.attribute(forName: "style").flatMap { MailInlineImageReference.extractURLFromStyle($0.stringValue ?? "") }].compactMap({ $0 }) {
                        if let file = MailInlineImageReference.attachment(for: raw, inline: inline) { referenced.insert(file.id) }
                    }
                }
                pending.append(contentsOf: node.children ?? [])
            }
        }
        let unreferencedInline = inline.filter { !referenced.contains($0.id) }
        for file in unreferencedInline {
            if !list.contains(where: { $0.id == file.id }) {
                list.append(file)
            }
        }
        return list
    }
}
enum MailAddresses {
    private static let addressRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9](?:[A-Z0-9-]*[A-Z0-9])?(?:\\.[A-Z0-9](?:[A-Z0-9-]*[A-Z0-9])?)+",
        options: .caseInsensitive
    )

    static func safeHeaderValue(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 16384 else { return nil }
        let value = raw.replacingOccurrences(of: "\r?\n[ \t]+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    private static func splitAddressList(_ text: String) -> [String]? {
        var items: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if !inQuotes && (ch == "," || ch == ";") {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { items.append(trimmed) }
                current = ""
                continue
            }
            current.append(ch)
        }
        if inQuotes || escaped { return nil }
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { items.append(trimmed) }
        return items
    }

    private static func hasUnquotedAngleBracket(_ prefix: Substring) -> Bool {
        var inQuotes = false
        var escaped = false
        for ch in prefix {
            if escaped { escaped = false; continue }
            if ch == "\\" && inQuotes { escaped = true; continue }
            if ch == "\"" { inQuotes.toggle(); continue }
            if !inQuotes && (ch == "<" || ch == ">") { return true }
        }
        return inQuotes || escaped
    }

    static func validated(_ text: String) -> [String]? {
        guard !text.contains("\n"), !text.contains("\r"),
              let values = splitAddressList(text) else { return nil }
        var result: [String] = []
        for value in values {
            let addresses = extract(value)
            guard addresses.count == 1 else { return nil }
            let address = addresses[0]
            if value != address {
                guard value.last == ">",
                      let start = value.lastIndex(of: "<") else { return nil }
                let bracketed = value[value.index(after: start)..<value.index(before: value.endIndex)]
                    .trimmingCharacters(in: .whitespaces)
                let prefix = value[..<start]
                guard bracketed == address,
                      !prefix.contains("@"),
                      !hasUnquotedAngleBracket(prefix) else { return nil }
            }
            if !result.contains(where: { $0.lowercased() == address.lowercased() }) {
                result.append(address)
            }
        }
        return result
    }

    static func extract(_ text: String) -> [String] {
        guard text.contains("@"), let regex = addressRegex else { return [] }
        var seen = Set<String>()
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let address = String(text[range])
            return seen.insert(address.lowercased()).inserted ? address : nil
        }
    }
    static func headerAddress(_ name:String, in headers:[String:Any]) -> String {
        let values = headers.filter { $0.key.caseInsensitiveCompare(name) == .orderedSame }
            .flatMap { entry -> [String] in
                if let text = entry.value as? String { return [text] }
                return entry.value as? [String] ?? []
            }
        return extract(values.joined(separator:", ")).joined(separator:", ")
    }
    static func reply(_ detail:MailDetail, own:[String], all:Bool = false) -> (to:String,cc:String) {
        let identities = Set(own.flatMap { extract($0) }.map { $0.lowercased() })
        let from = extract(detail.from)
        let externalReply = extract(detail.replyTo).filter { !identities.contains($0.lowercased()) }
        // Form notifications can also be sent From our own mailbox. Their
        // explicit customer Reply-To still takes precedence over sent-mail rules.
        let sentBySelf = externalReply.isEmpty && !from.isEmpty && from.allSatisfy { identities.contains($0.lowercased()) }
        let preferred = !externalReply.isEmpty ? externalReply : (sentBySelf ? extract(detail.to) : extract(detail.replyAddress))
        let to = preferred.filter { !identities.contains($0.lowercased()) }
        let excluded = identities.union(to.map { $0.lowercased() })
        let candidates = sentBySelf ? detail.cc : detail.to + "," + detail.cc
        let cc = all ? extract(candidates).filter { !excluded.contains($0.lowercased()) } : []
        return (to.joined(separator:", "),cc.joined(separator:", "))
    }
    static func replyAll(_ detail:MailDetail, own:String) -> (to:String,cc:String) {
        reply(detail, own:[own], all:true)
    }
}

// The authenticated account WebKit view never receives message HTML. A separate,
// cookie-free, script-disabled view renders this allowlisted fragment only.
enum MailHTML {
    static func sanitizeAnchorsForParser(_ html: String) -> String {
        guard !html.isEmpty else { return html }
        let utf8 = Array(html.utf8)
        let count = utf8.count
        guard count >= 3 else { return html }

        let b_less: UInt8 = 60 // '<'
        let b_slash: UInt8 = 47 // '/'
        let b_greater: UInt8 = 62 // '>'

        // Fast presence check
        var hasA = false
        var hasDivOrP = false
        var hasCenter = false

        var idx = 0
        while idx < count - 2 {
            if utf8[idx] == b_less {
                let c1 = utf8[idx + 1] | 0x20
                if c1 == 97 { // 'a'
                    let c2 = utf8[idx + 2]
                    if c2 == 32 || c2 == 62 || c2 == 47 || c2 == 9 || c2 == 10 || c2 == 13 {
                        hasA = true
                    }
                } else if c1 == 99 && idx + 6 < count { // 'c' -> 'center'
                    if (utf8[idx + 2] | 0x20) == 101 && (utf8[idx + 3] | 0x20) == 110 &&
                       (utf8[idx + 4] | 0x20) == 116 && (utf8[idx + 5] | 0x20) == 101 &&
                       (utf8[idx + 6] | 0x20) == 114 {
                        hasCenter = true
                    }
                } else if (c1 == 100 && (utf8[idx + 2] | 0x20) == 105) || c1 == 112 { // 'di' or 'p'
                    hasDivOrP = true
                }
            }
            if hasCenter && hasA && hasDivOrP { break }
            idx += 1
        }

        if !hasCenter && (!hasA || !hasDivOrP) {
            return html
        }

        var result = [UInt8]()
        result.reserveCapacity(count + 512)

        func isTagDelim(_ b: UInt8) -> Bool {
            b == 32 || b == 62 || b == 47 || b == 9 || b == 10 || b == 13
        }

        func isSelfClosingTag(from start: Int) -> Bool {
            var k = start
            var quote: UInt8 = 0
            while k < count {
                let b = utf8[k]
                if quote != 0 {
                    if b == quote { quote = 0 }
                } else if b == 34 || b == 39 { // '"' or '\''
                    quote = b
                } else if b == b_greater {
                    var slashPos = k - 1
                    while slashPos >= start && (utf8[slashPos] == 32 || utf8[slashPos] == 9 || utf8[slashPos] == 10 || utf8[slashPos] == 13) {
                        slashPos -= 1
                    }
                    guard slashPos >= start && utf8[slashPos] == b_slash else { return false }
                    if slashPos == start { return true }
                    let prev = utf8[slashPos - 1]
                    return prev == 32 || prev == 9 || prev == 10 || prev == 13 || prev == 34 || prev == 39
                }
                k += 1
            }
            return false
        }

        var i = 0
        var anchorDepth = 0

        while i < count {
            if utf8[i] == b_less && i + 1 < count {
                // Preserve HTML comments verbatim without altering anchorDepth
                if i + 3 < count && utf8[i + 1] == 33 && utf8[i + 2] == 45 && utf8[i + 3] == 45 {
                    var k = i + 4
                    while k + 2 < count {
                        if utf8[k] == 45 && utf8[k + 1] == 45 && utf8[k + 2] == b_greater {
                            k += 3
                            break
                        }
                        k += 1
                    }
                    let endIdx = min(count, k)
                    result.append(contentsOf: utf8[i..<endIdx])
                    i = endIdx
                    continue
                }

                let next = utf8[i + 1]
                let c1 = next | 0x20

                // Check <center> / <center ...>
                if c1 == 99 && i + 6 < count &&
                   (utf8[i + 2] | 0x20) == 101 && (utf8[i + 3] | 0x20) == 110 &&
                   (utf8[i + 4] | 0x20) == 116 && (utf8[i + 5] | 0x20) == 101 &&
                   (utf8[i + 6] | 0x20) == 114 {
                    let delim = i + 7 < count ? utf8[i + 7] : 0
                    if delim == 62 { // "<center>"
                        result.append(contentsOf: "<span style=\"display:block;text-align:center\">".utf8)
                        i += 8
                        continue
                    } else if isTagDelim(delim) { // "<center "
                        result.append(contentsOf: "<span style=\"display:block;text-align:center\"".utf8)
                        i += 7
                        continue
                    }
                }

                // Check </center>
                if next == b_slash && i + 7 < count &&
                   (utf8[i + 2] | 0x20) == 99 && (utf8[i + 3] | 0x20) == 101 &&
                   (utf8[i + 4] | 0x20) == 110 && (utf8[i + 5] | 0x20) == 116 &&
                   (utf8[i + 6] | 0x20) == 101 && (utf8[i + 7] | 0x20) == 114 {
                    var k = i + 8
                    while k < count && utf8[k] != b_greater { k += 1 }
                    if k < count {
                        result.append(contentsOf: "</span>".utf8)
                        i = k + 1
                        continue
                    }
                }

                // Check <a ...
                if c1 == 97 && i + 2 < count && isTagDelim(utf8[i + 2]) {
                    if !isSelfClosingTag(from: i + 2) {
                        anchorDepth += 1
                    }
                    result.append(utf8[i])
                    i += 1
                    continue
                }

                // Check </a ...
                if next == b_slash && i + 2 < count && (utf8[i + 2] | 0x20) == 97 {
                    let delim = i + 3 < count ? utf8[i + 3] : 0
                    if delim == 62 || isTagDelim(delim) {
                        anchorDepth = max(0, anchorDepth - 1)
                        result.append(utf8[i])
                        i += 1
                        continue
                    }
                }

                if anchorDepth > 0 {
                    func tagHasStyle(from start: Int) -> Bool {
                        var k = start
                        while k < count && utf8[k] != b_greater { k += 1 }
                        guard k > start else { return false }
                        let slice = String(decoding: utf8[start..<k], as: UTF8.self)
                        return slice.range(of: #"(?:^|\s)style\s*="#, options: [.regularExpression, .caseInsensitive]) != nil
                    }
                    // Inside anchor: check <div ...
                    if c1 == 100 && i + 3 < count && (utf8[i + 2] | 0x20) == 105 && (utf8[i + 3] | 0x20) == 118 {
                        let delim = i + 4 < count ? utf8[i + 4] : 0
                        if delim == 62 || isTagDelim(delim) {
                            let prefix = tagHasStyle(from: i + 4) ? "<span" : "<span style=\"display:block\""
                            result.append(contentsOf: prefix.utf8)
                            i += 4 // skips "<div"
                            continue
                        }
                    }

                    // Inside anchor: check </div ...
                    if next == b_slash && i + 4 < count &&
                       (utf8[i + 2] | 0x20) == 100 && (utf8[i + 3] | 0x20) == 105 && (utf8[i + 4] | 0x20) == 118 {
                        var k = i + 5
                        while k < count && utf8[k] != b_greater { k += 1 }
                        if k < count {
                            result.append(contentsOf: "</span>".utf8)
                            i = k + 1
                            continue
                        }
                    }

                    // Inside anchor: check <p ...
                    if c1 == 112 {
                        let delim = i + 2 < count ? utf8[i + 2] : 0
                        if delim == 62 || isTagDelim(delim) {
                            let prefix = tagHasStyle(from: i + 2) ? "<span" : "<span style=\"display:block;margin:1em 0\""
                            result.append(contentsOf: prefix.utf8)
                            i += 2 // skips "<p"
                            continue
                        }
                    }

                    // Inside anchor: check </p ...
                    if next == b_slash && i + 2 < count && (utf8[i + 2] | 0x20) == 112 {
                        var k = i + 3
                        while k < count && utf8[k] != b_greater { k += 1 }
                        if k < count {
                            result.append(contentsOf: "</span>".utf8)
                            i = k + 1
                            continue
                        }
                    }
                }
            }

            result.append(utf8[i])
            i += 1
        }

        return String(decoding: result, as: UTF8.self)
    }

    static func parsed(_ html:String)->XMLDocument? {
        let sanitized = sanitizeAnchorsForParser(html)
        var unicode = sanitized
        if unicode.contains("<?xml") || unicode.range(of: "<meta", options: .caseInsensitive) != nil {
            unicode = unicode.replacingOccurrences(of:"<\\?xml[^>]*\\?>|<meta\\b[^>]*(?:charset\\s*=|http-equiv\\s*=)[^>]*>",with:"",options:[.regularExpression,.caseInsensitive])
        }
        if unicode.range(of: "imagedata", options: .caseInsensitive) != nil {
            unicode = unicode
                .replacingOccurrences(of:"<v:imagedata",with:"<img data-vml=\"true\"",options:.caseInsensitive)
                .replacingOccurrences(of:"<imagedata",with:"<img data-vml=\"true\"",options:.caseInsensitive)
        }
        return try? XMLDocument(data:Data(("<meta http-equiv=\"Content-Type\" content=\"text/html; charset=UTF-8\">"+unicode).utf8),options:[.documentTidyHTML,.nodeLoadExternalEntitiesNever])
    }
    private static func safeCSSBackgroundURL(_ raw: String) -> String? {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil else { return nil }
        let value = url.absoluteString
        guard value.count <= 2048,
              value.rangeOfCharacter(from: CharacterSet(charactersIn: "'\"()\\;<>").union(.whitespacesAndNewlines).union(.controlCharacters)) == nil else {
            return nil
        }
        return value
    }
    static func escape(_ text:String) -> String { text.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;").replacingOccurrences(of:"\"",with:"&quot;").replacingOccurrences(of:"'",with:"&#39;") }
    private static let allowedCSSProperties: Set<String> = [
        "color","background-color","background-image","background",
        "font","font-size","font-family","font-weight","font-style","font-variant",
        "text-decoration","text-align","line-height","letter-spacing","white-space",
        "margin","margin-left","margin-right","margin-top","margin-bottom",
        "padding","padding-left","padding-right","padding-top","padding-bottom",
        "border","border-color","border-width","border-style","border-collapse","border-radius",
        "border-top","border-right","border-bottom","border-left",
        "border-top-color","border-right-color","border-bottom-color","border-left-color",
        "border-top-width","border-right-width","border-bottom-width","border-left-width",
        "border-top-style","border-right-style","border-bottom-style","border-left-style",
        "vertical-align","width","max-width","min-width","height","min-height","max-height",
        "display","overflow","overflow-x","overflow-y","visibility","opacity","box-sizing",
        "list-style","list-style-type","table-layout"
    ]

    private static func pixelLength(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "!important", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("px"), let n = Double(trimmed.dropLast(2).trimmingCharacters(in: .whitespaces)) {
            return n
        }
        return Double(trimmed)
    }

    private static func isSafeHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil
    }

    private static func isTrackingBeaconDimension(_ value: String?) -> Bool {
        guard var trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("px") { trimmed.removeLast(2) }
        trimmed = trimmed.trimmingCharacters(in: .whitespaces)
        return trimmed == "0" || trimmed == "1"
    }

    private static func isTrackingBeacon(_ element: XMLElement) -> Bool {
        let w = element.attributes?.first(where: { $0.name?.lowercased() == "width" })?.stringValue
        let h = element.attributes?.first(where: { $0.name?.lowercased() == "height" })?.stringValue
        return isTrackingBeaconDimension(w) && isTrackingBeaconDimension(h)
    }

    private static func splitCSSDeclarations(_ style: String) -> [Substring] {
        var results: [Substring] = []
        var start = style.startIndex
        var idx = start
        var parenDepth = 0
        var quote: Character?
        while idx < style.endIndex {
            let ch = style[idx]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "(" {
                parenDepth += 1
            } else if ch == ")" {
                parenDepth = max(0, parenDepth - 1)
            } else if ch == ";" && parenDepth == 0 {
                let slice = style[start..<idx]
                if !slice.isEmpty { results.append(slice) }
                start = style.index(after: idx)
            }
            idx = style.index(after: idx)
        }
        if start < style.endIndex {
            results.append(style[start..<style.endIndex])
        }
        return results
    }

    private static func stripImportant(_ raw: String) -> (value: String, important: String) {
        if let range = raw.range(of: "\\s*!\\s*important\\s*$", options: [.regularExpression, .caseInsensitive]) {
            let clean = raw[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return (clean, " !important")
        }
        return (raw.trimmingCharacters(in: .whitespacesAndNewlines), "")
    }

    /// Detects whether the HTML contains external HTTPS images (including CSS background
    /// images) that can actually be loaded when the user allows remote images.
    static func containsRemoteImages(_ html: String, inline: [MailAttachment] = []) -> Bool {
        if let rootElement = parsed(html)?.rootElement() {
            var pending: [XMLNode] = [rootElement]
            while let node = pending.popLast() {
                if let element = node as? XMLElement {
                    let tag = (element.name ?? "").lowercased()
                    if ["img", "v:imagedata", "imagedata"].contains(tag) {
                        let alt = element.attributes?.first(where: { $0.name?.lowercased() == "alt" })?.stringValue
                        let raw = MailInlineImageReference.imageSource(from: element) ?? ""
                        if MailInlineImageReference.attachment(for: raw, alt: alt, inline: inline) == nil,
                           !isTrackingBeacon(element),
                           !MailInlineImageReference.isProviderDisplayURL(raw),
                           let url = URL(string: raw), isSafeHTTPS(url) {
                            return true
                        }
                    }
                    if ["td", "th", "table", "body"].contains(tag),
                       let bg = element.attribute(forName: "background")?.stringValue,
                       MailInlineImageReference.attachment(for: bg, inline: inline) == nil,
                       let url = URL(string: bg), isSafeHTTPS(url) {
                        return true
                    }
                    if let style = element.attribute(forName: "style")?.stringValue {
                        for item in splitCSSDeclarations(style) {
                            let pieces = item.split(separator: ":", maxSplits: 1)
                            guard pieces.count == 2 else { continue }
                            let prop = pieces[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            guard prop == "background" || prop == "background-image" else { continue }
                            let rawVal = String(pieces[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                            if let urlStr = MailInlineImageReference.extractURLFromStyle(rawVal),
                               MailInlineImageReference.attachment(for: urlStr, inline: inline) == nil,
                               safeCSSBackgroundURL(urlStr) != nil {
                                return true
                            }
                        }
                    }
                }
                pending.append(contentsOf: node.children ?? [])
            }
            if html.range(of: "<style\\b[^>]*>[\\s\\S]*?background(?:-image)?\\s*:[^;{}]*url\\s*\\(\\s*['\"]?https://", options: [.regularExpression, .caseInsensitive]) != nil {
                return true
            }
            return false
        }
        return html.range(
            of: "(?:(?:src|background)\\s*=\\s*['\"]?https://|background(?:-image)?\\s*:[^;>]*url\\s*\\(\\s*['\"]?https://)",
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func sanitizeDeclarations(
        _ value: String,
        tag: String? = nil,
        inline: [MailAttachment] = [],
        images: Bool = false,
        dark: Bool = false
    ) -> String {
        splitCSSDeclarations(value).compactMap { item -> String? in
            let pieces = item.split(separator: ":", maxSplits: 1)
            guard pieces.count == 2 else { return nil }
            let property = pieces[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rawWithImportant = pieces[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let (raw, importantSuffix) = stripImportant(rawWithImportant)
            guard !raw.isEmpty else { return nil }
            if property == "background-image" {
                if raw.lowercased().contains("gradient(") && SignatureHTML.safeCSSValue(raw) {
                    return "background-image:" + raw + importantSuffix
                }
                if let urlStr = MailInlineImageReference.extractURLFromStyle(raw),
                   let file = MailInlineImageReference.attachment(for: urlStr, inline: inline) {
                    return "background-image:url(mail-inline://message/\(file.id))" + importantSuffix
                } else if images, let urlStr = MailInlineImageReference.extractURLFromStyle(raw),
                          let safeURL = safeCSSBackgroundURL(urlStr) {
                    return "background-image:url('\(safeURL)')" + importantSuffix
                }
                return nil
            }
            if property == "background" {
                if raw.lowercased().contains("gradient(") && SignatureHTML.safeCSSValue(raw) {
                    return "background:" + raw + importantSuffix
                }
                if raw.range(of: "url\\s*\\(", options: [.regularExpression, .caseInsensitive]) != nil {
                    if let urlStr = MailInlineImageReference.extractURLFromStyle(raw),
                       let file = MailInlineImageReference.attachment(for: urlStr, inline: inline) {
                        return "background-image:url(mail-inline://message/\(file.id))" + importantSuffix
                    } else if images, let urlStr = MailInlineImageReference.extractURLFromStyle(raw),
                              let safeURL = safeCSSBackgroundURL(urlStr) {
                        return "background-image:url('\(safeURL)')" + importantSuffix
                    }
                    return nil
                }
                guard raw.range(of: "url|expression|@|\\\\|[<>]", options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
                guard dark else { return "background-color:" + raw + importantSuffix }
                return "background-color:" + (mapDarkBackground(raw) ?? raw) + importantSuffix
            }
            guard allowedCSSProperties.contains(property),
                  raw.range(of: "url|expression|@|\\\\|[<>]", options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
            if property == "font", !SignatureHTML.safeCSSValue(raw) { return nil }
            if property == "min-width", let px = pixelLength(raw), px > 280 {
                return "min-width:0"
            }
            if property == "width", let px = pixelLength(raw), px > 320,
               tag == nil || ["table", "td", "th", "div", "p", "center"].contains(tag!) {
                return "width:100%;max-width:\(Int(px.rounded()))px"
            }
            guard dark else { return property + ":" + raw + importantSuffix }
            switch property {
            case "color":
                return "color:" + (mapDarkForeground(raw) ?? raw) + importantSuffix
            case "background-color":
                return "background-color:" + (mapDarkBackground(raw) ?? raw) + importantSuffix
            case "border-color", "border-top-color", "border-right-color", "border-bottom-color", "border-left-color":
                return property + ":" + (mapDarkBorder(raw) ?? raw) + importantSuffix
            case "border", "border-top", "border-right", "border-bottom", "border-left":
                return property + ":" + mapDarkShorthand(raw) + importantSuffix
            default:
                return property + ":" + raw + importantSuffix
            }
        }.joined(separator: ";")
    }

    private static func extractSanitizedStyles(from html: String, inline: [MailAttachment], images: Bool, dark: Bool) -> String {
        guard let styleRegex = try? NSRegularExpression(pattern: #"<style\b[^>]*>([\s\S]*?)</style>"#, options: [.caseInsensitive]) else {
            return ""
        }
        let nsHTML = html as NSString
        let matches = styleRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        guard !matches.isEmpty else { return "" }

        var output: [String] = []
        let selectorAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.#, >+~:*[]=\"'")

        for match in matches {
            let rawCSS = nsHTML.substring(with: match.range(at: 1))
            var css = rawCSS.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
            css = css.replacingOccurrences(of: #"@(?:import|charset|namespace)\b[^;]*;"#, with: "", options: [.regularExpression, .caseInsensitive])

            var index = css.startIndex
            while index < css.endIndex {
                while index < css.endIndex && css[index].isWhitespace { index = css.index(after: index) }
                guard index < css.endIndex else { break }

                if css[index] == "@" {
                    var depth = 0
                    var enteredBlock = false
                    while index < css.endIndex {
                        let ch = css[index]
                        index = css.index(after: index)
                        if ch == "{" { depth += 1; enteredBlock = true }
                        else if ch == "}" {
                            depth -= 1
                            if enteredBlock && depth <= 0 { break }
                        } else if ch == ";" && !enteredBlock {
                            break
                        }
                    }
                    continue
                }

                guard let openBrace = css[index...].firstIndex(of: "{") else { break }
                let rawSelector = String(css[index..<openBrace]).trimmingCharacters(in: .whitespacesAndNewlines)
                var cursor = css.index(after: openBrace)
                var depth = 1
                while cursor < css.endIndex && depth > 0 {
                    if css[cursor] == "{" { depth += 1 }
                    else if css[cursor] == "}" { depth -= 1 }
                    if depth > 0 { cursor = css.index(after: cursor) }
                }
                guard depth == 0 else { break }
                let rawBody = String(css[css.index(after: openBrace)..<cursor])
                index = css.index(after: cursor)

                guard !rawSelector.isEmpty, rawSelector.count <= 300,
                      rawSelector.unicodeScalars.allSatisfy({ selectorAllowed.contains($0) }) else { continue }

                let sanitizedBody = sanitizeDeclarations(rawBody, tag: nil, inline: inline, images: images, dark: dark)
                guard !sanitizedBody.isEmpty else { continue }

                let scopedSelectors = rawSelector.split(separator: ",").compactMap { part -> String? in
                    let sel = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sel.isEmpty else { return nil }
                    let lower = sel.lowercased()
                    if lower == "html" || lower == "body" || lower == ":root" {
                        return "#mail-lite-content"
                    }
                    if lower.hasPrefix("body ") || lower.hasPrefix("html ") {
                        let rest = sel.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        return rest.isEmpty ? "#mail-lite-content" : "#mail-lite-content \(rest)"
                    }
                    return "#mail-lite-content \(sel)"
                }
                guard !scopedSelectors.isEmpty else { continue }
                output.append("\(scopedSelectors.joined(separator: ",")){\(sanitizedBody)}")
            }
        }
        return output.joined()
    }

    static func document(_ html:String, inline:[MailAttachment] = [], images:Bool = false, dark:Bool = false, paper:Bool = false, sessionImages:[String:String] = [:]) -> String {
        let fragment:String
        if let document = parsed(html), let root = document.rootElement() {
            fragment = clean(root,inline:inline,images:images,dark:dark,sessionImages:sessionImages)
        } else { fragment = "<pre>\(escape(html.replacingOccurrences(of:"<[^>]*>",with:"",options:.regularExpression)))</pre>" }
        let authorCSS = extractSanitizedStyles(from: html, inline: inline, images: images, dark: dark)
        let imageSources = images ? "data: mail-inline: https:" : "data: mail-inline:"
        let quoteLineColor = dark && !paper ? "#44474f" : "#dfe1e6"
        let palette = paper
            ? ":root{color-scheme:light}body{color:#1c1d21;background:#ffffff}blockquote{border-left:2px solid #dfe1e6;color:#5f6368}a{color:#3556d8}"
            : dark
            ? ":root{color-scheme:dark}body{color:#e6e7ea;background:transparent}blockquote{border-left:2px solid #5a5d66;color:#a9adb7}a{color:#7aa2ff}"
            : ":root{color-scheme:light}body{color:#1c1d21;background:transparent}blockquote{border-left:2px solid #dfe1e6;color:#5f6368}a{color:#3556d8}"
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'; img-src \(imageSources); style-src 'unsafe-inline'"><meta name="viewport" content="width=device-width, initial-scale=1"><style>\(palette)*,*::before,*::after{box-sizing:border-box}html,body{overflow:hidden !important;overflow-x:hidden !important;overflow-y:hidden !important;height:auto !important;min-height:0 !important;margin:0;padding:0;font:15px -apple-system,BlinkMacSystemFont,sans-serif;line-height:1.45;overflow-wrap:anywhere}#mail-lite-content{display:flow-root;box-sizing:border-box;width:100%;height:auto;min-height:0;margin:0;padding:2px 0 8px}::-webkit-scrollbar{display:none !important;width:0px !important;height:0px !important;background:transparent !important}img{max-width:100% !important;border-radius:4px;display:inline-block;vertical-align:middle}img[width]{height:auto}table{font:inherit;table-layout:auto;word-wrap:break-word;overflow-wrap:anywhere;border-collapse:collapse}td,th{word-break:break-word;overflow-wrap:anywhere;vertical-align:top}div,p{word-wrap:break-word;overflow-wrap:anywhere}p{margin:0 0 0.45em}a{overflow-wrap:break-all;word-break:break-word;text-underline-offset:2px}pre{white-space:pre-wrap;word-break:break-word;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:13px;background:rgba(128,128,128,0.08);padding:8px 12px;border-radius:6px}code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:13px;background:rgba(128,128,128,0.08);padding:1px 4px;border-radius:3px}blockquote{margin:8px 0;padding:4px 0 4px 12px;border-radius:0}\(authorCSS)#mail-lite-content table,#mail-lite-content tbody,#mail-lite-content tr,#mail-lite-content td,#mail-lite-content th,#mail-lite-content div,#mail-lite-content p{max-width:100% !important;min-width:0 !important}[data-mail-quote-separator="true"]{border-top:1px solid \(quoteLineColor) !important;margin-top:20px !important;padding-top:16px !important}</style></head><body><div id="mail-lite-content">\(fragment)</div></body></html>
        """
    }
    static func clean(_ node:XMLNode, inline:[MailAttachment], images:Bool, dark:Bool = false, sessionImages:[String:String] = [:]) -> String {
        if node.kind == .text { return escape(node.stringValue ?? "") }
        guard let element = node as? XMLElement else { return "" }
        let tag = (element.name ?? "").lowercased()
        if ["script","style","iframe","frame","frameset","object","embed","form","input","textarea","button","select","link","meta","base","svg","math","head"].contains(tag) { return "" }
        let children = (element.children ?? []).map{clean($0,inline:inline,images:images,dark:dark,sessionImages:sessionImages)}.joined()
        let allowed:Set<String> = ["div","span","p","br","hr","b","strong","i","em","u","s","del","blockquote","pre","code","ul","ol","li","table","tbody","thead","tfoot","tr","td","th","h1","h2","h3","h4","h5","h6","a","img","font","center","sub","sup","v:imagedata","imagedata"]
        guard allowed.contains(tag) else { return children }
        var attributes = MailQuoteSeparator.shouldDecorate(element) ? " data-mail-quote-separator=\"true\"" : ""
        var extraStyleDeclarations: [String] = []
        var existingStyleDeclarations = ""
        let safeIdentChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_- ")

        for attribute in element.attributes ?? [] {
            let name = (attribute.name ?? "").lowercased(), value = attribute.stringValue ?? ""
            if name == "class", value.count <= 300 {
                let cleaned = String(value.unicodeScalars.filter { safeIdentChars.contains($0) }).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { attributes += " class=\"\(escape(cleaned))\"" }
            } else if name == "id", value.count <= 120 {
                let cleaned = String(value.unicodeScalars.filter { safeIdentChars.contains($0) && $0 != " " }).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty && cleaned.lowercased() != "mail-lite-content" {
                    attributes += " id=\"\(escape(cleaned))\""
                }
            } else if name == "width", ["table", "td", "th", "div", "center"].contains(tag),
                      let px = pixelLength(value), px > 320 {
                extraStyleDeclarations.append("width:100%;max-width:\(Int(px.rounded()))px")
            } else if ["title","alt","colspan","rowspan","width","height","align","valign"].contains(name), value.count <= 500 {
                attributes += " \(name)=\"\(escape(value))\""
            } else if name == "bgcolor", value.count <= 500 {
                let mapped = dark ? (mapDarkBackground(value) ?? value) : value
                attributes += " bgcolor=\"\(escape(mapped))\""
            } else if tag == "table", ["cellpadding", "cellspacing", "border"].contains(name),
                      let amount = Int(value), (0...100).contains(amount) {
                attributes += " \(name)=\"\(amount)\""
            } else if ["td","th","table","body"].contains(tag), name == "background" {
                if let file = MailInlineImageReference.attachment(for: value, inline: inline) {
                    attributes += " background=\"mail-inline://message/\(file.id)\""
                } else if images, let url = URL(string: value), isSafeHTTPS(url) {
                    attributes += " background=\"\(escape(url.absoluteString))\""
                }
            } else if name == "style" {
                let decls = sanitizeDeclarations(value, tag: tag, inline: inline, images: images, dark: dark)
                if !decls.isEmpty {
                    existingStyleDeclarations = existingStyleDeclarations.isEmpty ? decls : "\(existingStyleDeclarations);\(decls)"
                }
            } else if tag == "a", name == "href",
                      let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
                      Trust.outside(url) {
                attributes += " href=\"\(escape(url.absoluteString))\" rel=\"noreferrer noopener\""
            }
        }
        let combinedStyle = (extraStyleDeclarations + (existingStyleDeclarations.isEmpty ? [] : [existingStyleDeclarations])).joined(separator: ";")
        if !combinedStyle.isEmpty {
            attributes += " style=\"\(escape(combinedStyle))\""
        }
        if ["img", "v:imagedata", "imagedata"].contains(tag) {
            let alt = element.attributes?.first(where: { $0.name?.lowercased() == "alt" })?.stringValue
            let raw = MailInlineImageReference.imageSource(from: element) ?? ""
            let isBeacon = isTrackingBeacon(element)
            var source:String?
            if let file = MailInlineImageReference.attachment(for: raw, alt: alt, inline: inline) { source = "mail-inline://message/\(file.id)" }
            else if raw.range(of:"^data:image/(png|jpeg|gif|webp);base64,[A-Za-z0-9+/=\\s]+$",options:[.regularExpression,.caseInsensitive]) != nil { source = raw }
            else if let cached = sessionImages[raw] { source = "data:\(MailRasterImage.mimeType(for: Data(base64Encoded:cached) ?? Data()) ?? "image/png");base64,\(cached)" }
            else if images, !isBeacon, !MailInlineImageReference.isProviderDisplayURL(raw), let url = URL(string:raw), isSafeHTTPS(url) { source = url.absoluteString }
            if let source { attributes += " src=\"\(escape(source))\"" }
        }
        if ["br","hr","img"].contains(tag) { return "<\(tag)\(attributes)>" }
        if ["v:imagedata","imagedata"].contains(tag) { return "<img\(attributes)>" }
        if tag == "a", children.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "" }
        return "<\(tag)\(attributes)>\(children)</\(tag)>"
    }
    // MARK: - Dark mode colour mapping

    private static func parseChannelValue(_ token: String) -> Double? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("%"), let pct = Double(trimmed.dropLast()) {
            return min(1, max(0, pct / 100.0))
        }
        guard let num = Double(trimmed) else { return nil }
        return min(1, max(0, num / 255.0))
    }

    private static func parseAlphaValue(_ token: String) -> Double? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("%"), let pct = Double(trimmed.dropLast()) {
            return min(1, max(0, pct / 100.0))
        }
        guard let num = Double(trimmed) else { return nil }
        return min(1, max(0, num))
    }

    static func components(_ raw: String) -> (Double, Double, Double)? {
        let (stripped, _) = stripImportant(raw)
        let value = stripped.lowercased()
        if ["transparent", "inherit", "initial", "unset", "currentcolor", "none"].contains(value) {
            return nil
        }
        if value.hasPrefix("#") {
            let hex = String(value.dropFirst())
            if hex.count == 3 || hex.count == 4 {
                let chars = Array(hex)
                if hex.count == 4,
                   let a = UInt8(String([chars[3], chars[3]]), radix: 16),
                   Double(a) / 255.0 < 0.15 {
                    return nil
                }
                if let r = UInt8(String([chars[0], chars[0]]), radix: 16),
                   let g = UInt8(String([chars[1], chars[1]]), radix: 16),
                   let b = UInt8(String([chars[2], chars[2]]), radix: 16) {
                    return (Double(r) / 255.0, Double(g) / 255.0, Double(b) / 255.0)
                }
            }
            if hex.count == 6 || hex.count == 8 {
                if hex.count == 8,
                   let a = UInt8(hex.suffix(2), radix: 16),
                   Double(a) / 255.0 < 0.15 {
                    return nil
                }
                if let number = UInt32(hex.prefix(6), radix: 16) {
                    return (
                        Double((number >> 16) & 0xff) / 255.0,
                        Double((number >> 8) & 0xff) / 255.0,
                        Double(number & 0xff) / 255.0
                    )
                }
            }
            return nil
        }
        if value.hasPrefix("rgb(") || value.hasPrefix("rgba(") {
            guard let open = value.firstIndex(of: "("),
                  let close = value.lastIndex(of: ")"),
                  open < close else { return nil }
            let inside = value[value.index(after: open)..<close]
            let slashParts = inside.split(separator: "/", maxSplits: 1)
            let channelSource = String(slashParts[0])
            let tokens = channelSource
                .split(whereSeparator: { $0 == "," || $0.isWhitespace })
                .map(String.init)
            guard tokens.count >= 3,
                  let r = parseChannelValue(tokens[0]),
                  let g = parseChannelValue(tokens[1]),
                  let b = parseChannelValue(tokens[2]) else { return nil }
            if slashParts.count == 2 {
                if let a = parseAlphaValue(String(slashParts[1])), a < 0.15 { return nil }
            } else if tokens.count >= 4 {
                if let a = parseAlphaValue(tokens[3]), a < 0.15 { return nil }
            }
            return (r, g, b)
        }
        let named: [String: (Double, Double, Double)] = [
            "white": (1, 1, 1), "black": (0, 0, 0), "red": (1, 0, 0), "green": (0, 0.5, 0),
            "blue": (0, 0, 1), "gray": (0.5, 0.5, 0.5), "grey": (0.5, 0.5, 0.5),
            "silver": (0.75, 0.75, 0.75), "yellow": (1, 1, 0), "orange": (1, 0.65, 0)
        ]
        return named[value]
    }

    static func luminance(_ color: (Double, Double, Double)) -> Double {
        0.2126 * color.0 + 0.7152 * color.1 + 0.0722 * color.2
    }

    static func hex(_ color: (Double, Double, Double)) -> String {
        let r = Int((min(1, max(0, color.0)) * 255).rounded())
        let g = Int((min(1, max(0, color.1)) * 255).rounded())
        let b = Int((min(1, max(0, color.2)) * 255).rounded())
        return String(format: "#%02x%02x%02x", r, g, b)
    }

    /// Use neutral dark surfaces for neutral light email templates. White maps
    /// to the dark page; pale grey maps to a slightly raised field surface.
    /// Keep authored dark surfaces and the hue of coloured light surfaces.
    static func mapDarkBackground(_ raw: String) -> String? {
        guard let color = components(raw), luminance(color) > 0.45 else { return nil }
        let lightness = luminance(color)
        let surface = min(0.19, 0.14 + (1 - lightness) * 0.65)
        let chroma = max(color.0, color.1, color.2) - min(color.0, color.1, color.2)
        if chroma < 0.04 { return hex((surface, surface, surface)) }
        return hex((surface + (color.0 - lightness) * 0.16,
                    surface + (color.1 - lightness) * 0.16,
                    surface + (color.2 - lightness) * 0.16))
    }

    /// Dark text authored for a white page becomes light text; already-light
    /// text (buttons, badges) is preserved.
    static func mapDarkForeground(_ raw: String) -> String? {
        guard let color = components(raw), luminance(color) < 0.55 else { return nil }
        return hex((0.80 + color.0 * 0.20, 0.80 + color.1 * 0.20, 0.80 + color.2 * 0.20))
    }

    static func mapDarkShorthand(_ raw: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "#[0-9a-fA-F]{3,8}|rgba?\\([^)]*\\)", options: .caseInsensitive) else { return raw }
        var result = raw
        for match in regex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let token = String(result[range])
            if let mapped = mapDarkBorder(token) { result.replaceSubrange(range, with: mapped) }
        }
        return result
    }

    static func mapDarkBorder(_ raw: String) -> String? {
        guard let color = components(raw), luminance(color) > 0.45 else { return nil }
        return "#3a3b41"
    }

    static func unescape(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    static func plainText(_ html:String) -> String {
        // Image bytes carry no text; parsing them dominates the cost on quoted replies.
        let html = MailDataImageTokens.extract(html).html
        let fragment = parsed(html)?.rootElement().map { clean($0, inline: [], images: false) } ?? escape(html)
        let formatted = fragment
            .replacingOccurrences(of: "</t[dh][^>]*>", with: "\t", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(
                of: "<(br|hr|/p|/div|/tr|/li|/ul|/ol|/h[1-6]|/blockquote|/pre|/table)[^>]*>",
                with: "\n",
                options: [.regularExpression, .caseInsensitive]
            )
            .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        return unescape(formatted)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\t+\n", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "[ \t]+\n", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips editor signature (data-ml-signature) and quote history (data-ml-quote) elements,
    /// returning only the user-authored plain text (trimmed).
    static func authoredPlainText(from html: String) -> String {
        let html = MailDataImageTokens.extract(html).html
        if let doc = try? XMLDocument(data: Data(("<root>" + html + "</root>").utf8),
                                      options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
           let root = doc.rootElement() {
            func removeMarkedNodes(_ node: XMLNode) {
                if let elem = node as? XMLElement {
                    if elem.attribute(forName: "data-ml-signature") != nil ||
                       elem.attribute(forName: "data-ml-quote") != nil {
                        elem.detach()
                        return
                    }
                }
                for child in (node.children ?? []) {
                    removeMarkedNodes(child)
                }
            }
            removeMarkedNodes(root)
            return (root.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var fallback = html
        for attr in ["data-ml-signature", "data-ml-quote"] {
            if let range = fallback.range(of: "<[^>]*" + attr, options: .regularExpression) {
                fallback = String(fallback[..<range.lowerBound])
            }
        }
        return fallback.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
