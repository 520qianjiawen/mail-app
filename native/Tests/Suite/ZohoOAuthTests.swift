import Foundation

func runZohoOAuthTests(_ require: (@autoclosure () -> Bool, String) -> Void) {
    // 1. In-memory ZohoOAuthStore CRUD & case-insensitive lookup
    let store = ZohoOAuthStore(service: "local.mail-lite.test.\(UUID().uuidString)", useKeychain: false)
    let cred = ZohoOAuthCredential(
        clientID: "1000.TESTCLIENTID",
        clientSecret: "test-secret-value",
        refreshToken: "1000.test-refresh-token",
        accountID: "1234567890",
        email: "Sales@Example.COM",
        region: "zoho.com"
    )
    let saved = try? store.save(cred)
    require(saved != nil, "ZohoOAuthStore saves credential to in-memory cache")
    let fetched = store.find(email: "sales@example.com")
    require(fetched?.email == "sales@example.com" && fetched?.accountID == "1234567890", "ZohoOAuthStore finds credential case-insensitively")
    require(fetched?.regionID == "global", "zoho.com maps to global regionID")
    require(store.all().count == 1, "ZohoOAuthStore lists saved credentials")

    let cnCred = ZohoOAuthCredential(
        clientID: "1000.TESTCLIENTID",
        clientSecret: "test-secret-value",
        refreshToken: "1000.cn-refresh-token",
        accountID: "9876543210",
        email: "cn@example.cn",
        region: "zoho.com.cn"
    )
    let savedCN = try? store.save(cnCred)
    require(savedCN != nil, "ZohoOAuthStore saves second region credential")
    let expectedCNRegionID = Region.all.first { $0.domain == "zoho.com.cn" }?.id ?? "global"
    require(store.find(email: "cn@example.cn")?.regionID == expectedCNRegionID, "zoho.com.cn maps to expected regionID")
    require(store.delete(email: "SALES@example.com"), "ZohoOAuthStore deletes credential case-insensitively")
    require(store.find(email: "sales@example.com") == nil, "deleted credential is no longer found")
    require(store.all().count == 1, "deleting one account preserves other OAuth accounts")

    // 2. ZohoOAuthLogin URL generation, state generation & DC detection
    let state1 = ZohoOAuthLogin.generateState()
    let state2 = ZohoOAuthLogin.generateState()
    require(state1.count >= 32 && state1 != state2, "OAuth state token is random and non-empty")

    let authURL = ZohoOAuthLogin.authorizeURL(clientID: "1000.ABC", state: state1, regionDomain: "zoho.com")
    require(authURL != nil, "OAuth authorizeURL builds valid URL")
    let authString = authURL?.absoluteString ?? ""
    require(authString.hasPrefix("https://accounts.zoho.com/oauth/v2/auth?"), "authorizeURL targets Zoho accounts host")
    require(authString.contains("client_id=1000.ABC"), "authorizeURL includes client_id")
    require(authString.contains("access_type=offline"), "authorizeURL requests offline refresh token")
    require(authString.contains("prompt=consent"), "authorizeURL forces consent for refresh token")
    require(authString.contains("state=\(state1)"), "authorizeURL includes CSRF state")
    require(authString.contains("ZohoMail.messages.ALL"), "authorizeURL requests messages scope")

    require(ZohoOAuthLogin.regionDomain(fromAccountsServer: "https://accounts.zoho.com.cn") == "zoho.com.cn", "accounts-server detects China DC")
    require(ZohoOAuthLogin.regionDomain(fromAccountsServer: "https://accounts.zoho.eu/") == "zoho.eu", "accounts-server detects EU DC")
    require(ZohoOAuthLogin.regionDomain(fromAccountsServer: "https://accounts.zoho.in") == "zoho.in", "accounts-server detects India DC")
    require(ZohoOAuthLogin.regionDomain(fromAccountsServer: "https://accounts.zoho.com") == "zoho.com", "accounts-server detects US/Global DC")
    require(ZohoOAuthLogin.regionDomain(fromAccountsServer: "https://evil.example.com") == "zoho.com", "accounts-server ignores non-Zoho hosts and falls back to default DC")

    // 3. Loopback HTTP callback parser
    let validReq = "GET /oauth/callback?code=1000.code123&state=\(state1)&accounts-server=https%3A%2F%2Faccounts.zoho.eu HTTP/1.1\r\nHost: 127.0.0.1:53682\r\n\r\n"
    let parsed = ZohoOAuthLogin.parseCallbackRequest(validReq)
    require(parsed?.code == "1000.code123", "callback parser extracts authorization code")
    require(parsed?.state == state1, "callback parser extracts state")
    require(parsed?.accountsServer == "https://accounts.zoho.eu", "callback parser decodes accounts-server")
    require(parsed?.error == nil, "valid callback has no error")

    let errReq = "GET /oauth/callback?error=access_denied&state=\(state1) HTTP/1.1\r\nHost: 127.0.0.1:53682\r\n\r\n"
    let parsedErr = ZohoOAuthLogin.parseCallbackRequest(errReq)
    require(parsedErr?.error == "access_denied" && parsedErr?.code == nil, "callback parser extracts OAuth error")
    require(ZohoOAuthLogin.parseCallbackRequest("GET /favicon.ico HTTP/1.1\r\n\r\n") == nil, "callback parser ignores unrelated paths")

    // 4. Multipart upload body builder
    let payload = Data("hello-attachment".utf8)
    let multipart = ZohoOAuthManager.multipartBody(data: payload, fileName: "quote \"1\".pdf", mimeType: "application/pdf", boundary: "BoundaryTest123")
    let multipartText = String(data: multipart, encoding: .utf8) ?? ""
    require(multipartText.contains("--BoundaryTest123\r\n"), "multipart body opens with boundary")
    require(multipartText.contains("name=\"attach\""), "multipart body uses Zoho attach field name")
    require(multipartText.contains("filename=\"quote _1_.pdf\""), "multipart body sanitizes filename quotes")
    require(multipartText.contains("Content-Type: application/pdf"), "multipart body sets content type")
    require(multipartText.contains("hello-attachment"), "multipart body embeds payload bytes")
    require(multipartText.contains("--BoundaryTest123--\r\n"), "multipart body closes with boundary")
}
