import Foundation

struct AtlasSentReply: Equatable, Sendable {
    let account: String
    var date: Date
    var identifiers: Set<String>
    var sourceKeys: Set<String> = []
    var parentIDs: Set<String> = []
    var threadID: String?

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
                reply.threadID = reply.threadID ?? prior.threadID
            }
            for alias in reply.identifiers { aliases[reply.account, default: [:]][alias] = index }
            rows[index] = reply
        }
        return rows.keys.sorted().compactMap { rows[$0] }
    }
}

struct AtlasReplyBuckets {
    var firstByAccount: [String: Set<UUID>] = [:]
    var followupByAccount: [String: Set<UUID>] = [:]

    static func classify(_ replies: [AtlasSentReply], today: DateInterval,
                         links: [String: [String: Set<UUID>]], originals: [String: [String: Set<String>]],
                         threads: [String: [String: Set<String>]]) -> Self {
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
            // A single outgoing reply cannot be confidently assigned to multiple inquiries.
            guard linked.count == 1, let id = linked.first else { continue }
            for alias in reply.identifiers where alias.hasPrefix("rfc:") {
                resolvedSentIDs[reply.account, default: [:]][String(alias.dropFirst(4)), default: []].insert(id)
            }
            let isFirst = previouslyReplied.insert(id).inserted
            guard reply.date >= today.start, reply.date < today.end else { continue }
            if isFirst { result.firstByAccount[reply.account, default: []].insert(id) }
            else { result.followupByAccount[reply.account, default: []].insert(id) }
        }
        return result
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

    init(replyCount: Int?, inquiries: Int, followups: Int, checking: Bool, partial: Bool) {
        let unknown = checking ? "统计中" : "待核对"
        let isUnverified = replyCount == nil || partial
        replies = isUnverified && (replyCount ?? 0) == 0 ? unknown :
            (partial ? "≥" : "") + (replyCount ?? 0).formatted()
        self.inquiries = isUnverified && inquiries == 0 ? unknown : inquiries.formatted()
        self.followups = isUnverified && followups == 0 ? unknown :
            (isUnverified ? "≥" : "") + followups.formatted()
    }
}
