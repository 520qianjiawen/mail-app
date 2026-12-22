import Foundation

struct AtlasConfiguration: Codable, Sendable, Equatable {
    struct Source: Identifiable, Codable, Sendable, Equatable {
        var id = UUID()
        var domain: String
        var aliases: [String] = []
        var accountIDs: Set<String> = []
        var active = true
        var allowSubdomains = true
    }

    struct Mailbox: Codable, Sendable, Equatable {
        var included = false
        var autoIntakeSince: Date?
    }

    var sources: [Source] = []
    var mailboxes: [String: Mailbox] = [:]
    /// Optional industry/product keywords used to shortlist potential inquiry emails.
    var productKeywords: [String]? = nil
    static let externalAccountID = "atlas-external-import"

    var sourceNames: [String] { sources.filter(\.active).map(\.domain) }
    var activeProductKeywords: [String] {
        (productKeywords ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func includes(_ accountID: String) -> Bool {
        accountID == Self.externalAccountID || mailboxes[accountID]?.included == true
    }

    mutating func setIncluded(_ included: Bool, accountID: String) {
        guard !accountID.isEmpty, accountID != Self.externalAccountID else { return }
        var mailbox = mailboxes[accountID] ?? Mailbox()
        mailbox.included = included
        if !included { mailbox.autoIntakeSince = nil }
        mailboxes[accountID] = mailbox
    }

    mutating func setAutoIntake(_ on: Bool, accountID: String, now: Date = Date()) {
        guard accountID != Self.externalAccountID, var mailbox = mailboxes[accountID], mailbox.included else { return }
        mailbox.autoIntakeSince = on ? (mailbox.autoIntakeSince ?? now) : nil
        mailboxes[accountID] = mailbox
    }

    /// Caller must independently verify Inbox, incoming direction and not a
    /// bounce/list/automatic reply. Never bulk process already cached mail.
    func allowsAutomatic(_ accountID: String, receivedAt: Date, now: Date = Date()) -> Bool {
        guard accountID != Self.externalAccountID, receivedAt <= now,
              let mailbox = mailboxes[accountID], mailbox.included,
              let since = mailbox.autoIntakeSince else { return false }
        return receivedAt >= since
    }

    static func hostname(_ input: String) -> String? {
        let domain = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard domain.utf8.count <= 253,
              domain.range(of: #"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$"#,
                           options: .regularExpression) != nil else { return nil }
        return domain
    }

    private func source(for host: String) -> Source? {
        var best: (Source, Int)?
        for source in sources {
            for suffix in [source.domain] + source.aliases {
                guard host == suffix || (source.allowSubdomains && host.hasSuffix("." + suffix)) else { continue }
                if suffix.count > (best?.1 ?? 0) { best = (source, suffix.count) }
            }
        }
        return best?.0
    }

    private static let publicMailDomains: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "live.com", "msn.com",
        "icloud.com", "me.com", "mac.com", "yahoo.com", "yahoo.co.uk", "yahoo.co.jp", "ymail.com",
        "qq.com", "foxmail.com", "163.com", "126.com", "yeah.net", "sina.com", "sina.cn",
        "sohu.com", "aliyun.com", "zoho.com", "zoho.com.cn", "zoho.eu", "zoho.in", "zohomail.com",
        "proton.me", "protonmail.com", "aol.com", "mail.com", "gmx.com", "gmx.de", "web.de",
        "yandex.com", "yandex.ru", "mail.ru"
    ]

    /// Extracts the company domain from a mailbox address, skipping common public webmail hosts.
    static func businessDomain(fromEmail raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let at = trimmed.lastIndex(of: "@") else { return nil }
        let candidate = String(trimmed[trimmed.index(after: at)...])
        guard let domain = hostname(candidate), !publicMailDomains.contains(domain) else { return nil }
        return domain
    }

    func effectiveSourceNames(extraDomains: Set<String>) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for domain in sourceNames + extraDomains.sorted() {
            let lower = domain.lowercased()
            if seen.insert(lower).inserted { result.append(lower) }
        }
        return result
    }

    /// Explicit form hostname wins. A present but unrecognized or inactive
    /// source deliberately stays unknown rather than being reassigned.
    func category(submission: String, mailbox: String?, original: String, extraDomains: Set<String> = []) -> String {
        if !submission.isEmpty {
            guard let url = URLComponents(string: submission),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil, let raw = url.host,
                  let host = Self.hostname(raw)
            else { return AtlasIntake.unknown }
            if let site = source(for: host) {
                return site.active ? site.domain : AtlasIntake.unknown
            }
            if let inferred = extraDomains.filter({ host == $0 || host.hasSuffix("." + $0) })
                .max(by: { $0.count < $1.count }) {
                return inferred
            }
            return AtlasIntake.unknown
        }
        if let mailbox, includes(mailbox) {
            let matches = sources.filter { $0.active && $0.accountIDs.contains(mailbox) }
            if matches.count == 1 { return matches[0].domain }
            if matches.count > 1 { return AtlasIntake.unknown }
        }
        return original == AtlasIntake.direct ? AtlasIntake.direct : AtlasIntake.unknown
    }

    func validated() throws -> Self {
        guard sources.count <= 100, mailboxes.count <= 500,
              Set(sources.map(\.id)).count == sources.count else { throw AtlasConfigurationError.invalid }
        var normalized = self
        var names = Set<String>()
        for i in normalized.sources.indices {
            let previous = normalized.sources[i]
            guard let domain = Self.hostname(previous.domain), names.insert(domain).inserted,
                  previous.aliases.count <= 30, previous.accountIDs.count <= 500,
                  previous.accountIDs.allSatisfy(Self.validAccountID)
            else { throw AtlasConfigurationError.invalid }
            var aliases: [String] = []
            for input in previous.aliases {
                guard let alias = Self.hostname(input), names.insert(alias).inserted else { throw AtlasConfigurationError.invalid }
                aliases.append(alias)
            }
            normalized.sources[i].domain = domain
            normalized.sources[i].aliases = aliases
        }
        for (id, mailbox) in normalized.mailboxes {
            guard Self.validAccountID(id), mailbox.included || mailbox.autoIntakeSince == nil,
                  mailbox.autoIntakeSince?.timeIntervalSinceReferenceDate.isFinite ?? true
            else { throw AtlasConfigurationError.invalid }
        }
        if let rawKeywords = normalized.productKeywords {
            var seen = Set<String>()
            var cleaned: [String] = []
            for raw in rawKeywords {
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.isEmpty { continue }
                guard value.count <= 80, value.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw AtlasConfigurationError.invalid
                }
                if seen.insert(value.lowercased()).inserted {
                    cleaned.append(value)
                }
            }
            guard cleaned.count <= 100 else { throw AtlasConfigurationError.invalid }
            normalized.productKeywords = cleaned.isEmpty ? nil : cleaned
        }
        return normalized
    }

    private static func validAccountID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && id != externalAccountID &&
            id.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

enum AtlasConfigurationError: LocalizedError {
    case invalid
    var errorDescription: String? { "请检查站点域名、别名是否有效且不重复，以及关键词与邮箱范围设置。" }
}
