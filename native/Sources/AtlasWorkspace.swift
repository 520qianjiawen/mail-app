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
    @Published private(set) var replySnapshot: AtlasReplySnapshot?
    @Published private(set) var checkingReplies = false
    private var replyCheck: Task<Void, Never>?
    private var replyCheckID = UUID()
    private var lastReplyCheck: Date?
    private var replyCheckQueued = false

    func refreshReplyCounts(_ mail: AppState, force: Bool = false) {
        guard opened, loaded, !mail.fixture else { return }
        let now = Date()
        if checkingReplies {
            if force { replyCheckQueued = true }
            return
        }
        if !force, let lastReplyCheck, Calendar.current.isDate(lastReplyCheck, inSameDayAs: now),
           now.timeIntervalSince(lastReplyCheck) < 300 { return }
        let id = UUID()
        replyCheckID = id
        checkingReplies = true
        lastReplyCheck = now
        let links = data.links
        replyCheck = Task { @MainActor [weak self] in
            let snapshot = await mail.atlasScanTodayReplies(now: now, links: links) { [weak self] update in
                guard let self, self.replyCheckID == id, !Task.isCancelled else { return }
                if update.shouldPublish(over: self.replySnapshot) { self.replySnapshot = update }
            }
            guard let self, self.replyCheckID == id, !Task.isCancelled else { return }
            self.replySnapshot = snapshot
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

    func preview(_ detail: MailDetail) {
        guard loaded else { error = "正在打开 CRM，请稍后重试。"; return }
        let configuration = data.configuration
        guard configuration.includes(detail.message.accountID) else { settingUp = true; return }
        Task {
            var result = await Task.detached { AtlasIntake.read(detail) }.value
            result.inquiry.source = configuration.category(submission: result.submissionURL, mailbox: result.account, original: result.inquiry.source)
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
            defer { checkingCandidates = false }
            var found: [MailDetail] = []
            for item in candidates {
                guard data.configuration.allowsAutomatic(item.accountID, receivedAt: item.date) else { continue }
                if let result = try? await mail.fetchReadingDetail(item),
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
        guard loaded, !mail.fixture, !scanningHistory, !checkingCandidates, !busy else { return }
        let selected = Array(mail.atlasCandidates.filter { !autoChecked.contains($0.key) }.prefix(12))
        guard !selected.isEmpty else { return }
        checkingCandidates = true
        Task {
            defer { checkingCandidates = false }
            var records = [AtlasHistoryIntake.Entry]()
            for msg in selected {
                guard data.configuration.allowsAutomatic(msg.accountID, receivedAt: msg.date),
                      let acc = mail.accounts.first(where: { $0.id == msg.accountID }) else { continue }
                do {
                    let context = try await mail.mailbox(acc)
                    guard context.inbox?.id == msg.folderID else { continue }
                    let own = Set((context.addresses + [context.email]).map { $0.lowercased() })
                    let detail = try await mail.atlasReadOnlyBody(msg, context: context)
                    autoChecked.insert(msg.key)
                    if let entry = AtlasHistoryIntake.entry(detail, own: own, sent: false, config: data.configuration),
                       entry.strong && !entry.outgoing { records.append(entry) }
                } catch { continue }
            }
            let batch = records
            guard !batch.isEmpty else { return }
            do {
                data = try await store.write { value in try AtlasHistoryIntake.merge(batch, into: &value, automatic: true) }
                mail.useAtlasConfiguration(data.configuration, linked: Set(data.links.map(\.key)))
            } catch { self.error = AtlasError.database.errorDescription }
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
                                    } else if !AtlasHistoryIntake.candidate(message) && !topics.contains(topic) { continue }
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
        Task {
            let (countries, titles) = await Task.detached(priority: .utility) { () -> ([UUID: String], [UUID: String]) in
                var countryPatches: [UUID: String] = [:]
                var titlePatches: [UUID: String] = [:]
                for job in jobs {
                    var foundCountry: String?
                    var foundTitle: String?
                    for detail in job.details {
                        let proposal = AtlasIntake.read(detail)
                        guard !proposal.conflict else { continue }
                        if job.needsCountry, foundCountry == nil, !proposal.inquiry.country.isEmpty {
                            foundCountry = proposal.inquiry.country
                        }
                        if job.needsTitle, foundTitle == nil, !AtlasIntake.isGenericFormTitle(proposal.inquiry.title) {
                            foundTitle = proposal.inquiry.title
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
                    let proposal = AtlasIntake.read(detail)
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

    func enrichCustomers(_ mail: AppState, companiesOnly: Bool = false, signaturesOnly: Bool = false) {
        guard loaded, !mail.fixture, !scanningHistory, !enriching else { return }
        enriching = true
        Task {
            defer { enriching = false }
            let reportURL = mail.preferences.directory.appendingPathComponent(
                signaturesOnly ? "crm-signature-progress.json" : (companiesOnly ? "crm-company-progress.json" : "crm-enrichment-progress.json")
            )
            let grouped = Dictionary(grouping: data.links, by: \.inquiry)
            let eligible = data.inquiries.filter { row in
                guard AtlasIntake.safeAddress(row.email) != nil, !(grouped[row.id] ?? []).isEmpty else { return false }
                if signaturesOnly { return row.missingSignatureDetails }
                if companiesOnly { return row.company.isEmpty }
                return row.name.isEmpty || row.country.isEmpty || row.company.isEmpty || row.missingSignatureDetails || AtlasIntake.isGenericFormTitle(row.title)
            }
            var completed = 0, updated = 0, unreadable = 0
            var contexts = [String: MailboxSession]()
            var temporarilyUnavailable = Set<String>()
            @MainActor func publish(_ running: Bool) {
                historySummary = "补全客户资料：已检查 \(completed)/\(eligible.count) 条，补全 \(updated) 条"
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
                let links = (grouped[row.id] ?? []).sorted { $0.date < $1.date }
                for link in links.prefix(4) where data.configuration.includes(link.account) {
                    guard !temporarilyUnavailable.contains(link.account),
                          let original = mail.messageStore[link.key], original.accountID == link.account,
                          let account = mail.accounts.first(where: { $0.id == link.account }) else { continue }
                    do {
                        let context: MailboxSession
                        if let saved = contexts[link.account] { context = saved }
                        else { context = try await mail.mailbox(account); contexts[link.account] = context }
                        var detail = try await mail.atlasReadOnlyBody(original, context: context)
                        if detail.sourceIP == nil { detail.sourceIP = mail.cache.sourceIP(original) }
                        opened = true
                        let proposal = AtlasIntake.read(detail)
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
                        if !companiesOnly && !signaturesOnly && AtlasIntake.isGenericFormTitle(enriched.title) &&
                           !AtlasIntake.isGenericFormTitle(proposal.inquiry.title) {
                            enriched.title = proposal.inquiry.title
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
                if !companiesOnly && !signaturesOnly && enriched.country.isEmpty,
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
                            value.inquiries[i].fillCRMContactBlanks(from: candidate, companiesOnly: companiesOnly,
                                                                   signaturesOnly: signaturesOnly)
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
                          country: country, since: recentOnly ? Calendar.current.date(byAdding: .day, value: -30, to: now) : nil)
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
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
        if days <= 0 { return "今天" }
        return "\(days) 天前"
    }
    private func isReplyStale(since date: Date, item: AtlasInquiry) -> Bool {
        guard item.active else { return false }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day ?? 0
        return days >= 7
    }
    private var todayReplySnapshot: AtlasReplySnapshot? {
        guard let snapshot = crm.replySnapshot, Calendar.current.isDate(snapshot.day.start, inSameDayAs: now) else { return nil }
        return snapshot
    }
    private var firstRepliesToday: Set<UUID> {
        todayReplySnapshot?.buckets.inquiryIDs(account: account, followup: false) ?? []
    }
    private var followupRepliesToday: Set<UUID> {
        todayReplySnapshot?.buckets.inquiryIDs(account: account, followup: true) ?? []
    }

    private func followupDueToday(_ task: AtlasFollowup) -> Bool {
        !task.done && Calendar.current.isDate(task.due, inSameDayAs: now) &&
            crm.data.inquiry(task.inquiry)?.active == true
    }

    private var matches: [AtlasInquiry] {
        let view = projection
        let sentByAccount = sort == "最久未回" ? crm.cachedSentRecipients : [:]
        return scope.filter { row in
            (category == "已归档" ? row.archived : !row.archived) &&
            (category != "新询盘" || row.stage == .fresh) &&
            (category != "今日首回询盘" || firstRepliesToday.contains(row.id)) &&
            (category != "已星标" || row.starred) &&
            (category != "已报价" || row.stage == .quoted) &&
            (stage == nil || stage == row.stage) &&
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
                                AtlasPipelineCard(counts: visiblePipeline, selected: stage, date: now, source: crm.source) { picked in
                                    category = "全部询盘"; stage = stage == picked ? nil : picked; index = 0
                                }
                                metrics(columns: geo.size.width < 900 ? 2 : geo.size.width < 1450 ? 3 : 6)
                                filters
                                if board { kanban } else {
                                    let usedSidebar: CGFloat = sidebar ? effectiveSidebar + 5 : 0
                                    let padding: CGFloat = geo.size.width < 1000 ? 32 : 52
                                    let tableWidth = min(1500, geo.size.width - usedSidebar) - padding
                                    list(availableWidth: tableWidth)
                                }
                            case .contacts:
                                let usedSidebar: CGFloat = sidebar ? effectiveSidebar + 5 : 0
                                let padding: CGFloat = geo.size.width < 1000 ? 32 : 52
                                contacts(availableWidth: min(1500, geo.size.width - usedSidebar) - padding)
                            case .followups: followups
                            case .quotes: AtlasQuotesView(crm: crm, mail: mail, inquiries: scope)
                            case .statistics: statistics(columns: geo.size.width < 1100 ? 2 : 5)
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
        .onChange(of: country) { _, _ in contactPage = 0 }
        .onChange(of: recentOnly) { _, _ in contactPage = 0 }
        .onChange(of: mail.accounts.map(\.id)) { _, ids in
            if !account.isEmpty && !ids.contains(account) { account = "" }
        }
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
                        navButton(item.rawValue, icon: item.icon, selected: crm.page == item,
                                  count: item == .followups ? crm.data.dueTasks(now: now).count : nil) {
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
                    ForEach(crm.data.configuration.sourceNames + [AtlasIntake.direct, AtlasIntake.unknown], id: \.self) { domain in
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
        HStack {
            Text(crm.page.rawValue).font(.system(size: 29, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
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
        let dueIDs = Set(crm.data.followups.filter { ids.contains($0.inquiry) && followupDueToday($0) }.map(\.inquiry))
        let followupCount = ids.intersection(followupRepliesToday).union(dueIDs).count
        let labels = AtlasReplyMetricLabels(replyCount: replyCount, inquiries: inquiryCount, followups: followupCount,
                                            checking: crm.checkingReplies, partial: partial)
        let explanation = crm.checkingReplies ? "正在核对已发送邮件；先显示已确认的封数" :
            (partial ? "部分邮箱未能完整核对；可点此重试" : "按已发送回信去重，不含普通发信和收到的邮件")
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: columns), spacing: 14) {
            metric("全部询盘", count: base.count, icon: "tray", color: atlasAccent, dates: base.map(\.created)) { crm.page = .inquiries; category = "全部询盘"; stage = nil }
            metric("新询盘", count: base.filter { $0.stage == .fresh }.count, icon: "sparkle", color: .blue, dates: base.filter { $0.stage == .fresh }.map(\.created)) { crm.page = .inquiries; category = "新询盘"; stage = nil }
            metric("今日回信封数", count: replyCount ?? 0, icon: "arrowshape.turn.up.left", color: Palette.mint, value: labels.replies, note: explanation) {
                if !crm.checkingReplies { crm.refreshReplyCounts(mail, force: true) }
            }
            metric("今日首回询盘", count: inquiryCount, icon: "tray.full", color: Palette.mint, value: labels.inquiries,
                   note: "按已核对的已发送记录判断首回。历史邮件不全时，可能还有尚未识别的此前回复。") {
                crm.page = .inquiries; category = "今日首回询盘"; stage = nil
            }
            metric("今日跟进", count: followupCount, icon: "calendar", color: atlasAmber, value: labels.followups,
                   note: "今天到期的待办和今天再次回信的询盘，按询盘去重。") { crm.page = .followups }
            metric("已报价", count: base.filter { $0.stage == .quoted }.count, icon: "doc.text", color: AtlasVisual.violet, dates: crm.data.quotes.filter { ids.contains($0.inquiry) }.compactMap(\.sentAt)) { crm.page = .inquiries; category = "已报价"; stage = nil }
        }
    }
    private func metric(_ name: String, count: Int, icon: String, color: Color, dates: [Date] = [], value: String? = nil, note: String? = nil, action: @escaping () -> Void) -> some View {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        let recent = dates.filter { $0 <= now }
        let bins = (0..<14).map { index in
            guard let day = calendar.date(byAdding: .day, value: index - 13, to: start) else { return 0 }
            return recent.filter { calendar.isDate($0, inSameDayAs: day) }.count
        }
        let enoughHistory = bins.filter { $0 > 0 }.count > 1
        return Button { index = 0; action() } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
                        .frame(width: 29, height: 29).background(color.opacity(0.115), in: RoundedRectangle(cornerRadius: 8))
                    Text(name).font(.subheadline.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                }
                HStack(alignment: .lastTextBaseline, spacing: 3) {
                    Text(value ?? count.formatted()).font(.system(size: 34, weight: .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.55)
                    Spacer(minLength: 0)
                    if enoughHistory { AtlasTrace(values: bins, accent: color) }
                }
            }.padding(14)
                .frame(maxWidth: .infinity)
                .frame(height: 104, alignment: .leading)
                .background(surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
                .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(hairline))
        }.buttonStyle(.plain).accessibilityElement(children: .combine).help(note ?? name)
            .accessibilityHint(note ?? "")
    }
    private var filters: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                ForEach(["全部询盘", "新询盘", "今日首回询盘", "已星标", "已报价", "已归档"], id: \.self) { tab in
                    Button(tab) { category = tab; index = 0 }
                        .buttonStyle(.plain).foregroundStyle(category == tab ? atlasAccent : Color.secondary)
                        .accessibilityAddTraits(category == tab ? .isSelected : [])
                }
                Spacer()
                Picker("视图", selection: $board) {
                    Label("列表", systemImage: "list.bullet").tag(false)
                    Label("看板", systemImage: "rectangle.split.3x1").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 142)
            }
            HStack {
                Picker("阶段", selection: $stage) {
                    Text("全部").tag(AtlasStage?.none)
                    ForEach(AtlasStage.allCases) { Text($0.label).tag(Optional($0)) }
                }.frame(maxWidth: 150)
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
    private func list(availableWidth: CGFloat) -> some View {
        let width = max(1220, availableWidth)
        let nameWidth = min(150, max(110, width * 0.11))
        let emailWidth = min(210, max(150, width * 0.15))
        let companyWidth = min(200, max(120, width * 0.15))
        let rows = matches
        let page = min(index, max(0, (rows.count - 1) / 10))
        let view = projection
        let sentByAccount = crm.cachedSentRecipients
        return ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty { empty(crm.loaded ? "没有符合条件的询盘" : "载入本地资料", "可从邮件阅读区转为询盘，或手动新建。", icon: "tray") }
            if !rows.isEmpty {
                HStack(spacing: 12) {
                    Color.clear.frame(width: 16)
                    Color.clear.frame(width: 35)
                    Text("客户姓名").frame(width: nameWidth, alignment: .leading)
                    Text("客户邮箱").frame(width: emailWidth, alignment: .leading)
                    Text("客户公司名称").frame(width: companyWidth, alignment: .leading)
                    Text("询盘主题").frame(minWidth: 130, maxWidth: .infinity, alignment: .leading)
                    Text("国家／地区").frame(width: 104, alignment: .leading)
                    Text("询盘日期").frame(width: 86, alignment: .leading)
                    Text("最新回复").frame(width: 96, alignment: .leading)
                    Text("网站来源").frame(width: 82, alignment: .leading)
                    Text("阶段").frame(width: 68, alignment: .leading)
                    Color.clear.frame(width: 14)
                }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.leading, 16).padding(.trailing, 24).frame(height: 33)
                Divider()
            }
            ForEach(Array(rows.dropFirst(page * 10).prefix(10))) { item in
                let replyDate = lastReplyDate(for: item, view: view, sentByAccount: sentByAccount)
                HStack(spacing: 12) {
                    Button {
                        var next = item; next.starred.toggle()
                        let changed = next
                        crm.change { data in try data.save(changed, link: nil, existingOnly: false) }
                    } label: { Image(systemName: item.starred ? "star.fill" : "star").foregroundStyle(item.starred ? atlasAmber : Color.secondary) }
                    .buttonStyle(.plain).frame(width: 16).accessibilityLabel(item.starred ? "取消星标" : "添加星标")
                    Button { crm.inquiryID = item.id } label: {
                        HStack(spacing: 12) {
                            Text(String(item.customer.prefix(2)).uppercased()).font(.caption.bold()).frame(width: 35, height: 35)
                                .foregroundStyle(atlasAccent).background(atlasAccent.opacity(0.12), in: Circle())
                            let name = item.displayName
                            Text(name.isEmpty ? "未识别姓名" : name).font(.subheadline.bold()).lineLimit(1)
                                .foregroundStyle(name.isEmpty ? Color.secondary : Color.primary)
                                .frame(width: nameWidth, alignment: .leading)
                            Text(item.email.isEmpty ? "—" : item.email).font(.caption).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(item.email.isEmpty ? Color.secondary : Color.primary)
                                .frame(width: emailWidth, alignment: .leading)
                            Text(item.company.isEmpty ? "—" : item.company).font(.subheadline).lineLimit(2)
                                .foregroundStyle(item.company.isEmpty ? Color.secondary : Color.primary)
                                .frame(width: companyWidth, alignment: .leading)
                            Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                .frame(minWidth: 115, maxWidth: .infinity, alignment: .leading)
                            AtlasRegionLabel(item: item, showEmpty: true)
                                .font(.caption).frame(width: 104, alignment: .leading)
                            Text(item.created, format: .dateTime.year().month(.twoDigits).day(.twoDigits))
                                .font(.caption.monospacedDigit()).lineLimit(1).frame(width: 86, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                if let replyDate {
                                    Text(replyDate, format: .dateTime.year().month(.twoDigits).day(.twoDigits))
                                        .font(.caption.monospacedDigit()).lineLimit(1)
                                    Text(elapsedDaysText(since: replyDate))
                                        .font(.caption2)
                                        .foregroundStyle(isReplyStale(since: replyDate, item: item) ? atlasAmber : Color.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text("—").font(.caption).foregroundStyle(.secondary)
                                    Text(elapsedDaysText(since: item.created))
                                        .font(.caption2)
                                        .foregroundStyle(isReplyStale(since: item.created, item: item) ? atlasAmber : Color.secondary)
                                        .lineLimit(1)
                                }
                            }.frame(width: 96, alignment: .leading)
                            Text(view.sources(item).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).frame(width: 82, alignment: .leading)
                            AtlasStageBadge(stage: item.stage).frame(width: 68, alignment: .leading)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).frame(width: 14, alignment: .trailing)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.padding(.leading, 16).padding(.trailing, 24).frame(minHeight: 67)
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
                                        Text(item.title).font(.headline).lineLimit(2)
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
        let width = max(880, availableWidth)
        let nameWidth = min(210, max(135, width * 0.16))
        let emailWidth = min(290, max(190, width * 0.24))
        return VStack(alignment: .leading, spacing: 10) {
            if groups.isEmpty {
                empty("没有符合条件的客户", "可更改搜索条件，或从邮件创建询盘。", icon: "person.2")
            } else {
                Text("共 \(groups.count) 位客户 · \(groups.reduce(0) { $0 + $1.inquiries.count }) 条询盘")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 12) {
                            Text("客户姓名").frame(width: nameWidth, alignment: .leading)
                            Text("客户邮箱").frame(width: emailWidth, alignment: .leading)
                            Text("客户公司名称").frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                            Text("国家／地区").frame(width: 110, alignment: .leading)
                            Text("最近询盘").frame(width: 105, alignment: .leading)
                            Text("询盘数").frame(width: 54, alignment: .trailing)
                            Color.clear.frame(width: 14)
                        }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.leading, 16).padding(.trailing, 24).frame(height: 36).accessibilityAddTraits(.isHeader)
                        Divider()
                        ForEach(pageRows) { card in
                            contactRow(card, nameWidth: nameWidth, emailWidth: emailWidth)
                            Divider()
                        }
                        if groups.count > pageSize {
                            HStack {
                                Text("共 \(groups.count) 位客户 · 第 \(page + 1) / \(totalPages) 页").foregroundStyle(.secondary)
                                Spacer()
                                Button("上一页") { contactPage = max(0, page - 1) }.disabled(page == 0)
                                Button("下一页") { contactPage = min(totalPages - 1, page + 1) }.disabled(page + 1 >= totalPages)
                            }.padding(13)
                        }
                    }.frame(width: width)
                }.background(surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius).strokeBorder(hairline))
            }
        }
    }

    private func contactRow(_ card: AtlasContactCard, nameWidth: CGFloat, emailWidth: CGFloat) -> some View {
        let expanded = selectedContact == card.id
        return VStack(alignment: .leading, spacing: 0) {
            Button { selectedContact = expanded ? nil : card.id } label: {
                HStack(spacing: 12) {
                    Text(card.name.isEmpty ? "未识别姓名" : card.name).font(.subheadline.bold()).lineLimit(1)
                        .foregroundStyle(card.name.isEmpty ? Color.secondary : Color.primary)
                        .frame(width: nameWidth, alignment: .leading)
                    Text(card.email.isEmpty ? "—" : card.email).font(.caption).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(card.email.isEmpty ? Color.secondary : Color.primary)
                        .frame(width: emailWidth, alignment: .leading)
                    Text(card.companies.first ?? "—").lineLimit(2).help(card.companies.joined(separator: " · "))
                        .foregroundStyle(card.companies.isEmpty ? Color.secondary : Color.primary)
                        .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 3) {
                        AtlasRegionLabel(item: card.regions.first, showEmpty: true)
                        if card.regions.count > 1 { Text("另 \(card.regions.count - 1) 个地区").foregroundStyle(.secondary) }
                    }.font(.caption).frame(width: 110, alignment: .leading)
                    if let first = card.inquiries.first {
                        Text(first.created, format: .dateTime.year().month(.twoDigits).day(.twoDigits))
                            .font(.caption.monospacedDigit()).frame(width: 105, alignment: .leading)
                    }
                    Text(card.inquiries.count.formatted()).monospacedDigit().frame(width: 54, alignment: .trailing)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
                        .foregroundStyle(.secondary).frame(width: 14, alignment: .trailing)
                }.contentShape(Rectangle()).padding(.leading, 16).padding(.trailing, 24).frame(minHeight: 57)
            }.buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    contactFacts("联系人", card.names)
                    contactFacts("公司", card.companies)
                    contactFacts("职位", card.titles)
                    contactFacts("电话／WhatsApp", card.phones)
                    contactFacts("公司网站", card.websites)
                    if !card.regions.isEmpty {
                        HStack(spacing: 12) {
                            ForEach(card.regions) { AtlasRegionLabel(item: $0) }
                        }.font(.caption)
                    }
                    Divider()
                    ForEach(card.inquiries) { row in
                        Button { crm.inquiryID = row.id } label: {
                            HStack {
                                Image(systemName: "tray")
                                Text(row.title).lineLimit(2)
                                Spacer(minLength: 8)
                                Text(row.created, style: .date).foregroundStyle(.secondary)
                                AtlasStageBadge(stage: row.stage)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.padding(.vertical, 5).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("打开询盘，可编辑客户资料")
                    }
                }.padding(16).background(Palette.subtle)
            }
        }
    }

    @ViewBuilder private func contactFacts(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty { Text(label + "：" + values.joined(separator: " · ")).font(.caption).textSelection(.enabled) }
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
        let day = Calendar.current.startOfDay(for: now)
        let repliedIDs = followupRepliesToday
        let sentFollowups = scope.filter { !$0.archived && repliedIDs.contains($0.id) && view.matches(crm.search, row: $0) }
            .sorted { $0.created > $1.created }
        let open = rows.filter { !$0.done && crm.data.inquiry($0.inquiry)?.active == true }
        return VStack(alignment: .leading, spacing: 16) {
            if rows.isEmpty && sentFollowups.isEmpty { empty("暂无跟进", "再次回复询盘会出现在这里，也可以手动安排跟进。", icon: "calendar") }
            if !sentFollowups.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("今日已回信跟进").font(.headline)
                    ForEach(sentFollowups) { row in
                        Button { crm.inquiryID = row.id } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.title.isEmpty ? row.customer : row.title).lineLimit(1)
                                    AtlasCustomerLine(item: row)
                                }
                                Spacer()
                                Label("已回信", systemImage: "arrowshape.turn.up.left").foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            taskSection("已逾期", open.filter { $0.due < day })
            taskSection("今日待办", open.filter { followupDueToday($0) })
            taskSection("即将到期", open.filter { $0.due >= day && !Calendar.current.isDate($0.due, inSameDayAs: now) })
            taskSection("已完成", rows.filter(\.done))
            taskSection("已暂停", rows.filter { !$0.done && crm.data.inquiry($0.inquiry)?.active != true })
        }
    }
    private func taskSection(_ label: String, _ rows: [AtlasFollowup]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !rows.isEmpty { Text(label).font(.headline) }
            ForEach(rows) { task in
                Button { crm.inquiryID = task.inquiry } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(task.title)
                            if let row = crm.data.inquiry(task.inquiry) { AtlasCustomerLine(item: row) }
                        }
                        Spacer(); Text(task.due, style: .date).foregroundStyle(.secondary); Image(systemName: "chevron.right")
                    }.contentShape(Rectangle())
                        .padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain)
            }
        }
    }
    private func statistics(columns: Int) -> some View {
        let active = statisticsScope.filter { !$0.archived }
        let countries = Dictionary(grouping: active.filter { !$0.country.isEmpty }, by: \.country)
        let ids = Set(active.map(\.id))
        let delivered = crm.data.quotes.filter { ids.contains($0.inquiry) && $0.sentAt != nil }
        let latest = Dictionary(grouping: delivered, by: \.number).values.compactMap { $0.max { $0.version < $1.version } }
        let values = Dictionary(grouping: latest, by: \.currency)
        return VStack(alignment: .leading, spacing: 17) {
            metrics(columns: columns)
            if !values.isEmpty { Text("已发报价 · 按币种").font(.headline) }
            ForEach(values.keys.sorted(), id: \.self) { currency in
                if let rows = values[currency], let first = rows.first {
                    Button { crm.page = .quotes } label: {
                        HStack { Text(first.formatted(rows.reduce(Decimal.zero) { $0 + $1.total })); Spacer(); Text("\(rows.count) 份报价") }
                            .padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain)
                }
            }
            if !countries.isEmpty { Text("询盘地区").font(.headline) }
            ForEach(countries.keys.sorted(), id: \.self) { region in
                Button { country = region; stage = nil; category = "全部询盘"; crm.page = .inquiries; index = 0 } label: {
                    HStack {
                        if let flag = AtlasCountryBadge.flag(region) { Text(flag).accessibilityHidden(true) }
                        Text(region)
                        Spacer()
                        let samples = countries[region] ?? []
                        Text(samples.count.formatted())
                    }
                        .padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain)
            }
            Text("销售阶段").font(.headline)
            ForEach(AtlasStage.allCases) { item in
                let count = active.filter { $0.stage == item }.count
                Button {
                    crm.page = .inquiries; category = "全部询盘"; stage = item; index = 0
                } label: {
                    HStack { AtlasStageBadge(stage: item); Spacer(); Text(count.formatted()).monospacedDigit() }
                        .padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain)
            }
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

struct AtlasStageBadge: View {
    let stage: AtlasStage
    @Environment(\.colorScheme) private var scheme
    private var color: Color { scheme == .dark ? AtlasVisual.lightBlue : AtlasVisual.stage(stage) }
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
