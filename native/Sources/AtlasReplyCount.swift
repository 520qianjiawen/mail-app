import Foundation

struct AtlasSentReply: Equatable, Sendable {
    let account: String
    let date: Date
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
        var rows: [Self] = []
        for var reply in input where reply.date >= day.start && reply.date < day.end && reply.date <= now {
            // Multiple views of one send can contribute different identifiers and linkage evidence.
            var index = 0
            while index < rows.count {
                if rows[index].account == reply.account && !rows[index].identifiers.isDisjoint(with: reply.identifiers) {
                    let prior = rows.remove(at: index)
                    reply.identifiers.formUnion(prior.identifiers)
                    reply.sourceKeys.formUnion(prior.sourceKeys)
                    reply.parentIDs.formUnion(prior.parentIDs)
                    reply.threadID = reply.threadID ?? prior.threadID
                    index = 0
                } else { index += 1 }
            }
            rows.append(reply)
        }
        return rows
    }
}

struct AtlasReplySnapshot {
    let day: DateInterval
    let replies: [AtlasSentReply]
    let checkedAccounts: Set<String>
    let expectedAccounts: Set<String>
    let inquiryIDs: Set<UUID>
}
