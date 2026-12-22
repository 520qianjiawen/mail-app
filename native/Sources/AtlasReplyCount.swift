import Foundation

struct AtlasSentReply: Equatable, Sendable {
    let account: String
    var date: Date
    var identifiers: Set<String>
    var sourceKeys: Set<String> = []
    var parentIDs: Set<String> = []
    var threadID: String?
    var recipients: Set<String> = []

    static func ids(_ header: String?) -> Set<String> {
        guard let header, header.utf8.count <= 8192 else { return [] }
        let regex = try! NSRegularExpression(pattern: #"<[^<>\s@]+@[^<>\s@]+>"#)
        return Set(regex.matches(in: header, range: NSRange(header.startIndex..., in: header)).compactMap {
            Range($0.range, in: header).map { String(header[$0]) }
        })
    }

    static func unique(_ input: [Self], in day: DateInterval, through now: Date) -> [Self] {
        var rows: [Int: Self] = [:]
        var aliases: [String: [String: Int]] = [:]
        for (index, candidate) in input.enumerated() where candidate.date >= day.start && candidate.date < day.end && candidate.date <= now {
            var reply = candidate
            let matches = Set(reply.identifiers.compactMap { aliases[reply.account]?[$0] })
            for match in matches.sorted() {
                guard let prior = rows.removeValue(forKey: match) else { continue }
                reply.date = min(prior.date, reply.date)
                reply.identifiers.formUnion(prior.identifiers)
                reply.sourceKeys.formUnion(prior.sourceKeys)
                reply.parentIDs.formUnion(prior.parentIDs)
                reply.recipients.formUnion(prior.recipients)
                reply.threadID = reply.threadID ?? prior.threadID
            }
            for alias in reply.identifiers { aliases[reply.account, default: [:]][alias] = index }
            rows[index] = reply
        }
        return rows.keys.sorted().compactMap { rows[$0] }
    }
}

struct AtlasInquiryRef: Equatable, Sendable {
    let id: UUID
    let created: Date
}

struct AtlasReplyBuckets {
    var firstByAccount: [String: Set<UUID>] = [:]
    var followupByAccount: [String: Set<UUID>] = [:]
    var unverifiedFirstByAccount: [String: Set<UUID>] = [:]

    static func classify(_ replies: [AtlasSentReply], today: DateInterval,
                         links: [String: [String: Set<UUID>]], originals: [String: [String: Set<String>]],
                         threads: [String: [String: Set<String>]],
                         verifiedFirst: [UUID: Date], verifiedThrough: Date,
                         recipientInquiries: [String: [String: [AtlasInquiryRef]]] = [:]) -> Self {
        var result = Self()
        var previouslyReplied = Set<UUID>()
        var resolvedSentIDs: [String: [String: Set<UUID>]] = [:]
        let ordered = replies.enumerated().sorted {
            $0.element.date == $1.element.date ? $0.offset < $1.offset : $0.element.date < $1.element.date
        }
        for (_, reply) in ordered {
            var keys = reply.sourceKeys
            for parent in reply.parentIDs { keys.formUnion(originals[reply.account]?[parent] ?? []) }
            var linked = Set(keys.flatMap { links[reply.account]?[$0] ?? [] })
            if linked.isEmpty {
                linked = Set(reply.parentIDs.flatMap { resolvedSentIDs[reply.account]?[$0] ?? [] })
            }
            if linked.isEmpty, let thread = reply.threadID {
                linked = Set((threads[reply.account]?[thread] ?? []).flatMap { links[reply.account]?[$0] ?? [] })
            }
            if linked.isEmpty, !reply.recipients.isEmpty {
                let cutoff = reply.date.addingTimeInterval(300)
                for email in reply.recipients {
                    let scoped = (recipientInquiries[reply.account]?[email] ?? []).filter { $0.created <= cutoff }
                    let candidates = scoped.isEmpty
                        ? (recipientInquiries[""]?[email] ?? []).filter { $0.created <= cutoff }
                        : scoped
                    if let latest = candidates.max(by: { $0.created < $1.created }) {
                        linked.insert(latest.id)
                    }
                }
            }
            // A single outgoing reply cannot be confidently assigned to multiple inquiries.
            guard linked.count == 1, let id = linked.first else { continue }
            for alias in reply.identifiers where alias.hasPrefix("rfc:") {
                resolvedSentIDs[reply.account, default: [:]][String(alias.dropFirst(4)), default: []].insert(id)
            }
            let isFirst = previouslyReplied.insert(id).inserted
            guard reply.date >= today.start, reply.date < today.end else { continue }
            if !isFirst {
                result.followupByAccount[reply.account, default: []].insert(id)
            } else if let opened = verifiedFirst[id], opened <= reply.date, reply.date <= verifiedThrough {
                result.firstByAccount[reply.account, default: []].insert(id)
            } else {
                result.unverifiedFirstByAccount[reply.account, default: []].insert(id)
            }
        }
        return result
    }

    func unverifiedFirstIDs(account: String) -> Set<UUID> {
        account.isEmpty ? Set(unverifiedFirstByAccount.values.flatMap { $0 }) : (unverifiedFirstByAccount[account] ?? [])
    }

    func inquiryIDs(account: String, followup: Bool) -> Set<UUID> {
        let buckets = followup ? followupByAccount : firstByAccount
        return account.isEmpty ? Set(buckets.values.flatMap { $0 }) : (buckets[account] ?? [])
    }
}

struct AtlasReplySnapshot {
    let day: DateInterval
    let replies: [AtlasSentReply]
    let checkedAccounts: Set<String>
    let expectedAccounts: Set<String>
    let buckets: AtlasReplyBuckets
    var evidence: AtlasReplyEvidence? = nil
}

struct AtlasReplyEvidence {
    let day: DateInterval
    let lifetime: UInt64
    let expectedAccounts: Set<String>
    let observed: [AtlasSentReply]
    let historical: [AtlasSentReply]
    let unknownLocalAccounts: Set<String>
    var firstVerifiedThrough: Date? = nil

    func retaining(_ earlier: Self?, checked: Set<String>, valid: Set<String>) -> Self {
        let current = observed.filter { valid.contains($0.account) }
        let history = historical.filter { valid.contains($0.account) }
        let unknown = unknownLocalAccounts.intersection(valid)
        guard let earlier, earlier.day == day, earlier.lifetime == lifetime,
              earlier.expectedAccounts == expectedAccounts else {
            return .init(day: day, lifetime: lifetime, expectedAccounts: expectedAccounts,
                         observed: current, historical: history, unknownLocalAccounts: unknown,
                         firstVerifiedThrough: firstVerifiedThrough)
        }
        let incomplete = expectedAccounts.intersection(valid).subtracting(checked)
        return .init(day: day, lifetime: lifetime, expectedAccounts: expectedAccounts,
                     observed: current + earlier.observed.filter { incomplete.contains($0.account) },
                     historical: history + earlier.historical.filter { valid.contains($0.account) },
                     unknownLocalAccounts: unknown.union(earlier.unknownLocalAccounts.intersection(incomplete)),
                     firstVerifiedThrough: firstVerifiedThrough ?? earlier.firstVerifiedThrough)
    }

    /// Use one sampling time for the mail total and the inquiry classification.
    func normalized(through cutoff: Date) -> (evidence: Self, replies: [AtlasSentReply], linked: [AtlasSentReply]) {
        var replies = AtlasSentReply.unique(observed, in: day, through: cutoff)
        for account in unknownLocalAccounts {
            let server = replies.filter { $0.account == account && $0.identifiers.contains(where: { $0.hasPrefix("remote:") }) }
            let unmatched = replies.filter {
                $0.account == account && $0.identifiers.count == 1 && ($0.identifiers.first?.hasPrefix("local:") == true)
            }
            let omit = Set(unmatched.prefix(server.count).flatMap(\.identifiers))
            replies.removeAll { $0.account == account && !$0.identifiers.isDisjoint(with: omit) }
        }
        let historyWindow = DateInterval(start: .distantPast, end: day.start)
        let savedHistory = AtlasSentReply.unique(historical, in: historyWindow, through: cutoff)
        let all = AtlasSentReply.unique(savedHistory + replies, in: DateInterval(start: .distantPast, end: day.end), through: cutoff)
        let save = AtlasReplyEvidence(day: day, lifetime: lifetime, expectedAccounts: expectedAccounts,
                                     observed: AtlasSentReply.unique(observed, in: day, through: cutoff), historical: savedHistory,
                                     unknownLocalAccounts: unknownLocalAccounts, firstVerifiedThrough: firstVerifiedThrough)
        // A duplicate appearing in Sent today may actually be the same message sent yesterday.
        // Derive the total from the same normalized evidence used by the buckets.
        return (save, all.filter { $0.date >= day.start && $0.date < day.end }, all)
    }

    /// Only today's sent-folder coverage is known complete. An older inquiry never becomes a
    /// confirmed first reply merely because the bounded scan did not find an older message.
    static func verifiableFirstDates(_ dates: [UUID: Date], day: DateInterval, through cutoff: Date?) -> [UUID: Date] {
        guard let cutoff, cutoff >= day.start else { return [:] }
        return dates.filter { _, date in date >= day.start && date < day.end && date <= cutoff }
    }
}

extension AtlasReplySnapshot {
    /// Keep a previous same-day result during a refresh until comparable coverage is available.
    func shouldPublish(over previous: Self?) -> Bool {
        guard let previous, previous.day == day, previous.expectedAccounts == expectedAccounts else { return true }
        return previous.checkedAccounts.isSubset(of: checkedAccounts) &&
            Set(previous.replies.map(\.account)).isSubset(of: Set(replies.map(\.account)))
    }
}

struct AtlasReplyMetricLabels {
    let replies: String
    let inquiries: String
    let followups: String

    init(replyCount: Int?, inquiries: Int, followups: Int, checking: Bool, partial: Bool, unverifiedFirst: Int = 0) {
        let unknown = checking ? "统计中" : "待核对"
        let isUnverified = replyCount == nil || partial
        replies = isUnverified && (replyCount ?? 0) == 0 ? unknown :
            (partial ? "≥" : "") + (replyCount ?? 0).formatted()
        self.inquiries = (isUnverified || unverifiedFirst > 0) && inquiries == 0 ? unknown :
            (unverifiedFirst > 0 ? "≥" : "") + inquiries.formatted()
        self.followups = isUnverified && followups == 0 ? unknown :
            (isUnverified ? "≥" : "") + followups.formatted()
    }
}
