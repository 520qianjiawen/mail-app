import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import SQLite3

enum AtlasCountryBadge {
    private static let codes = Set(Locale.Region.isoRegions.map(\.identifier).filter { code in
        code.utf8.count == 2 && code.utf8.allSatisfy { (65...90).contains($0) }
    }).subtracting(["ZZ", "EU", "UN", "QO", "XA", "XB"])

    private static let names: [String: String] = {
        var values: [String: String] = [:]
        var ambiguous = Set<String>()
        for lang in ["en", "zh_Hans", "zh_Hant", "fr", "de", "es", "it", "pt", "ar", "ko", "ja", "pl", "nl", "cs", "hr", "hu", "ro", "ru", "vi", "tr", "id", "th", "uk", "hi"] {
            let locale = Locale(identifier: lang)
            for code in codes {
                guard let raw = locale.localizedString(forRegionCode: code), raw != code else { continue }
                let key = normalized(raw)
                if let previous = values[key], previous != code { ambiguous.insert(key) }
                else { values[key] = code }
            }
        }
        for key in ambiguous { values.removeValue(forKey: key) }
        for (name, code) in ["USA":"US", "U.S.A.":"US", "UK":"GB", "U.K.":"GB", "South Korea":"KR", "巴勒斯坦":"PS",
                             "United States of America":"US", "中国大陆":"CN", "中国香港":"HK", "中国澳门":"MO"] where codes.contains(code) {
            values[normalized(name)] = code
        }
        return values
    }()

    private static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
    }

    static func flag(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 72 else { return nil }
        let upper = text.uppercased()
        guard let code = codes.contains(upper) && text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) })
            ? upper : names[normalized(text)] else { return nil }
        return String(String.UnicodeScalarView(code.utf8.compactMap { UnicodeScalar(0x1F1E6 + Int($0) - 65) }))
    }
}

enum AtlasStage: String, CaseIterable, Codable, Sendable, Identifiable {
    case fresh, qualify, followup, pricing, quoted, negotiation, won, lost
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fresh: return "新询盘"
        case .qualify: return "待补资料"
        case .followup: return "跟进中"
        case .pricing: return "待报价"
        case .quoted: return "已报价"
        case .negotiation: return "洽谈中"
        case .won: return "已成交"
        case .lost: return "已失单"
        }
    }
    var closed: Bool { self == .won || self == .lost }
}

struct AtlasInquiry: Identifiable, Codable, Sendable {
    var id = UUID()
    var contactID = UUID()
    var company = "", name = "", email = "", country = "", website = "", kind = ""
    var title = "", source = "", material = "", capacity = "", equipment = "", photos = ""
    var feed = "", output = "", power = "", budget = "", delivery = "", notes = ""
    var countryIsEstimated: Bool?
    var jobTitle: String?
    var companyAnalysis: String?
    var phone: String?
    var stage: AtlasStage = .fresh
    var starred = false, archived = false
    var created = Date()
    var customer: String { [company, name, email].first { !$0.isEmpty } ?? "未命名客户" }
    var displayTitle: String { AtlasIntake.isGenericFormTitle(title) ? "未提取到询盘主题" : title }
    var active: Bool { !archived && !stage.closed }
}

struct AtlasLink: Identifiable, Codable, Sendable {
    var id: String { key }
    let key: String, account: String, stableID: String, inquiry: UUID, source: String, url: String
    let subject: String, date: Date
    var rfcMessageID: String? = nil
}
struct AtlasFollowup: Identifiable, Codable, Sendable {
    var id = UUID()
    var inquiry: UUID
    var title = "", result = ""
    var due = Date()
    var done = false
}

struct AtlasData: Codable, Sendable {
    var inquiries: [AtlasInquiry] = []
    var links: [AtlasLink] = []
    var followups: [AtlasFollowup] = []
    var history: [AtlasHistory] = []
    var quotes: [AtlasQuote] = []
    var configuration = AtlasConfiguration()

    private enum CodingKeys: String, CodingKey { case inquiries, links, followups, history, quotes, configuration }
    init() {}
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        inquiries = try box.decode([AtlasInquiry].self, forKey: .inquiries)
        links = try box.decode([AtlasLink].self, forKey: .links)
        followups = try box.decode([AtlasFollowup].self, forKey: .followups)
        history = try box.decode([AtlasHistory].self, forKey: .history)
        quotes = try box.decodeIfPresent([AtlasQuote].self, forKey: .quotes) ?? []
        configuration = try (box.decodeIfPresent(AtlasConfiguration.self, forKey: .configuration) ?? AtlasConfiguration()).validated()
    }
    struct AtlasHistory: Codable, Identifiable, Sendable {
        var id = UUID()
        var date = Date()
        var inquiry: UUID
        var text: String
    }
    func inquiry(_ id: UUID) -> AtlasInquiry? { inquiries.first { $0.id == id } }
    func sources(_ row: AtlasInquiry) -> [String] {
        var seen = Set<String>()
        return ([row.source] + links.filter { $0.inquiry == row.id }.map(\.source))
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    func tasks(_ row: AtlasInquiry) -> [AtlasFollowup] {
        followups.filter { $0.inquiry == row.id }.sorted { $0.due < $1.due }
    }
    func dueTasks(now: Date, calendar: Calendar = .current) -> [AtlasFollowup] {
        let today = calendar.startOfDay(for: now)
        return followups.filter { !$0.done && inquiry($0.inquiry)?.active == true && calendar.startOfDay(for: $0.due) <= today }
    }
    mutating func advanceReplied(_ id: UUID) {
        guard let i = inquiries.firstIndex(where: { $0.id == id }),
              inquiries[i].stage == .fresh, !inquiries[i].archived else { return }
        inquiries[i].stage = .followup
        history.append(.init(inquiry: id, text: "已回复：新询盘 → 跟进中"))
    }

    mutating func reconcileRepliedLinks(_ verifiedKeys: Set<String>) {
        let ids = Set(links.lazy.filter { verifiedKeys.contains($0.key) }.map(\.inquiry))
        for id in ids { advanceReplied(id) }
    }

    mutating func save(_ item: AtlasInquiry, link: AtlasLink?, existingOnly: Bool) throws {
        guard !item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AtlasError.invalid }
        if let link {
            guard link.inquiry == item.id else { throw AtlasError.invalid }
            guard !links.contains(where: { $0.key == link.key || ($0.account == link.account && $0.stableID == link.stableID) }) else { throw AtlasError.duplicate }
        }
        if let index = inquiries.firstIndex(where: { $0.id == item.id }) {
            if !existingOnly {
                if item.stage != inquiries[index].stage {
                    history.append(.init(inquiry: item.id, text: "阶段：\(inquiries[index].stage.label) → \(item.stage.label)"))
                }
                inquiries[index] = item
            }
        } else {
            guard !existingOnly else { throw AtlasError.invalid }
            inquiries.append(item)
            history.append(.init(inquiry: item.id, text: "新建询盘"))
        }
        if let link {
            links.append(link)
            history.append(.init(inquiry: item.id, text: "关联邮件 · \(link.source)"))
        }
    }
}

enum AtlasError: LocalizedError {
    case database, unsupported, duplicate, invalid, unavailable
    var errorDescription: String? {
        switch self {
        case .database: return "无法读取或保存 Atlas CRM。请检查磁盘空间和文件权限。"
        case .unsupported: return "此资料库版本无法读取，请用兼容版本打开。"
        case .duplicate: return "邮件已有关联；未重复添加。"
        case .invalid: return "请检查必要字段后重试。"
        case .unavailable: return "原邮件暂不可用；询盘资料仍保留。"
        }
    }
}

// Dedicated, versioned SQLite file. Serialize the read/modify/write in one
// transaction, even if two app instances happen to use the same profile.
actor AtlasStore {
    private let url: URL
    init(url: URL) { self.url = url }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private func sql(_ db: OpaquePointer, _ command: String) throws {
        guard sqlite3_exec(db, command, nil, nil, nil) == SQLITE_OK else { throw AtlasError.database }
    }
    private func stmt<T>(_ db: OpaquePointer, _ sql: String, run: (OpaquePointer) throws -> T) throws -> T {
        var s: OpaquePointer?
        defer { sqlite3_finalize(s) }
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw AtlasError.database }
        return try run(s)
    }
    private func access<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: url.path) {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 { close(fd) }
            else if errno != EEXIST { throw AtlasError.database }
        }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db else { throw AtlasError.database }
        sqlite3_busy_timeout(db, 4000)
        try sql(db, "BEGIN IMMEDIATE")
        do {
            let version: Int32 = try stmt(db, "PRAGMA user_version") {
                guard sqlite3_step($0) == SQLITE_ROW else { throw AtlasError.database }
                return sqlite3_column_int($0, 0)
            }
            guard version <= 1 else { throw AtlasError.unsupported }
            if version == 0 { try sql(db, "CREATE TABLE atlas_state(id INTEGER PRIMARY KEY CHECK(id=1), payload BLOB NOT NULL); PRAGMA user_version=1;") }
            let result = try body(db)
            try sql(db, "COMMIT")
            return result
        } catch {
            try? sql(db, "ROLLBACK")
            throw error
        }
    }
    private func read(_ db: OpaquePointer) throws -> AtlasData {
        try stmt(db, "SELECT payload FROM atlas_state WHERE id=1") {
            let step = sqlite3_step($0)
            if step == SQLITE_DONE { return AtlasData() }
            guard step == SQLITE_ROW, let data = sqlite3_column_blob($0, 0) else { throw AtlasError.database }
            return try JSONDecoder().decode(AtlasData.self, from: Data(bytes: data, count: Int(sqlite3_column_bytes($0, 0))))
        }
    }
    func snapshot() throws -> AtlasData { try access(read) }
    private func persist(_ value: AtlasData, db: OpaquePointer) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= Int(Int32.max) else { throw AtlasError.database }
        try stmt(db, "INSERT INTO atlas_state VALUES(1,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload") { s in
            let code = data.withUnsafeBytes {
                sqlite3_bind_blob(s, 1, $0.baseAddress, Int32($0.count), Self.transient)
            }
            guard code == SQLITE_OK, sqlite3_step(s) == SQLITE_DONE else { throw AtlasError.database }
        }
    }

    func write(_ transform: @Sendable (inout AtlasData) throws -> Void) throws -> AtlasData {
        try access { db in
            var value = try read(db)
            try transform(&value)
            value.configuration = try value.configuration.validated()
            try persist(value, db: db)
            return value
        }
    }

    func backup(to destination: URL) throws {
        let data = try snapshot()
        try AtlasBackup(data: data).save(destination)
    }

    func restore(from source: URL) throws -> (data: AtlasData, rollback: URL) {
        var restored = try AtlasBackup.read(source).data
        // A restored backup is historical. Explicitly re-enable automatic
        // intake after restore, never process a backlog based on old consent.
        for account in Array(restored.configuration.mailboxes.keys) {
            restored.configuration.setAutoIntake(false, accountID: account)
        }
        return try access { db in
            let old = try read(db)
            let folder = url.deletingLastPathComponent().appendingPathComponent("Atlas Backups", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let rollback = folder.appendingPathComponent("before-restore-\(UUID().uuidString).atlasbackup")
            try AtlasBackup(data: old).save(rollback)
            try persist(restored, db: db)
            return (restored, rollback)
        }
    }
}

struct AtlasContactCard: Identifiable {
    let id: String
    let inquiries: [AtlasInquiry]
    var name: String { names.first ?? "" }
    var email: String { inquiries.lazy.map(\.email).first { !$0.isEmpty } ?? "" }
    var names: [String] { distinct(inquiries.map(\.displayName)) }
    var companies: [String] { distinct(inquiries.map(\.company)) }
    var titles: [String] { distinct(inquiries.compactMap(\.jobTitle)) }
    var phones: [String] { distinct(inquiries.compactMap(\.phone)) }
    var websites: [String] { distinct(inquiries.map(\.website)) }
    var regions: [AtlasInquiry] {
        var byCountry: [String: AtlasInquiry] = [:]
        var order: [String] = []
        for row in inquiries where !row.country.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let key = AtlasCountryBadge.flag(row.country) ?? row.country.lowercased()
            if let previous = byCountry[key] {
                if previous.countryIsEstimated == true && row.countryIsEstimated != true { byCountry[key] = row }
            } else { order.append(key); byCountry[key] = row }
        }
        return order.compactMap { byCountry[$0] }
    }
    private func distinct(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}

extension AtlasInquiry {
    var displayName: String {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty, !cleaned.contains("@"), cleaned.contains(where: \.isLetter) { return cleaned }
        return AtlasIntake.formSubjectName(title) ?? ""
    }
    var missingSignatureDetails: Bool {
        (jobTitle ?? "").isEmpty || (phone ?? "").isEmpty || website.isEmpty
    }
    var crmContactValues: [String] {
        [name, company, country, countryIsEstimated == true ? "1" : "0", jobTitle ?? "", phone ?? "", website]
    }
    mutating func fillCRMContactBlanks(from candidate: AtlasInquiry, companiesOnly: Bool, signaturesOnly: Bool) {
        guard let own = AtlasIntake.safeAddress(email), let other = AtlasIntake.safeAddress(candidate.email),
              own.caseInsensitiveCompare(other) == .orderedSame else { return }
        if !signaturesOnly {
            if company.isEmpty { company = candidate.company }
            if !companiesOnly {
                if name.isEmpty { name = candidate.displayName }
                if country.isEmpty, !candidate.country.isEmpty {
                    country = candidate.country; countryIsEstimated = candidate.countryIsEstimated
                }
            }
        }
        if !companiesOnly {
            if (jobTitle ?? "").isEmpty, let value = candidate.jobTitle, !value.isEmpty { jobTitle = value }
            if (phone ?? "").isEmpty, let value = candidate.phone, !value.isEmpty { phone = value }
            if website.isEmpty { website = candidate.website }
        }
    }
    var searchFields: [String] {
        [name, displayName, company, email, country, website, jobTitle ?? "", phone ?? "", title, equipment]
    }
}

struct AtlasCRMIndex {
    let linksByInquiry: [UUID: [AtlasLink]]
    let linksByKey: [String: [AtlasLink]]
    init(_ data: AtlasData) {
        linksByInquiry = Dictionary(grouping: data.links, by: \.inquiry)
        linksByKey = Dictionary(grouping: data.links, by: \.key)
    }
    func sources(_ row: AtlasInquiry) -> [String] {
        var seen = Set<String>()
        return ([row.source] + (linksByInquiry[row.id] ?? []).map(\.source))
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    func scoped(_ rows: [AtlasInquiry], account: String, source: String, country: String, since: Date?) -> [AtlasInquiry] {
        rows.filter { row in
            (since.map { row.created >= $0 } ?? true) &&
            (account.isEmpty || (linksByInquiry[row.id] ?? []).contains { $0.account == account }) &&
            (source.isEmpty || sources(row).contains(source)) &&
            (country.isEmpty || row.country.localizedCaseInsensitiveContains(country) ||
             (AtlasCountryBadge.flag(country).map { $0 == AtlasCountryBadge.flag(row.country) } ?? false))
        }
    }
    static func matches(_ query: String, _ fields: [String]) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { word in
            fields.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
    func matches(_ query: String, row: AtlasInquiry) -> Bool {
        Self.matches(query, row.searchFields + sources(row))
    }
    func directory(_ rows: [AtlasInquiry], query: String) -> [AtlasContactCard] {
        let groups = Dictionary(grouping: rows) { row -> String in
            if let email = AtlasIntake.safeAddress(row.email) { return "mail:" + email.lowercased() }
            return "contact:" + row.contactID.uuidString
        }
        return groups.map { key, entries in
            AtlasContactCard(id: key, inquiries: entries.sorted {
                $0.created == $1.created ? $0.id.uuidString < $1.id.uuidString : $0.created > $1.created
            })
        }.filter { card in
            Self.matches(query, card.inquiries.flatMap { $0.searchFields + sources($0) })
        }.sorted {
            let d0 = $0.inquiries.first?.created ?? .distantPast
            let d1 = $1.inquiries.first?.created ?? .distantPast
            if d0 != d1 { return d0 > d1 }
            let a = $0.name.isEmpty ? ($0.companies.first ?? $0.email) : $0.name
            let b = $1.name.isEmpty ? ($1.companies.first ?? $1.email) : $1.name
            let comparison = a.localizedStandardCompare(b)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
    }
}
