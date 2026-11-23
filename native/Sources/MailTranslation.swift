import Foundation
import SwiftUI
import Security
#if canImport(FoundationXML)
import FoundationXML
#endif

// MARK: - Models & Keychain

enum MailTranslationEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    case zhipu
    case bing
    case google
    case deepl

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zhipu: return "智谱翻译"
        case .bing: return "Bing 翻译"
        case .google: return "Google 翻译"
        case .deepl: return "DeepL 翻译"
        }
    }

    var badge: String {
        switch self {
        case .zhipu: return "GLM-4-Flash · 免费"
        case .bing: return "在线 · 免配置"
        case .google: return "在线 · 免配置"
        case .deepl: return "高精度 · 需 Key"
        }
    }

    var requiresKey: Bool {
        self == .zhipu || self == .deepl
    }
}

enum MailTranslationLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case en = "en"
    case zh = "zh"
    case ja = "ja"
    case ko = "ko"
    case de = "de"
    case fr = "fr"
    case es = "es"
    case pt = "pt"
    case ru = "ru"
    case it = "it"
    case ar = "ar"
    case vi = "vi"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "自动检测"
        case .en: return "English"
        case .zh: return "中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .de: return "Deutsch"
        case .fr: return "Français"
        case .es: return "Español"
        case .pt: return "Português"
        case .ru: return "Русский"
        case .it: return "Italiano"
        case .ar: return "العربية"
        case .vi: return "Tiếng Việt"
        }
    }

    var englishName: String {
        switch self {
        case .auto: return "the source language"
        case .en: return "English"
        case .zh: return "Simplified Chinese"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .de: return "German"
        case .fr: return "French"
        case .es: return "Spanish"
        case .pt: return "Portuguese"
        case .ru: return "Russian"
        case .it: return "Italian"
        case .ar: return "Arabic"
        case .vi: return "Vietnamese"
        }
    }

    var bingCode: String {
        switch self {
        case .auto: return "auto-detect"
        case .zh: return "zh-Hans"
        default: return rawValue
        }
    }

    var googleCode: String {
        switch self {
        case .zh: return "zh-CN"
        default: return rawValue
        }
    }

    var deeplSourceCode: String? {
        switch self {
        case .auto: return nil
        case .zh: return "ZH"
        default: return rawValue.uppercased()
        }
    }

    var deeplTargetCode: String {
        switch self {
        case .zh: return "ZH-HANS"
        case .en: return "EN-US"
        case .pt: return "PT-PT"
        default: return rawValue.uppercased()
        }
    }

    static var targetOptions: [MailTranslationLanguage] {
        allCases.filter { $0 != .auto }
    }
}

enum MailTranslationKeychain {
    private static let service = "local.mail-lite.native.translation-keys"

    static func load(for engine: MailTranslationEngine) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: engine.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else { return "" }
        return key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func save(_ key: String, for engine: MailTranslationEngine) {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: engine.rawValue
        ]
        if clean.isEmpty {
            SecItemDelete(base as CFDictionary)
            return
        }
        let data = Data(clean.utf8)
        let update = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

enum MailTranslationError: LocalizedError {
    case missingKey(MailTranslationEngine)
    case network(String)
    case emptyResponse
    case noTranslatableText

    var errorDescription: String? {
        switch self {
        case .missingKey(let engine): return "请先在「设置 → 阅读与编写」中填写 \(engine.title) API Key"
        case .network(let detail): return "翻译请求失败：\(detail)"
        case .emptyResponse: return "翻译服务未返回有效译文，请重试"
        case .noTranslatableText: return "当前邮件没有可翻译的文本内容"
        }
    }
}

// MARK: - Translation Engine Actor (mirrors mao-chat Bing / Google / Zhipu / DeepL)

actor MailTranslationService {
    static let shared = MailTranslationService()

    private struct BingSession {
        let host: String
        let ig: String
        let iid: String
        let key: String
        let token: String
        let expiresAt: Date
        var cookie: String
    }

    private struct EdgeToken {
        let token: String
        let expiresAt: Date
    }

    private var bingSession: BingSession?
    private var edgeToken: EdgeToken?
    private var cache: [String: MailTranslatedEmail] = [:]

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 18
        config.timeoutIntervalForResource = 30
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    func cached(for key: String) -> MailTranslatedEmail? {
        cache[key]
    }

    func storeCache(_ value: MailTranslatedEmail, for key: String) {
        if cache.count >= 60, let first = cache.keys.first {
            cache.removeValue(forKey: first)
        }
        cache[key] = value
    }

    func translateText(
        _ text: String,
        from source: MailTranslationLanguage,
        to target: MailTranslationLanguage,
        engines: [MailTranslationEngine]
    ) async throws -> (text: String, engine: MailTranslationEngine) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", engines.first ?? .bing) }

        let candidates = engines.isEmpty ? [.bing, .google] : engines
        var lastError: Error = MailTranslationError.emptyResponse

        for engine in candidates {
            do {
                let translated: String
                switch engine {
                case .zhipu:
                    translated = try await translateZhipu(trimmed, from: source, to: target)
                case .bing:
                    translated = try await translateBing(trimmed, from: source, to: target)
                case .google:
                    translated = try await translateGoogle(trimmed, from: source, to: target)
                case .deepl:
                    translated = try await translateDeepL(trimmed, from: source, to: target)
                }
                if !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return (translated, engine)
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    func translateBatch(
        _ segments: [String],
        from source: MailTranslationLanguage,
        to target: MailTranslationLanguage,
        engines: [MailTranslationEngine]
    ) async throws -> (segments: [String], engine: MailTranslationEngine) {
        guard !segments.isEmpty else { return ([], engines.first ?? .bing) }

        // Group segments into chunks up to ~1400 chars separated by a unique marker
        // so an entire email completes in 1-3 requests with minimal latency.
        let markerPrefix = "<<<MLSEG_"
        let markerSuffix = ">>>"
        var batches: [[(Int, String)]] = []
        var current: [(Int, String)] = []
        var currentChars = 0

        for (idx, seg) in segments.enumerated() {
            let cost = seg.count + 18
            if !current.isEmpty && (currentChars + cost > 1400 || current.count >= 12) {
                batches.append(current)
                current = []
                currentChars = 0
            }
            current.append((idx, seg))
            currentChars += cost
        }
        if !current.isEmpty { batches.append(current) }

        var output = Array(repeating: "", count: segments.count)
        var usedEngine = engines.first ?? .bing

        for batch in batches {
            try Task.checkCancellation()
            if batch.count == 1 {
                let (idx, seg) = batch[0]
                let res = try await translateText(seg, from: source, to: target, engines: engines)
                output[idx] = res.text
                usedEngine = res.engine
                continue
            }

            let joined = batch.enumerated().map { offset, pair in
                "\(markerPrefix)\(offset)\(markerSuffix)\n\(pair.1)"
            }.joined(separator: "\n")

            let res = try await translateText(joined, from: source, to: target, engines: engines)
            usedEngine = res.engine

            if let parsed = splitMarkedBatch(res.text, count: batch.count) {
                for (offset, pair) in batch.enumerated() {
                    output[pair.0] = parsed[offset]
                }
            } else {
                // Fallback: translate each segment individually if an engine altered markers
                for (idx, seg) in batch {
                    try Task.checkCancellation()
                    let single = try await translateText(seg, from: source, to: target, engines: [usedEngine] + engines.filter { $0 != usedEngine })
                    output[idx] = single.text
                }
            }
        }
        return (output, usedEngine)
    }

    private func splitMarkedBatch(_ text: String, count: Int) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: #"<<<\s*MLSEG_(\d+)\s*>>>"#, options: .caseInsensitive) else {
            return nil
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard matches.count == count else { return nil }
        var result = Array(repeating: "", count: count)
        for i in 0..<matches.count {
            let numRange = matches[i].range(at: 1)
            guard let index = Int(ns.substring(with: numRange)), index >= 0, index < count else { return nil }
            let start = matches[i].range.location + matches[i].range.length
            let end = (i + 1 < matches.count) ? matches[i + 1].range.location : ns.length
            guard end >= start else { return nil }
            let piece = ns.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result[index] = piece
        }
        return result
    }

    // MARK: - 1. Zhipu GLM-4-Flash (open.bigmodel.cn)

    private func translateZhipu(_ text: String, from source: MailTranslationLanguage, to target: MailTranslationLanguage) async throws -> String {
        let apiKey = MailTranslationKeychain.load(for: .zhipu)
        guard !apiKey.isEmpty else { throw MailTranslationError.missingKey(.zhipu) }
        guard let url = URL(string: "https://open.bigmodel.cn/api/paas/v4/chat/completions") else {
            throw MailTranslationError.network("无效接口地址")
        }
        let systemPrompt = """
        You are a professional business email translator. Translate the text from \(source.englishName) to \(target.englishName) accurately and fluently.
        Rules:
        - Preserve any markers like <<<MLSEG_0>>> exactly as-is on their own line.
        - Preserve original line breaks, numbers, brand names, and punctuation.
        - Output ONLY the translated text without explanations or markdown code blocks.
        """
        let payload: [String: Any] = [
            "model": "glm-4-flash",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text]
            ],
            "temperature": 0.2
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw MailTranslationError.network("智谱 HTTP \(code)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let msg = choices.first?["message"] as? [String: Any],
              let content = msg["content"] as? String else {
            throw MailTranslationError.emptyResponse
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 2. Bing Translate (scrape ttranslatev3 primary + Edge JWT fallback)

    private func translateBing(_ text: String, from source: MailTranslationLanguage, to target: MailTranslationLanguage) async throws -> String {
        do {
            return try await translateBingScrape(text, from: source, to: target)
        } catch {
            // Reset cached scrape session once and try Edge JWT fallback
            bingSession = nil
            return try await translateBingEdge(text, from: source, to: target)
        }
    }

    private func getBingScrapeSession() async throws -> BingSession {
        if let existing = bingSession, existing.expiresAt > Date().addingTimeInterval(60) {
            return existing
        }
        let hosts = ["https://www.bing.com", "https://cn.bing.com"]
        var lastError: Error = MailTranslationError.network("无法访问 Bing 翻译页面")
        for host in hosts {
            do {
                guard let url = URL(string: "\(host)/translator") else { continue }
                var req = URLRequest(url: url)
                req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
                req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let html = String(data: data, encoding: .utf8) else { continue }
                guard let ig = firstMatch(html, pattern: #"IG:"([0-9A-Fa-f]+)""#),
                      let iid = firstMatch(html, pattern: #"data-iid="([^"]+)""#),
                      let abuse = twoMatches(html, pattern: #"params_AbusePreventionHelper\s*=\s*\[\s*(\d+)\s*,\s*"([^"]+)"\s*,\s*\d+\s*\]"#) else {
                    continue
                }
                let resolvedHost: String
                if let finalURL = http.url, let scheme = finalURL.scheme, let h = finalURL.host {
                    resolvedHost = "\(scheme)://\(h)"
                } else {
                    resolvedHost = host
                }
                let cookieHeader = extractCookies(from: http)
                let newSession = BingSession(
                    host: resolvedHost,
                    ig: ig,
                    iid: iid,
                    key: abuse.0,
                    token: abuse.1,
                    expiresAt: Date().addingTimeInterval(50 * 60),
                    cookie: cookieHeader
                )
                bingSession = newSession
                return newSession
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func translateBingScrape(_ text: String, from source: MailTranslationLanguage, to target: MailTranslationLanguage) async throws -> String {
        let bs = try await getBingScrapeSession()
        var comps = URLComponents(string: "\(bs.host)/ttranslatev3")
        comps?.queryItems = [
            URLQueryItem(name: "isVertical", value: "1"),
            URLQueryItem(name: "IG", value: bs.ig),
            URLQueryItem(name: "IID", value: bs.iid)
        ]
        guard let url = comps?.url else { throw MailTranslationError.network("Bing URL 无效") }
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "fromLang", value: source.bingCode),
            URLQueryItem(name: "text", value: text),
            URLQueryItem(name: "to", value: target.bingCode),
            URLQueryItem(name: "token", value: bs.token),
            URLQueryItem(name: "key", value: bs.key)
        ]
        guard let bodyString = form.percentEncodedQuery else { throw MailTranslationError.network("Bing 表单编码失败") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("\(bs.host)/translator", forHTTPHeaderField: "Referer")
        req.setValue(bs.host, forHTTPHeaderField: "Origin")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        if !bs.cookie.isEmpty { req.setValue(bs.cookie, forHTTPHeaderField: "Cookie") }
        req.httpBody = Data(bodyString.utf8)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MailTranslationError.network("Bing HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let translated = extractBingTranslation(json) else {
            throw MailTranslationError.emptyResponse
        }
        return translated
    }

    private func translateBingEdge(_ text: String, from source: MailTranslationLanguage, to target: MailTranslationLanguage) async throws -> String {
        let token: String
        if let cached = edgeToken, cached.expiresAt > Date().addingTimeInterval(60) {
            token = cached.token
        } else {
            guard let authURL = URL(string: "https://edge.microsoft.com/translate/auth") else {
                throw MailTranslationError.network("Edge Auth URL 无效")
            }
            let (authData, authResp) = try await session.data(from: authURL)
            guard let http = authResp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let jwt = String(data: authData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  jwt.split(separator: ".").count >= 3 else {
                throw MailTranslationError.network("Edge Auth 失败")
            }
            edgeToken = EdgeToken(token: jwt, expiresAt: Date().addingTimeInterval(9 * 60))
            token = jwt
        }

        var comps = URLComponents(string: "https://api-edge.cognitive.microsofttranslator.com/translate")
        var items = [
            URLQueryItem(name: "api-version", value: "3.0"),
            URLQueryItem(name: "to", value: target.bingCode)
        ]
        if source != .auto {
            items.append(URLQueryItem(name: "from", value: source.bingCode))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { throw MailTranslationError.network("Edge Translate URL 无效") }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: [["Text": text]])

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MailTranslationError.network("Edge HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let translated = extractBingTranslation(json) else {
            throw MailTranslationError.emptyResponse
        }
        return translated
    }

    private func extractBingTranslation(_ json: Any) -> String? {
        if let arr = json as? [Any], let first = arr.first {
            return extractBingTranslation(first)
        }
        if let obj = json as? [String: Any],
           let translations = obj["translations"] as? [[String: Any]],
           let text = translations.first?["text"] as? String {
            return text
        }
        return nil
    }

    // MARK: - 3. Google Translate (gtx)

    private func translateGoogle(_ text: String, from source: MailTranslationLanguage, to target: MailTranslationLanguage) async throws -> String {
        var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        comps?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "dj", value: "1"),
            URLQueryItem(name: "ie", value: "UTF-8"),
            URLQueryItem(name: "sl", value: source.googleCode),
            URLQueryItem(name: "tl", value: target.googleCode),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = comps?.url else { throw MailTranslationError.network("Google URL 无效") }
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw MailTranslationError.network("Google HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sentences = json["sentences"] as? [[String: Any]] else {
            throw MailTranslationError.emptyResponse
        }
        let result = sentences.compactMap { $0["trans"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw MailTranslationError.emptyResponse }
        return result
    }

    // MARK: - 4. DeepL Translate (Free :fx / Pro)

    private func translateDeepL(_ text: String, from source: MailTranslationLanguage, to target: MailTranslationLanguage) async throws -> String {
        let apiKey = MailTranslationKeychain.load(for: .deepl)
        guard !apiKey.isEmpty else { throw MailTranslationError.missingKey(.deepl) }
        let base = apiKey.hasSuffix(":fx") ? "https://api-free.deepl.com" : "https://api.deepl.com"
        guard let url = URL(string: "\(base)/v2/translate") else {
            throw MailTranslationError.network("DeepL URL 无效")
        }
        var payload: [String: Any] = [
            "text": [text],
            "target_lang": target.deeplTargetCode
        ]
        if let src = source.deeplSourceCode {
            payload["source_lang"] = src
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { throw MailTranslationError.network("DeepL API Key 无效") }
            if code == 456 { throw MailTranslationError.network("DeepL 额度已用完") }
            throw MailTranslationError.network("DeepL HTTP \(code)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["translations"] as? [[String: Any]],
              let translated = list.first?["text"] as? String else {
            throw MailTranslationError.emptyResponse
        }
        return translated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Helpers

    private func firstMatch(_ text: String, pattern: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern),
              let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private func twoMatches(_ text: String, pattern: String) -> (String, String)? {
        guard let rx = try? NSRegularExpression(pattern: pattern),
              let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r1 = Range(m.range(at: 1), in: text),
              let r2 = Range(m.range(at: 2), in: text) else { return nil }
        return (String(text[r1]), String(text[r2]))
    }

    private func extractCookies(from response: HTTPURLResponse) -> String {
        guard let url = response.url,
              let fields = response.allHeaderFields as? [String: String] else { return "" }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
}

// MARK: - Immersive Bilingual HTML Processor

struct MailTranslatedEmail: Sendable {
    let translatedSubject: String?
    let bilingualHTML: String
    let translatedPlainText: String
    let engine: MailTranslationEngine
}

enum MailBilingualTranslator {
    private static let blockTags: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "li", "td", "th", "blockquote", "div"
    ]
    private static let skipTags: Set<String> = [
        "script", "style", "pre", "code", "svg", "math", "head", "noscript"
    ]

    static func translateEmail(
        subject: String,
        html: String,
        from source: MailTranslationLanguage,
        to target: MailTranslationLanguage,
        engines: [MailTranslationEngine]
    ) async throws -> MailTranslatedEmail {
        let extracted = extractBlocks(from: html)
        let subjectTrimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let includeSubject = !subjectTrimmed.isEmpty && subjectTrimmed != "（无主题）"

        var allSegments: [String] = []
        if includeSubject { allSegments.append(subjectTrimmed) }
        allSegments.append(contentsOf: extracted.segments)

        guard !allSegments.isEmpty else {
            // Fallback to plain text translation if HTML had no standard block nodes
            let plain = MailHTML.plainText(html).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !plain.isEmpty else { throw MailTranslationError.noTranslatableText }
            let res = try await MailTranslationService.shared.translateText(plain, from: source, to: target, engines: engines)
            let bilingual = html + "<div style=\"margin-top:12px;padding-top:10px;border-top:1px solid rgba(128,128,128,0.2);color:#3556d8;\">\(MailHTML.escape(res.text).replacingOccurrences(of: "\n", with: "<br>"))</div>"
            return MailTranslatedEmail(translatedSubject: nil, bilingualHTML: bilingual, translatedPlainText: res.text, engine: res.engine)
        }

        let batchResult = try await MailTranslationService.shared.translateBatch(allSegments, from: source, to: target, engines: engines)
        var translatedList = batchResult.segments
        let translatedSubject = includeSubject ? translatedList.removeFirst() : nil

        let bilingualHTML = injectBilingual(into: extracted.document, targets: extracted.targets, translations: translatedList)
        let translatedPlain = translatedList.filter { !$0.isEmpty }.joined(separator: "\n\n")

        return MailTranslatedEmail(
            translatedSubject: translatedSubject,
            bilingualHTML: bilingualHTML,
            translatedPlainText: translatedPlain,
            engine: batchResult.engine
        )
    }

    private enum Target {
        case element(XMLElement, originalText: String)
        case run(parent: XMLElement, insertAfter: XMLNode, trailingBR: XMLElement?, originalText: String)
    }

    private struct ExtractedBlocks {
        let document: XMLDocument?
        let targets: [Target]
        let segments: [String]
    }

    private static func extractBlocks(from html: String) -> ExtractedBlocks {
        guard let doc = MailHTML.parsed(html), let root = doc.rootElement() else {
            return ExtractedBlocks(document: nil, targets: [], segments: [])
        }
        var targets: [Target] = []
        var segments: [String] = []

        func isContainerTag(_ tag: String) -> Bool {
            blockTags.contains(tag) || tag == "table" || tag == "ul" || tag == "ol" || tag == "tbody" || tag == "thead" || tag == "tfoot" || tag == "tr"
        }

        func hasBlockDescendant(_ element: XMLElement) -> Bool {
            for child in element.children ?? [] {
                guard let childElem = child as? XMLElement else { continue }
                let tag = (childElem.name ?? "").lowercased()
                if isContainerTag(tag) { return true }
                if hasBlockDescendant(childElem) { return true }
            }
            return false
        }

        func hasBRDescendant(_ element: XMLElement) -> Bool {
            for child in element.children ?? [] {
                guard let childElem = child as? XMLElement else { continue }
                let tag = (childElem.name ?? "").lowercased()
                if tag == "br" { return true }
                if !skipTags.contains(tag) && hasBRDescendant(childElem) { return true }
            }
            return false
        }

        func normalizedText(_ nodes: [XMLNode]) -> String {
            nodes.compactMap { $0.stringValue }
                .joined()
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func walkChildrenAndRuns(of container: XMLElement) {
            var currentRun: [XMLNode] = []

            func flushRun(trailingBR: XMLElement?) {
                guard let lastNode = currentRun.last else { return }
                let text = normalizedText(currentRun)
                if isTranslatable(text) {
                    targets.append(.run(parent: container, insertAfter: lastNode, trailingBR: trailingBR, originalText: text))
                    segments.append(text)
                }
                currentRun.removeAll(keepingCapacity: true)
            }

            for child in container.children ?? [] {
                if let childElem = child as? XMLElement {
                    let tag = (childElem.name ?? "").lowercased()
                    if skipTags.contains(tag) { continue }
                    if tag == "br" {
                        flushRun(trailingBR: childElem)
                        continue
                    }
                    if isContainerTag(tag) {
                        flushRun(trailingBR: nil)
                        walk(childElem)
                        continue
                    }
                    if hasBRDescendant(childElem) || hasBlockDescendant(childElem) {
                        flushRun(trailingBR: nil)
                        walkChildrenAndRuns(of: childElem)
                        continue
                    }
                    currentRun.append(childElem)
                } else if child.kind == .text {
                    currentRun.append(child)
                }
            }
            flushRun(trailingBR: nil)
        }

        func walk(_ node: XMLNode) {
            guard let elem = node as? XMLElement else { return }
            let tag = (elem.name ?? "").lowercased()
            if skipTags.contains(tag) { return }
            if blockTags.contains(tag) && !hasBlockDescendant(elem) {
                if hasBRDescendant(elem) {
                    walkChildrenAndRuns(of: elem)
                    return
                }
                let text = (elem.stringValue ?? "")
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if isTranslatable(text) {
                    targets.append(.element(elem, originalText: text))
                    segments.append(text)
                    return
                }
            }
            if tag == "body" || blockTags.contains(tag) {
                walkChildrenAndRuns(of: elem)
                return
            }
            for child in elem.children ?? [] {
                walk(child)
            }
        }

        if let body = (try? doc.nodes(forXPath: "//body").first) as? XMLElement {
            walk(body)
        } else {
            walk(root)
        }
        return ExtractedBlocks(document: doc, targets: targets, segments: segments)
    }

    private static func isTranslatable(_ text: String) -> Bool {
        guard text.count >= 2 else { return false }
        // Skip pure URLs, pure email addresses, or pure numbers/punctuation
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return false }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        return letters.count >= 2
    }

    private static func makeTranslationSpan(_ translated: String) -> XMLElement {
        let wrapper = XMLElement(name: "span")
        if let attr = XMLNode.attribute(withName: "style", stringValue: "display:block;margin-top:3px;margin-bottom:4px;font-weight:normal;opacity:0.82") as? XMLNode {
            wrapper.addAttribute(attr)
        }
        let lines = translated.components(separatedBy: "\n")
        for (lineIndex, line) in lines.enumerated() {
            if lineIndex > 0 { wrapper.addChild(XMLElement(name: "br")) }
            wrapper.addChild(XMLNode.text(withStringValue: line) as! XMLNode)
        }
        return wrapper
    }

    private static func clearFixedHeightIfNeeded(_ element: XMLElement) {
        guard let styleAttr = element.attribute(forName: "style"),
              let raw = styleAttr.stringValue,
              raw.range(of: #"(?:^|;)\s*height\s*:"#, options: [.regularExpression, .caseInsensitive]) != nil else { return }
        let updated = raw + ";height:auto"
        styleAttr.stringValue = updated
    }

    private static func injectBilingual(into document: XMLDocument?, targets: [Target], translations: [String]) -> String {
        guard let doc = document, let root = doc.rootElement() else { return "" }
        for (index, target) in targets.enumerated() where index < translations.count {
            let translated = translations[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !translated.isEmpty else { continue }

            switch target {
            case .element(let element, let orig):
                if translated.caseInsensitiveCompare(orig) == .orderedSame { continue }
                clearFixedHeightIfNeeded(element)
                element.addChild(makeTranslationSpan(translated))
            case .run(let parent, let insertAfter, let trailingBR, let orig):
                if translated.caseInsensitiveCompare(orig) == .orderedSame { continue }
                clearFixedHeightIfNeeded(parent)
                let wrapper = makeTranslationSpan(translated)
                let insertPos = insertAfter.index + 1
                if insertPos >= 0 && insertPos <= (parent.children?.count ?? 0) {
                    parent.insertChild(wrapper, at: insertPos)
                } else {
                    parent.addChild(wrapper)
                }
                if let br = trailingBR {
                    br.detach()
                }
            }
        }
        if let body = (try? doc.nodes(forXPath: "//body").first) as? XMLElement {
            return (body.children ?? []).map { $0.xmlString(options: .nodeCompactEmptyElement) }.joined()
        }
        return root.xmlString(options: .nodeCompactEmptyElement)
    }
}

// MARK: - Reader Translation Bar UI

struct MailTranslationBar: View {
    @ObservedObject var state: AppState
    @Binding var sourceLang: MailTranslationLanguage
    @Binding var targetLang: MailTranslationLanguage
    let isTranslating: Bool
    let isShowingTranslation: Bool
    let usedEngine: MailTranslationEngine?
    let error: String?
    let onTranslate: () -> Void
    let onToggleOriginal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "translate")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Palette.secondaryText)
                    Text("邮件翻译：")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                }

                Menu {
                    ForEach(MailTranslationLanguage.allCases) { lang in
                        Button {
                            sourceLang = lang
                        } label: {
                            if sourceLang == lang {
                                Label(lang.displayName, systemImage: "checkmark")
                            } else {
                                Text(lang.displayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(sourceLang.displayName)
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(Palette.accent)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Image(systemName: "arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Palette.tertiaryText)

                Menu {
                    ForEach(MailTranslationLanguage.targetOptions) { lang in
                        Button {
                            targetLang = lang
                            state.preferences.value.translationTargetLang = lang.rawValue
                            state.preferences.save()
                        } label: {
                            if targetLang == lang {
                                Label(lang.displayName, systemImage: "checkmark")
                            } else {
                                Text(lang.displayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(targetLang.displayName)
                            .font(.system(size: 12, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(Palette.accent)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                if isTranslating {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text("翻译中…")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Palette.secondaryText)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                } else if isShowingTranslation {
                    Button {
                        onToggleOriginal()
                    } label: {
                        Text("显示原文")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        onTranslate()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.secondaryText)
                    .help("重新翻译")
                } else {
                    Button {
                        onTranslate()
                    } label: {
                        Text("翻译")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.accent))
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 4)

                Menu {
                    ForEach(MailTranslationEngine.allCases) { engine in
                        Button {
                            selectEngine(engine)
                        } label: {
                            if selectedEngine == engine {
                                Label("\(engine.title)（\(engine.badge)）", systemImage: "checkmark")
                            } else {
                                Text("\(engine.title)（\(engine.badge)）")
                            }
                        }
                    }
                    Divider()
                    Button("配置 API Key…") {
                        state.showSettings()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(selectedEngine.title)
                            .font(.system(size: 10.5))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8))
                    }
                    .foregroundStyle(Palette.tertiaryText)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("选择翻译模型（单选）")
            }

            if let error, !error.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Palette.amber)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.amber)
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.038))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: 0.5)
        )
    }

    private var selectedEngine: MailTranslationEngine {
        state.preferences.value.translationEngines.compactMap(MailTranslationEngine.init(rawValue:)).first ?? .bing
    }

    private func selectEngine(_ engine: MailTranslationEngine) {
        state.preferences.value.translationEngines = [engine.rawValue]
        state.preferences.save()
        state.objectWillChange.send()
    }
}

// MARK: - Settings Card UI (mirrors mao-chat multi-engine grid)

struct MailTranslationSettingsCard: View {
    @ObservedObject var state: AppState
    @State private var zhipuKey: String = ""
    @State private var deeplKey: String = ""
    @State private var savedNotice: String?

    var body: some View {
        SettingsCard(
            title: "邮件翻译模型（单选）",
            detail: "选择阅读邮件时使用的翻译模型。Bing / Google 免配置即用，智谱 GLM-4-Flash 与 DeepL 填入 API Key 后即可选用，密钥安全存于 macOS 钥匙串。"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(MailTranslationEngine.allCases) { engine in
                        engineTile(engine)
                    }
                }

                DividerLine().padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("智谱 API Key")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(width: 96, alignment: .leading)
                        SecureField("GLM-4-Flash 免费 Key（选填）", text: $zhipuKey)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                    }
                    HStack(spacing: 8) {
                        Text("DeepL API Key")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(width: 96, alignment: .leading)
                        SecureField("DeepL Free (:fx) 或 Pro Key（选填）", text: $deeplKey)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                    }
                    HStack {
                        if let savedNotice {
                            Text(savedNotice)
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.mint)
                        }
                        Spacer()
                        Button("保存密钥到钥匙串") {
                            MailTranslationKeychain.save(zhipuKey, for: .zhipu)
                            MailTranslationKeychain.save(deeplKey, for: .deepl)
                            savedNotice = "已安全保存到 macOS 钥匙串"
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                                savedNotice = nil
                            }
                        }
                        .buttonStyle(GhostButtonStyle(tint: Palette.accent))
                    }
                }
            }
        }
        .onAppear {
            zhipuKey = MailTranslationKeychain.load(for: .zhipu)
            deeplKey = MailTranslationKeychain.load(for: .deepl)
        }
    }

    private func engineTile(_ engine: MailTranslationEngine) -> some View {
        let selected = (state.preferences.value.translationEngines.compactMap(MailTranslationEngine.init(rawValue:)).first ?? .bing) == engine
        let enabled = selected
        return Button {
            state.preferences.value.translationEngines = [engine.rawValue]
            state.preferences.save()
            state.objectWillChange.send()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(enabled ? Palette.accent : Palette.tertiaryText)
                Text(engine.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 4)
                Text(engine.badge)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.secondaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(enabled ? Palette.accent.opacity(0.06) : Color.primary.opacity(0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(enabled ? Palette.accent.opacity(0.35) : Palette.hairline, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }
}
