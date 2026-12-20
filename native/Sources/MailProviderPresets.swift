import Foundation

enum MailTransportSecurity: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case sslTls = "ssl"
    case startTLS = "starttls"
    case none = "none"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .sslTls: return "SSL / TLS"
        case .startTLS: return "STARTTLS"
        case .none: return "无加密"
        }
    }
}

enum MailAccountKind: String, Codable, Hashable, Sendable {
    case zoho = "zoho"
    case imapSmtp = "imap_smtp"
}

struct IMAPSMTPConfig: Codable, Hashable, Sendable {
    var email: String
    var displayName: String = ""
    var username: String = ""
    var imapHost: String
    var imapPort: Int = 993
    var imapSecurity: MailTransportSecurity = .sslTls
    var smtpHost: String
    var smtpPort: Int = 465
    var smtpSecurity: MailTransportSecurity = .sslTls
    var smtpUsername: String = ""

    var effectiveUsername: String {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? email.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    var effectiveSMTPUsername: String {
        let trimmed = smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? effectiveUsername : trimmed
    }

    /// Preserve the link between this account ID and its mailbox data.
    func sameIncomingMailbox(as other: IMAPSMTPConfig) -> Bool {
        originURL == other.originURL && effectiveUsername == other.effectiveUsername &&
            email.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(other.email.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    var originURL: URL {
        let cleanHost = imapHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let safeHost = cleanHost.isEmpty ? "imap.local" : cleanHost
        let scheme = imapSecurity == .sslTls ? "imaps" : "imap"
        return URL(string: "\(scheme)://\(safeHost):\(imapPort)") ?? URL(string: "imaps://imap.local:993")!
    }
}

struct MailProviderPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let domains: [String]
    let imapHost: String
    let imapPort: Int
    let imapSecurity: MailTransportSecurity
    let smtpHost: String
    let smtpPort: Int
    let smtpSecurity: MailTransportSecurity
    let hint: String

    static let all: [MailProviderPreset] = [
        .init(id: "custom", name: "自定义 IMAP / SMTP", domains: [],
              imapHost: "", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "填写邮件服务商提供的 IMAP 与 SMTP 服务器地址和端口。"),
        .init(id: "zoho_global", name: "Zoho Mail（国际）", domains: ["zoho.com", "zohomail.com"],
              imapHost: "imappro.zoho.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtppro.zoho.com", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "若开启了两步验证，请在 Zoho 账户安全页生成「应用专用密码」。"),
        .init(id: "zoho_cn", name: "Zoho Mail（中国）", domains: ["zoho.com.cn"],
              imapHost: "imappro.zoho.com.cn", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtppro.zoho.com.cn", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "若开启了两步验证，请在 Zoho 中国账户安全页生成「应用专用密码」。"),
        .init(id: "aliyun_qiye", name: "阿里企业邮箱", domains: ["aliyun.com"],
              imapHost: "imap.qiye.aliyun.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.qiye.aliyun.com", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "使用完整企业邮箱地址和客户端密码/安全密码登录。"),
        .init(id: "tencent_exmail", name: "腾讯企业邮箱", domains: ["exmail.qq.com"],
              imapHost: "imap.exmail.qq.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.exmail.qq.com", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "若已开启微信绑定或安全登录，请使用客户端专用密码。"),
        .init(id: "qq", name: "QQ 邮箱", domains: ["qq.com", "foxmail.com"],
              imapHost: "imap.qq.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.qq.com", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "需在 QQ 邮箱网页版「设置 → 账户」中开启 IMAP/SMTP 并获取 16 位授权码。"),
        .init(id: "netease_163", name: "网易 163 邮箱", domains: ["163.com"],
              imapHost: "imap.163.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.163.com", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "需在网易邮箱网页版开启 IMAP/SMTP 服务，密码处填写客户端授权密码。"),
        .init(id: "netease_126", name: "网易 126 邮箱", domains: ["126.com"],
              imapHost: "imap.126.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.126.com", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "需在 126 邮箱网页版开启 IMAP/SMTP 服务，密码处填写客户端授权密码。"),
        .init(id: "gmail", name: "Gmail", domains: ["gmail.com", "googlemail.com"],
              imapHost: "imap.gmail.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.gmail.com", smtpPort: 465, smtpSecurity: .sslTls,
              hint: "需开启 Google 两步验证并使用「应用专用密码」（App Password）。"),
        .init(id: "outlook", name: "Outlook / Hotmail", domains: ["outlook.com", "hotmail.com", "live.com"],
              imapHost: "outlook.office365.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.office365.com", smtpPort: 587, smtpSecurity: .startTLS,
              hint: "个人或组织账号需确认已启用 IMAP/SMTP 访问权限。"),
        .init(id: "icloud", name: "iCloud 邮箱", domains: ["icloud.com", "me.com", "mac.com"],
              imapHost: "imap.mail.me.com", imapPort: 993, imapSecurity: .sslTls,
              smtpHost: "smtp.mail.me.com", smtpPort: 587, smtpSecurity: .startTLS,
              hint: "请在 appleid.apple.com 生成「App 专用密码」作为登录密码。")
    ]

    static func detect(for email: String) -> MailProviderPreset? {
        let lower = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let at = lower.lastIndex(of: "@") else { return nil }
        let domain = String(lower[lower.index(after: at)...])
        return all.first { $0.domains.contains(domain) }
    }
}
