import SwiftUI
import Combine

@MainActor
final class AtlasWorkspace: ObservableObject {
    enum Page: String, CaseIterable {
        case inquiries = "询盘管理", contacts = "客户资料", followups = "跟进任务", quotes = "报价管理", statistics = "销售统计"
        var icon: String {
            switch self {
            case .inquiries: return "tray"
            case .contacts: return "person.2"
            case .followups: return "calendar"
            case .quotes: return "doc.text"
            case .statistics: return "chart.bar"
            }
        }
    }
    @Published private(set) var data = AtlasData() {
        didSet {
            revision &+= 1
            rebuildDerivedCaches()
        }
    }
    @Published private(set) var revision: UInt64 = 0
    private(set) var index = AtlasCRMIndex(AtlasData())
    private(set) var cachedMailboxTotals: [String: Int] = [:]
    private(set) var cachedSourceTotalsAll: [String: Int] = [:]
    private(set) var cachedSourceTotalsByAccount: [String: [String: Int]] = [:]
    private(set) var cachedStages: [String: AtlasStage] = [:]
    @Published private(set) var cachedSentRecipients: [String: [String: Date]] = [:]
    @Published private(set) var cachedAwaitingFollowups: [UUID: AtlasPendingCustomerReply] = [:]
    @Published private(set) var replySnapshot: AtlasReplySnapshot?
    @Published private(set) var checkingReplies = false
    private var replyCheck: Task<Void, Never>?
    private var replyCheckID = UUID()
    private var lastReplyCheck: Date?
    private var replyCheckQueued = false

    func refreshAwaitingFollowups(_ mail: AppState, sentByAccount: [String: [String: Date]]? = nil) {
        guard loaded, !mail.fixture else { return }
        let sent = sentByAccount ?? cachedSentRecipients
        let awaiting = mail.atlasAwaitingFollowupReplies(
            inquiries: data.inquiries,
            links: data.links,
            sentByAccount: sent,
            todayReplies: replySnapshot?.replies ?? []
        )
        if cachedAwaitingFollowups != awaiting { cachedAwaitingFollowups = awaiting }
    }

    func refreshReplyCounts(_ mail: AppState, force: Bool = false) {
        guard opened, loaded, !mail.fixture else { return }
        let now = Date()
        if checkingReplies {
            if force { replyCheckQueued = true }
            return
        }
        if !force, let lastReplyCheck, AtlasBeijing.calendar.isDate(lastReplyCheck, inSameDayAs: now),
           now.timeIntervalSince(lastReplyCheck) < 300 { return }
        let id = UUID()
        replyCheckID = id
        checkingReplies = true
        lastReplyCheck = now
        let links = data.links
        let inquiries = data.inquiries
        let dates = Dictionary(inquiries.map { ($0.id, $0.created) }, uniquingKeysWith: min)
        let earlier = replySnapshot?.evidence
        replyCheck = Task { @MainActor [weak self] in
            let snapshot = await mail.atlasScanTodayReplies(now: now, links: links, inquiryDates: dates, inquiries: inquiries, previous: earlier) { [weak self] update in
                guard let self, self.replyCheckID == id, !Task.isCancelled else { return }
                if update.shouldPublish(over: self.replySnapshot) {
                    self.replySnapshot = update
                    self.refreshAwaitingFollowups(mail)
                }
            }
            guard let self, self.replyCheckID == id, !Task.isCancelled else { return }
            self.replySnapshot = snapshot
            self.refreshAwaitingFollowups(mail)
            self.checkingReplies = false
            self.replyCheck = nil
            if self.replyCheckQueued {
                self.replyCheckQueued = false
                self.refreshReplyCounts(mail, force: true)
            }
        }
    }

    func stopReplyCheck() {
        if checkingReplies { lastReplyCheck = nil }
        replyCheck?.cancel()
        replyCheck = nil
        replyCheckQueued = false
        replyCheckID = UUID()
        checkingReplies = false
    }

    @Published private(set) var cachedThreadActivity: [UUID: Date] = [:]
    private func rebuildDerivedCaches() {
        let idx = AtlasCRMIndex(data)
        index = idx
        let activeInquiries = data.inquiries.filter { !$0.archived }
        let activeIDs = Set(activeInquiries.map(\.id))
        var mailboxSets: [String: Set<UUID>] = [:]
        for link in data.links where activeIDs.contains(link.inquiry) {
            mailboxSets[link.account, default: []].insert(link.inquiry)
        }
        cachedMailboxTotals = mailboxSets.mapValues(\.count)
        var allSources: [String: Int] = [:]
        var byAccount: [String: [String: Int]] = [:]
        for row in activeInquiries {
            let sources = idx.sources(row)
            let rowAccounts = Set((idx.linksByInquiry[row.id] ?? []).map(\.account))
            for domain in sources {
                allSources[domain, default: 0] += 1
                for acc in rowAccounts {
                    byAccount[acc, default: [:]][domain, default: 0] += 1
                }
            }
        }
        cachedSourceTotalsAll = allSources
        cachedSourceTotalsByAccount = byAccount
        var stages: [String: AtlasStage] = [:]
        let inquiryByID = Dictionary(uniqueKeysWithValues: data.inquiries.map { ($0.id, $0.stage) })
        for link in data.links where data.configuration.includes(link.account) {
            if stages[link.key] == nil, let st = inquiryByID[link.inquiry] {
                stages[link.key] = st
            }
        }
        cachedStages = stages
    }
    let reminders = AtlasReminders()
    @Published var opened = false
    @Published var inspector = false
    @Published var page: Page = .inquiries
    @Published var intake: AtlasIntake?
    @Published var importing = false
    @Published var settingUp = false
    @Published var candidateDetails: [MailDetail] = []
    @Published private(set) var checkingCandidates = false
    @Published var inquiryID: UUID?
    @Published var search = ""
    @Published var source = ""
    @Published var error: String?
    @Published private(set) var busy = false
    @Published private(set) var loaded = false
    @Published private(set) var scanningHistory = false
    @Published private(set) var historySummary = ""
    private var requestedHistoryStarted = false
    private var requestedEnrichmentStarted = false
    @Published private(set) var enriching = false
    private var autoChecked = Set<String>()
    private let store: AtlasStore
    init(directory: URL) { store = AtlasStore(url: directory.appendingPathComponent("crm.sqlite")) }

    func show(_ page: Page) {
        self.page = page; opened = true
        if !loaded { reload() }
    }
    func reload() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { data = try await store.snapshot(); loaded = true }
            catch { self.error = (error as? AtlasError)?.errorDescription ?? (error as? AtlasImport.Invalid)?.errorDescription ?? AtlasError.database.errorDescription }
        }
    }
    func change(_ action: @escaping @Sendable (inout AtlasData) throws -> Void, done: @escaping () -> Void = {}) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { data = try await store.write(action); loaded = true; done() }
            catch { self.error = (error as? AtlasError)?.errorDescription ?? (error as? AtlasImport.Invalid)?.errorDescription ?? AtlasError.database.errorDescription }
        }
    }
    func recordCompanyAnalysis(_ result: AtlasAIResult, id: UUID) async throws {
        guard !busy, loaded else { throw AtlasError.database }
        busy = true
        defer { busy = false }
        data = try await store.write { data in
            guard var latest = data.inquiry(id) else { throw AtlasError.unavailable }
            latest.applyCompanyAnalysis(result)
            try data.save(latest, link: nil, existingOnly: false)
            data.history.append(.init(inquiry: id, text: "录入公司分析"))
        }
    }

    func intakeFromMessage(_ message: MailMessage, mail: AppState) {
        guard loaded else { error = "正在打开 CRM，请稍后重试。"; return }
        guard data.configuration.includes(message.accountID) else { settingUp = true; return }
        guard let context = mail.atlasInboxContext(message) else {
            error = AtlasError.unavailable.errorDescription
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let detail = try await mail.atlasReadOnlyBody(message, context: context)
                self.preview(detail, mail: mail)
            } catch {
                self.error = "暂时无法读取该邮件正文；请打开原邮件后重试。"
            }
        }
    }
    func effectiveSourceDomains(for accountID: String? = nil, mail: AppState? = nil) -> Set<String> {
        var domains = Set<String>()
        if let mail {
            let candidates = accountID.map { id in mail.accounts.filter { $0.id == id } }
                ?? mail.accounts.filter { data.configuration.includes($0.id) }
            for acc in candidates {
                if let d = AtlasConfiguration.businessDomain(fromEmail: mail.email(for: acc.id)) { domains.insert(d) }
                if let d = AtlasConfiguration.businessDomain(fromEmail: acc.name) { domains.insert(d) }
            }
        }
        return domains
    }

    func effectiveSourceNames(mail: AppState? = nil) -> [String] {
        data.configuration.effectiveSourceNames(extraDomains: effectiveSourceDomains(mail: mail))
    }

    func preview(_ detail: MailDetail, mail: AppState? = nil) {
        guard loaded else { error = "正在打开 CRM，请稍后重试。"; return }
        let configuration = data.configuration
        guard configuration.includes(detail.message.accountID) else { settingUp = true; return }
        let ownDomains = effectiveSourceDomains(for: detail.message.accountID, mail: mail)
        let known = configuration.effectiveSourceNames(extraDomains: ownDomains)
        Task {
            var result = await Task.detached { AtlasIntake.read(detail, knownSources: known) }.value
            result.inquiry.source = configuration.category(submission: result.submissionURL, mailbox: result.account, original: result.inquiry.source, extraDomains: ownDomains)
            intake = result
        }
    }
    func exportBackup(_ url: URL) async throws { try await store.backup(to: url) }
    func restoreBackup(_ url: URL) async throws -> URL {
        guard !busy else { throw AtlasError.database }
        busy = true
        defer { busy = false }
        let outcome = try await store.restore(from: url)
        data = outcome.data
        loaded = true
        return outcome.rollback
    }
    func startPreviewIfNeeded(_ app: AppState) {
        #if ATLAS_PREVIEW
        guard loaded, data.configuration.mailboxes.isEmpty else { return }
        let ids = app.accounts.map(\.id)
        change { value in for id in ids { value.configuration.setIncluded(true, accountID: id) } }
        #endif
    }
    func reviewNewMail(_ mail: AppState) {
        let candidates = Array(mail.atlasCandidates.filter { data.configuration.includes($0.accountID) }.prefix(12))
        guard !candidates.isEmpty, !checkingCandidates else { return }
        checkingCandidates = true
        Task {
            defer { checkingCandidates = false; automaticallyFile(mail) }
            var found: [MailDetail] = []
            for item in candidates {
                guard data.configuration.allowsAutomatic(item.accountID, receivedAt: item.date) else { continue }
                if let context = mail.atlasInboxContext(item),
                   let result = try? await mail.atlasReadOnlyBody(item, context: context),
                   data.configuration.allowsAutomatic(item.accountID, receivedAt: item.date) { found.append(result) }
            }
            if found.isEmpty { error = "暂时无法读取候选邮件；未修改邮箱。"; return }
            candidateDetails = found
            importing = true
        }
    }
    func prepareProductionIntake(_ mail: AppState) {
        guard !mail.fixture, loaded, !busy else { return }
        let missing = mail.accounts.map(\.id).filter { data.configuration.mailboxes[$0] == nil }
        if !missing.isEmpty {
            change { value in
                for id in missing where value.configuration.mailboxes[id] == nil {
                    value.configuration.setIncluded(true, accountID: id)
                    value.configuration.setAutoIntake(true, accountID: id)
                }
            } done: { [weak self] in
                Task { @MainActor in self?.startRequestedHistory(mail) }
            }
        } else { startRequestedHistory(mail) }
    }

    private func startRequestedHistory(_ mail: AppState) {
        reconcileReplyStages(mail)
        backfillLocalInsights(mail)
        if !requestedEnrichmentStarted, CommandLine.arguments.contains("--atlas-recover-form-titles") {
            requestedEnrichmentStarted = true
            enrichCustomers(mail, titlesOnly: true)
            return
        }
        if !requestedEnrichmentStarted, CommandLine.arguments.contains("--atlas-repair-cached-countries") {
            requestedEnrichmentStarted = true
            repairCachedCountries(mail)
            return
        }
        if !requestedHistoryStarted, CommandLine.arguments.contains("--atlas-history-import") {
            requestedHistoryStarted = true
            startHistory(mail)
        } else if !requestedEnrichmentStarted, CommandLine.arguments.contains("--atlas-enrich-existing") ||
                    CommandLine.arguments.contains("--atlas-enrich-companies") ||
                    CommandLine.arguments.contains("--atlas-enrich-signatures") {
            requestedEnrichmentStarted = true
            enrichCustomers(mail, companiesOnly: CommandLine.arguments.contains("--atlas-enrich-companies"),
                            signaturesOnly: CommandLine.arguments.contains("--atlas-enrich-signatures"))
        }
    }

    func automaticallyFile(_ mail: AppState) {
        guard loaded, !mail.fixture, !scanningHistory, !checkingCandidates, !busy,
              mail.atlasCandidates.contains(where: { !autoChecked.contains($0.key) }) else { return }
        checkingCandidates = true
        Task {
            defer { checkingCandidates = false }
            var attempted = Set<String>()
            while !Task.isCancelled, !scanningHistory, !busy {
                let selected = Array(mail.atlasCandidates.filter {
                    !autoChecked.contains($0.key) && !attempted.contains($0.key)
                }.prefix(12))
                guard !selected.isEmpty else { return }
                var records = [AtlasHistoryIntake.Entry]()
                var inspected = Set<String>()
                var rejected = Set<String>()
                var bodyOnlyNoise = Set<String>()
                for msg in selected {
                    attempted.insert(msg.key)
                    guard data.configuration.allowsAutomatic(msg.accountID, receivedAt: msg.date),
                          let context = mail.atlasInboxContext(msg) else { continue }
                    let own = Set((context.addresses + [context.email]).map { $0.lowercased() })
                    do {
                        let detail = try await mail.atlasReadOnlyBody(msg, context: context)
                        guard mail.atlasInboxContext(msg) != nil, detail.message.key == msg.key,
                              detail.message.origin == msg.origin,
                              data.configuration.allowsAutomatic(msg.accountID, receivedAt: msg.date) else { continue }
                        inspected.insert(msg.key)
                        if let entry = AtlasHistoryIntake.entry(detail, own: own, sent: false, config: data.configuration) {
                            if entry.outgoing { rejected.insert(msg.key) }
                            else {
                                records.append(entry)
                                if !mail.isAtlasCandidate(msg), !entry.suggestsInquiry { bodyOnlyNoise.insert(msg.key) }
                            }
                        } else if !mail.isAtlasCandidate(msg) {
                            rejected.insert(msg.key)
                        }
                    } catch { continue } // Retry failed reads after the next inbox refresh.
                }
                // Re-check the mailbox after all asynchronous reads and merge inside
                // the database transaction, where duplicates/settings are revalidated.
                let batch = records.filter { mail.atlasInboxContext($0.message) != nil }
                do {
                    if !batch.isEmpty {
                        data = try await store.write { value in try AtlasHistoryIntake.merge(batch, into: &value, automatic: true) }
                        mail.useAtlasConfiguration(data)
                        var identities: [String: Set<String>] = [:]
                        for link in data.links { identities[link.account, default: []].insert(link.stableID) }
                        for entry in batch {
                            if let id = entry.draft.stableID, identities[entry.message.accountID]?.contains(id) == true {
                                rejected.insert(entry.message.key)
                            }
                        }
                    }
                    autoChecked.formUnion(inspected)
                    mail.finishAtlasCandidates(rejected.union(bodyOnlyNoise))
                } catch {
                    self.error = AtlasError.database.errorDescription
                    return
                }
            }
        }
    }

    func startHistory(_ mail: AppState) {
        guard loaded, !mail.fixture, !scanningHistory, !enriching, !busy else { return }
        let chosen = mail.accounts.filter { data.configuration.includes($0.id) }
        guard !chosen.isEmpty else { settingUp = true; return }
        scanningHistory = true
        Task {
            defer { scanningHistory = false; automaticallyFile(mail) }
            let reportURL = mail.preferences.directory.appendingPathComponent("crm-history-progress.json")
            var report = AtlasHistoryReport()
            let before = data.links.count
            let cfg = data.configuration
            do {
                let backup = mail.preferences.directory.appendingPathComponent("crm-before-history-\(UUID().uuidString).json")
                try await store.backup(to: backup)
                @MainActor func publish(_ report: AtlasHistoryReport) {
                    var snapshot = report; snapshot.updated = Date()
                    historySummary = "历史整理：已扫 \(snapshot.scanned) 封，新增 \(snapshot.linked) 个邮件关联" +
                        (snapshot.phase == "running" ? "，整理中…" : "，扫描结束")
                    if snapshot.accountsFailed + snapshot.foldersFailed + snapshot.bodyErrors > 0 {
                        historySummary += "；\(snapshot.accountsFailed) 个账号、\(snapshot.foldersFailed) 个文件夹、\(snapshot.bodyErrors) 封候选未能完成"
                    }
                    if let payload = try? JSONEncoder().encode(snapshot) { try? payload.write(to: reportURL, options: .atomic) }
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reportURL.path)
                }
                publish(report)
                for acc in chosen {
                    try Task.checkCancellation()
                    guard data.configuration.includes(acc.id) else { continue }
                    let context: MailboxSession
                    do { context = try await mail.mailbox(acc) }
                    catch { report.accountsFailed += 1; publish(report); continue }
                    let own = Set((context.addresses + [context.email]).map { $0.lowercased() })
                    let blocked: Set<String> = ["drafts","templates","spam","trash","outbox","junk","deleted","snoozed"]
                    let eligible = context.folders.filter { f in
                        let role = (f.systemName ?? f.type).lowercased()
                        let name = f.name.lowercased()
                        return !blocked.contains(role) && !blocked.contains(name)
                    }
                    let folders = eligible.filter { $0.id != context.sent?.id } + eligible.filter { $0.id == context.sent?.id }
                    var seenKeys = Set(data.links.filter { $0.account == acc.id }.map(\.key))
                    var topics = Set(data.links.filter { $0.account == acc.id }.map { AtlasHistoryIntake.topic($0.subject) })
                    var buyerEmails = Set(data.inquiries.filter { row in
                        !row.email.isEmpty && data.links.contains { $0.inquiry == row.id && $0.account == acc.id }
                    }.map { $0.email.lowercased() })
                    for folder in folders {
                        var cursor = 1
                        var seenRemote = Set<String>()
                        var validity: UInt32?
                        do {
                            while true {
                                try Task.checkCancellation()
                                let current = try await mail.atlasHistoryPage(acc, context, folder, start: cursor)
                                guard current.folderID == folder.id, current.remoteID == context.remoteID else { throw MailFailure.response }
                                if cursor == 1 { validity = current.imapUIDValidity }
                                else if validity != current.imapUIDValidity { throw MailFailure.response }
                                let unseen = current.messages.filter { seenRemote.insert($0.key).inserted }
                                if current.more && (unseen.isEmpty || current.next <= cursor) { throw MailFailure.response }
                                report.scanned += unseen.count
                                report.perAccount[acc.id,default:0] += unseen.count
                                let sent = context.sent?.id == folder.id
                                var proposals = [AtlasHistoryIntake.Entry]()
                                for message in unseen where !seenKeys.contains(message.key) && !AtlasHistoryIntake.contains(AtlasHistoryIntake.excluded, message.subject + " " + message.sender) {
                                    let topic = AtlasHistoryIntake.topic(message.subject)
                                    if sent {
                                        let recipientHint = AtlasHistoryIntake.addresses((message.fromAddress ?? "") + " " + message.sender)
                                        if !topics.contains(topic) && recipientHint.isDisjoint(with: buyerEmails) { continue }
                                    } else if !AtlasHistoryIntake.candidate(message, productKeywords: cfg.activeProductKeywords) && !topics.contains(topic) { continue }
                                    do {
                                        let detail = try await mail.atlasReadOnlyBody(message, context: context)
                                        if let entry = AtlasHistoryIntake.entry(detail, own: own, sent: sent, config: cfg) { proposals.append(entry) }
                                    } catch {
                                        report.bodyErrors += 1
                                        if let failure = error as? MailFailure, failure == .rate || failure == .auth { throw error }
                                    }
                                }
                                let batch = proposals
                                if !batch.isEmpty {
                                    data = try await store.write { value in try AtlasHistoryIntake.merge(batch, into: &value, automatic: false) }
                                    let links = data.links.filter { $0.account == acc.id }
                                    seenKeys = Set(links.map(\.key))
                                    topics = Set(links.map { AtlasHistoryIntake.topic($0.subject) })
                                    buyerEmails = Set(data.inquiries.filter { row in
                                        !row.email.isEmpty && links.contains { $0.inquiry == row.id }
                                    }.map { $0.email.lowercased() })
                                    mail.atlasRememberLinkedMessages(batch.map(\.message).filter { seenKeys.contains($0.key) })
                                    report.linked = data.links.count - before
                                }
                                publish(report)
                                if !current.more { break }
                                cursor = current.next
                                try await Task.sleep(nanoseconds: 220_000_000)
                            }
                            report.folders += 1
                        } catch is CancellationError { throw CancellationError() }
                        catch {
                            report.foldersFailed += 1
                            if let failure = error as? MailFailure, failure == .rate || failure == .auth { break }
                            if error is AtlasError { throw error }
                        }
                    }
                    report.accounts += 1
                    publish(report)
                }
                report.phase = report.accountsFailed + report.foldersFailed + report.bodyErrors == 0 ? "complete" : "partial"
                publish(report)
            } catch {
                report.phase = "failed"
                report.updated = Date()
                if let bytes = try? JSONEncoder().encode(report) { try? bytes.write(to: reportURL, options: .atomic) }
                self.error = "历史整理未完成；已保存的关联和原邮件均保留。"
            }
        }
    }

    func reconcileReplyStages(_ mail: AppState, confirmed: String? = nil) {
        guard loaded, !mail.fixture else { return }
        let sentByAccount = mail.atlasConfirmedSentRecipients()
        if cachedSentRecipients != sentByAccount { cachedSentRecipients = sentByAccount }
        let threadActivity = mail.atlasLatestThreadActivity(for: data.links)
        if cachedThreadActivity != threadActivity { cachedThreadActivity = threadActivity }
        refreshAwaitingFollowups(mail, sentByAccount: sentByAccount)
        let freshRows = data.inquiries.filter { $0.stage == .fresh && !$0.archived }
        guard !freshRows.isEmpty else { return }
        let freshIDs = Set(freshRows.map(\.id))
        let possible = data.links.filter { freshIDs.contains($0.inquiry) }
        var keys = mail.atlasConfirmedReplyKeys(in: possible)
        if let confirmed, !confirmed.isEmpty, possible.contains(where: { $0.key == confirmed }) { keys.insert(confirmed) }
        var repliedInquiryIDs = Set<UUID>()
        if !sentByAccount.isEmpty {
            let accountsByInquiry = Dictionary(grouping: possible, by: \.inquiry).mapValues { Set($0.map(\.account)) }
            for row in freshRows where !row.email.isEmpty {
                let email = row.email.lowercased()
                let rowAccounts = accountsByInquiry[row.id] ?? Set(sentByAccount.keys)
                for accID in rowAccounts {
                    if let sentDate = sentByAccount[accID]?[email], sentDate >= row.created.addingTimeInterval(-300) {
                        repliedInquiryIDs.insert(row.id)
                        break
                    }
                }
            }
        }
        let evidence = keys
        let sentIDs = repliedInquiryIDs
        guard !evidence.isEmpty || !sentIDs.isEmpty else { return }
        Task {
            do {
                data = try await store.write { value in
                    if !evidence.isEmpty { value.reconcileRepliedLinks(evidence) }
                    for id in sentIDs { value.advanceReplied(id) }
                }
            }
            catch { self.error = AtlasError.database.errorDescription }
        }
    }

    private var localBackfillRan = false
    func backfillLocalInsights(_ mail: AppState) {
        guard loaded, !mail.fixture, !localBackfillRan else { return }
        localBackfillRan = true
        let grouped = index.linksByInquiry
        let cachedKeys = Set(mail.cache.detailKeys())
        struct BackfillJob: Sendable {
            let id: UUID
            let email: String
            let website: String
            let phone: String?
            let needsCountry: Bool
            let needsTitle: Bool
            let details: [MailDetail]
        }
        var jobs: [BackfillJob] = []
        for row in data.inquiries {
            let needsCountry = row.country.isEmpty
            let needsTitle = AtlasIntake.isGenericFormTitle(row.title)
            guard needsCountry || needsTitle else { continue }
            var details: [MailDetail] = []
            for link in (grouped[row.id] ?? []).sorted(by: { $0.date < $1.date }) where data.configuration.includes(link.account) {
                guard cachedKeys.contains(link.key),
                      let original = mail.messageStore[link.key], original.accountID == link.account,
                      let detail = mail.cache.detail(original) else { continue }
                details.append(detail)
                if details.count >= 3 { break }
            }
            jobs.append(BackfillJob(id: row.id, email: row.email, website: row.website, phone: row.phone,
                                    needsCountry: needsCountry, needsTitle: needsTitle, details: details))
        }
        guard !jobs.isEmpty else { return }
        let configuredSources = data.configuration.sourceNames
        Task {
            let (countries, titles) = await Task.detached(priority: .utility) { () -> ([UUID: String], [UUID: String]) in
                var countryPatches: [UUID: String] = [:]
                var titlePatches: [UUID: String] = [:]
                for job in jobs {
                    var foundCountry: String?
                    var foundTitle: String?
                    for detail in job.details {
                        let proposal = AtlasIntake.read(detail, knownSources: configuredSources)
                        guard !proposal.conflict else { continue }
                        if job.needsCountry, foundCountry == nil, !proposal.inquiry.country.isEmpty {
                            foundCountry = proposal.inquiry.country
                        }
                        if job.needsTitle, foundTitle == nil {
                            foundTitle = proposal.recoveredFormTitle(for: job.email)
                        }
                        if (!job.needsCountry || foundCountry != nil) && (!job.needsTitle || foundTitle != nil) { break }
                    }
                    if job.needsCountry, foundCountry == nil {
                        foundCountry = AtlasIntake.inferCountryFromContact(email: job.email, website: job.website, phone: job.phone)
                    }
                    if let c = foundCountry { countryPatches[job.id] = c }
                    if let t = foundTitle { titlePatches[job.id] = t }
                }
                return (countryPatches, titlePatches)
            }.value
            guard !countries.isEmpty || !titles.isEmpty else { return }
            do {
                data = try await store.write { value in
                    for i in value.inquiries.indices {
                        let id = value.inquiries[i].id
                        if let c = countries[id], value.inquiries[i].country.isEmpty {
                            value.inquiries[i].country = c
                            value.inquiries[i].countryIsEstimated = true
                        }
                        if let t = titles[id], AtlasIntake.isGenericFormTitle(value.inquiries[i].title) {
                            value.inquiries[i].title = t
                        }
                    }
                }
            } catch {}
        }
    }

    private func repairCachedCountries(_ mail: AppState) {
        guard loaded, !mail.fixture, !scanningHistory, !enriching else { return }
        enriching = true
        Task {
            defer { enriching = false }
            let reportURL = mail.preferences.directory.appendingPathComponent("crm-cached-countries-progress.json")
            var patches: [UUID: (email: String, country: String)] = [:]
            let grouped = Dictionary(grouping: data.links, by: \.inquiry)
            let rows = data.inquiries.filter { $0.country.isEmpty && !$0.email.isEmpty }
            for row in rows {
                if Task.isCancelled { return }
                var countries = Set<String>()
                for link in grouped[row.id] ?? [] where data.configuration.includes(link.account) {
                    guard let original = mail.messageStore[link.key], original.accountID == link.account,
                          let detail = mail.cache.detail(original) else { continue }
                    let proposal = AtlasIntake.read(detail, knownSources: data.configuration.sourceNames)
                    guard !proposal.conflict, proposal.inquiry.countryIsEstimated == true,
                          !proposal.inquiry.country.isEmpty,
                          proposal.inquiry.email.caseInsensitiveCompare(row.email) == .orderedSame else { continue }
                    countries.insert(proposal.inquiry.country)
                }
                if countries.count == 1, let country = countries.first { patches[row.id] = (row.email, country) }
            }
            do {
                if !patches.isEmpty {
                    let candidates = patches
                    let backup = mail.preferences.directory.appendingPathComponent("crm-before-country-repair-\(UUID().uuidString).json")
                    try await store.backup(to: backup)
                    data = try await store.write { value in
                        for index in value.inquiries.indices {
                            guard let candidate = candidates[value.inquiries[index].id],
                                  value.inquiries[index].country.isEmpty,
                                  value.inquiries[index].email.caseInsensitiveCompare(candidate.email) == .orderedSame else { continue }
                            value.inquiries[index].country = candidate.country
                            value.inquiries[index].countryIsEstimated = true
                        }
                    }
                }
                let updated = data.inquiries.filter { row in
                    guard let expected = patches[row.id] else { return false }
                    return row.country == expected.country && row.countryIsEstimated == true
                }.count
                let report = ["phase": "done", "checked": rows.count, "updated": updated] as [String: Any]
                try JSONSerialization.data(withJSONObject: report).write(to: reportURL, options: .atomic)
            } catch { self.error = AtlasError.database.errorDescription }
        }
    }

    func enrichCustomers(_ mail: AppState, companiesOnly: Bool = false, signaturesOnly: Bool = false, titlesOnly: Bool = false) {
        guard loaded, !mail.fixture, !scanningHistory, !enriching else { return }
        enriching = true
        Task {
            defer { enriching = false }
            let reportURL = mail.preferences.directory.appendingPathComponent(
                titlesOnly ? "crm-title-progress.json" : signaturesOnly ? "crm-signature-progress.json" : (companiesOnly ? "crm-company-progress.json" : "crm-enrichment-progress.json")
            )
            let grouped = Dictionary(grouping: data.links, by: \.inquiry)
            let eligible = data.inquiries.filter { row in
                guard AtlasIntake.safeAddress(row.email) != nil, !(grouped[row.id] ?? []).isEmpty else { return false }
                if titlesOnly { return AtlasIntake.isGenericFormTitle(row.title) }
                if signaturesOnly { return row.missingSignatureDetails }
                if companiesOnly { return row.company.isEmpty }
                return row.name.isEmpty || row.country.isEmpty || row.company.isEmpty || row.missingSignatureDetails || AtlasIntake.isGenericFormTitle(row.title)
            }
            var completed = 0, updated = 0, unreadable = 0
            var contexts = [String: MailboxSession]()
            var temporarilyUnavailable = Set<String>()
            @MainActor func publish(_ running: Bool) {
                historySummary = "\(titlesOnly ? "补全询盘主题" : "补全客户资料")：已检查 \(completed)/\(eligible.count) 条，补全 \(updated) 条"
                if unreadable > 0 { historySummary += "；\(unreadable) 条未能读取原邮件" }
                let payload = ["phase": running ? "running" : "done", "checked": completed,
                               "total": eligible.count, "updated": updated, "unreadable": unreadable] as [String: Any]
                if let bytes = try? JSONSerialization.data(withJSONObject: payload) { try? bytes.write(to: reportURL, options: .atomic) }
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reportURL.path)
            }
            publish(true)
            for row in eligible {
                if Task.isCancelled { break }
                var enriched = row
                var opened = false
                let links = (grouped[row.id] ?? []).filter { !titlesOnly || data.configuration.includes($0.account) }.sorted {
                    if titlesOnly, AtlasIntake.isGenericFormTitle($0.subject) != AtlasIntake.isGenericFormTitle($1.subject) {
                        return AtlasIntake.isGenericFormTitle($0.subject)
                    }
                    return $0.date < $1.date
                }
                for link in links.prefix(4) where data.configuration.includes(link.account) {
                    guard !temporarilyUnavailable.contains(link.account),
                          let original = mail.messageStore[link.key], original.accountID == link.account,
                          let account = mail.accounts.first(where: { $0.id == link.account }) else { continue }
                    do {
                        if titlesOnly, let cached = mail.cache.detail(original),
                           let title = AtlasIntake.read(cached, knownSources: data.configuration.sourceNames).recoveredFormTitle(for: row.email) {
                            opened = true
                            enriched.title = title
                            break
                        }
                        let context: MailboxSession
                        if let saved = contexts[link.account] { context = saved }
                        else { context = try await mail.mailbox(account); contexts[link.account] = context }
                        var detail = try await mail.atlasReadOnlyBody(original, context: context)
                        if detail.sourceIP == nil { detail.sourceIP = mail.cache.sourceIP(original) }
                        opened = true
                        let proposal = AtlasIntake.read(detail, knownSources: data.configuration.sourceNames)
                        if titlesOnly {
                            if let title = proposal.recoveredFormTitle(for: row.email) {
                                enriched.title = title
                                break
                            }
                            continue
                        }
                        let matchesBuyer = !row.email.isEmpty && (
                            proposal.inquiry.email.caseInsensitiveCompare(row.email) == .orderedSame ||
                            proposal.candidates.contains { $0.caseInsensitiveCompare(row.email) == .orderedSame }
                        )
                        if !companiesOnly && !signaturesOnly && enriched.country.isEmpty,
                           matchesBuyer || proposal.inquiry.email.isEmpty,
                           let ip = proposal.visitorIP,
                           let resolved = AtlasIntake.offlineCountry(for: ip) {
                            enriched.country = resolved
                            enriched.countryIsEstimated = true
                        }
                        guard !proposal.conflict, !row.email.isEmpty,
                              proposal.inquiry.email.caseInsensitiveCompare(row.email) == .orderedSame else { continue }
                        enriched.fillCRMContactBlanks(from: proposal.inquiry, companiesOnly: companiesOnly,
                                                       signaturesOnly: signaturesOnly)
                        if !companiesOnly && !signaturesOnly && AtlasIntake.isGenericFormTitle(enriched.title),
                           let title = proposal.recoveredFormTitle(for: row.email) {
                            enriched.title = title
                        }
                        if signaturesOnly ? !enriched.missingSignatureDetails :
                            (!enriched.company.isEmpty && (companiesOnly ||
                              (!enriched.name.isEmpty && !enriched.country.isEmpty && !enriched.missingSignatureDetails && !AtlasIntake.isGenericFormTitle(enriched.title)))) { break }
                    } catch {
                        if let issue = error as? MailFailure, issue == .auth || issue == .rate {
                            temporarilyUnavailable.insert(link.account)
                        }
                    }
                }
                if !titlesOnly && !companiesOnly && !signaturesOnly && enriched.country.isEmpty,
                   let inferred = AtlasIntake.inferCountryFromContact(email: enriched.email, website: enriched.website, phone: enriched.phone) {
                    enriched.country = inferred
                    enriched.countryIsEstimated = true
                }
                completed += 1
                if !opened { unreadable += 1 }
                let titleUpgraded = enriched.title != row.title
                if row.crmContactValues != enriched.crmContactValues || titleUpgraded {
                    let candidate = enriched
                    do {
                        data = try await store.write { value in
                            guard let i = value.inquiries.firstIndex(where: { $0.id == row.id }) else { return }
                            let live = value.inquiries[i].email
                            guard !live.isEmpty, live.caseInsensitiveCompare(row.email) == .orderedSame else { return }
                            if !titlesOnly {
                                value.inquiries[i].fillCRMContactBlanks(from: candidate, companiesOnly: companiesOnly,
                                                                       signaturesOnly: signaturesOnly)
                            }
                            if titleUpgraded && AtlasIntake.isGenericFormTitle(value.inquiries[i].title) {
                                value.inquiries[i].title = candidate.title
                            }
                        }
                        if data.inquiry(row.id)?.crmContactValues != row.crmContactValues || data.inquiry(row.id)?.title != row.title { updated += 1 }
                    } catch { unreadable += 1 }
                }
                if completed.isMultiple(of: 10) { publish(true) }
            }
            publish(false)
        }
    }

    func linked(_ key: String) -> AtlasInquiry? {
        guard let link = data.links.first(where: { $0.key == key && data.configuration.includes($0.account) }) else { return nil }
        return data.inquiry(link.inquiry)
    }
}

private let atlasAccent = Palette.accent
private let atlasAmber = AtlasVisual.amber

struct AtlasDashboard: View {
    @ObservedObject var crm: AtlasWorkspace
    @ObservedObject var mail: AppState
    @FocusState private var searchFocused: Bool
    @AppStorage("atlas.ui.board") private var board = false
    @AppStorage("atlas.ui.sidebarWidth") private var sidebarWidth: Double = 252
    @State private var sidebarDragBase: Double?
    @State private var sidebar = true
    @State private var category = "全部询盘"
    @State private var stage: AtlasStage?
    @State private var country = ""
    @State private var account = ""
    @State private var sort = "最新"
    @State private var index = 0
    @State private var now = Date()
    @State private var selectedContact: String?
    @State private var contactPage = 0
    @State private var recentOnly = false
    private let ticker = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
    private var background: Color { Palette.elevated }
    private var surface: Color { Palette.surface }
    private var hairline: Color { Palette.hairline }
    private var visiblePipeline: [AtlasStage: Int] {
        Dictionary(grouping: scope.filter { !$0.archived }, by: \.stage).mapValues(\.count)
    }
    private var projection: AtlasCRMIndex { crm.index }
    private var scope: [AtlasInquiry] {
        projection.scoped(crm.data.inquiries, account: account, source: crm.source,
                          country: country, since: recentOnly ? AtlasBeijing.calendar.date(byAdding: .day, value: -30, to: now) : nil)
    }
    private func lastReplyDate(for item: AtlasInquiry, view: AtlasCRMIndex, sentByAccount: [String: [String: Date]]) -> Date? {
        let links = view.linksByInquiry[item.id] ?? []
        var latest: Date? = links.compactMap { $0.date > item.created.addingTimeInterval(60) ? $0.date : nil }.max()
        if let threadDate = crm.cachedThreadActivity[item.id], threadDate > item.created.addingTimeInterval(60) {
            if latest == nil || threadDate > latest! { latest = threadDate }
        }
        if !item.email.isEmpty {
            let email = item.email.lowercased()
            let linkedAccounts = Set(links.map(\.account))
            let candidateAccounts = linkedAccounts.isEmpty ? Set(sentByAccount.keys) : linkedAccounts
            for accID in candidateAccounts {
                if let sentDate = sentByAccount[accID]?[email], sentDate >= item.created.addingTimeInterval(-300) {
                    if latest == nil || sentDate > latest! { latest = sentDate }
                }
            }
        }
        for quote in crm.data.quotes where quote.inquiry == item.id {
            if let sentAt = quote.sentAt, latest == nil || sentAt > latest! { latest = sentAt }
        }
        return latest
    }
    private func elapsedDaysText(since date: Date) -> String {
        let cal = AtlasBeijing.calendar
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
        if days <= 0 { return "今天" }
        return "\(days) 天前"
    }
    private func isReplyStale(since date: Date, item: AtlasInquiry) -> Bool {
        guard item.active else { return false }
        let cal = AtlasBeijing.calendar
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
        return days >= 7
    }
    private var todayReplySnapshot: AtlasReplySnapshot? {
        guard let snapshot = crm.replySnapshot, snapshot.day == AtlasBeijing.day(for: now) else { return nil }
        return snapshot
    }
    private var firstRepliesToday: Set<UUID> {
        guard let buckets = todayReplySnapshot?.buckets else { return [] }
        return buckets.inquiryIDs(account: account, followup: false)
            .union(buckets.unverifiedFirstIDs(account: account))
    }
    private var followupRepliesToday: Set<UUID> {
        todayReplySnapshot?.buckets.inquiryIDs(account: account, followup: true) ?? []
    }

    private func followupDueToday(_ task: AtlasFollowup) -> Bool {
        !task.done && AtlasBeijing.calendar.isDate(task.due, inSameDayAs: now) &&
            crm.data.inquiry(task.inquiry)?.active == true
    }

    private func pendingInquiryIDs(in rows: [AtlasInquiry], todayOnly: Bool) -> Set<UUID> {
        let sent = todayReplySnapshot?.buckets
        var replied = sent?.inquiryIDs(account: "", followup: false) ?? []
        replied.formUnion(sent?.inquiryIDs(account: "", followup: true) ?? [])
        // An unverified *first* reply is nevertheless a verified sent reply.
        replied.formUnion(sent?.unverifiedFirstIDs(account: "") ?? [])
        let candidates = rows.compactMap { row -> (UUID, [AtlasLink])? in
            let links = projection.linksByInquiry[row.id] ?? []
            // linked dates are original message timestamps, not import times.
            // The intake mailbox supplies the receive date. Externally pasted/imported
            // mail has no trustworthy mailbox receipt timestamp.
            let firstReceived = links.filter { $0.account != AtlasImport.externalAccount }.map(\.date).min()
            guard AtlasBeijing.isPending(received: firstReceived, active: row.active, replied: replied.contains(row.id),
                                         todayOnly: todayOnly, now: now) else { return nil }
            return (row.id, links)
        }
        let confirmed = mail.atlasConfirmedReplyKeys(in: candidates.flatMap { $0.1 })
        return Set(candidates.compactMap { id, links in
            links.contains { confirmed.contains($0.key) } ? nil : id
        })
    }

    private var recentUnrepliedEmails: [MailMessage] {
        let includedIDs = Set(mail.accounts.map(\.id).filter { crm.data.configuration.includes($0) })
        let targetAccounts: Set<String> = account.isEmpty ? includedIDs : includedIDs.intersection([account])
        guard !targetAccounts.isEmpty else { return [] }
        let view = projection
        let query = crm.search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let countryFilter = country.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = mail.atlasRecentUnrepliedEmails(
            accountIDs: targetAccounts,
            links: crm.data.links,
            inquiries: crm.data.inquiries,
            todayReplies: todayReplySnapshot?.replies ?? [],
            sentByAccount: crm.cachedSentRecipients,
            now: now
        )
        return all.filter { msg in
            let linkedRows = (view.linksByKey[msg.key] ?? []).compactMap { crm.data.inquiry($0.inquiry) }
            if !crm.source.isEmpty {
                guard linkedRows.contains(where: { view.sources($0).contains(crm.source) }) else { return false }
            }
            if !countryFilter.isEmpty {
                guard linkedRows.contains(where: { $0.country.lowercased().contains(countryFilter) }) else { return false }
            }
            if !query.isEmpty {
                let mailHay = [msg.sender, msg.fromAddress ?? "", msg.subject, msg.preview].joined(separator: "\n").lowercased()
                if mailHay.contains(query) { return true }
                return linkedRows.contains { view.matches(crm.search, row: $0) }
            }
            return true
        }
    }

    private var matches: [AtlasInquiry] {
        let view = projection
        let sentByAccount = sort == "最久未回" ? crm.cachedSentRecipients : [:]
        let pending: Set<UUID> = category == "待回复" ? pendingInquiryIDs(in: statisticsScope, todayOnly: false) : []
        return scope.filter { row in
            (category == "已归档" ? row.archived : !row.archived) &&
            (category != "待回复" || pending.contains(row.id)) &&
            (category != "今日首回询盘" || firstRepliesToday.contains(row.id)) &&
            (category != "已星标" || row.starred) &&
            (category != "已报价" || row.stage == .quoted) &&
            (stage == nil || stage == row.stage || category == "待回复") &&
            view.matches(crm.search, row: row)
        }.sorted { lhs,rhs in
            if sort == "最早" { return lhs.created < rhs.created }
            if sort == "最久未回" {
                let a = lastReplyDate(for: lhs, view: view, sentByAccount: sentByAccount) ?? lhs.created
                let b = lastReplyDate(for: rhs, view: view, sentByAccount: sentByAccount) ?? rhs.created
                if a != b { return a < b }
            }
            if sort == "跟进日期" {
                let a = crm.data.tasks(lhs).first { !$0.done }?.due ?? .distantFuture
                let b = crm.data.tasks(rhs).first { !$0.done }?.due ?? .distantFuture
                if a != b { return a < b }
            }
            return lhs.created > rhs.created
        }
    }
    private var sidebarResizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 5)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if sidebarDragBase == nil { sidebarDragBase = sidebarWidth }
                        let base = sidebarDragBase ?? sidebarWidth
                        sidebarWidth = min(380, max(190, base + Double(value.translation.width)))
                    }
                    .onEnded { _ in sidebarDragBase = nil }
            )
    }

    var body: some View {
        GeometryReader { geo in
            let effectiveSidebar = sidebar ? min(380, max(190, CGFloat(sidebarWidth))) : 0
            HStack(spacing: 0) {
                if sidebar {
                    navigation.frame(width: effectiveSidebar)
                    sidebarResizeHandle
                }
                VStack(spacing: 0) {
                    toolbar
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            heading
                            if !crm.historySummary.isEmpty { Text(crm.historySummary).font(.caption).foregroundStyle(.secondary) }
                            if crm.page != .inquiries { sharedScopeControls }
                            switch crm.page {
                            case .inquiries:
                                let usedSidebar: CGFloat = sidebar ? effectiveSidebar + 5 : 0
                                let padding: CGFloat = geo.size.width < 1000 ? 32 : 52
                                let tableWidth = max(0, min(1500, geo.size.width - usedSidebar) - padding)
                                AtlasPipelineCard(counts: visiblePipeline, selected: stage, date: now, source: crm.source,
                                                  columns: tableWidth >= 830 ? 8 : 4) { picked in
                                    category = "全部询盘"; stage = stage == picked ? nil : picked; index = 0
                                }
                                metrics(columns: tableWidth >= 830 ? 6 : tableWidth >= 480 ? 3 : 2)
                                filters
                                if category == "24h 未回邮件" {
                                    recentEmailList(availableWidth: tableWidth)
                                } else if board { kanban } else {
                                    list(availableWidth: tableWidth)
                                }
                            case .contacts:
                                let usedSidebar: CGFloat = sidebar ? effectiveSidebar + 5 : 0
                                let padding: CGFloat = geo.size.width < 1000 ? 32 : 52
                                contacts(availableWidth: min(1500, geo.size.width - usedSidebar) - padding)
                            case .followups: followups
                            case .quotes: AtlasQuotesView(crm: crm, mail: mail, inquiries: scope)
                            case .statistics:
                                let available = geo.size.width - (sidebar ? effectiveSidebar + 5 : 0) - (geo.size.width < 1000 ? 32 : 52)
                                statistics(columns: available >= 830 ? 6 : available >= 480 ? 3 : 2)
                            }
                        }
                        .padding(geo.size.width < 1000 ? 16 : 26)
                        .frame(maxWidth: 1500)
                        .frame(maxWidth: .infinity)
                    }
                }
                .background(background)
            }
        }
        .padding(.top, 27)
        .background(Palette.elevated)
        .tint(Palette.brandFill)
        .onChange(of: crm.search) { _, _ in index = 0; contactPage = 0 }
        .onChange(of: crm.source) { _, _ in index = 0; contactPage = 0; selectedContact = nil }
        .onChange(of: account) { _, _ in index = 0; contactPage = 0; selectedContact = nil }
        .onChange(of: country) { _, _ in index = 0; contactPage = 0 }
        .onChange(of: recentOnly) { _, _ in index = 0; contactPage = 0 }
        .onChange(of: mail.accounts.map(\.id)) { _, ids in
            if !account.isEmpty && !ids.contains(account) { account = "" }
        }
        .environment(\.timeZone, AtlasBeijing.zone)
        .environment(\.calendar, AtlasBeijing.calendar)
        .onReceive(ticker) { now = $0; crm.refreshReplyCounts(mail) }
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                AtlasMailMark(size: 27)
                Text("Atlas Mail").font(.system(size: 15, weight: .semibold))
                Text("CRM").font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .foregroundStyle(Palette.accent)
                    .background(Palette.accent.opacity(0.12), in: Capsule())
            }.padding(.bottom, 20).padding(.leading, 8).padding(.top, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(AtlasWorkspace.Page.allCases, id: \.self) { item in
                        let followupBadge = Set(crm.data.dueTasks(now: now).map(\.inquiry)).union(crm.cachedAwaitingFollowups.keys).count
                        navButton(item.rawValue, icon: item.icon, selected: crm.page == item,
                                  count: item == .followups ? followupBadge : nil) {
                            crm.page = item
                        }
                    }
                    Divider().padding(.vertical, 8)
                    Text("邮箱账号").font(.caption.weight(.semibold)).foregroundStyle(Palette.secondaryText).padding(.leading, 10)
                    let totals = mailboxTotals
                    navButton("全部邮箱", icon: "tray.2", selected: account.isEmpty, count: nil) {
                        selectMailbox("")
                    }
                    ForEach(mail.accounts) { mailbox in
                        let address = mail.email(for: mailbox.id)
                        navButton(address.isEmpty ? mailbox.name : address, icon: "envelope", selected: account == mailbox.id,
                                  count: totals[mailbox.id, default: 0]) {
                            selectMailbox(mailbox.id)
                        }
                    }
                    Divider().padding(.vertical, 8)
                    Text("网站来源").font(.caption.weight(.semibold)).foregroundStyle(Palette.secondaryText).padding(.leading, 10)
                    navButton("全部网站来源", icon: "globe", selected: crm.source.isEmpty, count: nil) {
                        crm.source = ""; category = "全部询盘"; stage = nil
                    }
                    ForEach(crm.effectiveSourceNames(mail: mail) + [AtlasIntake.direct, AtlasIntake.unknown], id: \.self) { domain in
                        navButton(domain, icon: "circle.fill", selected: crm.source == domain,
                                  count: sourceTotal(domain)) {
                            crm.source = domain; category = "全部询盘"; stage = nil
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
            }
            Divider()
            navButton("工作区设置", icon: "gearshape", selected: false, count: nil) { crm.settingUp = true }
            navButton("返回邮件", icon: "arrow.left", selected: false, count: nil) { crm.opened = false }
        }
        .padding(12)
        .background(ColumnBackground(material: .sidebar))
        .overlay(alignment: .trailing) { Rectangle().fill(Palette.hairline).frame(width: 0.5) }
    }
    private var mailboxTotals: [String: Int] { crm.cachedMailboxTotals }
    private func sourceTotal(_ domain: String) -> Int {
        if account.isEmpty { return crm.cachedSourceTotalsAll[domain, default: 0] }
        return crm.cachedSourceTotalsByAccount[account]?[domain, default: 0] ?? 0
    }
    private func selectMailbox(_ id: String) {
        account = id; crm.source = ""; category = "全部询盘"; stage = nil
        if !country.isEmpty { country = "" }
        index = 0; selectedContact = nil
    }
    private func navButton(_ title: String, icon: String, selected: Bool, count: Int?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).foregroundStyle(icon == "circle.fill" ? AtlasVisual.sources(title) : (selected ? Palette.accent : Palette.secondaryText)).font(.system(size: icon == "circle.fill" ? 8 : 14)).frame(width: 17)
                Text(title).lineLimit(1).truncationMode(.middle).foregroundStyle(selected ? Palette.accent : Color.primary)
                Spacer(minLength: 0)
                if let count, count > 0 { Text(count.formatted()).font(.caption.monospacedDigit()).padding(5).foregroundStyle(Palette.secondaryText).background(Palette.subtle, in: Capsule()) }
            }
            .padding(.horizontal, 11).frame(height: 37)
            .background(selected ? Palette.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius))
            .overlay(alignment: .leading) {
                if selected { Capsule().fill(Palette.accent).frame(width: 2, height: 15).padding(.leading, 3) }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : []).help(title)
    }
    private var toolbar: some View {
        HStack(spacing: 12) {
            Button { sidebar.toggle() } label: { Image(systemName: "sidebar.left") }.help("收起或展开导航").accessibilityLabel("收起或展开导航")
            if !sidebar { Button("返回邮件") { crm.opened = false } }
            Text("Atlas CRM › \(crm.page.rawValue)").font(.subheadline).lineLimit(1)
            Text("北京时间").font(.caption2).foregroundStyle(.secondary).fixedSize()
                .help("工作台所有日期按 Asia/Shanghai（UTC+8）显示")
            Spacer(minLength: 4)
            TextField("搜索客户、域名、主题或设备", text: $crm.search).textFieldStyle(.roundedBorder)
                .frame(maxWidth: 285).focused($searchFocused)
                .onSubmit { index = 0 }
                .background(Button("") { searchFocused = true }.keyboardShortcut("k", modifiers: .command).opacity(0).accessibilityHidden(true))
            Button { crm.reload() } label: { Image(systemName: "arrow.clockwise") }.help("重新载入本地资料").accessibilityLabel("重新载入本地资料")
            Button { crm.show(.followups) } label: { Image(systemName: "bell") }.help("查看跟进任务").accessibilityLabel("查看跟进任务")
        }.padding(.horizontal, 20).frame(height: 60).background(surface)
    }
    private var heading: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 16) {
                headingIdentity
                Spacer(minLength: 8)
                headingActions
            }
            VStack(alignment: .leading, spacing: 10) {
                headingIdentity
                ScrollView(.horizontal) { headingActions }.scrollIndicators(.hidden)
            }
        }
        .padding(.bottom, 2)
    }
    private var headingIdentity: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("商务工作台", systemImage: crm.page.icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(atlasAccent)
            Text(crm.page.rawValue)
                .font(.system(size: 30, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(pagePurpose).font(.subheadline).foregroundStyle(.secondary)
        }
    }
    private var pagePurpose: String {
        switch crm.page {
        case .inquiries: return "查看新询盘、回信和各阶段进度。"
        case .contacts: return "从公司和联系人找到对应询盘。"
        case .followups: return "先看逾期和今日待办，再安排下一步。"
        case .quotes: return "管理草稿、报价版本与发送记录。"
        case .statistics: return "查看各阶段、报价与市场分布。"
        }
    }
    private var headingActions: some View {
        HStack(spacing: 7) {
            if crm.page == .inquiries || crm.page == .contacts {
                if crm.page == .inquiries, !mail.atlasCandidates.isEmpty {
                    Button("待核对（\(mail.atlasCandidates.count)）") { crm.reviewNewMail(mail) }
                        .disabled(crm.checkingCandidates)
                }
                Button(crm.enriching ? "补全中…" : "补全客户资料") { crm.enrichCustomers(mail) }.disabled(crm.enriching || crm.scanningHistory)
                if crm.page == .inquiries {
                    Button(crm.scanningHistory ? "整理中…" : "整理历史邮件") { crm.startHistory(mail) }.disabled(crm.scanningHistory)
                    Button("导入邮件") { crm.importing = true }
                    Button { crm.intake = AtlasIntake(inquiry: AtlasInquiry(source: AtlasIntake.unknown)) } label: {
                        Label("新建询盘", systemImage: "plus")
                    }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
    private var sharedScopeControls: some View {
        HStack(spacing: 10) {
            Picker("邮箱", selection: $account) {
                Text("全部").tag("")
                ForEach(mail.accounts.filter { crm.data.configuration.includes($0.id) }) { Text(mail.email(for: $0.id)).tag($0.id) }
            }.frame(maxWidth: 235)
            TextField("国家或地区", text: $country).textFieldStyle(.roundedBorder).frame(maxWidth: 130)
            Toggle("近 30 天", isOn: $recentOnly).toggleStyle(.checkbox)
            Button("清空筛选") {
                crm.search = ""; crm.source = ""; country = ""; account = ""; recentOnly = false; selectedContact = nil
            }
            Spacer(minLength: 0)
        }
    }
    private var statisticsScope: [AtlasInquiry] {
        let view = projection
        return scope.filter { view.matches(crm.search, row: $0) }
    }
    private func metrics(columns: Int) -> some View {
        let base = (crm.page == .statistics ? statisticsScope : scope).filter { !$0.archived }
        let ids = Set(base.map(\.id))
        let snapshot = todayReplySnapshot
        let expected = snapshot.map { value in
            account.isEmpty ? value.expectedAccounts : value.expectedAccounts.intersection([account])
        } ?? []
        let partial = snapshot.map { !expected.isSubset(of: $0.checkedAccounts) } ?? false
        let replyCount = snapshot?.replies.filter { account.isEmpty || $0.account == account }.count
        let inquiryCount = ids.intersection(firstRepliesToday).count
        let unverifiedFirst = ids.intersection(snapshot?.buckets.unverifiedFirstIDs(account: account) ?? []).count
        let awaitingIDs = Set(crm.cachedAwaitingFollowups.keys)
        let followupCount = ids.intersection(awaitingIDs).count
        let labels = AtlasReplyMetricLabels(replyCount: replyCount, inquiries: inquiryCount, followups: followupCount,
                                            checking: crm.checkingReplies, partial: partial, unverifiedFirst: 0)
        let explanation = crm.checkingReplies ? "正在核对已发送邮件；先显示已确认的封数" :
            (partial ? "部分邮箱未能完整核对；可点此重试" : "按已发送回信去重，不含普通发信和收到的邮件")
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: columns), spacing: 1) {
            metric("全部询盘", count: base.count, icon: "tray", color: atlasAccent) { crm.page = .inquiries; category = "全部询盘"; stage = nil }
            metric("24h 未回邮件", count: recentUnrepliedEmails.count, icon: "sparkle", color: .blue,
                   note: "最近 24 小时内收件箱新收到且尚未回复的邮件（不含已发、草稿、垃圾邮件、回收站、退信、DMARC 与自动回复）；点击查看列表。") {
                crm.page = .inquiries; category = "24h 未回邮件"; stage = nil; board = false
            }
            metric("今日回信封数", count: replyCount ?? 0, icon: "arrowshape.turn.up.left", color: Palette.mint, value: labels.replies, note: explanation) {
                if !crm.checkingReplies { crm.refreshReplyCounts(mail, force: true) }
            }
            metric("今日首回询盘", count: inquiryCount, icon: "tray.full", color: Palette.mint, value: labels.inquiries,
                   note: unverifiedFirst > 0 ? "含 \(unverifiedFirst) 条早于今日收到的询盘（按当前已同步发件记录与已关联发件邮件未见更早回信）。" :
                       "今日第一次回复的询盘；已有历史回信的归入跟进。") {
                crm.page = .inquiries; category = "今日首回询盘"; stage = nil
            }
            metric("今日跟进", count: followupCount, icon: "calendar", color: atlasAmber, value: followupCount.formatted(),
                   note: "客户已回复、我尚未回复的询盘（按询盘去重，近 7 天或未读）。") { crm.page = .followups }
            metric("已报价", count: base.filter { $0.stage == .quoted }.count, icon: "doc.text", color: AtlasVisual.violet) { crm.page = .inquiries; category = "已报价"; stage = nil }
        }
        .padding(1).background(hairline)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
    private func metric(_ name: String, count: Int, icon: String, color: Color, value: String? = nil, note: String? = nil, action: @escaping () -> Void) -> some View {
        let display = value ?? count.formatted()
        let unit = ["今日回信封数", "24h 未回邮件"].contains(name) ? "封" : "条"
        return Button { index = 0; action() } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(color)
                    .frame(width: 25, height: 25)
                    .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(display).font(.system(size: 25, weight: .semibold)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.64)
                        if display.last?.isNumber == true {
                            Text(unit).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 68)
            .background(surface)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine).help(note ?? name)
            .accessibilityHint(note ?? "")
    }
    private var filters: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 12) {
                ScrollView(.horizontal) {
                HStack(spacing: 13) {
                ForEach(["全部询盘", "24h 未回邮件", "待回复", "今日首回询盘", "已星标", "已报价", "已归档"], id: \.self) { tab in
                    Button(tab) {
                        category = tab; index = 0
                        if tab == "24h 未回邮件" || tab == "待回复" { stage = nil }
                    }
                        .buttonStyle(.plain).foregroundStyle(category == tab ? atlasAccent : Color.secondary)
                        .fixedSize()
                        .accessibilityAddTraits(category == tab ? .isSelected : [])
                }
                }.padding(.vertical, 3)
                }.scrollIndicators(.hidden)
                Spacer(minLength: 0)
                Picker("视图", selection: $board) {
                    Label("列表", systemImage: "list.bullet").tag(false)
                    Label("看板", systemImage: "rectangle.split.3x1").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 142)
                    .disabled(category == "24h 未回邮件")
            }
            HStack {
                Picker("阶段", selection: $stage) {
                    Text("全部").tag(AtlasStage?.none)
                    ForEach(AtlasStage.allCases) { Text($0.label).tag(Optional($0)) }
                }.frame(maxWidth: 150).disabled(category == "24h 未回邮件")
                Picker("账号", selection: $account) {
                    Text("全部").tag("")
                    ForEach(mail.accounts.filter { crm.data.configuration.includes($0.id) }) { Text(mail.email(for: $0.id)).tag($0.id) }
                }.frame(maxWidth: 195)
                TextField("国家或地区", text: $country).textFieldStyle(.roundedBorder).frame(maxWidth: 130)
                Picker("排序", selection: $sort) { ForEach(["最新","最早","跟进日期","最久未回"], id: \.self) { Text($0) } }.frame(maxWidth: 150)
                Toggle("近 30 天", isOn: $recentOnly).toggleStyle(.checkbox)
                Button("清空") { crm.search = ""; crm.source = ""; stage = nil; account = ""; country = ""; recentOnly = false; index = 0 }
            }.onChange(of: stage) { _, _ in index = 0 }
             .onChange(of: account) { _, _ in index = 0 }
             .onChange(of: country) { _, _ in index = 0 }
        }.padding(14).background(surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
    }
    private func recentEmailList(availableWidth: CGFloat) -> some View {
        let width = max(585, availableWidth)
        let compact = width < 1010
        let senderWidth = min(compact ? 172 : 210, max(130, width * 0.21))
        let mailboxWidth = min(185, max(125, width * 0.16))
        let rows = recentUnrepliedEmails
        let sorted = sort == "最早" ? rows.sorted { $0.date < $1.date } : rows
        let page = min(index, max(0, (sorted.count - 1) / 10))
        let view = projection
        return ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                if sorted.isEmpty {
                    empty("近 24 小时没有未回复邮件", "新收到的收件箱邮件（排除退信、DMARC 与自动回复）会显示在这里。", icon: "checkmark.circle")
                }
                if !sorted.isEmpty {
                    HStack(spacing: 9) {
                        Text("发件人／邮箱").frame(width: senderWidth, alignment: .leading)
                        Text("邮件主题／摘要").frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                        if !compact { Text("接收邮箱").frame(width: mailboxWidth, alignment: .leading) }
                        Text("收到时间").frame(width: 96, alignment: .leading)
                        Text("CRM 状态").frame(width: 78, alignment: .leading)
                        Text("操作").frame(width: 68, alignment: .trailing)
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).frame(height: 34)
                    Divider()
                }
                ForEach(Array(sorted.dropFirst(page * 10).prefix(10)), id: \.key) { msg in
                    let linkedInquiry = (view.linksByKey[msg.key] ?? []).compactMap { crm.data.inquiry($0.inquiry) }.first
                    let fromEmail = MailAddresses.extract(msg.fromAddress ?? "").first ?? MailAddresses.extract(msg.sender).first ?? ""
                    let mailboxEmail = mail.email(for: msg.accountID)
                    HStack(spacing: 9) {
                        Button {
                            crm.inquiryID = nil
                            crm.opened = false
                            mail.open(msg)
                        } label: {
                            HStack(spacing: 9) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(msg.sender.isEmpty ? (fromEmail.isEmpty ? "未知发件人" : fromEmail) : msg.sender)
                                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                                    if !fromEmail.isEmpty && fromEmail.caseInsensitiveCompare(msg.sender) != .orderedSame {
                                        Text(fromEmail).font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                    if compact && !mailboxEmail.isEmpty {
                                        Text(mailboxEmail).font(.caption2).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                }.frame(width: senderWidth, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(msg.subject.isEmpty ? "（无主题）" : msg.subject)
                                        .font(.subheadline.weight(.medium)).lineLimit(1)
                                    let snippet = msg.preview.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !snippet.isEmpty {
                                        Text(snippet).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }.frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                                if !compact {
                                    Text(mailboxEmail.isEmpty ? msg.accountID : mailboxEmail)
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                        .frame(width: mailboxWidth, alignment: .leading)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(AtlasBeijing.shortDateTime(msg.date))
                                        .font(.system(size: 11, design: .monospaced)).lineLimit(1)
                                    Text(AtlasBeijing.elapsedRecentText(since: msg.date, now: now))
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }.frame(width: 96, alignment: .leading)
                                Group {
                                    if let linkedInquiry {
                                        AtlasStageBadge(stage: linkedInquiry.stage)
                                    } else {
                                        Text("未建询盘")
                                            .font(.caption.weight(.medium)).lineLimit(1)
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .foregroundStyle(.secondary)
                                            .background(Palette.subtle, in: Capsule())
                                    }
                                }.frame(width: 78, alignment: .leading)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help("打开原邮件")
                        Group {
                            if let linkedInquiry {
                                Button("看询盘") { crm.inquiryID = linkedInquiry.id }
                                    .buttonStyle(.bordered).controlSize(.small)
                            } else {
                                Button("转为询盘") { crm.intakeFromMessage(msg, mail: mail) }
                                    .buttonStyle(.borderedProminent).controlSize(.small)
                            }
                        }.frame(width: 68, alignment: .trailing)
                    }
                    .padding(.horizontal, 12).frame(minHeight: compact ? 60 : 54)
                    Divider().padding(.horizontal, 12)
                }
                if !sorted.isEmpty {
                    HStack {
                        Text("共 \(sorted.count) 封 · 第 \(page + 1) 页").foregroundStyle(.secondary)
                        Spacer()
                        Button("上一页") { index = page - 1 }.disabled(page == 0)
                        Button("下一页") { index = page + 1 }.disabled((page + 1) * 10 >= sorted.count)
                    }.padding(13)
                }
            }.frame(width: sorted.isEmpty ? max(0, availableWidth) : width)
        }.background(surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(hairline))
    }

    private func list(availableWidth: CGFloat) -> some View {
        let width = max(585, availableWidth)
        let compact = width < 1010
        let showReplyColumn = width >= 745
        let customerWidth = min(compact ? 172 : 208, max(130, width * 0.20))
        let companyWidth = min(175, max(120, width * 0.14))
        let rows = matches
        let page = min(index, max(0, (rows.count - 1) / 10))
        let view = projection
        let sentByAccount = crm.cachedSentRecipients
        return ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty { empty(crm.loaded ? "没有符合条件的询盘" : "载入本地资料", "可从邮件阅读区转为询盘，或手动新建。", icon: "tray") }
            if !rows.isEmpty {
                HStack(spacing: 9) {
                    Color.clear.frame(width: 16)
                    Text(compact ? "客户／公司" : "客户／邮箱").frame(width: customerWidth, alignment: .leading)
                    if !compact { Text("客户公司").frame(width: companyWidth, alignment: .leading) }
                    Text("询盘主题").frame(minWidth: 114, maxWidth: .infinity, alignment: .leading)
                    Text("国家／地区").frame(width: compact ? 72 : 90, alignment: .leading)
                    Text(showReplyColumn ? "询盘日期" : "来信／回复").frame(width: 75, alignment: .leading)
                    if showReplyColumn { Text("最新回复").frame(width: 78, alignment: .leading) }
                    Text("阶段").frame(width: 68, alignment: .leading)
                    Color.clear.frame(width: 12)
                }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 11).frame(height: 34)
                Divider()
            }
            ForEach(Array(rows.dropFirst(page * 10).prefix(10))) { item in
                let replyDate = lastReplyDate(for: item, view: view, sentByAccount: sentByAccount)
                HStack(spacing: 9) {
                    Button {
                        var next = item; next.starred.toggle()
                        let changed = next
                        crm.change { data in try data.save(changed, link: nil, existingOnly: false) }
                    } label: { Image(systemName: item.starred ? "star.fill" : "star").foregroundStyle(item.starred ? atlasAmber : Color.secondary) }
                    .buttonStyle(.plain).frame(width: 16).accessibilityLabel(item.starred ? "取消星标" : "添加星标")
                    Button { crm.inquiryID = item.id } label: {
                        HStack(spacing: 9) {
                            AtlasInquiryCustomerCell(row: item, compact: compact)
                                .frame(width: customerWidth, alignment: .leading)
                            if !compact {
                                Text(item.company.isEmpty ? "—" : item.company)
                                    .font(.subheadline).lineLimit(2)
                                    .foregroundStyle(item.company.isEmpty ? Color.secondary : Color.primary)
                                    .frame(width: companyWidth, alignment: .leading)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayTitle).font(.subheadline.weight(.medium)).lineLimit(2)
                                Text(view.sources(item).joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }.frame(minWidth: 114, maxWidth: .infinity, alignment: .leading)
                            AtlasRegionLabel(item: item, showEmpty: true)
                                .font(.caption).frame(width: compact ? 72 : 90, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(AtlasBeijing.shortDate(item.created))
                                    .font(.system(size: 10, design: .monospaced)).lineLimit(1)
                                if !showReplyColumn, let replyDate {
                                    Text(AtlasBeijing.shortDate(replyDate))
                                        .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }.frame(width: 75, alignment: .leading)
                            if showReplyColumn {
                                VStack(alignment: .leading, spacing: 2) {
                                    if let replyDate {
                                        Text(AtlasBeijing.shortDate(replyDate, includeYear: false))
                                            .font(.caption.monospacedDigit()).lineLimit(1)
                                    } else {
                                        Text("—").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(elapsedDaysText(since: replyDate ?? item.created))
                                        .font(.caption2)
                                        .foregroundStyle(isReplyStale(since: replyDate ?? item.created, item: item) ? atlasAmber : Color.secondary)
                                        .lineLimit(1)
                                }.frame(width: 78, alignment: .leading)
                            }
                            AtlasStageBadge(stage: item.stage).frame(width: 68, alignment: .leading)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                .frame(width: 12, alignment: .trailing)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.padding(.horizontal, 11).frame(minHeight: compact ? 60 : 54)
                Divider().padding(.leading, 27)
            }
            if !rows.isEmpty {
                HStack {
                    Text("共 \(rows.count) 条 · 第 \(page + 1) 页").foregroundStyle(.secondary)
                    Spacer()
                    Button("上一页") { index = page - 1 }.disabled(page == 0)
                    Button("下一页") { index = page + 1 }.disabled((page + 1) * 10 >= rows.count)
                }.padding(13)
            }
            }.frame(width: rows.isEmpty ? max(0, availableWidth) : width)
        }.background(surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(hairline))
    }
    private var kanban: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 12) {
                ForEach(AtlasStage.allCases) { phase in
                    let rows = matches.filter { $0.stage == phase }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { AtlasStageBadge(stage: phase); Spacer(); Text(rows.count.formatted()).foregroundStyle(.secondary) }
                        ForEach(rows) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                Button { crm.inquiryID = item.id } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(item.displayTitle).font(.headline).lineLimit(2)
                                        AtlasCustomerLine(item: item)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(.plain)
                                Menu("修改阶段") {
                                    ForEach(AtlasStage.allCases) { next in
                                        Button(next.label) {
                                            var row = item; row.stage = next
                                            let updated = row
                                            crm.change { try $0.save(updated, link: nil, existingOnly: false) }
                                        }
                                    }
                                }.controlSize(.small)
                            }.padding(12).background(surface, in: RoundedRectangle(cornerRadius: 10))
                            .draggable(item.id.uuidString)
                        }
                        if rows.isEmpty { Text("暂无询盘").foregroundStyle(.secondary).font(.caption).padding(.vertical, 12) }
                    }.padding(12).frame(width: 250).background(atlasAccent.opacity(0.07), in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
                        .dropDestination(for: String.self) { values, _ in
                            guard values.count == 1, let id = UUID(uuidString: values[0]), var row = crm.data.inquiry(id), row.stage != phase, !crm.busy else { return false }
                            row.stage = phase
                            let updated = row
                            crm.change { try $0.save(updated, link: nil, existingOnly: false) }
                            return true
                        }
                }
            }.padding(.bottom, 8)
        }
    }
    private func contacts(availableWidth: CGFloat) -> some View {
        let groups = projection.directory(scope, query: crm.search)
        let pageSize = 50
        let totalPages = max(1, (groups.count + pageSize - 1) / pageSize)
        let page = min(contactPage, totalPages - 1)
        let pageRows = Array(groups.dropFirst(page * pageSize).prefix(pageSize))
        let width = max(580, availableWidth)
        let contactWidth = min(290, max(150, width * 0.29))
        let regionWidth = min(126, max(80, width * 0.14))
        let dateWidth: CGFloat = width < 690 ? 85 : 105
        let linkedCount = groups.reduce(0) { $0 + $1.inquiries.count }
        return VStack(alignment: .leading, spacing: 0) {
            if groups.isEmpty {
                empty("没有符合条件的客户", "可更改搜索条件，或从邮件创建询盘。", icon: "person.2")
            } else {
                HStack {
                    Label("客户目录", systemImage: "person.2").font(.headline)
                    Spacer(minLength: 6)
                    Text("\(groups.count.formatted()) 位客户 · \(linkedCount.formatted()) 条询盘")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }.padding(.horizontal, 14).padding(.vertical, 11)
                Divider()
                ScrollView(.horizontal) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 10) {
                            Text("联系人／邮箱").frame(width: contactWidth, alignment: .leading)
                            Text("公司／官网").frame(minWidth: 98, maxWidth: .infinity, alignment: .leading)
                            Text("国家／地区").frame(width: regionWidth, alignment: .leading)
                            Text("最近询盘").frame(width: dateWidth, alignment: .leading)
                            Text("询盘").frame(width: 37, alignment: .trailing)
                            Color.clear.frame(width: 14)
                        }.font(.caption.weight(.semibold)).foregroundStyle(Palette.secondaryText)
                            .padding(.leading, 14).padding(.trailing, 24).frame(height: 32).background(Palette.subtle)
                            .accessibilityAddTraits(.isHeader)
                        Divider()
                        ForEach(pageRows) { card in
                            contactRow(card, contactWidth: contactWidth, regionWidth: regionWidth, dateWidth: dateWidth)
                            Divider().padding(.horizontal, 14)
                        }
                    }
                    // Use the scroll viewport, which accounts for the scrollbar and actual insets.
                    .containerRelativeFrame(.horizontal, alignment: .leading) { viewport, _ in
                        max(580, viewport)
                    }
                }
                if groups.count > pageSize {
                    HStack {
                        Text("第 \(page + 1) / \(totalPages) 页").monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Button { selectedContact = nil; contactPage = max(0, page - 1) } label: {
                            Image(systemName: "chevron.left").frame(minWidth: 18)
                        }.help("上一页").accessibilityLabel("上一页").disabled(page == 0)
                        Button { selectedContact = nil; contactPage = min(totalPages - 1, page + 1) } label: {
                            Image(systemName: "chevron.right").frame(minWidth: 18)
                        }.help("下一页").accessibilityLabel("下一页").disabled(page + 1 >= totalPages)
                    }.font(.caption).padding(.horizontal, 14).padding(.vertical, 9)
                }
            }
        }.background(surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
            .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius))
            .overlay { RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(hairline).allowsHitTesting(false) }
    }

    private func safeWebsiteURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, host.contains("."),
              components.user == nil, components.password == nil,
              let url = components.url, Trust.outside(url) else { return nil }
        return url
    }

    private func websiteDisplayLabel(_ url: URL) -> String {
        let host = url.host ?? url.absoluteString
        let path = url.path == "/" ? "" : url.path
        return host + path
    }

    private func contactRow(_ card: AtlasContactCard, contactWidth: CGFloat, regionWidth: CGFloat, dateWidth: CGFloat) -> some View {
        let expanded = selectedContact == card.id
        let identity = card.name.isEmpty ? card.email : card.name
        let website = card.websites.lazy.compactMap { safeWebsiteURL($0) }.first
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button { selectedContact = expanded ? nil : card.id } label: {
                    HStack(spacing: 8) {
                        Text(identity.isEmpty ? "?" : String(identity.prefix(2)).uppercased())
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(atlasAccent)
                            .frame(width: 27, height: 27)
                            .background(atlasAccent.opacity(0.12), in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.name.isEmpty ? "未识别姓名" : card.name)
                                .font(.subheadline.weight(.semibold)).lineLimit(1)
                                .foregroundStyle(card.name.isEmpty ? Color.secondary : Color.primary)
                            if !card.email.isEmpty {
                                Text(card.email).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }.help([card.name, card.email].filter { !$0.isEmpty }.joined(separator: "\n"))
                    }.frame(width: contactWidth, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityHint(expanded ? "收起客户资料" : "展开客户资料")
                    .accessibilityAddTraits(expanded ? .isSelected : [])
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.companies.first ?? "—").font(.subheadline).lineLimit(1)
                        .help(card.companies.joined(separator: " · "))
                        .foregroundStyle(card.companies.isEmpty ? Color.secondary : Color.primary)
                    if let website {
                        Link(destination: website) {
                            HStack(spacing: 3) {
                                Text(websiteDisplayLabel(website)).lineLimit(1).truncationMode(.middle)
                                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .medium))
                            }
                            .font(.caption)
                            .foregroundStyle(atlasAccent)
                        }
                        .help("打开官网：\(website.absoluteString)")
                        .accessibilityLabel("打开官网 \(websiteDisplayLabel(website))")
                    }
                }
                .frame(minWidth: 98, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { selectedContact = expanded ? nil : card.id }
                Button { selectedContact = expanded ? nil : card.id } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            AtlasRegionLabel(item: card.regions.first, showEmpty: true)
                            if card.regions.count > 1 { Text("另 \(card.regions.count - 1) 个地区").foregroundStyle(.secondary) }
                        }.font(.caption).frame(width: regionWidth, alignment: .leading)
                        Group {
                            if let first = card.inquiries.first { atlasDirectoryDate(first.created) }
                            else { Text("—").font(.caption).foregroundStyle(.secondary) }
                        }.frame(width: dateWidth, alignment: .leading)
                        Text(card.inquiries.count.formatted()).font(.subheadline.monospacedDigit())
                            .frame(width: 37, alignment: .trailing)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(expanded ? atlasAccent : Palette.secondaryText)
                            .frame(width: 14, alignment: .center).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityHint(expanded ? "收起客户资料" : "展开客户资料")
                    .accessibilityAddTraits(expanded ? .isSelected : [])
            }.padding(.leading, 14).padding(.trailing, 24).frame(minHeight: 54)
                .background(expanded ? atlasAccent.opacity(0.09) : Color.clear)
            if expanded {
                VStack(alignment: .leading, spacing: 9) {
                    if !card.email.isEmpty { contactFacts("邮箱", [card.email]) }
                    contactFacts("联系人", card.names)
                    contactFacts("公司", card.companies)
                    contactFacts("职位", card.titles)
                    contactFacts("电话／WhatsApp", card.phones)
                    contactWebsiteFacts("公司网站", card.websites)
                    if !card.regions.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(card.regions) { AtlasRegionLabel(item: $0) }
                        }.font(.caption)
                    }
                    Divider()
                    Text("关联询盘").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(card.inquiries) { row in
                        Button { crm.inquiryID = row.id } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "tray").foregroundStyle(atlasAccent)
                                Text(row.displayTitle).lineLimit(2)
                                Spacer(minLength: 6)
                                atlasDirectoryDate(row.created).foregroundStyle(.secondary)
                                AtlasStageBadge(stage: row.stage)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                            }.padding(.vertical, 4).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("打开询盘，可编辑客户资料")
                    }
                }.padding(.horizontal, 14).padding(.vertical, 12).background(Palette.subtle)
            }
        }
    }

    private func atlasDirectoryDate(_ date: Date) -> some View {
        let calendar = AtlasBeijing.calendar
        let value = date.formatted(Date.FormatStyle(date: .numeric, time: .omitted, locale: Locale(identifier: "zh_CN"),
                                                    calendar: calendar, timeZone: calendar.timeZone))
        return Text(value).font(.caption.monospacedDigit()).lineLimit(1)
    }

    @ViewBuilder private func contactWebsiteFacts(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(label).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(values, id: \.self) { raw in
                        if let url = safeWebsiteURL(raw) {
                            Link(destination: url) {
                                HStack(spacing: 3) {
                                    Text(websiteDisplayLabel(url)).lineLimit(1).truncationMode(.middle)
                                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .medium))
                                }
                                .foregroundStyle(atlasAccent)
                            }
                            .help("打开官网：\(url.absoluteString)")
                        } else {
                            Text(raw).textSelection(.enabled)
                        }
                    }
                }
            }.font(.caption)
        }
    }

    @ViewBuilder private func contactFacts(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(label).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
                Text(values.joined(separator: " · ")).textSelection(.enabled)
            }.font(.caption)
        }
    }

    private var messages: some View {
        let rows = Dictionary(uniqueKeysWithValues: scope.map { ($0.id, $0) })
        let view = projection
        let records = crm.data.links.filter { link in
            guard let row = rows[link.inquiry], crm.data.configuration.includes(link.account),
                  account.isEmpty || link.account == account else { return false }
            return AtlasCRMIndex.matches(crm.search, row.searchFields + view.sources(row) + [link.subject, link.source])
        }.sorted { $0.date > $1.date }
        return LazyVStack(alignment: .leading, spacing: 8) {
            if records.isEmpty { empty("暂无已关联邮件", "只显示已关联的邮件，原邮件仍在各自邮箱。", icon: "envelope") }
            ForEach(records) { link in
                AtlasMailLink(crm: crm, mail: mail, link: link, showCustomer: true).padding(12).background(surface, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
    private var followups: some View {
        let ids = Dictionary(uniqueKeysWithValues: scope.map { ($0.id, $0) })
        let view = projection
        let rows = crm.data.followups.filter { task in
            guard let row = ids[task.inquiry] else { return false }
            return AtlasCRMIndex.matches(crm.search, row.searchFields + view.sources(row) + [task.title])
        }.sorted { $0.due < $1.due }
        let calendar = AtlasBeijing.calendar
        let day = calendar.startOfDay(for: now)
        let open = rows.filter { !$0.done && ids[$0.inquiry]?.active == true }
        let overdue = open.filter { $0.due < day }
        let today = open.filter { calendar.isDate($0.due, inSameDayAs: now) }
        let upcoming = open.filter { $0.due >= day && !calendar.isDate($0.due, inSameDayAs: now) }
        let paused = rows.filter { !$0.done && ids[$0.inquiry]?.active != true }
        let completed = rows.filter(\.done).reversed()
        let awaitingMap = crm.cachedAwaitingFollowups
        let awaitingRows = scope.filter { $0.active && awaitingMap[$0.id] != nil && view.matches(crm.search, row: $0) }
            .sorted { lhs, rhs in
                let a = awaitingMap[lhs.id]!, b = awaitingMap[rhs.id]!
                if a.unread != b.unread { return a.unread }
                return a.date > b.date
            }
        let repliedIDs = followupRepliesToday
        let sentFollowups = scope.filter { !$0.archived && repliedIDs.contains($0.id) && view.matches(crm.search, row: $0) }
            .sorted { $0.created > $1.created }
        return LazyVStack(alignment: .leading, spacing: 12) {
            if rows.isEmpty && sentFollowups.isEmpty && awaitingRows.isEmpty {
                empty("暂无跟进", "客户回复后待你回信的询盘会出现在这里，也可以从询盘详情手动安排跟进。", icon: "calendar")
            } else {
                if !open.isEmpty || !awaitingRows.isEmpty {
                    HStack(alignment: .top, spacing: 0) {
                        atlasTaskFigure("待我回信", value: awaitingRows.count, icon: "envelope.badge", tint: atlasAmber)
                        Divider().frame(height: 33)
                        atlasTaskFigure("已逾期", value: overdue.count, icon: "exclamationmark.circle", tint: atlasAmber)
                        Divider().frame(height: 33)
                        atlasTaskFigure("今日待办", value: today.count, icon: "calendar", tint: atlasAccent)
                        Divider().frame(height: 33)
                        atlasTaskFigure("即将到期", value: upcoming.count, icon: "clock", tint: AtlasVisual.cobalt)
                    }.padding(.vertical, 10).modifier(AtlasFollowupPanel(surface: surface, border: hairline))
                }
                if !awaitingRows.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        atlasTaskHeading("待我回信（客户已回复）", count: awaitingRows.count, icon: "envelope.badge", tint: atlasAmber)
                        Divider()
                        ForEach(awaitingRows) { row in
                            let pending = awaitingMap[row.id]!
                            Button { crm.inquiryID = row.id } label: {
                                HStack(spacing: 10) {
                                    if pending.unread {
                                        Circle().fill(atlasAccent).frame(width: 7, height: 7)
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.displayTitle).font(.subheadline.weight(.medium)).lineLimit(2)
                                        AtlasCustomerLine(item: row)
                                    }
                                    Spacer(minLength: 6)
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text(pending.unread ? "客户新回信（未读）" : "客户已回信")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(pending.unread ? atlasAmber : Palette.secondaryText)
                                        Text(AtlasBeijing.shortDate(pending.date, includeYear: false))
                                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                                }.padding(.horizontal, 14).padding(.vertical, 8)
                                    .frame(minHeight: 49).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityHint("打开对应询盘")
                            if row.id != awaitingRows.last?.id { Divider().padding(.horizontal, 14) }
                        }
                    }.modifier(AtlasFollowupPanel(surface: surface, border: hairline))
                }
                taskSection("已逾期", overdue, icon: "exclamationmark.circle", tint: atlasAmber)
                taskSection("今日待办", today, icon: "calendar", tint: atlasAccent)
                taskSection("即将到期", upcoming, icon: "clock", tint: AtlasVisual.cobalt)
                if !sentFollowups.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        atlasTaskHeading("今日已回信跟进", count: sentFollowups.count, icon: "arrowshape.turn.up.left", tint: Palette.mint)
                        Divider()
                        ForEach(sentFollowups) { row in
                            Button { crm.inquiryID = row.id } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(row.displayTitle).font(.subheadline.weight(.medium)).lineLimit(2)
                                        AtlasCustomerLine(item: row)
                                    }
                                    Spacer(minLength: 6)
                                    Text("已回信").font(.caption.weight(.semibold)).foregroundStyle(Palette.secondaryText)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                                }.padding(.horizontal, 14).padding(.vertical, 8)
                                    .frame(minHeight: 49).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityHint("打开对应询盘")
                            if row.id != sentFollowups.last?.id { Divider().padding(.horizontal, 14) }
                        }
                    }.modifier(AtlasFollowupPanel(surface: surface, border: hairline))
                }
                taskSection("已暂停", paused, icon: "pause.circle", tint: Palette.secondaryText)
                taskSection("已完成", Array(completed), icon: "checkmark.circle", tint: Palette.secondaryText)
            }
        }
    }

    private func atlasTaskFigure(_ label: String, value: Int, icon: String, tint: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 23, height: 23).background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(value.formatted()).font(.title3.weight(.semibold).monospacedDigit()).lineLimit(1)
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }

    private func atlasTaskHeading(_ label: String, count: Int, icon: String, tint: Color) -> some View {
        HStack(spacing: 7) {
            Label(label, systemImage: icon).font(.subheadline.weight(.semibold))
                .labelStyle(AtlasFollowupSectionLabelStyle(tint: tint))
            Spacer()
            Text(count.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(.horizontal, 14).padding(.vertical, 10).background(Palette.subtle)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func taskSection(_ label: String, _ rows: [AtlasFollowup], icon: String, tint: Color) -> some View {
        if !rows.isEmpty {
            LazyVStack(alignment: .leading, spacing: 0) {
                atlasTaskHeading(label, count: rows.count, icon: icon, tint: tint)
                Divider()
                ForEach(rows) { task in
                    Button { crm.inquiryID = task.inquiry } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(task.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                if let row = crm.data.inquiry(task.inquiry) { AtlasCustomerLine(item: row) }
                            }
                            Spacer(minLength: 6)
                            atlasDirectoryDate(task.due).foregroundStyle(Palette.secondaryText)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                        }.padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 49)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHint("打开对应询盘")
                    if task.id != rows.last?.id { Divider().padding(.horizontal, 14) }
                }
            }.modifier(AtlasFollowupPanel(surface: surface, border: hairline))
        }
    }

    private func statistics(columns: Int) -> some View {
        let active = statisticsScope.filter { !$0.archived }
        let ids = Set(active.map(\.id))
        return VStack(alignment: .leading, spacing: 15) {
            metrics(columns: columns)
            AtlasSalesOverview(inquiries: active, quotes: crm.data.quotes.filter { ids.contains($0.inquiry) },
                showQuotes: { crm.page = .quotes },
                chooseCountry: { region in
                    country = region; stage = nil; category = "全部询盘"; crm.page = .inquiries; index = 0
                },
                chooseStage: { item in
                    crm.page = .inquiries; category = "全部询盘"; stage = item; index = 0
                })
        }
    }
    private func empty(_ title: String, _ subtitle: String, icon: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.title2).foregroundStyle(atlasAccent)
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(36)
    }
}

struct AtlasMark: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        return Path { p in
            p.move(to: CGPoint(x: w * 0.5, y: 0))
            p.addLines([CGPoint(x: w,y: h),CGPoint(x: w * 0.71,y: h),CGPoint(x: w * 0.5,y: h * 0.5),CGPoint(x: w * 0.29,y: h),CGPoint(x: 0,y: h)])
            p.closeSubpath()
        }
    }
}

private struct AtlasInquiryCustomerCell: View {
    let row: AtlasInquiry
    let compact: Bool

    var body: some View {
        HStack(spacing: 7) {
            Text(String(row.customer.prefix(2)).uppercased())
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 27, height: 27)
                .foregroundStyle(atlasAccent)
                .background(atlasAccent.opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.displayName.isEmpty ? "未识别姓名" : row.displayName)
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                if !row.email.isEmpty {
                    Text(row.email).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                if compact && !row.company.isEmpty {
                    Text(row.company).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.accessibilityElement(children: .combine)
    }
}

struct AtlasStageBadge: View {
    let stage: AtlasStage
    @Environment(\.colorScheme) private var scheme
    private var color: Color { AtlasVisual.stageInk(stage, dark: scheme == .dark) }
    var body: some View {
        Label(stage.label, systemImage: stage == .won ? "checkmark" : "circle.fill")
            .labelStyle(AtlasStageLabelStyle()).font(.caption.weight(.semibold)).lineLimit(1).fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 4).foregroundStyle(color).background(color.opacity(0.13), in: Capsule())
    }
}

struct AtlasMailLink: View {
    @ObservedObject var crm: AtlasWorkspace
    @ObservedObject var mail: AppState
    let link: AtlasLink
    var showCustomer = false
    var body: some View {
        Button {
            if let message = mail.messageStore[link.key], message.accountID == link.account {
                crm.inquiryID = nil; crm.opened = false; mail.open(message)
            } else { crm.error = AtlasError.unavailable.errorDescription }
        } label: {
            HStack {
                Image(systemName: "envelope")
                VStack(alignment: .leading, spacing: 4) {
                    Text(link.subject.isEmpty ? "（无主题）" : link.subject).lineLimit(2)
                    if showCustomer, let row = crm.data.inquiry(link.inquiry) { AtlasCustomerLine(item: row) }
                    Text(link.source).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(link.date, style: .date).font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help("返回原邮件")
    }
}

private struct AtlasStageLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 6, weight: .semibold)).accessibilityHidden(true)
            configuration.title
        }
    }
}

struct AtlasRegionLabel: View {
    let item: AtlasInquiry?
    var showEmpty = false
    var body: some View {
        if let item, !item.country.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let flag = AtlasCountryBadge.flag(item.country) { Text(flag).accessibilityHidden(true) }
                Text(item.country).lineLimit(2)
            }
        } else if showEmpty { Text("—").foregroundStyle(.secondary) }
    }
}

struct AtlasCustomerLine: View {
    let item: AtlasInquiry
    var body: some View {
        HStack(spacing: 7) {
            let name = item.displayName
            let identity = [name, item.company].filter { !$0.isEmpty }.joined(separator: " · ")
            Text(identity.isEmpty ? (item.email.isEmpty ? "未识别客户" : item.email) : identity).lineLimit(1)
            AtlasRegionLabel(item: item)
        }.font(.caption).foregroundStyle(.secondary)
    }
}
