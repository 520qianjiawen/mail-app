import Foundation

struct ParsedMIMEAttachment: Sendable {
    let id: String
    let name: String
    let mimeType: String
    let cid: String
    let isInline: Bool
    let data: Data
}

struct ParsedMIMEMessage: Sendable {
    let headers: [String: String]
    let rawHeaderMap: [String: Any]
    let from: String
    let to: String
    let cc: String
    let replyTo: String
    let subject: String
    let date: Date
    let messageID: String?
    let inReplyTo: String?
    let references: String?
    let html: String
    let plainText: String
    let attachments: [ParsedMIMEAttachment]
    let inlineImages: [ParsedMIMEAttachment]
}

struct OutgoingMIMEAttachment: Sendable {
    let name: String
    let mimeType: String
    let data: Data
    let cid: String?
}

enum MIMECodec {
    // MARK: - Charset decoding

    static func decodeString(_ data: Data, charset: String?) -> String {
        let lower = (charset ?? "utf-8")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r\n"))
            .lowercased()
        switch lower {
        case "", "utf-8", "utf8", "us-ascii", "ascii":
            if let s = String(data: data, encoding: .utf8) { return s }
        case "iso-8859-1", "latin1", "latin-1":
            if let s = String(data: data, encoding: .isoLatin1) { return s }
        case "windows-1252", "cp1252":
            if let s = String(data: data, encoding: .windowsCP1252) { return s }
        case "gbk", "gb2312", "gb18030", "gb_2312-80":
            let enc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            if let s = String(data: data, encoding: String.Encoding(rawValue: enc)) { return s }
        case "big5", "big5-hkscs":
            let enc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5_HKSCS_1999.rawValue))
            if let s = String(data: data, encoding: String.Encoding(rawValue: enc)) { return s }
        case "shift_jis", "shift-jis", "sjis":
            if let s = String(data: data, encoding: .shiftJIS) { return s }
        case "euc-jp":
            if let s = String(data: data, encoding: .japaneseEUC) { return s }
        default:
            let cfEnc = CFStringConvertIANACharSetNameToEncoding(lower as CFString)
            if cfEnc != kCFStringEncodingInvalidId {
                let nsEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
                if let s = String(data: data, encoding: nsEnc) { return s }
            }
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }

    // MARK: - RFC 2047 header decoding / encoding

    static func decodeHeader(_ raw: String) -> String {
        guard raw.contains("=?") else { return raw }
        // Collapse whitespace between adjacent encoded-words per RFC 2047 §6.2
        let collapsed = raw.replacingOccurrences(
            of: #"\?=\s+=\?"#,
            with: "?==?",
            options: .regularExpression
        )
        let pattern = #"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return raw }
        let ns = collapsed as NSString
        let matches = regex.matches(in: collapsed, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }

        var result = ""
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let charset = ns.substring(with: match.range(at: 1))
            let encoding = ns.substring(with: match.range(at: 2)).uppercased()
            let payload = ns.substring(with: match.range(at: 3))
            if encoding == "B" {
                let padded: String
                let rem = payload.count % 4
                padded = rem == 0 ? payload : payload + String(repeating: "=", count: 4 - rem)
                if let data = Data(base64Encoded: padded) {
                    result += decodeString(data, charset: charset)
                } else {
                    result += ns.substring(with: match.range)
                }
            } else {
                let data = decodeQEncoding(payload)
                result += decodeString(data, charset: charset)
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }

    private static func decodeQEncoding(_ input: String) -> Data {
        let bytes = Array(input.utf8)
        var out = Data()
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48
            case 65...70: return b - 55
            case 97...102: return b - 87
            default: return nil
            }
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x5F { // '_' -> space
                out.append(0x20)
                i += 1
            } else if b == 0x3D, i + 2 < bytes.count, let hi = hex(bytes[i + 1]), let lo = hex(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(b)
                i += 1
            }
        }
        return out
    }

    static func encodeHeaderValue(_ text: String) -> String {
        let clean = text.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
        if clean.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }) {
            return clean
        }
        // Chunk UTF-8 safely so each encoded-word stays <= 75 chars
        var chunks: [String] = []
        var current = Data()
        for ch in clean {
            let chData = Data(String(ch).utf8)
            if current.count + chData.count > 36 && !current.isEmpty {
                chunks.append("=?UTF-8?B?\(current.base64EncodedString())?=")
                current = Data()
            }
            current.append(chData)
        }
        if !current.isEmpty {
            chunks.append("=?UTF-8?B?\(current.base64EncodedString())?=")
        }
        return chunks.joined(separator: "\r\n ")
    }

    static func formatAddressHeader(_ raw: String) -> String {
        let parts = raw.split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.map { part -> String in
            if let lt = part.lastIndex(of: "<"), let gt = part.lastIndex(of: ">"), lt < gt {
                let name = String(part[..<lt]).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                let addr = String(part[part.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
                if name.isEmpty { return addr }
                let encoded = encodeHeaderValue(name)
                if encoded.hasPrefix("=?") {
                    return "\(encoded) <\(addr)>"
                }
                let escaped = encoded.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\" <\(addr)>"
            }
            return part
        }.joined(separator: ", ")
    }

    // MARK: - RFC 5322 Date parsing / formatting

    static func parseDate(_ raw: String?) -> Date? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        // Strip trailing parenthetical timezone comment like "(UTC)" or "(CST)"
        s = s.replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
        // Normalize multiple spaces
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        // Map common named timezone abbreviations to numeric offsets
        let tzMap = [
            " GMT": " +0000", " UTC": " +0000", " UT": " +0000",
            " EST": " -0500", " EDT": " -0400", " CST": " +0800", " CDT": " -0500",
            " MST": " -0700", " MDT": " -0600", " PST": " -0800", " PDT": " -0700"
        ]
        for (abbr, offset) in tzMap where s.hasSuffix(abbr) {
            s = String(s.dropLast(abbr.count)) + offset
            break
        }
        let formats = [
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "d MMM yyyy HH:mm:ss Z",
            "dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm Z",
            "d MMM yyyy HH:mm Z",
            "EEE, d MMM yy HH:mm:ss Z",
            "d-MMM-yyyy HH:mm:ss Z",
            "yyyy-MM-dd HH:mm:ss Z"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            formatter.dateFormat = fmt
            if let date = formatter.date(from: s) { return date }
        }
        return nil
    }

    static func formatDate(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }

    // MARK: - Header parsing

    static func parseHeaders(_ headerText: String) -> (flat: [String: String], multi: [String: [String]]) {
        var flat: [String: String] = [:]
        var multi: [String: [String]] = [:]
        var lastKey = ""
        let normalized = headerText.replacingOccurrences(of: "\r\n", with: "\n")
        for line in normalized.components(separatedBy: "\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                let continuation = line.trimmingCharacters(in: .whitespaces)
                if !lastKey.isEmpty, !continuation.isEmpty {
                    flat[lastKey] = (flat[lastKey] ?? "") + " " + continuation
                    if var arr = multi[lastKey], !arr.isEmpty {
                        arr[arr.count - 1] += " " + continuation
                        multi[lastKey] = arr
                    }
                }
            } else if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                lastKey = key
                if flat[key] == nil {
                    flat[key] = value
                } else if key == "received" {
                    flat[key] = (flat[key] ?? "") + "\n" + value
                }
                multi[key, default: []].append(value)
            }
        }
        return (flat, multi)
    }

    private static func decodeRFC2231(_ raw: String) -> String {
        // e.g. UTF-8''hello%20world.pdf
        let parts = raw.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return raw }
        let charset = String(parts[0])
        let encoded = String(parts[2])
        let bytes = percentDecodeBytes(encoded)
        return decodeString(bytes, charset: charset)
    }

    private static func percentDecodeBytes(_ s: String) -> Data {
        let utf8 = Array(s.utf8)
        var out = Data()
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48
            case 65...70: return b - 55
            case 97...102: return b - 87
            default: return nil
            }
        }
        while i < utf8.count {
            if utf8[i] == 0x25, i + 2 < utf8.count, let hi = hex(utf8[i + 1]), let lo = hex(utf8[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(utf8[i])
                i += 1
            }
        }
        return out
    }

    static func extractFilename(disposition: String, contentType: String) -> String? {
        if let star = MailOriginalHTML.parameter("filename*", in: disposition) {
            return decodeRFC2231(star)
        }
        if let name = MailOriginalHTML.parameter("filename", in: disposition) {
            return decodeHeader(name)
        }
        if let star = MailOriginalHTML.parameter("name*", in: contentType) {
            return decodeRFC2231(star)
        }
        if let name = MailOriginalHTML.parameter("name", in: contentType) {
            return decodeHeader(name)
        }
        return nil
    }

    // MARK: - Full MIME parser

    static func parse(rawData: Data) -> ParsedMIMEMessage {
        let rawString = String(data: rawData, encoding: .utf8)
            ?? String(data: rawData, encoding: .isoLatin1)
            ?? ""
        let normalized = rawString.replacingOccurrences(of: "\r\n", with: "\n")
        let headerText: String
        let bodyText: String
        if let sep = normalized.range(of: "\n\n") {
            headerText = String(normalized[..<sep.lowerBound])
            bodyText = String(normalized[sep.upperBound...])
        } else {
            headerText = normalized
            bodyText = ""
        }

        let parsedHeaders = parseHeaders(headerText)
        let flat = parsedHeaders.flat
        var rawHeaderMap: [String: Any] = [:]
        for (k, v) in parsedHeaders.multi {
            rawHeaderMap[k] = v.count == 1 ? v[0] : v
        }

        var htmlParts: [String] = []
        var plainParts: [String] = []
        var attachments: [ParsedMIMEAttachment] = []
        var inlineImages: [ParsedMIMEAttachment] = []
        var nextAttachmentID = 1

        func decodeTransferBody(_ body: String, encoding: String) -> Data {
            let enc = encoding.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if enc == "base64" {
                let clean = body.filter { !$0.isWhitespace }
                return Data(base64Encoded: clean, options: .ignoreUnknownCharacters) ?? Data(body.utf8)
            } else if enc == "quoted-printable" {
                return MailOriginalHTML.quotedPrintable(body) ?? Data(body.utf8)
            }
            return Data(body.utf8)
        }

        func walk(headers: [String: String], body: String, depth: Int) {
            guard depth < 12 else { return }
            let ct = headers["content-type"] ?? "text/plain; charset=utf-8"
            let mimeType = ct.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let disposition = headers["content-disposition"] ?? ""
            let dispType = disposition.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let encoding = headers["content-transfer-encoding"] ?? "7bit"
            let cid = (headers["content-id"] ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n<>"))

            if mimeType.hasPrefix("multipart/"),
               let boundary = MailOriginalHTML.parameter("boundary", in: ct),
               !boundary.isEmpty {
                let parts = splitMultipart(body: body, boundary: boundary)
                for partText in parts {
                    let pHeader: String
                    let pBody: String
                    if let sep = partText.range(of: "\n\n") {
                        pHeader = String(partText[..<sep.lowerBound])
                        pBody = String(partText[sep.upperBound...])
                    } else {
                        continue
                    }
                    let subHeaders = parseHeaders(pHeader).flat
                    walk(headers: subHeaders, body: pBody, depth: depth + 1)
                }
                return
            }

            let filename = extractFilename(disposition: disposition, contentType: ct)
            let isExplicitAttachment = dispType == "attachment"
            let isInlineMedia = (!cid.isEmpty || dispType == "inline") && (mimeType.hasPrefix("image/") || filename != nil)

            if isExplicitAttachment || (!mimeType.hasPrefix("text/") && mimeType != "message/rfc822") || (filename != nil && dispType != "inline" && !mimeType.hasPrefix("text/")) {
                let data = decodeTransferBody(body, encoding: encoding)
                let id = String(nextAttachmentID)
                nextAttachmentID += 1
                let safeName = (filename?.nonEmpty ?? (cid.isEmpty ? "attachment-\(id)" : cid))
                let item = ParsedMIMEAttachment(
                    id: id,
                    name: (safeName as NSString).lastPathComponent,
                    mimeType: mimeType,
                    cid: cid,
                    isInline: isInlineMedia && !isExplicitAttachment,
                    data: data
                )
                if item.isInline {
                    inlineImages.append(item)
                } else {
                    attachments.append(item)
                }
                return
            }

            let charset = MailOriginalHTML.parameter("charset", in: ct)
            let data = decodeTransferBody(body, encoding: encoding)
            let text = decodeString(data, charset: charset)
            if mimeType == "text/html" {
                htmlParts.append(text)
            } else if mimeType == "text/plain" {
                plainParts.append(text)
            }
        }

        walk(headers: flat, body: bodyText, depth: 0)

        let htmlBody: String
        if !htmlParts.isEmpty {
            htmlBody = htmlParts.joined(separator: "<br>")
        } else if !plainParts.isEmpty {
            let plain = plainParts.joined(separator: "\n")
            htmlBody = "<div style=\"white-space:pre-wrap;font-family:-apple-system,BlinkMacSystemFont,sans-serif\">\(MailHTML.escape(plain))</div>"
        } else {
            htmlBody = ""
        }

        let plainText = plainParts.isEmpty ? MailHTML.plainText(htmlBody) : plainParts.joined(separator: "\n")

        return ParsedMIMEMessage(
            headers: flat,
            rawHeaderMap: rawHeaderMap,
            from: decodeHeader(flat["from"] ?? ""),
            to: decodeHeader(flat["to"] ?? ""),
            cc: decodeHeader(flat["cc"] ?? ""),
            replyTo: decodeHeader(flat["reply-to"] ?? ""),
            subject: decodeHeader(flat["subject"] ?? ""),
            date: parseDate(flat["date"]) ?? Date(),
            messageID: MailAddresses.safeHeaderValue(flat["message-id"]),
            inReplyTo: MailAddresses.safeHeaderValue(flat["in-reply-to"]),
            references: MailAddresses.safeHeaderValue(flat["references"]),
            html: htmlBody,
            plainText: plainText,
            attachments: attachments,
            inlineImages: inlineImages
        )
    }

    private static func splitMultipart(body: String, boundary: String) -> [String] {
        let delimiter = "--" + boundary
        let endDelimiter = delimiter + "--"
        var parts: [String] = []
        var current: [String] = []
        var collecting = false
        for line in body.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == delimiter || trimmed == endDelimiter {
                if collecting {
                    parts.append(current.joined(separator: "\n"))
                    current = []
                }
                if trimmed == endDelimiter {
                    collecting = false
                    break
                }
                collecting = true
            } else if collecting {
                current.append(line)
            }
        }
        if collecting && !current.isEmpty {
            parts.append(current.joined(separator: "\n"))
        }
        return parts
    }

    // MARK: - Outgoing RFC 5322 + MIME Builder

    static func wrapBase64(_ data: Data) -> String {
        let b64 = data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        return b64
    }

    static func mimeType(for filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "pdf": return "application/pdf"
        case "txt", "log", "csv": return "text/plain"
        case "html", "htm": return "text/html"
        case "zip": return "application/zip"
        case "doc": return "application/msword"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "xls": return "application/vnd.ms-excel"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "ppt": return "application/vnd.ms-powerpoint"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        default: return "application/octet-stream"
        }
    }

    static func build(
        from: String,
        to: [String],
        cc: [String],
        subject: String,
        html: String,
        inlineImages: [OutgoingMIMEAttachment],
        attachments: [OutgoingMIMEAttachment],
        inReplyTo: String?,
        references: String?,
        priority: Int,
        receipt: Bool,
        domain: String
    ) -> (messageID: String, raw: Data) {
        let safeDomain = domain.isEmpty ? "mail-lite.local" : domain
        let messageID = "<\(UUID().uuidString.lowercased())@\(safeDomain)>"
        let plainText = MailHTML.plainText(html)

        var lines: [String] = []
        lines.append("From: \(formatAddressHeader(from))")
        lines.append("To: \(to.joined(separator: ", "))")
        if !cc.isEmpty {
            lines.append("Cc: \(cc.joined(separator: ", "))")
        }
        lines.append("Subject: \(encodeHeaderValue(subject))")
        lines.append("Date: \(formatDate())")
        lines.append("Message-ID: \(messageID)")
        lines.append("MIME-Version: 1.0")
        lines.append("User-Agent: Mail Lite")
        if let inReplyTo, !inReplyTo.isEmpty {
            lines.append("In-Reply-To: \(inReplyTo)")
            let refs = [references, inReplyTo].compactMap { $0?.nonEmpty }.joined(separator: " ")
            if !refs.isEmpty { lines.append("References: \(refs)") }
        } else if let references, !references.isEmpty {
            lines.append("References: \(references)")
        }
        if priority == 1 {
            lines.append("X-Priority: 1 (Highest)")
            lines.append("Importance: High")
        } else if priority == 5 {
            lines.append("X-Priority: 5 (Lowest)")
            lines.append("Importance: Low")
        }
        if receipt, let addr = MailAddresses.extract(from).first {
            lines.append("Disposition-Notification-To: \(addr)")
        }

        let altBoundary = "ml_alt_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        func buildAlternativeBody() -> String {
            var alt = ""
            alt += "--\(altBoundary)\r\n"
            alt += "Content-Type: text/plain; charset=UTF-8\r\n"
            alt += "Content-Transfer-Encoding: base64\r\n\r\n"
            alt += wrapBase64(Data(plainText.utf8)) + "\r\n"
            alt += "--\(altBoundary)\r\n"
            alt += "Content-Type: text/html; charset=UTF-8\r\n"
            alt += "Content-Transfer-Encoding: base64\r\n\r\n"
            alt += wrapBase64(Data(html.utf8)) + "\r\n"
            alt += "--\(altBoundary)--\r\n"
            return alt
        }

        let bodyContent: String
        if attachments.isEmpty && inlineImages.isEmpty {
            lines.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
            bodyContent = buildAlternativeBody()
        } else if attachments.isEmpty {
            let relBoundary = "ml_rel_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            lines.append("Content-Type: multipart/related; boundary=\"\(relBoundary)\"")
            var rel = ""
            rel += "--\(relBoundary)\r\n"
            rel += "Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"\r\n\r\n"
            rel += buildAlternativeBody()
            for img in inlineImages {
                let cid = img.cid ?? UUID().uuidString.lowercased()
                let encodedName = encodeHeaderValue(img.name)
                rel += "--\(relBoundary)\r\n"
                rel += "Content-Type: \(img.mimeType); name=\"\(encodedName)\"\r\n"
                rel += "Content-Transfer-Encoding: base64\r\n"
                rel += "Content-ID: <\(cid)>\r\n"
                rel += "Content-Disposition: inline; filename=\"\(encodedName)\"\r\n\r\n"
                rel += wrapBase64(img.data) + "\r\n"
            }
            rel += "--\(relBoundary)--\r\n"
            bodyContent = rel
        } else {
            let mixBoundary = "ml_mix_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            lines.append("Content-Type: multipart/mixed; boundary=\"\(mixBoundary)\"")
            var mix = ""
            if inlineImages.isEmpty {
                mix += "--\(mixBoundary)\r\n"
                mix += "Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"\r\n\r\n"
                mix += buildAlternativeBody()
            } else {
                let relBoundary = "ml_rel_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
                mix += "--\(mixBoundary)\r\n"
                mix += "Content-Type: multipart/related; boundary=\"\(relBoundary)\"\r\n\r\n"
                mix += "--\(relBoundary)\r\n"
                mix += "Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"\r\n\r\n"
                mix += buildAlternativeBody()
                for img in inlineImages {
                    let cid = img.cid ?? UUID().uuidString.lowercased()
                    let encodedName = encodeHeaderValue(img.name)
                    mix += "--\(relBoundary)\r\n"
                    mix += "Content-Type: \(img.mimeType); name=\"\(encodedName)\"\r\n"
                    mix += "Content-Transfer-Encoding: base64\r\n"
                    mix += "Content-ID: <\(cid)>\r\n"
                    mix += "Content-Disposition: inline; filename=\"\(encodedName)\"\r\n\r\n"
                    mix += wrapBase64(img.data) + "\r\n"
                }
                mix += "--\(relBoundary)--\r\n"
            }
            for file in attachments {
                let encodedName = encodeHeaderValue(file.name)
                mix += "--\(mixBoundary)\r\n"
                mix += "Content-Type: \(file.mimeType); name=\"\(encodedName)\"\r\n"
                mix += "Content-Transfer-Encoding: base64\r\n"
                mix += "Content-Disposition: attachment; filename=\"\(encodedName)\"\r\n\r\n"
                mix += wrapBase64(file.data) + "\r\n"
            }
            mix += "--\(mixBoundary)--\r\n"
            bodyContent = mix
        }

        let full = lines.joined(separator: "\r\n") + "\r\n\r\n" + bodyContent
        return (messageID, Data(full.utf8))
    }
}
