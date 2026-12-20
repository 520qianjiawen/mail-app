import AppKit
import Foundation
import Security
import WebKit

enum ZohoOAuthLoginError: LocalizedError, Equatable {
    case notConfigured
    case portBusy(UInt16)
    case cancelled
    case invalidState
    case providerError(String)
    case tokenExchangeFailed(String)
    case accountDiscoveryFailed

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置 Zoho OAuth 客户端（请在设置中填写 Server-based Client ID 与 Client Secret）"
        case .portBusy(let port):
            return "本机回调端口 127.0.0.1:\(port) 被占用，请稍后重试"
        case .cancelled:
            return "已取消或等待登录授权超时"
        case .invalidState:
            return "OAuth 授权校验失败（state 不匹配），请重试"
        case .providerError(let message):
            return "Zoho 授权失败：\(message)"
        case .tokenExchangeFailed(let detail):
            return detail.isEmpty ? "换取 Zoho 访问令牌失败，请重试" : "换取 Zoho 访问令牌失败：\(detail)"
        case .accountDiscoveryFailed:
            return "已获得授权，但未能从 Zoho 读取邮箱账号信息"
        }
    }
}

struct ZohoOAuthCallbackPayload: Equatable, Sendable {
    let code: String?
    let state: String?
    let accountsServer: String?
    let location: String?
    let error: String?
}

struct ZohoOAuthLoginResult: Sendable {
    let credential: ZohoOAuthCredential
    let accessToken: String
    let expiresIn: TimeInterval
}

/// Handles interactive Zoho OAuth 2.0 login in a fresh, non-persistent (ephemeral)
/// in-app WebKit window so every click always shows the Zoho sign-in page without
/// inheriting cookies from the system browser or previous accounts.
enum ZohoOAuthLogin {
    static func generateState() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    static func authorizeURL(
        clientID: String,
        redirectURI: String = ZohoOAuthAppConfig.redirectURI,
        scope: String = ZohoOAuthAppConfig.scopes,
        state: String,
        regionDomain: String = "zoho.com"
    ) -> URL? {
        let domain = Region.all.first { $0.domain.caseInsensitiveCompare(regionDomain) == .orderedSame }?.domain ?? "zoho.com"
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "accounts.\(domain)"
        comps.path = "/oauth/v2/auth"
        comps.queryItems = [
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "state", value: state)
        ]
        return comps.url
    }

    /// Resolves the Zoho datacenter domain (e.g. `zoho.com`, `zoho.com.cn`, `zoho.eu`)
    /// from the `accounts-server` URL or `location` query parameter returned in the OAuth callback.
    static func regionDomain(fromAccountsServer accountsServer: String?, location: String? = nil) -> String {
        if let raw = accountsServer?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw),
           url.scheme?.lowercased() == "https",
           let host = url.host?.lowercased() {
            if let matched = Region.all.first(where: { host == "accounts.\($0.domain)" }) {
                return matched.domain
            }
        }
        if let loc = location?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            switch loc {
            case "us", "com": return "zoho.com"
            case "cn": return "zoho.com.cn"
            case "eu": return "zoho.eu"
            case "in": return "zoho.in"
            case "au": return "zoho.com.au"
            case "jp": return "zoho.jp"
            case "ca": return "zohocloud.ca"
            case "sa": return "zoho.sa"
            case "ae": return "zoho.ae"
            case "sg": return "zoho.sg"
            default: break
            }
        }
        return "zoho.com"
    }

    static func parseCallbackURL(
        _ url: URL,
        expectedHost: String = ZohoOAuthAppConfig.callbackHost,
        expectedPort: Int = Int(ZohoOAuthAppConfig.callbackPort),
        expectedPath: String = ZohoOAuthAppConfig.callbackPath
    ) -> ZohoOAuthCallbackPayload? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme?.lowercased() == "http",
              comps.host?.lowercased() == expectedHost.lowercased(),
              comps.port == expectedPort,
              comps.path == expectedPath else {
            return nil
        }
        let items = comps.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value
        }
        return ZohoOAuthCallbackPayload(
            code: value("code"),
            state: value("state"),
            accountsServer: value("accounts-server"),
            location: value("location"),
            error: value("error")
        )
    }

    static func parseCallbackRequest(
        _ rawRequest: String,
        expectedPath: String = ZohoOAuthAppConfig.callbackPath
    ) -> ZohoOAuthCallbackPayload? {
        guard let firstLine = rawRequest.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).first else {
            return nil
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else { return nil }
        let target = String(parts[1])
        guard let url = URL(string: "http://\(ZohoOAuthAppConfig.callbackHost):\(ZohoOAuthAppConfig.callbackPort)\(target)") else {
            return nil
        }
        return parseCallbackURL(url, expectedPath: expectedPath)
    }

    /// Runs the full interactive Zoho OAuth login flow in an isolated ephemeral WebKit window
    /// and persists the resulting credential in Keychain.
    @MainActor
    static func authenticate(
        clientID: String = ZohoOAuthAppConfig.clientID,
        clientSecret: String = ZohoOAuthAppConfig.clientSecret,
        initialRegionDomain: String = "zoho.com",
        timeout: TimeInterval = 300
    ) async throws -> ZohoOAuthLoginResult {
        let cid = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let csec = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cid.isEmpty, !csec.isEmpty else {
            throw ZohoOAuthLoginError.notConfigured
        }

        let state = generateState()
        guard let authURL = authorizeURL(
            clientID: cid,
            redirectURI: ZohoOAuthAppConfig.redirectURI,
            scope: ZohoOAuthAppConfig.scopes,
            state: state,
            regionDomain: initialRegionDomain
        ) else {
            throw ZohoOAuthLoginError.notConfigured
        }

        let session = ZohoOAuthWebSession()
        let callback = try await session.authenticate(url: authURL, timeout: timeout)
        if let err = callback.error, !err.isEmpty {
            throw ZohoOAuthLoginError.providerError(err)
        }
        guard callback.state == state else {
            throw ZohoOAuthLoginError.invalidState
        }
        guard let code = callback.code, !code.isEmpty else {
            throw ZohoOAuthLoginError.tokenExchangeFailed("回调缺少授权码")
        }

        let region = regionDomain(fromAccountsServer: callback.accountsServer, location: callback.location)
        let exchanged = try await exchangeCode(
            code: code,
            region: region,
            clientID: cid,
            clientSecret: csec,
            redirectURI: ZohoOAuthAppConfig.redirectURI
        )

        let accounts = try await ZohoOAuthManager.shared.accountsRequest(region: region, accessToken: exchanged.accessToken)
        let primary = accounts.first { ($0["isDefaultAccount"] as? Bool) == true } ?? accounts.first
        guard let accountID = Trust.numericID(primary?["accountId"]),
              let email = MailAddresses.extract(Trust.text(primary?["primaryEmailAddress"], limit: 320)).first else {
            throw ZohoOAuthLoginError.accountDiscoveryFailed
        }

        let credential = try ZohoOAuthStore.shared.save(ZohoOAuthCredential(
            clientID: cid,
            clientSecret: csec,
            refreshToken: exchanged.refreshToken,
            accountID: accountID,
            email: email,
            region: region
        ))
        await ZohoOAuthManager.shared.primeToken(exchanged.accessToken, for: credential.email, expiresIn: exchanged.expiresIn)
        return ZohoOAuthLoginResult(credential: credential, accessToken: exchanged.accessToken, expiresIn: exchanged.expiresIn)
    }

    private struct TokenExchangeResponse {
        let accessToken: String
        let refreshToken: String
        let expiresIn: TimeInterval
    }

    private static func exchangeCode(
        code: String,
        region: String,
        clientID: String,
        clientSecret: String,
        redirectURI: String
    ) async throws -> TokenExchangeResponse {
        guard let tokenURL = URL(string: "https://accounts.\(region)/oauth/v2/token") else {
            throw ZohoOAuthLoginError.tokenExchangeFailed("无效的数据中心地址")
        }
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "client_secret", value: clientSecret),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code", value: code)
        ]
        guard let encoded = form.percentEncodedQuery else {
            throw ZohoOAuthLoginError.tokenExchangeFailed("参数编码失败")
        }
        req.httpBody = Data(encoded.utf8)
        req.timeoutInterval = 20

        let (data, resp) = try await URLSession.shared.data(for: req)
        let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ZohoOAuthLoginError.tokenExchangeFailed("HTTP \(statusCode)")
        }
        if let err = json["error"] as? String, !err.isEmpty {
            let desc = (json["error_description"] as? String) ?? err
            throw ZohoOAuthLoginError.tokenExchangeFailed(desc)
        }
        guard let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            throw ZohoOAuthLoginError.tokenExchangeFailed("未返回 access_token")
        }
        guard let refreshToken = json["refresh_token"] as? String, !refreshToken.isEmpty else {
            throw ZohoOAuthLoginError.tokenExchangeFailed("未返回 refresh_token，请确认已允许离线访问")
        }
        let expiresIn = Double(String(describing: json["expires_in"] ?? "3600")) ?? 3600
        return TokenExchangeResponse(accessToken: accessToken, refreshToken: refreshToken, expiresIn: expiresIn)
    }
}

// MARK: - Ephemeral In-App OAuth Login Window

/// Presents an isolated `WKWebsiteDataStore.nonPersistent()` WebKit window for Zoho OAuth.
/// Zero cookies are carried in or saved out, so every login starts fresh at Zoho's sign-in page
/// and automatically closes once the loopback redirect callback is intercepted.
@MainActor
private final class ZohoOAuthWebSession: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private let webView: WKWebView
    private var window: NSWindow?
    private var statusLabel: NSTextField?
    private var hostLabel: NSTextField?
    private var spinner: NSProgressIndicator?
    private var timeoutTimer: Timer?
    private var continuation: CheckedContinuation<ZohoOAuthCallbackPayload, Error>?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.isFraudulentWebsiteWarningEnabled = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setAccessibilityLabel("Zoho OAuth 登录")
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    }

    func authenticate(url: URL, timeout: TimeInterval) async throws -> ZohoOAuthCallbackPayload {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Zoho OAuth 登录"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.minSize = NSSize(width: 440, height: 540)

        let bar = NSVisualEffectView()
        bar.material = .headerView
        bar.blendingMode = .withinWindow

        let back = NSButton(image: NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "后退") ?? NSImage(), target: self, action: #selector(goBack))
        let reload = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新") ?? NSImage(), target: self, action: #selector(reloadPage))
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelLogin))
        back.bezelStyle = .accessoryBarAction
        reload.bezelStyle = .accessoryBarAction
        cancel.bezelStyle = .accessoryBarAction

        let host = NSTextField(labelWithString: url.host ?? "accounts.zoho.com")
        host.font = .systemFont(ofSize: 11)
        host.textColor = .secondaryLabelColor
        host.lineBreakMode = .byTruncatingMiddle

        let status = NSTextField(labelWithString: "独立无痕登录会话")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle

        let progress = NSProgressIndicator()
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [back, reload, host, spacer, progress, status, cancel])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        bar.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(bar)
        container.addSubview(webView)
        bar.translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.topAnchor.constraint(equalTo: container.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 38),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        win.contentView = container
        win.center()
        self.window = win
        self.statusLabel = status
        self.hostLabel = host
        self.spinner = progress

        webView.load(URLRequest(url: url))
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                self.continuation = cont
                self.timeoutTimer?.invalidate()
                self.timeoutTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
                    Task { @MainActor in self?.finish(with: .failure(ZohoOAuthLoginError.cancelled)) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(with: .failure(ZohoOAuthLoginError.cancelled))
            }
        }
    }

    private func finish(with result: Result<ZohoOAuthCallbackPayload, Error>) {
        timeoutTimer?.invalidate()
        timeoutTimer = nil
        if let win = window {
            win.delegate = nil
            win.orderOut(nil)
            win.contentView = nil
            win.close()
        }
        window = nil
        statusLabel = nil
        hostLabel = nil
        spinner = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        if webView.superview != nil { webView.removeFromSuperview() }
        let cont = continuation
        continuation = nil
        cont?.resume(with: result)
    }

    @objc private func goBack() { if webView.canGoBack { webView.goBack() } }
    @objc private func reloadPage() { webView.reload() }
    @objc private func cancelLogin() { finish(with: .failure(ZohoOAuthLoginError.cancelled)) }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        finish(with: .failure(ZohoOAuthLoginError.cancelled))
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if let payload = ZohoOAuthLogin.parseCallbackURL(url) {
            decisionHandler(.cancel)
            finish(with: .success(payload))
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if ["https", "about", "blob", "data"].contains(scheme) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        spinner?.startAnimation(nil)
        statusLabel?.stringValue = "正在加载…"
        hostLabel?.stringValue = webView.url?.host ?? ""
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        hostLabel?.stringValue = webView.url?.host ?? ""
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        spinner?.stopAnimation(nil)
        hostLabel?.stringValue = webView.url?.host ?? ""
        statusLabel?.stringValue = "请登录并点击允许授权"
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        spinner?.stopAnimation(nil)
        if (error as NSError).code == NSURLErrorCancelled { return }
        statusLabel?.stringValue = "加载失败：\(error.localizedDescription)"
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        spinner?.stopAnimation(nil)
        if (error as NSError).code == NSURLErrorCancelled { return }
        statusLabel?.stringValue = "无法打开：\(error.localizedDescription)"
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
           ["http", "https"].contains((url.scheme ?? "").lowercased()) {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "好")
        if let win = window { alert.beginSheetModal(for: win) { _ in completionHandler() } }
        else { alert.runModal(); completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        if let win = window {
            alert.beginSheetModal(for: win) { response in completionHandler(response == .alertFirstButtonReturn) }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = prompt
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        if let win = window {
            alert.beginSheetModal(for: win) { response in
                completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
            }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }
}
