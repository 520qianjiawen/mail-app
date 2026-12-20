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

    var sources = ["energycle.com", "rumtoo.com", "recyclemachine.net"].map { Source(domain: $0) }
    var mailboxes: [String: Mailbox] = [:]
    static let externalAccountID = "atlas-external-import"

    var sourceNames: [String] { sources.filter(\.active).map(\.domain) }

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

    /// Explicit form hostname wins. A present but unrecognized or inactive
    /// source deliberately stays unknown rather than being reassigned.
    func category(submission: String, mailbox: String?, original: String) -> String {
        if !submission.isEmpty {
            guard let url = URLComponents(string: submission),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil, let raw = url.host,
                  let host = Self.hostname(raw),
                  let site = source(for: host), site.active
            else { return AtlasIntake.unknown }
            return site.domain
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
        return normalized
    }

    private static func validAccountID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && id != externalAccountID &&
            id.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

enum AtlasConfigurationError: LocalizedError {
    case invalid
    var errorDescription: String? { "请检查站点域名、别名是否有效且不重复，以及邮箱范围设置。" }
}
