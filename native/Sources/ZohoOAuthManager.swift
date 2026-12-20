import Foundation
import Security

// MARK: - App-level Server-based OAuth Client Configuration

/// Holds the app-level Zoho Server-based OAuth client configuration.
/// Per-account credentials (refreshToken, accountID, email, region) are NEVER stored in source;
/// they live exclusively in the macOS Keychain via `ZohoOAuthStore`.
enum ZohoOAuthAppConfig {
    static let callbackHost = "127.0.0.1"
    static let callbackPort: UInt16 = 53682
    static let callbackPath = "/oauth/callback"
    static let redirectURI = "http://\(callbackHost):\(callbackPort)\(callbackPath)"

    /// Scopes required for full native Mail Lite functionality (discovery, folders, messages, send, attachments, labels).
    static let scopes = [
        "ZohoMail.accounts.READ",
        "ZohoMail.folders.ALL",
        "ZohoMail.messages.ALL",
        "ZohoMail.tags.ALL"
    ].joined(separator: ",")

    /// Fill in the Server-based Application client credentials created at https://api-console.zoho.com
    /// (Client Type: Server-based Applications, Redirect URI: http://127.0.0.1:53682/oauth/callback, Multi-DC enabled).
    /// Can also be overridden via environment variables `MAIL_LITE_ZOHO_CLIENT_ID` / `MAIL_LITE_ZOHO_CLIENT_SECRET`
    /// or the application settings (uses the encrypted credential vault for the secret).
    static let defaultClientID = ""
    static let defaultClientSecret = ""

    private static let defaultsClientIDKey = "MailLite.ZohoOAuth.ClientID"
    private static let defaultsClientSecretKey = "MailLite.ZohoOAuth.ClientSecret"
    private static let appSecretService = "local.mail-lite.native.zoho-oauth-app"
    private static let appSecretAccount = "client-secret"
    private static let configLock = NSLock()

    static var clientID: String {
        if let env = ProcessInfo.processInfo.environment["MAIL_LITE_ZOHO_CLIENT_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        if let saved = UserDefaults.standard.string(forKey: defaultsClientIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            return saved
        }
        return defaultClientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var clientSecret: String {
        if let env = ProcessInfo.processInfo.environment["MAIL_LITE_ZOHO_CLIENT_SECRET"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        configLock.lock()
        defer { configLock.unlock() }
        if let data = LocalSecretStore.shared.load(service: appSecretService, account: appSecretAccount),
           let saved = String(data: data, encoding: .utf8), !saved.isEmpty {
            UserDefaults.standard.removeObject(forKey: defaultsClientSecretKey)
            return saved
        }
        if let legacy = UserDefaults.standard.string(forKey: defaultsClientSecretKey)?.trimmingCharacters(in: .whitespacesAndNewlines), !legacy.isEmpty {
            if LocalSecretStore.shared.save(Data(legacy.utf8), service: appSecretService, account: appSecretAccount) {
                UserDefaults.standard.removeObject(forKey: defaultsClientSecretKey)
            }
            return legacy
        }
        return defaultClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var isConfigured: Bool {
        !clientID.isEmpty && !clientSecret.isEmpty
    }

    @discardableResult
    static func saveOverride(clientID: String, clientSecret: String) -> Bool {
        configLock.lock()
        defer { configLock.unlock() }
        let cid = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let csec = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cid.isEmpty == csec.isEmpty else { return false }
        if cid.isEmpty {
            guard LocalSecretStore.shared.delete(service: appSecretService, account: appSecretAccount) else { return false }
            UserDefaults.standard.removeObject(forKey: defaultsClientIDKey)
        } else {
            guard LocalSecretStore.shared.save(Data(csec.utf8), service: appSecretService, account: appSecretAccount) else { return false }
            UserDefaults.standard.set(cid, forKey: defaultsClientIDKey)
        }
        UserDefaults.standard.removeObject(forKey: defaultsClientSecretKey)
        return true
    }
}

// MARK: - OAuth Credential Model

struct ZohoOAuthCredential: Codable, Equatable, Sendable {
    let clientID: String
    let clientSecret: String
    let refreshToken: String
    let accountID: String   // Zoho numeric account ID
    let email: String       // primary email address of the account
    let region: String      // domain, e.g. "zoho.com", "zoho.eu", "zoho.com.cn"

    var tokenURL: URL? { URL(string: "https://accounts.\(region)/oauth/v2/token") }
    var accountsURL: URL? { URL(string: "https://mail.\(region)/api/accounts") }
    var apiBase: URL? { URL(string: "https://mail.\(region)/api/accounts/\(accountID)/") }
    var mailOrigin: URL? { URL(string: "https://mail.\(region)") }

    /// Maps domain (e.g. "zoho.com.cn") to `Region.id` (e.g. "china").
    var regionID: String {
        Region.all.first { $0.domain.caseInsensitiveCompare(region) == .orderedSame }?.id ?? "global"
    }

    func isSameMailbox(as candidate: ZohoOAuthCredential) -> Bool {
        accountID == candidate.accountID &&
        region.caseInsensitiveCompare(candidate.region) == .orderedSame &&
        email.caseInsensitiveCompare(candidate.email) == .orderedSame
    }

    static func find(email: String?) -> ZohoOAuthCredential? {
        ZohoOAuthStore.shared.find(email: email)
    }
}

// MARK: - Keychain-backed OAuth Credential Store

/// Stores one encrypted local vault record per Zoho OAuth account (JSON-encoded `ZohoOAuthCredential`)
/// with a thread-safe in-memory cache so synchronous lookups (`ZohoOAuthCredential.find`) are fast.
final class ZohoOAuthStore: @unchecked Sendable {
    static let shared = ZohoOAuthStore()
    static let defaultService = "local.mail-lite.native.zoho-oauth"

    private let service: String
    private let useKeychain: Bool
    private let lock = NSLock()
    private var cache: [String: ZohoOAuthCredential] = [:]
    private var loaded = false

    init(service: String = ZohoOAuthStore.defaultService, useKeychain: Bool = true) {
        self.service = service
        self.useKeychain = useKeychain
    }

    func find(email: String?) -> ZohoOAuthCredential? {
        guard let raw = email?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let key = raw.lowercased()
        lock.lock()
        ensureLoadedLocked()
        let cached = cache[key]
        lock.unlock()
        if let cached { return cached }
        guard useKeychain else { return nil }
        // Fallback single-item lookup in case a record was added externally after launch.
        if let fetched = readKeychainItem(account: key) {
            lock.lock()
            cache[key] = fetched
            lock.unlock()
            return fetched
        }
        return nil
    }

    func all() -> [ZohoOAuthCredential] {
        lock.lock()
        ensureLoadedLocked()
        let values = Array(cache.values).sorted { $0.email.lowercased() < $1.email.lowercased() }
        lock.unlock()
        return values
    }

    func checkedCredentials() throws -> [String: ZohoOAuthCredential] {
        guard useKeychain else {
            lock.lock()
            defer { lock.unlock() }
            return cache
        }
        return try LocalSecretStore.shared.loadAllChecked(service: service).mapValues {
            try JSONDecoder().decode(ZohoOAuthCredential.self, from: $0)
        }
    }

    @discardableResult
    func save(_ credential: ZohoOAuthCredential) throws -> ZohoOAuthCredential {
        let normalizedEmail = credential.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedEmail.isEmpty, !credential.refreshToken.isEmpty,
              !credential.clientID.isEmpty, !credential.clientSecret.isEmpty,
              Trust.numericID(credential.accountID) != nil else {
            throw MailFailure.auth
        }
        let clean = ZohoOAuthCredential(
            clientID: credential.clientID.trimmingCharacters(in: .whitespacesAndNewlines),
            clientSecret: credential.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines),
            refreshToken: credential.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines),
            accountID: credential.accountID,
            email: normalizedEmail,
            region: credential.region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )
        if useKeychain {
            let data = try JSONEncoder().encode(clean)
            guard LocalSecretStore.shared.save(data, service: service, account: normalizedEmail) else {
                throw MailFailure.auth
            }
        }
        lock.lock()
        ensureLoadedLocked()
        cache[normalizedEmail] = clean
        lock.unlock()
        return clean
    }

    @discardableResult
    func delete(email: String) -> Bool {
        let key = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return false }
        var removed = true
        if useKeychain {
            removed = LocalSecretStore.shared.delete(service: service, account: key)
        }
        lock.lock()
        cache.removeValue(forKey: key)
        lock.unlock()
        return removed
    }

    func reloadFromKeychain() {
        lock.lock()
        loaded = false
        cache.removeAll()
        ensureLoadedLocked()
        lock.unlock()
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard useKeychain else { return }
        let rows = LocalSecretStore.shared.loadAll(service: service)
        let decoder = JSONDecoder()
        for (_, data) in rows {
            guard let cred = try? decoder.decode(ZohoOAuthCredential.self, from: data),
                  !cred.email.isEmpty, !cred.refreshToken.isEmpty else { continue }
            cache[cred.email.lowercased()] = cred
        }
    }

    private func readKeychainItem(account: String) -> ZohoOAuthCredential? {
        guard let data = LocalSecretStore.shared.load(service: service, account: account),
              let cred = try? JSONDecoder().decode(ZohoOAuthCredential.self, from: data),
              !cred.email.isEmpty, !cred.refreshToken.isEmpty else { return nil }
        return cred
    }
}

// MARK: - Token Manager
/// Thread-safe actor that caches short-lived access tokens only in memory,
/// coalesces concurrent token refreshes per account, and paces token requests
/// so Zoho's `/oauth/v2/token` endpoint never triggers burst rate-limiting.
actor ZohoOAuthManager {
    static let shared = ZohoOAuthManager()

    private var cache: [String: (token: String, expiry: Date)] = [:]
    private var inFlight: [String: (id: UUID, task: Task<String, Error>)] = [:]
    private var lastRefreshStartedAt: Date = .distantPast

    private init() {}

    /// Old versions persisted short-lived access tokens. This release does not
    /// need to read or copy them; refresh tokens remain in the credential vault.
    static func removeLegacyTokenCache(directory: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: directory.appendingPathComponent("oauth-tokens.json"))
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return true
        } catch { return false }
    }

    /// Seeds the cache with an access token obtained during interactive OAuth login.
    func primeToken(_ token: String, for email: String, expiresIn: TimeInterval = 3400) {
        let key = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, !token.isEmpty else { return }
        let safeTTL = max(120, min(expiresIn - 120, 3500))
        inFlight.removeValue(forKey: key)?.task.cancel()
        cache[key] = (token, Date().addingTimeInterval(safeTTL))
    }

    /// Returns a valid access token, coalescing concurrent callers for the same account.
    func accessToken(for credential: ZohoOAuthCredential) async throws -> String {
        let key = credential.email.lowercased()
        if let cached = cache[key], cached.expiry > Date().addingTimeInterval(60) {
            return cached.token
        }
        if let existing = inFlight[key] {
            let token = try await existing.task.value
            guard inFlight[key]?.id == existing.id || cache[key]?.token == token else { throw CancellationError() }
            return token
        }
        let task = Task<String, Error> {
            try await self.performPacedRefresh(credential)
        }
        let id = UUID()
        inFlight[key] = (id, task)
        defer { if inFlight[key]?.id == id { inFlight.removeValue(forKey: key) } }
        let token = try await task.value
        guard inFlight[key]?.id == id else { throw CancellationError() }
        cache[key] = (token, Date().addingTimeInterval(3400))
        return token
    }

    /// Invalidate cached token (when token is expired/revoked or account is removed).
    func invalidate(_ email: String) {
        let key = email.lowercased()
        cache.removeValue(forKey: key)
        inFlight.removeValue(forKey: key)?.task.cancel()
    }

    // MARK: Private

    private func performPacedRefresh(_ credential: ZohoOAuthCredential) async throws -> String {
        // Space cold token refreshes across multiple accounts by ~250ms so Zoho's
        // IP-level token endpoint rate limiter does not reject burst startup requests.
        let now = Date()
        let nextAllowed = lastRefreshStartedAt.addingTimeInterval(0.25)
        if nextAllowed > now {
            let waitNs = UInt64(nextAllowed.timeIntervalSince(now) * 1_000_000_000)
            lastRefreshStartedAt = nextAllowed
            try await Task.sleep(nanoseconds: waitNs)
        } else {
            lastRefreshStartedAt = now
        }

        do {
            return try await refresh(credential)
        } catch MailFailure.rate {
            // Back off briefly and retry once on transient token endpoint rate limit.
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return try await refresh(credential)
        }
    }

    private func refresh(_ credential: ZohoOAuthCredential) async throws -> String {
        let active = ZohoOAuthStore.shared.find(email: credential.email) ?? credential
        guard !active.refreshToken.isEmpty, let tokenURL = active.tokenURL else { throw MailFailure.auth }
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "client_id", value: active.clientID),
            URLQueryItem(name: "client_secret", value: active.clientSecret),
            URLQueryItem(name: "refresh_token", value: active.refreshToken)
        ]
        guard let body = form.percentEncodedQuery else { throw MailFailure.auth }
        req.httpBody = body.data(using: .utf8)
        req.timeoutInterval = 15

        let (data, resp) = try await URLSession.shared.data(for: req)
        let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let bodyText = String(data: data, encoding: .utf8)?.lowercased() ?? ""

        if statusCode == 429 || bodyText.contains("too many requests") || bodyText.contains("try again after some time") {
            throw MailFailure.rate
        }
        if statusCode >= 500 {
            throw MailFailure.network
        }
        guard statusCode == 200 else {
            throw MailFailure.auth
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailFailure.response
        }
        if let errStr = (json["error"] as? String)?.lowercased() {
            let desc = (json["error_description"] as? String)?.lowercased() ?? ""
            if desc.contains("too many requests") || errStr.contains("rate") {
                throw MailFailure.rate
            }
            if errStr.contains("invalid_client") || errStr.contains("invalid_code") || errStr.contains("invalid_grant") {
                throw MailFailure.auth
            }
            throw MailFailure.rate
        }
        guard let token = json["access_token"] as? String, !token.isEmpty else {
            throw MailFailure.response
        }
        return token
    }

    fileprivate func classifyHTTPError(statusCode: Int, data: Data, email: String) -> MailFailure {
        let text = String(data: data, encoding: .utf8)?.uppercased() ?? ""
        if statusCode == 429 || text.contains("TOO MANY REQUESTS") || text.contains("RATE_LIMIT") {
            return .rate
        }
        if text.contains("INVALID_OAUTHSCOPE") {
            // Token is valid; the endpoint simply requires a scope not granted to this token.
            // Never invalidate the cached token on a scope mismatch!
            return .rejected
        }
        if statusCode == 401 {
            invalidate(email)
            return .auth
        }
        if statusCode >= 500 {
            return .network
        }
        return .response
    }
}

// MARK: - Native HTTP requests
extension ZohoOAuthManager {
    static func ambiguousPostStatus(method: String, detailedErrors: Bool, status: Int) -> Bool {
        detailedErrors && method == "POST" && (status == 408 || status >= 500)
    }

    private func authorizedSend(url: URL, method: String = "GET", accept: String = "application/json",
                                contentType: String? = nil, body: Data? = nil, timeout: TimeInterval = 20,
                                detailedErrors: Bool = false,
                                credential: ZohoOAuthCredential) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0..<2 {
            let token = try await accessToken(for: credential)
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("Zoho-oauthtoken \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(accept, forHTTPHeaderField: "Accept")
            if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
            req.httpBody = body
            req.timeoutInterval = timeout

            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw MailFailure.response }
            if (200..<300).contains(http.statusCode) {
                return (data, http)
            }
            // A timeout or server error after a send POST is not proof of rejection.
            // Provider message text must not turn it into a safe retry.
            if Self.ambiguousPostStatus(method: method, detailedErrors: detailedErrors, status: http.statusCode) {
                let parsed = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                throw MailServerRejection(http: http.statusCode, body: parsed)
            }
            let failure = classifyHTTPError(statusCode: http.statusCode, data: data, email: credential.email)
            if failure == .auth, attempt == 0 {
                // Cached token was revoked/expired early on server; classifyHTTPError already invalidated it.
                continue
            }
            if detailedErrors, failure != .auth, failure != .rate, failure != .network {
                let parsed = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                throw MailServerRejection(http: http.statusCode, body: parsed)
            }
            throw failure
        }
        throw MailFailure.auth
    }

    private func buildURL(path: String, query: [String: String], credential: ZohoOAuthCredential) throws -> URL {
        guard let apiBase = credential.apiBase,
              var comps = URLComponents(url: apiBase.appendingPathComponent(path),
                                        resolvingAgainstBaseURL: false) else { throw MailFailure.response }
        if !query.isEmpty {
            comps.queryItems = query.sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = comps.url else { throw MailFailure.response }
        return url
    }

    /// Calls GET /api/accounts with a raw access token (used during interactive OAuth login discovery).
    func accountsRequest(region: String, accessToken: String) async throws -> [[String: Any]] {
        guard let url = URL(string: "https://mail.\(region)/api/accounts") else { throw MailFailure.response }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Zoho-oauthtoken \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw MailFailure.response }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw MailFailure.auth }
            if http.statusCode == 429 { throw MailFailure.rate }
            if http.statusCode >= 500 { throw MailFailure.network }
            throw MailFailure.response
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailFailure.response
        }
        if let arr = json["data"] as? [[String: Any]] { return arr }
        if let obj = json["data"] as? [String: Any] { return [obj] }
        return []
    }

    /// Calls GET /api/accounts using an existing OAuth credential.
    func discoverAccounts(credential: ZohoOAuthCredential) async throws -> [[String: Any]] {
        guard let url = credential.accountsURL else { throw MailFailure.response }
        let (data, _) = try await authorizedSend(url: url, credential: credential)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailFailure.response
        }
        if let arr = json["data"] as? [[String: Any]] { return arr }
        if let obj = json["data"] as? [String: Any] { return [obj] }
        return []
    }

    /// Calls the Zoho REST API with a Bearer token instead of WebKit cookies.
    /// Mirrors the contract of MailboxAPI.listRequest — returns the inner `data` array.
    func listRequest(path: String, query: [String: String] = [:],
                     credential: ZohoOAuthCredential) async throws -> [[String: Any]] {
        let url = try buildURL(path: path, query: query, credential: credential)
        let (data, _) = try await authorizedSend(url: url, credential: credential)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailFailure.response
        }
        if let arr = json["data"] as? [[String: Any]] { return arr }
        if let obj = json["data"] as? [String: Any]   { return [obj] }
        return []
    }

    /// Calls the Zoho REST API with a Bearer token and returns an object dictionary (from `data` or root).
    func objectRequest(path: String, query: [String: String] = [:],
                       credential: ZohoOAuthCredential) async throws -> [String: Any] {
        let url = try buildURL(path: path, query: query, credential: credential)
        let (data, _) = try await authorizedSend(url: url, credential: credential)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailFailure.response
        }
        if let obj = json["data"] as? [String: Any] { return obj }
        return json
    }

    /// Sends a JSON POST request via Zoho OAuth REST API and returns the unwrapped `data` value.
    @discardableResult
    func postJSON(path: String, query: [String: String] = [:], body: [String: Any],
                  timeout: TimeInterval = 30, detailedErrors: Bool = false,
                  credential: ZohoOAuthCredential) async throws -> Any {
        let url = try buildURL(path: path, query: query, credential: credential)
        let encoded = try JSONSerialization.data(withJSONObject: body)
        let (data, http) = try await authorizedSend(
            url: url,
            method: "POST",
            contentType: "application/json",
            body: encoded,
            timeout: timeout,
            detailedErrors: detailedErrors,
            credential: credential
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if detailedErrors { throw MailServerRejection(http: http.statusCode, body: [:]) }
            throw MailFailure.response
        }
        if let status = json["status"] as? [String: Any], let code = status["code"] as? Int, code != 200 {
            if detailedErrors { throw MailServerRejection(http: http.statusCode, body: json) }
            throw MailFailure.rejected
        }
        return json["data"] ?? json
    }

    /// Sends a JSON PUT request via Zoho OAuth REST API and returns the unwrapped `data` value.
    @discardableResult
    func putJSON(path: String, query: [String: String] = [:], body: [String: Any],
                 credential: ZohoOAuthCredential) async throws -> Any {
        let url = try buildURL(path: path, query: query, credential: credential)
        let encoded = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await authorizedSend(
            url: url,
            method: "PUT",
            contentType: "application/json",
            body: encoded,
            credential: credential
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [String: Any]()
        }
        if let status = json["status"] as? [String: Any], let code = status["code"] as? Int, code != 200 {
            throw MailFailure.rejected
        }
        return json["data"] ?? json
    }

    /// Sends a DELETE request via Zoho OAuth REST API.
    func deleteRequest(path: String, query: [String: String] = [:],
                       credential: ZohoOAuthCredential) async throws {
        let url = try buildURL(path: path, query: query, credential: credential)
        let (data, _) = try await authorizedSend(url: url, method: "DELETE", credential: credential)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let status = json["status"] as? [String: Any],
           let code = status["code"] as? Int, code != 200 {
            throw MailFailure.rejected
        }
    }

    /// Downloads raw binary attachment/inline image bytes via Zoho OAuth REST API.
    func dataRequest(path: String, query: [String: String] = [:],
                     maxBytes: Int = 25 * 1024 * 1024,
                     credential: ZohoOAuthCredential) async throws -> Data {
        let url = try buildURL(path: path, query: query, credential: credential)
        let (data, http) = try await authorizedSend(
            url: url,
            accept: "application/octet-stream",
            timeout: 30,
            credential: credential
        )
        if http.expectedContentLength > 0, http.expectedContentLength > Int64(maxBytes) {
            throw MailFailure.response
        }
        guard data.count <= maxBytes else { throw MailFailure.response }
        return data
    }

    /// Calls PUT /updatemessage with a Bearer token to update message state (trash, spam, read, unread, flag, move, etc.).
    func updateMessage(payload: [String: Any], credential: ZohoOAuthCredential) async throws {
        _ = try await putJSON(path: "updatemessage", body: payload, credential: credential)
    }

    /// Uploads an attachment or inline image using Zoho Mail's OAuth multipart upload endpoint:
    /// `POST /api/accounts/{id}/messages/attachments?uploadType=multipart&isInline={true|false}`
    func uploadAttachment(data: Data, fileName: String, isInline: Bool,
                          credential: ZohoOAuthCredential) async throws -> [String: String] {
        let maxBytes = isInline ? MailBodyPolicy.maximumImageBytes : 25 * 1024 * 1024
        guard data.count <= maxBytes else {
            throw isInline ? MailInlineImageSend.Failure.malformedImage : MailFailure.response
        }
        if isInline, MailRasterImage.mimeType(for: data) == nil {
            throw MailInlineImageSend.Failure.malformedImage
        }
        let cleanName = (fileName as NSString).lastPathComponent
        let boundary = "MailLite-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let mime = isInline ? (MailRasterImage.mimeType(for: data) ?? "application/octet-stream") : "application/octet-stream"
        let body = Self.multipartBody(data: data, fileName: cleanName, mimeType: mime, boundary: boundary)
        let url = try buildURL(
            path: "messages/attachments",
            query: ["uploadType": "multipart", "isInline": isInline ? "true" : "false"],
            credential: credential
        )
        let (respData, http) = try await authorizedSend(
            url: url,
            method: "POST",
            contentType: "multipart/form-data; boundary=\(boundary)",
            body: body,
            timeout: 60,
            detailedErrors: true,
            credential: credential
        )
        guard let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw MailServerRejection(http: http.statusCode, body: [:])
        }
        if let status = json["status"] as? [String: Any], let code = status["code"] as? Int, code != 200 {
            throw MailServerRejection(http: http.statusCode, body: json)
        }
        let rawData = json["data"] ?? json
        let row: [String: Any]?
        if let dict = rawData as? [String: Any] {
            row = dict
        } else if let arr = rawData as? [[String: Any]], let first = arr.first {
            row = first
        } else {
            row = nil
        }
        guard let result = row,
              let storeName = result["storeName"] as? String,
              let path = result["attachmentPath"] as? String,
              let file = result["attachmentName"] as? String else {
            throw MailAPI.uploadShapeFailure(rawData, inline: isInline, requestBytes: data.count)
        }
        if isInline {
            guard let imageURL = result["url"] as? String else {
                throw MailAPI.uploadShapeFailure(rawData, inline: true, requestBytes: data.count)
            }
            return ["storeName": storeName, "attachmentPath": path, "attachmentName": file, "url": imageURL]
        }
        return ["storeName": storeName, "attachmentPath": path, "attachmentName": file]
    }

    nonisolated static func multipartBody(data: Data, fileName: String, mimeType: String, boundary: String) -> Data {
        let safeName = fileName
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"attach\"; filename=\"\(safeName)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// Sends a new email (`POST /messages`) or replies/forwards (`POST /messages/{replyMessageID}`) via OAuth REST API.
    func sendMessage(body: [String: Any], replyMessageID: String? = nil,
                     credential: ZohoOAuthCredential) async throws -> String {
        let path: String
        if let replyMessageID {
            guard Trust.numericID(replyMessageID) != nil else { throw MailFailure.response }
            path = "messages/\(replyMessageID)"
        } else {
            path = "messages"
        }
        let result = try await postJSON(
            path: path,
            body: body,
            timeout: 45,
            detailedErrors: true,
            credential: credential
        )
        return try MailAPI.sentMessageID(result)
    }
}
