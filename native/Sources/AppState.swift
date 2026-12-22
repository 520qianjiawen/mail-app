import AppKit
import SwiftUI
import WebKit

enum ScopeKind: String, Codable { case all, sent, unread, flagged, attachments, folder, label, search, outbox, offline }

struct Scope: Equatable {
    var kind: ScopeKind = .all
    var accountID: String? = nil
    var folderID: String? = nil
    var label: MailLabel? = nil
    var query: String = ""

    var isSmart: Bool { [.all, .sent, .unread, .flagged, .attachments, .outbox, .offline].contains(kind) }
    var isInboxLike: Bool { [.all, .unread, .flagged, .attachments].contains(kind) }
}

enum ListFilter: Int, CaseIterable, Identifiable {
    case all = 0, unread = 1, attachments = 2, flagged = 3
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .unread: return "未读"
        case .attachments: return "附件"
        case .flagged: return "标记"
        }
    }
    var symbol: String {
        switch self {
        case .all: return "line.3.horizontal.decrease"
        case .unread: return "circle.inset.filled"
        case .attachments: return "paperclip"
        case .flagged: return "flag"
        }
    }
}

/// Central application state. Views observe `@Published` fields; all mailbox
/// work happens on the main actor and every network call is bound to the
/// account's own WebKit session.
@MainActor final class AppState: ObservableObject {
    let fixture: Bool
    // Only consulted in isolated fixtures, never in normal account operation.
    var inlineImageDataHook: ((MailAttachment, MailMessage) async throws -> Data)?
    var sessionImageDataHook: ((String) async throws -> Data)?
    let preferences: PreferenceFile
    let cache: MailCache
    let draftStore: DraftStore
    let outboxStore: OutboxStore
    let repliedStore: RepliedMessageStore
    let api = MailAPI()
    let imageBytes = MailImageByteCache()
    let notifier = Notifier()
    lazy var tracking = MailTrackingController(directory: preferences.directory, fixture: fixture)
    lazy var deliveryReports = MailDeliveryStore(directory: preferences.directory)
    lazy var mcpServer = MailMCPServer(state: self)
    private var deliveryTask: Task<Void, Never>?

    @Published var accounts: [MailAccount]
    @Published private(set) var atlasCandidates: [MailMessage] = []
    private var atlasConfiguration = AtlasConfiguration()
    @Published private(set) var atlasIntakeRefresh: UInt64 = 0
    private var atlasInboxHeads: [String: [MailMessage]] = [:]
    private var atlasRejected: Set<String> = []
    private var atlasLinked: Set<String> = []
    private var atlasTopics: [String: Set<String>] = [:]
    private var atlasContacts: [String: Set<String>] = [:]
    private var atlasKnownThreads: [String: Set<String>] = [:]
    private var atlasKnownParents: [String: Set<String>] = [:]

    func useAtlasConfiguration(_ data: AtlasData) {
        let configuration = data.configuration, links = data.links
        atlasConfiguration = configuration
        atlasLinked = Set(links.map(\.key))
        var topics: [String: Set<String>] = [:]
        var contacts: [String: Set<String>] = [:]
        var threads: [String: Set<String>] = [:]
        var parents: [String: Set<String>] = [:]
        let emails = Dictionary(data.inquiries.map { ($0.id, $0.email.lowercased()) }, uniquingKeysWith: { first, _ in first })
        for link in links {
            if let address = emails[link.inquiry], !address.isEmpty { contacts[link.account, default: []].insert(address) }
            if let thread = messageStore[link.key]?.threadID, !thread.isEmpty, thread != "0" {
                threads[link.account, default: []].insert(thread)
            }
            if let id = AtlasHistoryIntake.rfcID(link) ?? messageStore[link.key]?.imapMessageID {
                parents[link.account, default: []].insert(id)
            }
            let topic = AtlasHistoryIntake.topic(link.subject)
            if !topic.isEmpty { topics[link.account, default: []].insert(topic) }
        }
        atlasTopics = topics
        atlasContacts = contacts
        atlasKnownThreads = threads
        atlasKnownParents = parents
        rebuildAtlasCandidates()
    }

    func finishAtlasCandidates(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        atlasRejected.formUnion(keys)
        rebuildAtlasCandidates()
    }

    func isAtlasCandidate(_ item: MailMessage) -> Bool {
        AtlasHistoryIntake.candidate(item, knownTopics: atlasTopics[item.accountID, default: []],
            knownContacts: atlasContacts[item.accountID, default: []],
            knownThread: item.threadID.map { atlasKnownThreads[item.accountID, default: []].contains($0) } ?? false,
            knownParents: atlasKnownParents[item.accountID, default: []],
            productKeywords: atlasConfiguration.activeProductKeywords)
    }

    private func rebuildAtlasCandidates() {
        guard !fixture else { return }
        let now = Date()
        let connected = Set(accounts.map(\.id))
        var known = Set<String>()
        let pending = (atlasCandidates + atlasInboxHeads.values.flatMap { $0 }).filter { item in
            guard connected.contains(item.accountID), !invalidatedAccounts.contains(item.accountID),
                  !atlasLinked.contains(item.key), !atlasRejected.contains(item.key),
                  atlasConfiguration.allowsAutomatic(item.accountID, receivedAt: item.date, now: now),
                  isAtlasCandidate(item) || AtlasHistoryIntake.needsBodyPreview(item, now: now)
            else { return false }
            return known.insert(item.key).inserted
        }.sorted { $0.date == $1.date ? $0.key < $1.key : $0.date < $1.date }
        if pending.map(\.key) != atlasCandidates.map(\.key) { atlasCandidates = pending }
    }

    private func observeAtlasCandidates(_ messages: [MailMessage], accountID: String) {
        guard !fixture else { return }
        atlasInboxHeads[accountID] = messages
        rebuildAtlasCandidates()
    }

    func atlasInboxContext(_ message: MailMessage) -> MailboxSession? {
        guard !stopped, !invalidatedAccounts.contains(message.accountID),
              let context = sessions[message.accountID], context.inbox?.id == message.folderID,
              context.remoteID == message.remoteID, context.origin == message.origin,
              messageStore[message.key].map({ Self.sameReadingIdentity($0, message) }) == true else { return nil }
        return context
    }
    @Published var scope = Scope()
    @Published var filter: ListFilter = .all
    @Published var rows: [MailMessage] = []
    @Published var threadRows: [MailMessage] = []
    @Published var selectedKeys: Set<String> = []
    @Published var selectedDraftIDs: Set<String> = []
    @Published var activeKey: String?
    @Published var detail: MailDetail?
    @Published var threadDetails: [String: MailDetail] = [:]
    @Published var detailLoading = false
    @Published var readingError: String?
    private var openingToken = UUID()
    private var readingRetry: (message: MailMessage, preferLatest: Bool)?
    // Destructive changes fence only the affected messages, not mark-read acks.
    private var readingRemovalRevisions: [String: UInt64] = [:]
    @Published var loading = false
    @Published var loadingMore = false
    @Published var accountErrors: [String: String] = [:]
    @Published var sendAuthRequiredAccounts: Set<String> = []
    private var sendAuthVerifiedAccounts: Set<String> = []
    var sendAuthPromptHook: ((MailAccount) async -> Bool)?
    @Published var status = ""
    @Published var labelsByAccount: [String: [MailLabel]] = [:]
    @Published var labelsLoading = false
    @Published var outbox: [OutboxItem] = []
    @Published var uploadProgress: [String: MailUploadProgress] = [:]
    @Published var searchText = ""
    @Published var unreadTotal = 0
    @Published var visibleLimit = 100
    @Published var foldersVersion = 0
    @Published var draftsVersion = 0
    @Published var composeCount = 0
    @Published var showingSettings = false
    @Published var showingDrafts = false
    @Published var loginAccountID: String?
    @Published var readyAccounts = 0
    @Published var totalAccounts = 0
    @Published var listWidth: Double
    @Published var sidebarWidth: Double
    @Published var expandedAccounts: Set<String> = []
    @Published var searchFocusToken = 0
    @Published var selectedLabelFilter: MailLabel?

    var sessions: [String: MailboxSession] = [:]
    let listSourceIPLoader = MailListSourceIPLoader()
    var foldersByAccount: [String: [MailFolder]] = [:]
    var messageStore: [String: MailMessage] = [:]
    var moreByFolder: [String: Bool] = [:]
    var searchResults: [MailMessage] = []
    var accountSessions: [String: AccountSession] = [:]
    var refreshTask: Task<Void, Never>?
    var detailTask: Task<Void, Never>?
    var generation = 0
    var refreshTimer: Timer?
    var outboxTimer: Timer?
    var cloudDraftSaveHook: ((MailDraft, [String: Any]) async throws -> String)?
    var cloudDraftRemoveHook: ((String) async throws -> Void)?
    var outboxSendHook: ((OutboxItem) async throws -> Void)?
    var knownUnread: Set<String> = []
    var composeControllers: [ComposeController] = []
    @Published var inlineReplyModel: ComposeModel? = nil
    var contextComposePending: Set<String> = []
    @Published var composeSourcePending: Set<String> = []
    @Published var composePreparationFailure: String?
    var composePreparationRetry: (() -> Void)?
    var offlineSavePending: Set<String> = []
    var contextSearchToken = UUID()
    var contextSearchTask: Task<Void, Never>?
    var contextComposeHook: ((MailDetail, ComposeMode) -> Void)?
    @Published var mailRemindersVersion = 0
    lazy var mailReminderStore = MailReminderStore(state: self)
    lazy var primarySenderSync = PrimarySenderSyncStore(state: self)
    var settingsController: SettingsWindowController?
    var draftsController: DraftsWindowController?
    @Published var signaturesVersion = 0
    var signatureFetchHook: ((MailAccount, String) async throws -> [MailSignature])?
    var remoteSignatureCache: [String: [MailSignature]] = [:]
    var signatureAccountEpoch: [String: UInt64] = [:]
    var signatureFetchLifetime: UInt64 = 0
    var signatureFetchingAllowed: Bool { !stopped }
    var started = false
    let syncHooks: MailSyncHooks?
    let mutationQueue = MailMutationQueue()
    @Published private(set) var unreadCountsStale = true
    private(set) var counterSyncedAt: [String: Date] = [:]
    private var counterRefreshPending: Set<String> = []
    private var syncLifetime: UInt64 = 0
    private var stopped = false
    private var invalidatedAccounts: Set<String> = []
    private var mutationRevisions: [String: UInt64] = [:]
    private var catalogSerial: UInt64 = 0
    private var adoptedCatalogSerial: [String: UInt64] = [:]
    private var syncObservers: [NSObjectProtocol] = []
    private var wakeObserver: NSObjectProtocol?
    private(set) var viewWindows: [MailViewQuery: MailViewWindow] = [:]
    private var messageObservationSerial: [String: UInt64] = [:]
    private var imapGenerations: [String: [String: (validity: UInt32, serial: UInt64)]] = [:]
    private var pendingReadMutations: [String: (unread: Bool, token: UUID)] = [:]
    private var recentReadAcknowledgements: [String: (unread: Bool, expiresAt: Date)] = [:]
    private var postMutationSyncTask: Task<Void, Never>?
    lazy var viewSyncScheduler = MailSyncScheduler { [weak self] in
        guard let self else { return }
        await self.refreshTask?.value
        guard self.started, !self.stopped else { return }
        self.beginViewLoad(silent: true, more: false)
        await self.refreshTask?.value
    }
    lazy var syncScheduler = MailSyncScheduler { [weak self] in
        await self?.reconcileAllAccounts()
    }

    init(fixture: Bool = false, syncHooks: MailSyncHooks? = nil) {
        #if MAIL_LITE_TESTS
        self.fixture = fixture
        self.syncHooks = syncHooks
        let prefs: PreferenceFile
        if fixture {
            #if ATLAS_PREVIEW
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Atlas Desk Preview", isDirectory: true)
            #else
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mail-lite-fixture-\(UUID().uuidString)")
            #endif
            prefs = PreferenceFile(directory: directory)
            prefs.value.accounts = [
                .init(id: "fixture-work", name: "design@northwind.studio", region: "global"),
                .init(id: "fixture-personal", name: "mira@aurora.mail", region: "global")
            ]
        } else {
            prefs = PreferenceFile()
        }
        #else
        self.fixture = false
        self.syncHooks = nil
        let prefs = PreferenceFile()
        #endif
        let previousSignatures = prefs.value.accountSignatures
        SignaturePolicy.migrate(&prefs.value)
        if previousSignatures != prefs.value.accountSignatures { prefs.save() }
        preferences = prefs
        let loaded = prefs.value.accounts
        accounts = loaded
        totalAccounts = loaded.count
        listWidth = prefs.value.listWidth
        sidebarWidth = prefs.value.sidebarWidth
        let mailboxCache = MailCache(directory: prefs.directory)
        let localDrafts = DraftStore(directory: prefs.directory)
        let queue = OutboxStore(directory: prefs.directory.appendingPathComponent("outbox"))
        let repliedTracker = RepliedMessageStore(directory: prefs.directory)
        repliedTracker.seedFromOutbox(queue.all())
        mailboxCache.restorePins(prefs.value.offlineSaved)
        cache = mailboxCache
        draftStore = localDrafts
        outboxStore = queue
        repliedStore = repliedTracker
        let identifiers = Set(loaded.map { $0.id })
        outbox = queue.all().filter { identifiers.contains($0.accountID) && !["sent", "cancelled"].contains($0.state) }
        for item in mailboxCache.contexts(accounts: identifiers) {
            sessions[item.accountID] = item
            foldersByAccount[item.accountID] = item.folders
        }
        if !fixture {
            for var message in mailboxCache.messages(accounts: identifiers) {
                repliedTracker.applyStatus(to: &message)
                messageStore[message.key] = message
            }
        }
        expandedAccounts = Set(loaded.map { $0.id })
        restoreScope()
        rebuildRows()
        if prefs.readError { status = "无法读取本机设置；原文件已保留。请恢复设置后重新启动。" }
    }

    func saveLayout() {
        preferences.value.listWidth = min(Metrics.listMax, max(Metrics.listMin, listWidth))
        preferences.value.sidebarWidth = min(320, max(208, sidebarWidth))
        preferences.save()
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        stopped = false
        mailReminderStore.restore()
        if fixture, syncHooks == nil { seedFixture(); refresh(); return }
        knownUnread = Set(messageStore.values.filter { $0.unread }.map { $0.key })
        handleSyncEvent(.startup, isActive: true)
        // Hook-driven fixtures exercise the real scheduler without timers,
        // notification permissions, account sessions or login documents.
        if fixture { rebuildRows(); return }
        guard !preferences.readError else { return }
        if !preferences.discardLegacyMCPToken() {
            status = "旧版 MCP 令牌未能从本机设置移除；不会继续使用旧令牌。"
        }
        if !ZohoOAuthManager.removeLegacyTokenCache(directory: preferences.directory) {
            status = "旧版的短期 Zoho 令牌缓存未能删除；新版不会读取或写入此缓存。"
        }
        beginViewLoad(silent: false, more: false)
        syncObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSyncEvent(.activation) }
        })
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSyncEvent(.wake) }
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.handleSyncEvent(.periodic) }
        }
        outboxTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.processOutbox() }
        }
        tracking.start()
        mcpServer.start()
        processOutbox()
        Task { @MainActor in
            if preferences.value.notificationsEnabled {
                _ = await notifier.requestAuthorization()
            }
        }
    }

    func shutdown() -> Bool {
        if composeControllers.contains(where: { $0.busy }) || (inlineReplyModel?.busy == true) {
            let alert = NSAlert()
            alert.messageText = "有邮件正在发送或同步，请完成后再退出。"
            alert.runModal()
            return false
        }
        if let model = inlineReplyModel {
            model.persistFallbackDraft()
            model.stopBackgroundWork()
            inlineReplyModel = nil
        }
        for composer in composeControllers { composer.persistDraft() }
        contextSearchToken = UUID()
        contextSearchTask?.cancel(); contextSearchTask = nil
        primarySenderSync.stop()
        tracking.stop()
        mcpServer.stop()
        deliveryTask?.cancel(); deliveryTask = nil
        mailReminderStore.stop()
        for session in accountSessions.values { session.finishLogin(false) }
        AttachmentPreviewer.shared.cleanup()
        started = false
        stopped = true
        signatureFetchLifetime &+= 1
        syncLifetime &+= 1
        generation += 1
        refreshTask?.cancel()
        detailTask?.cancel()
        postMutationSyncTask?.cancel(); postMutationSyncTask = nil
        pendingReadMutations.removeAll()
        recentReadAcknowledgements.removeAll()
        syncScheduler.stop()
        viewSyncScheduler.stop()
        mutationQueue.stop()
        refreshTimer?.invalidate(); refreshTimer = nil
        outboxTimer?.invalidate(); outboxTimer = nil
        for observer in syncObservers { NotificationCenter.default.removeObserver(observer) }
        syncObservers.removeAll()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        return true
    }

    // MARK: - Independent mailbox reconciliation

    func handleSyncEvent(_ event: MailSyncEvent, isActive: Bool? = nil) {
        guard started, !stopped, !fixture || syncHooks != nil,
              event.shouldReconcile(isActive: isActive ?? NSApp.isActive,
                                    notificationsEnabled: preferences.value.notificationsEnabled) else { return }
        syncScheduler.request()
        switch event {
        case .periodic, .activation, .wake:
            if !fixture || syncHooks?.fetchView != nil { viewSyncScheduler.request() }
        default: break
        }
    }

    func contextActionLifetime() -> UInt64 { syncLifetime }

    func acceptsContextAction(accountID: String, lifetime: UInt64) -> Bool {
        acceptsLifetimeReply(accountID: accountID, lifetime: lifetime)
    }

    private func acceptsLifetimeReply(accountID: String, lifetime: UInt64) -> Bool {
        !stopped && lifetime == syncLifetime && !invalidatedAccounts.contains(accountID) &&
        accounts.contains(where: { $0.id == accountID })
    }

    private func acceptsReply(accountID: String, lifetime: UInt64, revision: UInt64) -> Bool {
        acceptsLifetimeReply(accountID: accountID, lifetime: lifetime) && mutationRevisions[accountID, default: 0] == revision
    }

    private func nextCatalogSerial() -> UInt64 {
        catalogSerial &+= 1
        return catalogSerial
    }

    func imapCredentials(for account: MailAccount) throws -> (IMAPSMTPConfig, String) {
        guard account.isIMAPSMTP, let config = account.imapSmtp else { throw MailFailure.auth }
        guard let password = MailAccountKeychain.password(for: account.id), !password.isEmpty else { throw MailFailure.auth }
        return (config, password)
    }

    private func verifiedOAuthMailbox(_ account: MailAccount) -> (email: String, remoteID: String, region: String)? {
        guard !account.isIMAPSMTP else { return nil }
        if let email = account.oauthMailboxEmail, let id = account.oauthMailboxID,
           let region = Region.find(account.region) {
            return (email.lowercased(), id, region.domain)
        }
        if let context = sessions[account.id], Trust.mail(context.origin),
           let host = context.origin.host, let id = Trust.numericID(context.remoteID) {
            return (context.email.lowercased(), id, String(host.dropFirst("mail.".count)))
        }
        return nil
    }

    func oauthCredential(for account: MailAccount) -> ZohoOAuthCredential? {
        guard !account.isIMAPSMTP else { return nil }
        if let expected = verifiedOAuthMailbox(account) {
            guard let credential = ZohoOAuthCredential.find(email: expected.email),
                  credential.accountID == expected.remoteID, credential.region == expected.region else { return nil }
            return credential
        }
        // Legacy bootstrap can discover a session from the account's original
        // email. Never use the display name for reauthorization or removal.
        guard let credential = ZohoOAuthCredential.find(email: account.name),
              credential.region == Region.find(account.region)?.domain else { return nil }
        return credential
    }

    func isZohoOAuth(_ account: MailAccount) -> Bool {
        oauthCredential(for: account) != nil
    }

    private func effectiveUnread(_ message: MailMessage, now: Date = Date()) -> Bool {
        guard !fixture else { return message.unread }
        if let pending = pendingReadMutations[message.key] {
            return pending.unread
        }
        if let recent = recentReadAcknowledgements[message.key] {
            if recent.expiresAt > now {
                return recent.unread
            }
            recentReadAcknowledgements.removeValue(forKey: message.key)
        }
        return message.unread
    }

    private func previousUnreadFallback(accountID: String, folderID: String) -> Int {
        sessions[accountID]?.folders.first(where: { $0.id == folderID })?.unread ?? 0
    }

    private func pruneExpiredReadAcknowledgements(now: Date = Date()) {
        guard !recentReadAcknowledgements.isEmpty else { return }
        recentReadAcknowledgements = recentReadAcknowledgements.filter { $0.value.expiresAt > now }
    }

    private func reconcileAllAccounts() async {
        pruneExpiredReadAcknowledgements()
        let lifetime = syncLifetime
        for account in accounts {
            guard started, !stopped, lifetime == syncLifetime, !Task.isCancelled else { return }
            guard !invalidatedAccounts.contains(account.id) else { continue }
            let revision = mutationRevisions[account.id, default: 0]
            let serial = nextCatalogSerial()
            do {
                let snapshot: MailSyncSnapshot
                if let syncHooks {
                    snapshot = try await syncHooks.fetchInbox(account)
                } else if account.isIMAPSMTP {
                    let (config, password) = try imapCredentials(for: account)
                    var context = try await IMAPClient.discover(account: account, config: config, password: password)
                    guard let inbox = context.inbox else { throw MailFailure.folder }
                    let head = try await IMAPClient.fetchMessages(account: account, context: context, folder: inbox, config: config, password: password, start: 1, limit: 50, filter: 0)
                    let headUnread = Set(head.messages.filter { effectiveUnread($0) }.map(\.key)).count
                    let laggingReadFixes = Set(head.messages.filter { $0.unread && !effectiveUnread($0) }.map(\.key)).count
                    if let index = context.folders.firstIndex(where: { $0.id == inbox.id }) {
                        if !head.more {
                            context.folders[index].unread = headUnread
                        } else {
                            if laggingReadFixes > 0, let remote = context.folders[index].unread {
                                context.folders[index].unread = max(0, remote - laggingReadFixes)
                            }
                            if headUnread > 0, (context.folders[index].unread ?? 0) < headUnread {
                                context.folders[index].unread = headUnread
                            }
                        }
                    }
                    snapshot = MailSyncSnapshot(context: context, head: head)
                } else {
                    let webSession = session(account)
                    var context: MailboxSession
                    if let credential = oauthCredential(for: account) {
                        do {
                            context = try await api.oauthDiscover(account: account, credential: credential)
                        } catch MailFailure.rejected {
                            // Legacy Self-Client tokens without folders.READ scope fall back to the cached catalog.
                            guard let saved = sessions[account.id],
                                  credential.accountID == saved.remoteID,
                                  saved.origin.host == "mail.\(credential.region)",
                                  Trust.mail(saved.origin) else { throw MailFailure.auth }
                            context = saved
                            if let idx = context.folders.firstIndex(where: { $0.systemName == "Inbox" }) {
                                context.folders[idx].unread = nil
                            }
                        }
                    } else {
                        try await webSession.ready()
                        context = try await api.discover(account: account, store: webSession.store,
                                                         origin: webSession.origin, browser: webSession.webView)
                    }
                    guard let inbox = context.inbox else { throw MailFailure.folder }
                    let head = try await api.messages(context: context, folder: inbox, store: webSession.store,
                                                       browser: webSession.webView)
                    let headUnread = Set(head.messages.filter { effectiveUnread($0) }.map(\.key)).count
                    let laggingReadFixes = Set(head.messages.filter { $0.unread && !effectiveUnread($0) }.map(\.key)).count
                    if let index = context.folders.firstIndex(where: { $0.id == inbox.id }) {
                        if !head.more {
                            context.folders[index].unread = headUnread
                        } else {
                            if context.folders[index].unread == nil {
                                var unreadKeys = Set<String>()
                                var cursor = 1
                                var complete = false
                                for _ in 0..<5 {
                                    let unreadPage = try await api.messages(
                                        context: context, folder: inbox, store: webSession.store,
                                        browser: webSession.webView, start: cursor, filter: ListFilter.unread.rawValue
                                    )
                                    unreadKeys.formUnion(unreadPage.messages.filter { effectiveUnread($0) }.map(\.key))
                                    if !unreadPage.more {
                                        complete = true
                                        break
                                    }
                                    guard unreadPage.next > cursor else { break }
                                    cursor = unreadPage.next
                                }
                                if complete {
                                    context.folders[index].unread = unreadKeys.count
                                } else if !unreadKeys.isEmpty {
                                    context.folders[index].unread = max(previousUnreadFallback(accountID: account.id, folderID: inbox.id), unreadKeys.count)
                                }
                            } else if laggingReadFixes > 0, let remote = context.folders[index].unread {
                                context.folders[index].unread = max(0, remote - laggingReadFixes)
                            }
                            if headUnread > 0, (context.folders[index].unread ?? 0) < headUnread {
                                context.folders[index].unread = headUnread
                            }
                        }
                    }
                    snapshot = MailSyncSnapshot(context: context, head: head)
                }
                guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision), !Task.isCancelled else { continue }
                let context = snapshot.context, head = snapshot.head
                guard context.accountID == account.id, Trust.accountOrigin(context.origin), Trust.numericID(context.remoteID) != nil,
                      let inbox = context.inbox, head.folderID == inbox.id, head.remoteID == context.remoteID,
                      head.messages.allSatisfy({ $0.accountID == account.id && $0.remoteID == context.remoteID &&
                          $0.origin == context.origin && $0.folderID == inbox.id && Trust.numericID($0.id) != nil }) else { throw MailFailure.response }
                adopt(context, account: account, observationSerial: serial)
                // The Inbox head is a partial observation, never deletion
                // authority for older pages or offline-saved metadata.
                let query = MailViewQuery(accountID: account.id, kind: "folder", identifier: inbox.id, filter: ListFilter.all.rawValue)
                mergeObservation(head, account: account, query: query, replacing: true, serial: serial, headOnly: true)
                accountErrors[account.id] = nil
                observeAtlasCandidates(head.messages, accountID: account.id)
                let newUnread = head.messages.filter { effectiveUnread($0) && !knownUnread.contains($0.key) }
                if !fixture, !newUnread.isEmpty {
                    let unreadQuery = MailViewQuery(accountID: account.id, kind: "folder", identifier: inbox.id, filter: ListFilter.unread.rawValue)
                    if let cached = viewWindows[unreadQuery], cached.keys.isEmpty {
                        viewWindows.removeValue(forKey: unreadQuery)
                    }
                }
                knownUnread.formUnion(head.messages.filter { effectiveUnread($0) }.map { $0.key })
                if preferences.value.notificationsEnabled, !fixture, !NSApp.isActive, !newUnread.isEmpty {
                    notifier.notifyNewMessages(newUnread, accounts: accounts, sound: preferences.value.playSound)
                }
            } catch {
                guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision), !Task.isCancelled else { continue }
                // Do not surface a transient rate-limit as an account error badge when the mailbox is already connected.
                if !fixture, (error as? MailFailure) == .rate, sessions[account.id] != nil {
                    continue
                }
                // Preserve last-known catalogs and metadata on failure.
                accountErrors[account.id] = (error as? MailFailure)?.label ?? MailFailure.network.label
            }
            rebuildRows()
        }
        guard started, !stopped, lifetime == syncLifetime else { return }
        updateStatus()
        rebuildRows()
        scheduleDeliveryChecks()
        if !atlasCandidates.isEmpty { atlasIntakeRefresh &+= 1 }
    }

    private func scheduleDeliveryChecks() {
        guard !fixture, !stopped, deliveryTask == nil else { return }
        let candidates = messageStore.values.filter { message in
            MailDeliveryParser.candidate(message) && !deliveryReports.contains(message) && accounts.contains(where: { $0.id == message.accountID })
        }.sorted { $0.date > $1.date }.prefix(20)
        guard !candidates.isEmpty else { return }
        deliveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.deliveryTask = nil }
            for message in candidates {
                guard !Task.isCancelled, !self.stopped else { return }
                await self.inspectDeliveryReport(message)
            }
        }
    }

    private func inspectDeliveryReport(_ message: MailMessage) async {
        guard !fixture, MailDeliveryParser.candidate(message), !deliveryReports.contains(message),
              let account = accounts.first(where: { $0.id == message.accountID }), !account.isIMAPSMTP else { return }
        let lifetime = syncLifetime
        do {
            let value: [String: Any]
            if let context = sessions[account.id],
               let credential = ZohoOAuthCredential.find(email: context.email) {
                guard credential.accountID == message.remoteID, message.origin.host == "mail.\(credential.region)" else { return }
                value = try await ZohoOAuthManager.shared.objectRequest(path: "messages/\(message.id)/originalmessage", credential: credential)
            } else {
                let web = session(account)
                try await web.ready()
                let token = try await api.csrf(web.store, origin: message.origin)
                let url = message.origin.appendingPathComponent("api/accounts/\(message.remoteID)/messages/\(message.id)/originalmessage")
                guard let result = try await api.browserRequest(url, csrf: token, browser: web.webView, responseLimit: 48 * 1024 * 1024) as? [String: Any] else { return }
                value = result
            }
            guard !Task.isCancelled, acceptsLifetimeReply(accountID: account.id, lifetime: lifetime),
                  value["messageId"] == nil || Trust.numericID(value["messageId"]) == message.id,
                  let raw = value["content"] as? String else { return }
            let failures = MailDeliveryParser.parse(raw)
            try deliveryReports.save(MailDeliveryRecord(accountID: account.id, remoteID: message.remoteID,
                origin: message.origin, bounceKey: message.key, date: message.date, failures: failures))
            objectWillChange.send()
        } catch {
            // Keep existing delivery evidence on transport/auth/storage errors.
            // A later synchronization retries; failure here never changes read state.
        }
    }

    /// Called only after the server acknowledges a mutation. Do not blindly
    /// adjust a cached server count: an overlapping snapshot may include it.
    private func acknowledgedMutation(accountID: String) {
        mutationRevisions[accountID, default: 0] &+= 1
        counterRefreshPending.insert(accountID)
        unreadCountsStale = true
        handleSyncEvent(.mutation, isActive: true)
        if !fixture {
            postMutationSyncTask?.cancel()
            let lifetime = syncLifetime
            postMutationSyncTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let self, !Task.isCancelled, !self.stopped, self.syncLifetime == lifetime else { return }
                self.handleSyncEvent(.mutation, isActive: true)
            }
        }
    }

    // MARK: - Scope

    func restoreScope() {
        let kind = ScopeKind(rawValue: preferences.value.lastScopeKind) ?? .all
        if kind == .folder, let account = preferences.value.lastAccountID,
           let folder = preferences.value.lastFolderID,
           foldersByAccount[account]?.contains(where: { $0.id == folder }) == true {
            scope = Scope(kind: .folder, accountID: account, folderID: folder)
        } else if kind == .outbox {
            let validAccount = preferences.value.lastAccountID.flatMap { id in
                accounts.contains(where: { $0.id == id }) ? id : nil
            }
            scope = Scope(kind: .outbox, accountID: validAccount)
        } else {
            scope = Scope(kind: .all)
        }
    }

    func persistScope() {
        preferences.value.lastScopeKind = scope.kind.rawValue
        preferences.value.lastAccountID = scope.accountID
        preferences.value.lastFolderID = scope.folderID
        preferences.save()
    }

    func select(_ newScope: Scope, filter newFilter: ListFilter? = nil) {
        scope = newScope
        filter = MailSyncPolicy.effectiveFilter(scopeKind: newScope.kind, selected: newFilter ?? filter)
        searchText = newScope.kind == .search ? newScope.query : ""
        if newScope.kind != .search { searchResults = [] }
        selectedKeys = []
        selectedDraftIDs = []
        persistScope()
        rebuildRows()
        refresh()
    }

    func showAllInbox() { select(Scope(kind: .all), filter: .all) }

    func showAllSent() { select(Scope(kind: .sent), filter: .all) }

    func showOutbox(accountID: String? = nil) { select(Scope(kind: .outbox, accountID: accountID)) }

    func outboxItems(accountID: String? = nil) -> [OutboxItem] {
        guard let accountID else { return outbox }
        return outbox.filter { $0.accountID == accountID }
    }

    func setFilter(_ value: ListFilter) {
        let nextKind = MailSyncPolicy.scopeKindAfterSelectingFilter(value, in: scope.kind)
        if nextKind != scope.kind {
            // A different toolbar choice exits the intrinsic smart scope, so
            // every selectable toolbar filter has a visible, consistent effect.
            select(Scope(kind: nextKind, accountID: scope.accountID), filter: value)
            return
        }
        guard filter != value else { return }
        filter = value
        rebuildRows()
        if scope.kind != .offline && scope.kind != .outbox {
            beginViewLoad(silent: false, more: false)
        }
    }

    // MARK: - Loading

    func refresh(silent: Bool = false, more: Bool = false) {
        guard !stopped else { return }
        if !more { handleSyncEvent(.manual, isActive: true) }
        beginViewLoad(silent: silent, more: more)
    }

    private func beginViewLoad(silent: Bool, more: Bool) {
        guard !stopped else { return }
        if fixture, syncHooks?.fetchView == nil { rebuildRows(); return }
        refreshTask?.cancel()
        generation += 1
        let requestGeneration = generation, requestScope = scope, requestFilter = effectiveFilter
        // Refresh retains the loaded range; new query windows still begin at page one.
        if !silent { loading = true; status = "正在同步…" }
        refreshTask = Task { @MainActor [weak self] in
            await self?.load(generation: requestGeneration, more: more, scope: requestScope, filter: requestFilter)
        }
    }

    private func loadAccount(_ account: MailAccount, generation: Int, more: Bool, scope requestScope: Scope, filter requestFilter: ListFilter) async {
        guard !Task.isCancelled, generation == self.generation, scope == requestScope else { return }
        let fence = captureViewReplyFence(accountID: account.id)
        do {
            let context: MailboxSession
            if fixture, syncHooks?.fetchView != nil {
                guard let saved = sessions[account.id] else { return }
                context = saved
            } else { context = try await mailbox(account) }
            guard let query = MailViewQuery.make(accountID: account.id, scope: requestScope, filter: requestFilter, inboxID: context.inbox?.id, sentID: context.sent?.id) else { return }
            let start = more ? (viewWindows[query]?.next ?? 1) : 1
            let loadedNext = more ? start : (viewWindows[query]?.next ?? 1)
            func fetchPage(_ start: Int) async throws -> InboxPage {
                let page: InboxPage
                if let fetch = syncHooks?.fetchView {
                    page = try await fetch(account, requestScope, requestFilter, start)
                } else if account.isIMAPSMTP {
                    let (config, password) = try imapCredentials(for: account)
                    switch requestScope.kind {
                    case .all, .unread, .flagged, .attachments:
                        guard let inbox = context.inbox else { throw MailFailure.folder }
                        page = try await IMAPClient.fetchMessages(account: account, context: context, folder: inbox, config: config, password: password, start: start, filter: requestFilter.rawValue)
                    case .sent:
                        guard let sent = context.sent else { throw MailFailure.folder }
                        page = try await IMAPClient.fetchMessages(account: account, context: context, folder: sent, config: config, password: password, start: start, filter: requestFilter.rawValue)
                    case .folder:
                        guard let folder = context.folders.first(where: { $0.id == requestScope.folderID }) else { throw MailFailure.folder }
                        page = try await IMAPClient.fetchMessages(account: account, context: context, folder: folder, config: config, password: password, start: start, filter: requestFilter.rawValue)
                    case .search:
                        page = try await IMAPClient.search(account: account, context: context, query: requestScope.query, config: config, password: password, start: start)
                    case .label, .offline, .outbox:
                        throw MailFailure.folder
                    }
                } else {
                    let web = session(account)
                    switch requestScope.kind {
                    case .all, .unread, .flagged, .attachments:
                        guard let inbox = context.inbox else { throw MailFailure.folder }
                        page = try await api.messages(context: context, folder: inbox, store: web.store, browser: web.webView, start: start, filter: requestFilter.rawValue)
                    case .sent:
                        guard let sent = context.sent else { throw MailFailure.folder }
                        page = try await api.messages(context: context, folder: sent, store: web.store, browser: web.webView, start: start, filter: requestFilter.rawValue)
                    case .folder:
                        guard let folder = context.folders.first(where: { $0.id == requestScope.folderID }) else { throw MailFailure.folder }
                        page = try await api.messages(context: context, folder: folder, store: web.store, browser: web.webView, start: start, filter: requestFilter.rawValue)
                    case .label:
                        guard let inbox = context.inbox, let label = requestScope.label else { throw MailFailure.folder }
                        page = try await api.messages(context: context, folder: inbox, labelID: label.id, store: web.store, browser: web.webView, start: start, filter: requestFilter.rawValue)
                    case .search:
                        page = try await api.search(context: context, query: requestScope.query, store: web.store, browser: web.webView, start: start)
                    case .offline, .outbox: throw MailFailure.folder
                    }
                }
                return page
            }
            var page = try await fetchPage(start)
            let restartIMAPWindow = more && account.isIMAPSMTP && page.imapUIDValidity.map {
                imapGenerations[account.id]?[page.folderID]?.validity != $0
            } == true
            if restartIMAPWindow { page = try await fetchPage(1) }
            var combined = page.messages
            var cursor = restartIMAPWindow ? 1 : start
            let validity = page.imapUIDValidity
            // Re-fetch the complete previously loaded window, then replace
            // membership once. Failure never truncates a successful old view.
            while !more, page.more, page.next < loadedNext {
                guard page.next > cursor, !Task.isCancelled, generation == self.generation else { throw MailFailure.response }
                cursor = page.next
                page = try await fetchPage(cursor)
                guard page.imapUIDValidity == validity else { throw IMAPClientError.staleMailbox }
                combined += page.messages
            }
            if !more { page = InboxPage(messages: combined, remoteID: page.remoteID, folderID: page.folderID,
                                        next: page.next, more: page.more, imapUIDValidity: validity) }
            guard !Task.isCancelled, generation == self.generation, scope == requestScope,
                  acceptsReply(accountID: account.id, lifetime: fence.lifetime, revision: fence.mutationRevision) else { return }
            guard mergeObservation(page, account: account, query: query, replacing: !more || restartIMAPWindow, serial: fence.observationSerial) else { return }
            // A complete, successful Inbox unread query is an authoritative
            // counter observation. Cached message metadata may include old
            // unread flags and must not override an empty result.
            if !more, !page.more, requestFilter == .unread,
               [.all, .unread, .folder].contains(requestScope.kind),
               let current = sessions[account.id],
               query.kind == "folder", query.identifier == page.folderID,
               var updated = sessions[account.id],
               let index = updated.folders.firstIndex(where: { $0.id == page.folderID }) {
                let exactCount = Set(page.messages.filter { effectiveUnread($0) }.map(\.key)).count
                if page.folderID == current.inbox?.id || !fixture {
                    updated.folders[index].unread = exactCount
                    adopt(updated, account: account, observationSerial: fence.observationSerial)
                }
            } else if !fixture, !more, requestFilter == .all,
                      [.all, .folder].contains(requestScope.kind),
                      query.kind == "folder", query.identifier == page.folderID,
                      var updated = sessions[account.id],
                      let index = updated.folders.firstIndex(where: { $0.id == page.folderID }) {
                let pageUnread = Set(page.messages.filter { effectiveUnread($0) }.map(\.key)).count
                if !page.more {
                    updated.folders[index].unread = pageUnread
                    adopt(updated, account: account, observationSerial: fence.observationSerial)
                    let presentKeys = Set(page.messages.map(\.key))
                    let pinnedKeys = Set(preferences.value.offlineSaved)
                    var clearedGhosts: [MailMessage] = []
                    for (key, var cachedMsg) in messageStore
                        where cachedMsg.accountID == account.id && cachedMsg.folderID == page.folderID &&
                              cachedMsg.unread && !presentKeys.contains(key) && !pinnedKeys.contains(key) {
                        cachedMsg.unread = false
                        messageStore[key] = cachedMsg
                        clearedGhosts.append(cachedMsg)
                    }
                    if !clearedGhosts.isEmpty {
                        cache.store(clearedGhosts, account: account.id, replace: false)
                    }
                } else if pageUnread > (updated.folders[index].unread ?? 0) {
                    updated.folders[index].unread = pageUnread
                    adopt(updated, account: account, observationSerial: fence.observationSerial)
                }
            }
            accountErrors[account.id] = nil
            if !fixture, labelsByAccount[account.id] == nil { await loadLabels(account) }
        } catch {
            guard !Task.isCancelled, generation == self.generation,
                  acceptsReply(accountID: account.id, lifetime: fence.lifetime, revision: fence.mutationRevision) else { return }
            if !fixture, (error as? MailFailure) == .rate, sessions[account.id] != nil {
                status = MailFailure.rate.label
            } else {
                accountErrors[account.id] = (error as? MailFailure)?.label ?? MailFailure.network.label
            }
        }
        rebuildRows()
    }

    private func load(generation: Int, more: Bool, scope requestScope: Scope, filter requestFilter: ListFilter) async {
        defer { if generation == self.generation { loading = false; loadingMore = false } }
        guard requestScope.kind != .offline, requestScope.kind != .outbox else { rebuildRows(); return }
        let targets = accounts.filter { requestScope.accountID == nil || $0.id == requestScope.accountID }
        if fixture || targets.count <= 1 {
            for account in targets {
                guard !Task.isCancelled, generation == self.generation, scope == requestScope else { return }
                await loadAccount(account, generation: generation, more: more, scope: requestScope, filter: requestFilter)
            }
        } else {
            await withTaskGroup(of: Void.self) { group in
                for account in targets {
                    group.addTask { @MainActor [weak self] in
                        await self?.loadAccount(account, generation: generation, more: more, scope: requestScope, filter: requestFilter)
                    }
                }
            }
        }
        guard generation == self.generation else { return }
        updateStatus(); rebuildRows()
    }

    private var effectiveFilter: ListFilter {
        MailSyncPolicy.effectiveFilter(scopeKind: scope.kind, selected: filter)
    }

    private var apiFilter: Int { MailSyncPolicy.apiFilter(effectiveFilter) }

    func webSession(_ account: MailAccount) -> AccountSession { session(account) }

    private func session(_ account: MailAccount) -> AccountSession {
        if let existing = accountSessions[account.id] { return existing }
        let created = AccountSession(account: account, fixture: fixture)
        created.state = self
        accountSessions[account.id] = created
        return created
    }

    func mailbox(_ account: MailAccount) async throws -> MailboxSession {
        if fixture, syncHooks != nil {
            guard !stopped, !invalidatedAccounts.contains(account.id), let saved = sessions[account.id] else { throw MailFailure.folder }
            return saved
        }
        let lifetime = syncLifetime, revision = mutationRevisions[account.id, default: 0]
        if account.isIMAPSMTP {
            if let saved = sessions[account.id], saved.folders.allSatisfy({ $0.imapSystemRole != nil }) {
                guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision) else { throw CancellationError() }
                return saved
            }
            let (config, password) = try imapCredentials(for: account)
            let serial = nextCatalogSerial()
            let context = try await IMAPClient.discover(account: account, config: config, password: password)
            guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision) else { throw CancellationError() }
            adopt(context, account: account, observationSerial: serial)
            return sessions[account.id] ?? context
        }
        let webSession = session(account)
        // A cached catalog is enough for display, but every REST call still
        // needs the account's WebKit document on its mail origin. Loading it
        // here also turns an expired cookie into an immediate auth error
        // instead of a misleading "response" failure on first use.
        if let saved = sessions[account.id] {
            if oauthCredential(for: account) != nil {
                guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision) else { throw CancellationError() }
                return saved
            }
            try await webSession.ready()
            guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision) else { throw CancellationError() }
            return saved
        }
        if let credential = oauthCredential(for: account) {
            let serial = nextCatalogSerial()
            let context = try await api.oauthDiscover(account: account, credential: credential)
            guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision) else { throw CancellationError() }
            adopt(context, account: account, observationSerial: serial)
            return sessions[account.id] ?? context
        }
        if fixture, let fake = fixtureSession(account) { return fake }
        try await webSession.ready()
        let serial = nextCatalogSerial()
        let context = try await api.discover(account: account, store: webSession.store,
                                             origin: webSession.origin, browser: webSession.webView)
        guard acceptsReply(accountID: account.id, lifetime: lifetime, revision: revision) else { throw CancellationError() }
        adopt(context, account: account, observationSerial: serial)
        return sessions[account.id] ?? context
    }

    func adopt(_ context: MailboxSession, account: MailAccount, observationSerial: UInt64? = nil) {
        guard !stopped, context.accountID == account.id, !invalidatedAccounts.contains(account.id),
              accounts.contains(where: { $0.id == account.id }) else { return }
        let serial = observationSerial ?? nextCatalogSerial()
        guard serial >= adoptedCatalogSerial[account.id, default: 0] else { return }
        adoptedCatalogSerial[account.id] = serial
        // A partial catalog must not turn a last-known server total into a
        // synthesized zero or make an inherited counter observation fresh.
        let previous = Dictionary(uniqueKeysWithValues: (sessions[account.id]?.folders ?? []).map { ($0.id, $0) })
        var merged = context
        merged.folders = context.folders.map { folder in
            var value = folder
            if value.unread == nil { value.unread = previous[folder.id]?.unread }
            if value.total == nil { value.total = previous[folder.id]?.total }
            if account.isIMAPSMTP { value.imapUIDValidity = previous[folder.id]?.imapUIDValidity }
            return value
        }
        if context.inbox?.unread != nil {
            counterSyncedAt[account.id] = Date()
            counterRefreshPending.remove(account.id)
        }
        accountErrors[context.accountID] = nil
        sessions[context.accountID] = merged
        foldersByAccount[context.accountID] = merged.folders
        cache.store(merged)
        foldersVersion += 1
        if let index = accounts.firstIndex(where: { $0.id == account.id }), accounts[index].name != context.email,
           preferences.value.accounts.contains(where: { $0.id == account.id && $0.name.hasPrefix("账号") }) {
            accounts[index].name = context.email
            preferences.value.accounts[index].name = context.email
            preferences.save()
        }
    }

    func captureViewReplyFence(accountID: String) -> MailSyncReplyFence {
        MailSyncReplyFence(accountID: accountID, lifetime: syncLifetime,
                           mutationRevision: mutationRevisions[accountID, default: 0], observationSerial: nextCatalogSerial())
    }

    /// View loading and fixture regressions share this exact acceptance fence.
    @discardableResult
    func mergeViewPage(_ page: InboxPage, account: MailAccount, replacing: Bool, fence: MailSyncReplyFence) -> Bool {
        guard fence.accountID == account.id, !Task.isCancelled,
              acceptsReply(accountID: account.id, lifetime: fence.lifetime, revision: fence.mutationRevision) else { return false }
        guard let query = MailViewQuery.make(accountID: account.id, scope: scope, filter: effectiveFilter,
                                            inboxID: sessions[account.id]?.inbox?.id,
                                            sentID: sessions[account.id]?.sent?.id) else { return false }
        return mergeObservation(page, account: account, query: query, replacing: replacing, serial: fence.observationSerial)
    }

    /// A query page replaces membership, never canonical/offline mail. Request
    /// ordering is shared across background and view requests, even different queries.
    @discardableResult
    private func mergeObservation(_ page: InboxPage, account: MailAccount, query: MailViewQuery, replacing: Bool, serial: UInt64, headOnly: Bool = false) -> Bool {
        guard query.accountID == account.id, serial >= viewWindows[query]?.serial ?? 0,
              let context = sessions[account.id], context.accountID == account.id,
              Trust.accountOrigin(context.origin), page.remoteID == context.remoteID, page.next >= 1,
              Trust.numericID(page.folderID) != nil,
              query.kind != "folder" || page.folderID == query.identifier,
              page.messages.allSatisfy({ message in
                  message.accountID == account.id && message.remoteID == context.remoteID && message.origin == context.origin &&
                  Trust.numericID(message.id) != nil && Trust.numericID(message.folderID) != nil &&
                  (query.kind != "folder" || message.folderID == query.identifier)
              }) else { return false }
        if account.isIMAPSMTP, !fixture {
            guard let validity = page.imapUIDValidity, validity > 0,
                  page.messages.allSatisfy({ $0.folderID == page.folderID && $0.imapUIDValidity == validity }),
                  observeIMAPGeneration(accountID: account.id, folderID: page.folderID, validity: validity, serial: serial)
            else { return false }
        }
        let accepted = page.messages.filter { message in
            serial >= messageObservationSerial[message.key, default: 0]
        }
        let now = Date()
        var merged: [MailMessage] = []
        for var message in accepted {
            if !fixture {
                message.unread = effectiveUnread(message, now: now)
            }
            // Apply persistent replied/forwarded status if server returns 0/nil.
            repliedStore.applyStatus(to: &message)
            if let existing = messageStore[message.key], let localSt2 = existing.status2,
               (message.status2 == nil || message.status2 == "0") {
                message.status2 = localSt2
            }
            messageStore[message.key] = message
            messageObservationSerial[message.key] = serial
            merged.append(message)
        }
        cache.store(merged, account: account.id, replace: false)
        if headOnly, let old = viewWindows[query], old.next > page.next {
            // Head polling is not authority to discard an older loaded page.
            // The selected-view refresh separately validates the whole range.
            if MailViewQuery.make(accountID: account.id, scope: scope, filter: effectiveFilter, inboxID: context.inbox?.id, sentID: context.sent?.id) == query {
                viewSyncScheduler.request()
            }
            return true
        }
        var seen = Set<String>()
        let keys = (replacing ? [] : (viewWindows[query]?.keys ?? [])) + page.messages.map(\.key)
        viewWindows[query] = MailViewWindow(keys: keys.filter { seen.insert($0).inserted }, next: page.next, more: page.more, serial: serial)
        let legacyKey = "\(account.id):\(query.kind == "label" ? "label:" + query.identifier : query.identifier)"
        moreByFolder[legacyKey] = page.more
        return true
    }

    private func observeIMAPGeneration(accountID: String, folderID: String, validity: UInt32, serial: UInt64) -> Bool {
        let prior = imapGenerations[accountID]?[folderID]
        let previousValidity = prior?.validity ?? sessions[accountID]?.folders.first(where: { $0.id == folderID })?.imapUIDValidity
        // An older response must not bring back invalidated UIDs.
        if let prior, prior.validity != validity, prior.serial > serial { return false }
        imapGenerations[accountID, default: [:]][folderID] = (validity, max(prior?.serial ?? 0, serial))
        if var context = sessions[accountID],
           let index = context.folders.firstIndex(where: { $0.id == folderID }),
           context.folders[index].imapUIDValidity != validity {
            context.folders[index].imapUIDValidity = validity
            sessions[accountID] = context
            foldersByAccount[accountID] = context.folders
            cache.store(context)
        }
        let offline = Set(preferences.value.offlineSaved)
        let retired = messageStore.values.filter {
            $0.accountID == accountID && $0.folderID == folderID && $0.imapUIDValidity != validity &&
                (!offline.contains($0.key) || previousValidity != validity)
        }
        if (previousValidity != nil && previousValidity != validity) || !retired.isEmpty {
            let staleKeys = Set(retired.map(\.key))
            viewWindows = viewWindows.filter { key, window in
                key.accountID != accountID ||
                    (key.identifier != folderID && key.kind != "search" && window.keys.allSatisfy { !staleKeys.contains($0) })
            }
            if let activeKey, staleKeys.contains(activeKey) && scope.kind != .offline { closeReader() }
            selectedKeys.subtract(staleKeys)
            for key in staleKeys {
                pendingReadMutations[key] = nil
                recentReadAcknowledgements[key] = nil
                messageObservationSerial[key] = nil
                knownUnread.remove(key)
                guard !offline.contains(key) else { continue }
                messageStore[key] = nil
                cache.removeMessage(key)
            }
        }
        return true
    }

    var canLoadMoreResults: Bool {
        guard scope.kind != .offline, scope.kind != .outbox else { return false }
        var missingWindow = false
        for account in accounts where scope.accountID == nil || scope.accountID == account.id {
            guard let query = MailViewQuery.make(accountID: account.id, scope: scope, filter: effectiveFilter,
                                                inboxID: sessions[account.id]?.inbox?.id,
                                                sentID: sessions[account.id]?.sent?.id),
                  let window = viewWindows[query] else { missingWindow = true; continue }
            if window.more { return true }
        }
        return missingWindow && rows.count >= visibleLimit
    }

    func loadMore() {
        guard !loading, !loadingMore else { return }
        loadingMore = true
        visibleLimit += 100
        if scope.kind == .offline || scope.kind == .outbox { rebuildRows(); loadingMore = false; return }
        refresh(silent: true, more: true)
    }

    private func hasQueryWindow(accountID: String) -> Bool {
        guard let key = MailViewQuery.make(accountID: accountID, scope: scope, filter: effectiveFilter,
                                          inboxID: sessions[accountID]?.inbox?.id,
                                          sentID: sessions[accountID]?.sent?.id) else { return false }
        return viewWindows[key] != nil
    }

    private func queryMessages(scope: Scope, filter: ListFilter) -> [MailMessage] {
        accounts.filter { scope.accountID == nil || $0.id == scope.accountID }.flatMap { account in
            if let query = MailViewQuery.make(accountID: account.id, scope: scope, filter: filter,
                                             inboxID: sessions[account.id]?.inbox?.id,
                                             sentID: sessions[account.id]?.sent?.id),
               let window = viewWindows[query] {
                return window.keys.compactMap { messageStore[$0] }
            }
            if scope.kind == .search { return [] }
            return messageStore.values.filter { message in
                guard message.accountID == account.id else { return false }
                guard account.isIMAPSMTP, let known = imapGenerations[account.id]?[message.folderID]?.validity ??
                    sessions[account.id]?.folders.first(where: { $0.id == message.folderID })?.imapUIDValidity else { return true }
                return message.imapUIDValidity == known
            }
        }
    }

    func rebuildRows() {
        var pool: [MailMessage]
        switch scope.kind {
        case .search: pool = queryMessages(scope: scope, filter: effectiveFilter).filter { MailContextSearch.matches($0, query: scope.query) }
        case .offline: pool = preferences.value.offlineSaved.compactMap { messageStore[$0] }
        case .outbox: pool = []
        default: pool = queryMessages(scope: scope, filter: effectiveFilter)
        }
        let inboxIDs = sessions.mapValues { $0.inbox?.id }
        let sentIDs = sessions.mapValues { $0.sent?.id }
        pool = pool.filter { message in
            switch scope.kind {
            case .all, .unread, .flagged, .attachments:
                guard accounts.contains(where: { $0.id == message.accountID }) else { return false }
                if let wanted = scope.accountID, message.accountID != wanted { return false }
                return message.folderID == (inboxIDs[message.accountID] ?? message.folderID) || inboxIDs[message.accountID] == nil
            case .sent:
                guard accounts.contains(where: { $0.id == message.accountID }) else { return false }
                if let wanted = scope.accountID, message.accountID != wanted { return false }
                return message.folderID == (sentIDs[message.accountID] ?? message.folderID) || sentIDs[message.accountID] == nil
            case .folder:
                return message.accountID == scope.accountID && message.folderID == scope.folderID
            case .label:
                return message.accountID == scope.accountID &&
                    (hasQueryWindow(accountID: message.accountID) || (message.labels ?? []).contains(scope.label?.id ?? ""))
            default:
                return true
            }
        }
        let listFilter = effectiveFilter
        pool = pool.filter { MailSyncPolicy.matches($0, filter: listFilter) }
        for i in pool.indices {
            repliedStore.applyStatus(to: &pool[i])
        }
        var rows = MailMessage.conversations(pool)
        rows.sort { a, b in
            if (a.pinned == true) != (b.pinned == true) { return a.pinned == true }
            return a.date > b.date
        }
        if scope.kind == .offline { rows.sort { $0.date > $1.date } }
        self.rows = Array(rows.prefix(visibleLimit))
        unreadTotal = accounts.filter { !invalidatedAccounts.contains($0.id) }.reduce(0) { total, account in
            guard let inbox = sessions[account.id]?.inbox else { return total }
            return total + folderUnread(account.id, inbox)
        }
        let now = Date()
        unreadCountsStale = accounts.contains { account in
            guard !invalidatedAccounts.contains(account.id), sessions[account.id]?.inbox?.unread != nil,
                  let observed = counterSyncedAt[account.id] else { return true }
            return counterRefreshPending.contains(account.id) || accountErrors[account.id] != nil || now.timeIntervalSince(observed) > 120
        }
        rebuildThread()
        updateBadge()
    }

    private func rebuildThread() {
        guard let key = activeKey, let active = messageStore[key] ?? rows.first(where: { $0.key == key }) ?? threadRows.first(where: { $0.key == key }) else {
            threadRows = []; return
        }
        if let threadID = active.threadID {
            let members = messageStore.values.filter { Self.sameReadingMailbox($0, active) && $0.threadID == threadID }
            if members.count > 1 {
                threadRows = Self.orderedReadingMembers(members)
                return
            }
        }
        if !threadRows.contains(where: { $0.key == active.key }) {
            threadRows = [active]
        }
    }

    func threadMembers(for message: MailMessage) -> [MailMessage] {
        guard let threadID = message.threadID else { return [message] }
        let members = messageStore.values.filter { Self.sameReadingMailbox($0, message) && $0.threadID == threadID }
        if members.isEmpty { return [message] }
        return Self.orderedReadingMembers(Array(members))
    }


    func aiReplyContext(for source: MailDetail) async -> AtlasAIReplyContext {
        let anchor = source.message
        let lifetime = syncLifetime
        guard acceptsLifetimeReply(accountID: anchor.accountID, lifetime: lifetime) else {
            return .init(excerpts: [], incomplete: true)
        }
        var candidates = threadMembers(for: anchor)
        var incomplete = anchor.threadID == nil
        if !fixture, anchor.threadID != nil {
            do { candidates += try await fetchReadingThread(anchor) }
            catch { incomplete = true }
        }
        var identities = Set<String>()
        let verified = Self.orderedReadingMembers(candidates.filter {
            Self.sameReadingMailbox($0, anchor) &&
            ($0.key == anchor.key || (anchor.threadID != nil && $0.threadID == anchor.threadID)) &&
            !isDraft($0)
        }).filter { identities.insert($0.key).inserted && $0.key != anchor.key }
        incomplete = incomplete || verified.count + 1 > AtlasAIReply.limit
        var details = [source]
        for row in verified.prefix(AtlasAIReply.limit - 1) {
            guard !Task.isCancelled, acceptsLifetimeReply(accountID: anchor.accountID, lifetime: lifetime) else {
                return .init(excerpts: [], incomplete: true)
            }
            let cached = (threadDetails[row.key] ?? cache.detail(row)).flatMap {
                Self.sameReadingIdentity($0.message, row) ? $0 : nil
            }
            if let cached { details.append(cached) }
            else if fixture {
                if let value = try? await fetchReadingDetail(row), Self.sameReadingIdentity(value.message, row) { details.append(value) }
                else { incomplete = true }
            } else if let context = sessions[anchor.accountID],
                      let value = try? await atlasReadOnlyBody(row, context: context),
                      Self.sameReadingIdentity(value.message, row) { details.append(value) }
            else { incomplete = true }
        }
        guard !Task.isCancelled, acceptsLifetimeReply(accountID: anchor.accountID, lifetime: lifetime) else {
            return .init(excerpts: [], incomplete: true)
        }
        var rfcIDs = Set<String>()
        var excerpts = details.compactMap { detail -> AtlasAIReplyExcerpt? in
            if let id = detail.rfcMessageID, !id.isEmpty, !rfcIDs.insert(id).inserted { return nil }
            let body = AtlasAIReply.excerpt(detail.html)
            guard !body.isEmpty else { return nil }
            let outgoing = MailSentStatus.isOutgoing(detail.message, detail: detail, state: self)
            return .init(id: detail.message.key, direction: outgoing ? "我方已发" : "对方来信",
                         date: detail.message.date, text: body)
        }
        let visibleKeys = Set(details.map { $0.message.key })
        let remoteSent = Set(details.map { $0.message.id })
        // Include verified local Sent jobs linked to this thread, never unsent drafts.
        let localSent = outboxStore.all().filter { item in
            guard item.state == "sent", item.accountID == anchor.accountID,
                  let parent = item.replySource, Self.sameReadingMailbox(parent, anchor),
                  visibleKeys.contains(parent.key),
                  item.sentMessageID.map({ !remoteSent.contains($0) }) ?? true else { return false }
            return true
        }.sorted { ($0.sentAt ?? $0.createdAt) > ($1.sentAt ?? $1.createdAt) }
        for item in localSent.prefix(AtlasAIReply.limit - 1) {
            let body = AtlasAIReply.excerpt(item.html)
            guard !body.isEmpty, !excerpts.contains(where: { $0.direction == "我方已发" && $0.text == body }) else { continue }
            excerpts.append(.init(id: "sent-job:" + item.id, direction: "我方已发", date: item.sentAt ?? item.createdAt, text: body))
        }
        if excerpts.count > AtlasAIReply.limit { incomplete = true }
        let latest = excerpts.sorted { a, b in
            if a.id == anchor.key || b.id == anchor.key { return a.id == anchor.key && b.id != anchor.key }
            return a.date == b.date ? a.id < b.id : a.date > b.date
        }.prefix(AtlasAIReply.limit)
        return .init(excerpts: latest.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date },
                     incomplete: incomplete)
    }

    func ensureThreadLoaded(_ message: MailMessage) {
        guard message.threadID != nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let fetched = try await self.fetchReadingThread(message)
                let now = Date()
                for var member in fetched {
                    if !self.fixture {
                        member.unread = self.effectiveUnread(member, now: now)
                    }
                    self.repliedStore.applyStatus(to: &member)
                    if let existing = self.messageStore[member.key], let localSt2 = existing.status2,
                       (member.status2 == nil || member.status2 == "0") {
                        member.status2 = localSt2
                    }
                    self.messageStore[member.key] = member
                }
                self.rebuildThread()
                self.objectWillChange.send()
            } catch {}
        }
    }

    func email(for accountID: String) -> String {
        sessions[accountID]?.email ?? accounts.first(where: { $0.id == accountID })?.name ?? ""
    }

    /// In a merged list the mailbox is the missing piece of identity. In a
    /// single-account folder it is already implied, so the badge is hidden.
    var showsAccountBadge: Bool {
        guard accounts.count > 1 else { return false }
        switch scope.kind {
        case .folder, .label, .outbox: return false
        default: return true
        }
    }

    func isDraft(_ message: MailMessage) -> Bool {
        folders(message.accountID).first { $0.id == message.folderID }?.systemName == "Drafts"
    }

    func unreadCount(accountID: String, folderID: String) -> Int {
        messageStore.values.filter { $0.accountID == accountID && $0.folderID == folderID && $0.unread }.count
    }

    func folderUnread(_ accountID: String, _ folder: MailFolder) -> Int {
        // A known server snapshot wins over a partial or stale local cache.
        // With no server counter, this remains a cached estimate, not a total.
        let current = foldersByAccount[accountID]?.first(where: { $0.id == folder.id }) ?? folder
        if counterSyncedAt[accountID] != nil, let remote = current.unread {
            return remote
        }
        return unreadCount(accountID: accountID, folderID: folder.id)
    }

    func customFolders(_ accountID: String) -> [MailFolder] {
        folders(accountID).filter { $0.systemName == nil }
    }

    func systemFolder(_ accountID: String, _ name: String) -> MailFolder? {
        folders(accountID).first { $0.systemName == name }
    }

    func recipientSuggestions(_ prefix: String) -> [String] {
        let value = prefix.lowercased()
        var seen = Set<String>()
        var result: [String] = []
        for account in accounts {
            for address in sessions[account.id]?.addresses ?? [] where seen.insert(address.lowercased()).inserted { result.append(address) }
        }
        for message in messageStore.values {
            if let address = MailAddresses.extract(message.sender).first, seen.insert(address.lowercased()).inserted { result.append(address) }
        }
        if value.isEmpty { return Array(result.prefix(8)) }
        return result.filter { $0.lowercased().contains(value) }.prefix(8).map { $0 }
    }

    func updateStatus() {
        let valid = Set(accounts.map { $0.id })
        if accountErrors.keys.contains(where: { !valid.contains($0) }) {
            accountErrors = accountErrors.filter { valid.contains($0.key) }
        }
        let ready = accounts.filter { sessions[$0.id] != nil && accountErrors[$0.id] == nil }.count
        readyAccounts = ready
        totalAccounts = accounts.count
        if accounts.isEmpty { status = "添加账号后开始同步" }
        else if loading { status = "正在同步 \(accounts.count) 个账号…" }
        else if ready == 0 { status = "账号需要重新登录" }
        else { status = "\(ready)/\(accounts.count) 个账号已连接 · \(rows.count) 个会话" + (ready < accounts.count ? " · 部分账号待验证" : "") }
        updateBadge()
    }

    func updateBadge() {
        notifier.setBadge(unreadTotal, enabled: preferences.value.badgeEnabled)
    }

    // MARK: - Reading

    private func conversationUnreadTargets(for anchor: MailMessage, candidates: [MailMessage]? = nil) -> [MailMessage] {
        let excludedSystemFolders: Set<String> = ["Trash", "Spam", "Drafts"]
        let excludedIDs = Set(folders(anchor.accountID).filter { excludedSystemFolders.contains($0.systemName ?? "") }.map(\.id))
        let pool = candidates ?? Array(messageStore.values)
        var seen = Set<String>()
        var targets: [MailMessage] = []
        for item in pool {
            let canonical = messageStore[item.key] ?? item
            guard canonical.unread, !excludedIDs.contains(canonical.folderID) else { continue }
            let belongs = canonical.key == anchor.key ||
                (anchor.threadID != nil && canonical.threadID == anchor.threadID && Self.sameReadingMailbox(canonical, anchor))
            if belongs, seen.insert(canonical.key).inserted {
                targets.append(canonical)
            }
        }
        return targets
    }

    func openConversationFromList(_ row: MailMessage) {
        open(row, preferLatest: true, markConversationRead: true)
    }

    /// List/navigation opens prefer the newest member. Cards, reminders and
    /// explicit message actions keep their exact target by default.
    func open(_ row: MailMessage, preferLatest: Bool = false, markConversationRead: Bool = false) {
        guard acceptsLifetimeReply(accountID: row.accountID, lifetime: syncLifetime) else { return }
        if let model = inlineReplyModel, model.draft.source?.message.key != row.key {
            disposeInlineReply(model, save: true)
        }
        // Conversation unread is aggregate presentation state, never server state.
        let message = messageStore[row.key] ?? row
        if messageStore[message.key] == nil { messageStore[message.key] = message }
        detailTask?.cancel()
        let token = UUID(), lifetime = syncLifetime
        openingToken = token
        let removals = readingRemovalRevisions
        readingError = nil
        readingRetry = (message, preferLatest)
        activeKey = message.key
        selectedKeys = [message.key]
        if var cachedDetail = cache.detail(message).flatMap({ Self.sameReadingIdentity($0.message, message) ? $0 : nil }) {
            repliedStore.applyStatus(to: &cachedDetail.message)
            detail = cachedDetail
        } else {
            detail = nil
        }
        detailLoading = detail == nil
        rebuildThread()
        if preferences.value.markReadOnOpen {
            if markConversationRead {
                let targets = conversationUnreadTargets(for: message)
                if !targets.isEmpty {
                    perform(.read, on: targets, quiet: true)
                }
            } else if message.unread {
                perform(.read, on: [message], quiet: true)
            }
        }
        detailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func valid(_ expected: MailMessage) -> Bool {
                !Task.isCancelled && self.openingToken == token &&
                self.acceptsLifetimeReply(accountID: message.accountID, lifetime: lifetime) &&
                self.readingRemovalRevisions[message.key, default: 0] == removals[message.key, default: 0] &&
                self.readingRemovalRevisions[expected.key, default: 0] == removals[expected.key, default: 0] &&
                self.messageStore[message.key].map { Self.sameReadingIdentity($0, message) } == true &&
                self.messageStore[expected.key].map { Self.sameReadingIdentity($0, expected) } == true &&
                self.activeKey == expected.key
            }
            defer {
                if self.openingToken == token, !Task.isCancelled { self.detailLoading = false }
            }
            do {
                // Even if the representative body fails, discovering the newest
                // member can still succeed and show its complete headers/body.
                do {
                    var loaded = try await self.fetchReadingDetail(message)
                    guard valid(message) else { return }
                    guard Self.sameReadingIdentity(loaded.message, message) else { throw MailFailure.response }
                    self.repliedStore.applyStatus(to: &loaded.message)
                    self.cache.store(loaded)
                    self.threadDetails[message.key] = loaded
                    self.detail = loaded
                } catch {
                    guard valid(message) else { return }
                    self.readingError = "正文读取失败，请重试"
                }
                guard valid(message), message.threadID != nil,
                      !self.fixture || self.syncHooks?.fetchThread != nil else { return }
                let fetched = try await self.fetchReadingThread(message)
                guard valid(message) else { return }
                // The request is scoped to one thread. Missing echoed threadId
                // is accepted only here; conflicting IDs/accounts/origins fail.
                guard fetched.allSatisfy({ member in
                    Self.sameReadingMailbox(member, message) &&
                    Trust.numericID(member.id) != nil && Trust.numericID(member.folderID) != nil &&
                    (member.threadID == nil || member.threadID == message.threadID)
                }) else { throw MailFailure.response }
                var members: [String: MailMessage] = [:]
                for current in self.messageStore.values where Self.sameReadingMailbox(current, message) && current.threadID == message.threadID {
                    members[current.key] = current
                }
                for var member in fetched {
                    guard self.readingRemovalRevisions[member.key, default: 0] == removals[member.key, default: 0] else { continue }
                    if member.threadID == nil { member.threadID = message.threadID }
                    if !self.fixture {
                        member.unread = self.effectiveUnread(member)
                    }
                    // Do not revert concurrently acknowledged read/flag metadata.
                    if let current = self.messageStore[member.key] {
                        guard Self.sameReadingIdentity(current, member) else { continue }
                        member = current
                    }
                    if member.threadID == nil { member.threadID = message.threadID }
                    members[member.key] = member
                }
                members[message.key] = self.messageStore[message.key] ?? message
                let sentFolderID = self.sessions[message.accountID]?.sent?.id
                let addresses = Set(self.sessions[message.accountID]?.addresses ?? [])
                let hasSentMember = members.values.contains { m in
                    (sentFolderID != nil && m.folderID == sentFolderID) ||
                    (m.fromAddress != nil && addresses.contains(m.fromAddress!))
                }
                if hasSentMember {
                    self.repliedStore.markReplied(key: message.key, id: message.id, threadID: message.threadID)
                    for (k, var m) in members {
                        let isSent = (sentFolderID != nil && m.folderID == sentFolderID) || (m.fromAddress != nil && addresses.contains(m.fromAddress!))
                        if !isSent {
                            self.repliedStore.markReplied(key: m.key, id: m.id, threadID: m.threadID)
                            m.status2 = m.forwarded ? "3" : "1"
                            members[k] = m
                            self.messageStore[k] = m
                        }
                    }
                    for i in self.rows.indices {
                        if self.rows[i].key == message.key || (message.threadID != nil && self.rows[i].threadID == message.threadID) {
                            self.rows[i].status2 = self.rows[i].forwarded ? "3" : "1"
                        }
                    }
                    if var curDetail = self.detail {
                        self.repliedStore.applyStatus(to: &curDetail.message)
                        self.detail = curDetail
                    }
                }
                for member in members.values { self.messageStore[member.key] = member }
                self.threadRows = Self.orderedReadingMembers(Array(members.values))
                if markConversationRead, self.preferences.value.markReadOnOpen {
                    let newlyDiscoveredUnread = self.conversationUnreadTargets(for: message, candidates: Array(members.values))
                    if !newlyDiscoveredUnread.isEmpty {
                        self.perform(.read, on: newlyDiscoveredUnread, quiet: true)
                    }
                }
                guard preferLatest, let latest = self.threadRows.first, latest.key != message.key else { return }
                // Adopt within this task, never recursively open/cancel ourselves.
                self.activeKey = latest.key
                self.selectedKeys = [latest.key]
                self.detail = self.cache.detail(latest).flatMap { Self.sameReadingIdentity($0.message, latest) ? $0 : nil }
                self.detailLoading = self.detail == nil
                self.readingError = nil
                if self.preferences.value.markReadOnOpen, latest.unread {
                    self.perform(.read, on: [latest], quiet: true)
                }
                var loaded = try await self.fetchReadingDetail(latest)
                guard valid(latest) else { return }
                guard Self.sameReadingIdentity(loaded.message, latest) else { throw MailFailure.response }
                self.repliedStore.applyStatus(to: &loaded.message)
                self.cache.store(loaded)
                self.threadDetails[latest.key] = loaded
                self.detail = loaded
                self.readingError = nil
            } catch {
                guard !Task.isCancelled, self.openingToken == token,
                      self.acceptsLifetimeReply(accountID: message.accountID, lifetime: lifetime) else { return }
                self.readingError = "会话或最新正文读取失败，请重试"
            }
        }
    }

    struct MailConversationSendFence {
        fileprivate let message: MailMessage
        fileprivate let token: UUID
        fileprivate let lifetime: UInt64
    }

    func captureVisibleConversationSend(accountID: String, replyToMessageID: String?) -> MailConversationSendFence? {
        guard let replyID = replyToMessageID, let activeKey, let active = messageStore[activeKey],
              active.accountID == accountID,
              let original = messageStore.values.first(where: {
                  $0.id == replyID && Self.sameReadingMailbox($0, active)
              }), isActiveConversation(original),
              acceptsLifetimeReply(accountID: accountID, lifetime: syncLifetime) else { return nil }
        return MailConversationSendFence(message: active, token: openingToken, lifetime: syncLifetime)
    }

    func refreshVisibleConversationAfterSend(_ fence: MailConversationSendFence?) {
        guard let fence, openingToken == fence.token,
              acceptsLifetimeReply(accountID: fence.message.accountID, lifetime: fence.lifetime),
              messageStore[fence.message.key].map({ Self.sameReadingIdentity($0, fence.message) }) == true,
              isActiveConversation(fence.message) else { return }
        open(fence.message, preferLatest: true)
    }

    func retryReading() {
        guard let retry = readingRetry else { return }
        open(retry.message, preferLatest: retry.preferLatest)
    }

    private static func sameReadingMailbox(_ a: MailMessage, _ b: MailMessage) -> Bool {
        a.accountID == b.accountID && a.remoteID == b.remoteID && a.origin == b.origin
    }

    private static func sameReadingIdentity(_ a: MailMessage, _ b: MailMessage) -> Bool {
        a.key == b.key && sameReadingMailbox(a, b)
    }

    private static func orderedReadingMembers(_ members: [MailMessage]) -> [MailMessage] {
        members.sorted { $0.date == $1.date ? $0.key < $1.key : $0.date > $1.date }
    }

    private func fetchReadingThread(_ message: MailMessage) async throws -> [MailMessage] {
        if let fetch = syncHooks?.fetchThread { return try await fetch(message) }
        guard let account = accounts.first(where: { $0.id == message.accountID }) else { throw MailFailure.auth }
        if account.isIMAPSMTP { return [message] }
        // A thread request does not require a catalog revision fence: mark-read
        // acknowledgements do not change its mailbox identity or membership.
        guard let context = sessions[account.id], context.accountID == message.accountID,
              context.remoteID == message.remoteID, context.origin == message.origin else { throw MailFailure.response }
        if let credential = ZohoOAuthCredential.find(email: context.email) {
            return try await api.oauthThread(message, context: context, credential: credential)
        }
        let web = session(account)
        try await web.ready()
        var result: [MailMessage] = [], start = 1
        // Read every page before claiming a latest member, independent of server
        // sort direction. Bounded malformed/repeating pagination is visible error.
        for _ in 0..<20 {
            try Task.checkCancellation()
            let page = try await api.thread(message, context: context, store: web.store, browser: web.webView, start: start)
            result.append(contentsOf: page.messages)
            if !page.more { return result }
            guard page.next > start else { throw MailFailure.response }
            start = page.next
        }
        throw MailFailure.response
    }

    static func imapSourceFolder(for message: MailMessage, in context: MailboxSession) throws -> MailFolder {
        // A UID identifies a message only within its original mailbox. Never
        // substitute INBOX or another folder just because the source disappeared.
        guard context.accountID == message.accountID, context.remoteID == message.remoteID,
              context.origin == message.origin,
              let folder = context.folders.first(where: { $0.id == message.folderID }),
              !folder.type.isEmpty else { throw MailFailure.folder }
        return folder
    }

    func fetchReadingDetail(_ message: MailMessage) async throws -> MailDetail {
        if let fetch = syncHooks?.fetchDetail { return try await fetch(message) }
        if fixture { return fixtureDetail(message) }
        guard let account = accounts.first(where: { $0.id == message.accountID }) else { throw MailFailure.auth }
        if account.isIMAPSMTP {
            let (config, password) = try imapCredentials(for: account)
            let context = try await mailbox(account)
            let folder = try Self.imapSourceFolder(for: message, in: context)
            let result = try await IMAPClient.fetchDetail(message: message, folder: folder, config: config, password: password)
            for (attID, data) in result.binaries {
                let key = "attachment|\(message.key)|\(message.origin)|\(attID)"
                imageBytes.insert(data, for: key)
            }
            return result.detail
        }
        if let email = sessions[account.id]?.email,
           let credential = ZohoOAuthCredential.find(email: email) {
            let detail = try await api.oauthDetail(message, credential: credential)
            await inspectDeliveryReport(message)
            return detail
        }
        let web = session(account)
        try await web.ready()
        let detail = try await api.detail(message, store: web.store, browser: web.webView)
        await inspectDeliveryReport(message)
        return detail
    }

    func loadDetail(_ message: MailMessage) async -> MailDetail? {
        let lifetime = syncLifetime
        guard acceptsLifetimeReply(accountID: message.accountID, lifetime: lifetime) else { return nil }
        if var existing = threadDetails[message.key] ?? cache.detail(message),
           existing.sourceIP != nil,
           existing.imageSourceRecovery != nil || !MailOriginalHTML.needsRecovery(existing.html) {
            repliedStore.applyStatus(to: &existing.message)
            threadDetails[message.key] = existing
            return existing
        }
        do {
            var loaded = try await fetchReadingDetail(message)
            try Task.checkCancellation()
            guard acceptsLifetimeReply(accountID: message.accountID, lifetime: lifetime),
                  loaded.message.key == message.key, loaded.message.origin == message.origin else { return nil }
            repliedStore.applyStatus(to: &loaded.message)
            cache.store(loaded)
            threadDetails[message.key] = loaded
            return loaded
        } catch {
            // An old offline body is still readable when source-header enrichment fails.
            if acceptsLifetimeReply(accountID: message.accountID, lifetime: lifetime),
               var cached = cache.detail(message), Self.sameReadingIdentity(cached.message, message) {
                repliedStore.applyStatus(to: &cached.message)
                return cached
            }
            return nil
        }
    }

    func openMessageFromNotification(_ key: String) -> Bool {
        guard let message = messageStore[key] else { return false }
        if scope.kind != .all && scope.kind != .unread {
            showAllInbox()
        }
        open(message, preferLatest: true)
        return true
    }

    func closeReader() {
        if let model = inlineReplyModel {
            disposeInlineReply(model, save: true)
        }
        openingToken = UUID()
        readingError = nil; readingRetry = nil; detailLoading = false
        activeKey = nil; detail = nil; threadRows = []; detailTask?.cancel(); detailTask = nil
    }

    func isActiveConversation(_ row: MailMessage) -> Bool {
        guard let activeKey, let active = messageStore[activeKey] else { return false }
        return active.key == row.key || (Self.sameReadingMailbox(active, row) &&
            active.threadID != nil && active.threadID == row.threadID)
    }

    func activeConversationIndex() -> Int? { rows.firstIndex(where: isActiveConversation) }

    func attachmentData(_ file: MailAttachment, message: MailMessage) async throws -> Data {
        guard let account = accounts.first(where: { $0.id == message.accountID }) else { throw MailFailure.auth }
        if fixture, let hook = inlineImageDataHook { return try await hook(file, message) }
        if fixture, let data = "Mail Lite fixture attachment".data(using: .utf8) { return data }
        let key = "attachment|\(message.key)|\(message.origin)|\(file.id)"
        return try await imageBytes.data(for: key) { [weak self] in
            guard let self else { throw MailFailure.auth }
            if account.isIMAPSMTP {
                let (config, password) = try self.imapCredentials(for: account)
                let context = try await self.mailbox(account)
                let folder = try Self.imapSourceFolder(for: message, in: context)
                let result = try await IMAPClient.fetchDetail(message: message, folder: folder, config: config, password: password)
                for (attID, data) in result.binaries {
                    self.imageBytes.insert(data, for: "attachment|\(message.key)|\(message.origin)|\(attID)")
                }
                guard let data = result.binaries[file.id] else { throw MailFailure.response }
                return data
            }
            let context = try await self.mailbox(account)
            if let credential = ZohoOAuthCredential.find(email: context.email),
               credential.accountID == message.remoteID,
               message.origin.host?.lowercased() == "mail.\(credential.region.lowercased())" {
                do {
                    return try await self.api.oauthAttachment(file, message: message, credential: credential)
                } catch {
                    if let existing = self.accountSessions[account.id],
                       !existing.webView.isLoading, let url = existing.webView.url, Trust.mail(url) {
                        return try await self.api.attachment(file, message: message, store: existing.store, browser: existing.webView)
                    }
                    throw error
                }
            }
            let session = self.session(account)
            try await session.ready()
            return try await self.api.attachment(file, message: message, store: session.store, browser: session.webView)
        }
    }

    /// Session-only provider image bytes. Fixture mode serves the hook so tests
    /// never touch a network; production re-validates trust and raster format.
    func sessionImageData(_ raw: String, message: MailMessage) async throws -> Data {
        guard MailInlineImageReference.sessionImageURL(raw, origin: message.origin) != nil,
              let account = accounts.first(where: { $0.id == message.accountID }) else { throw MailFailure.auth }
        if fixture, let hook = sessionImageDataHook {
            let data = try await hook(raw)
            guard MailRasterImage.mimeType(for: data) != nil else { throw MailFailure.response }
            return data
        }
        guard let url = MailInlineImageReference.sessionImageURL(raw, origin: message.origin) else { throw MailFailure.auth }
        let key = "session|\(message.accountID)|\(message.origin)|\(url.absoluteString)"
        return try await imageBytes.data(for: key) { [weak self] in
            guard let self else { throw MailFailure.auth }
            _ = try await self.mailbox(account)
            let session = self.session(account)
            let data = try await self.api.sessionImage(url, origin: message.origin, store: session.store)
            guard MailRasterImage.mimeType(for: data) != nil else { throw MailFailure.response }
            return data
        }
    }

    // MARK: - Actions

    func perform(_ action: MailAction, on targets: [MailMessage], quiet: Bool = false) {
        if fixture, syncHooks == nil { applyLocal(action, targets); return }
        // Establish FIFO synchronously, rather than racing two newly spawned
        // Tasks to reach the enqueue point.
        _ = enqueueMutation(action, targets: targets, quiet: quiet)
    }

    /// UI and tests enter the exact same account FIFO and ack-only pipeline.
    func performAndWait(_ action: MailAction, on targets: [MailMessage], quiet: Bool = false) async {
        if fixture, syncHooks == nil { applyLocal(action, targets); return }
        let tasks = enqueueMutation(action, targets: targets, quiet: quiet)
        for task in tasks { await task.value }
    }

    private func adjustCachedFolderUnread(accountID: String, folderDeltas: [String: Int]) {
        guard !fixture, !folderDeltas.isEmpty, var session = sessions[accountID] else { return }
        var changed = false
        for idx in session.folders.indices {
            let folderID = session.folders[idx].id
            guard let delta = folderDeltas[folderID], delta != 0,
                  let current = session.folders[idx].unread else { continue }
            let updated = max(0, current + delta)
            if updated != current {
                session.folders[idx].unread = updated
                changed = true
            }
        }
        guard changed else { return }
        sessions[accountID] = session
        foldersByAccount[accountID] = session.folders
        cache.store(session)
        foldersVersion += 1
    }

    private func enqueueMutation(_ action: MailAction, targets: [MailMessage], quiet: Bool) -> [Task<Void, Never>] {
        guard !stopped else { return [] }
        let localOnly: Bool
        switch action { case .label, .snooze, .pin: localOnly = true; default: localOnly = false }
        if !fixture, !localOnly, targets.contains(where: { message in
            guard accounts.contains(where: { $0.id == message.accountID && $0.isIMAPSMTP }) else { return false }
            let known = imapGenerations[message.accountID]?[message.folderID]?.validity ??
                sessions[message.accountID]?.folders.first(where: { $0.id == message.folderID })?.imapUIDValidity
            return message.imapUIDValidity == nil || (known != nil && known != message.imapUIDValidity)
        }) {
            if !quiet { status = IMAPClientError.staleMailbox.safeMutationMessage ?? "请刷新邮件后重试" }
            return []
        }
        let groups = Dictionary(grouping: targets.filter { Trust.numericID($0.id) != nil }, by: { $0.accountID })
        let lifetime = syncLifetime
        let isReadToggle = !fixture && (action == .read || action == .unread)
        return groups.compactMap { accountID, rawMessages in
            guard let account = accounts.first(where: { $0.id == accountID }), !invalidatedAccounts.contains(accountID) else { return nil }
            var seenKeys = Set<String>()
            let messages = rawMessages.filter { seenKeys.insert($0.key).inserted }
            var previousUnread: [String: Bool] = [:]
            var folderDeltas: [String: Int] = [:]
            var mutationToken: UUID?
            if isReadToggle {
                let targetUnread = (action == .unread)
                let token = UUID()
                mutationToken = token
                for msg in messages {
                    let prev = messageStore[msg.key]?.unread ?? msg.unread
                    previousUnread[msg.key] = prev
                    pendingReadMutations[msg.key] = (unread: targetUnread, token: token)
                    if prev != targetUnread {
                        folderDeltas[msg.folderID, default: 0] += targetUnread ? 1 : -1
                    }
                }
                applyLocal(action, messages)
                adjustCachedFolderUnread(accountID: accountID, folderDeltas: folderDeltas)
                rebuildRows()
            }
            let capturedPrevious = previousUnread
            let capturedDeltas = folderDeltas
            let capturedToken = mutationToken
            return mutationQueue.enqueue(accountID: accountID) { [weak self] in
                await self?.executeMutation(
                    action,
                    messages: messages,
                    account: account,
                    lifetime: lifetime,
                    quiet: quiet,
                    readToken: capturedToken,
                    previousUnread: capturedPrevious,
                    optimisticDeltas: capturedDeltas
                )
            }
        }
    }

    private func executeMutation(
        _ action: MailAction,
        messages: [MailMessage],
        account: MailAccount,
        lifetime: UInt64,
        quiet: Bool,
        readToken: UUID? = nil,
        previousUnread: [String: Bool] = [:],
        optimisticDeltas: [String: Int] = [:]
    ) async {
        let accountID = account.id
        func active() -> Bool {
            acceptsReply(accountID: accountID, lifetime: lifetime, revision: mutationRevisions[accountID, default: 0])
        }
        guard active(), !Task.isCancelled else { return }

        @MainActor func runRemoteAction() async throws {
            if fixture {
                guard let actionHook = syncHooks?.performAction else { throw MailFailure.rejected }
                try await actionHook(action, messages)
            } else if account.isIMAPSMTP {
                let (config, password) = try imapCredentials(for: account)
                let context = try await mailbox(account)
                guard active(), !Task.isCancelled else { throw CancellationError() }
                try await IMAPClient.perform(action: action, messages: messages, context: context, config: config, password: password)
            } else {
                let context = try await mailbox(account)
                let session = self.session(account)
                if ZohoOAuthCredential.find(email: context.email) == nil {
                    try await session.ready()
                }
                guard active(), !Task.isCancelled else { throw CancellationError() }
                try await api.perform(action, messages: messages, context: context,
                                      store: session.store, browser: session.webView)
            }
        }

        do {
            do {
                try await runRemoteAction()
            } catch {
                // Retry transient failures once for read/unread toggles so concurrent IMAP
                // logins or brief session wakeups never leave an opened message stuck unread.
                if let readToken, !fixture, active(), !Task.isCancelled,
                   messages.contains(where: { pendingReadMutations[$0.key]?.token == readToken }) {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard active(), !Task.isCancelled else { return }
                    try await runRemoteAction()
                } else {
                    throw error
                }
            }
            guard active() else { return }
            if let readToken {
                let targetUnread = (action == .unread)
                let expiry = Date().addingTimeInterval(10)
                for msg in messages where pendingReadMutations[msg.key]?.token == readToken {
                    pendingReadMutations.removeValue(forKey: msg.key)
                    recentReadAcknowledgements[msg.key] = (unread: targetUnread, expiresAt: expiry)
                }
            }
            acknowledgedMutation(accountID: accountID)
            if readToken == nil {
                applyLocal(action, messages)
            } else {
                let stillOwned = messages.filter {
                    pendingReadMutations[$0.key] == nil
                }
                if !stillOwned.isEmpty { applyLocal(action, stillOwned) }
            }
            if !quiet { status = actionLabel(action) }
        } catch {
            guard active() else { return }
            if let readToken {
                var rollbackDeltas: [String: Int] = [:]
                var reverted: [MailMessage] = []
                for msg in messages where pendingReadMutations[msg.key]?.token == readToken {
                    pendingReadMutations.removeValue(forKey: msg.key)
                    if let prev = previousUnread[msg.key], var current = messageStore[msg.key], current.unread != prev {
                        current.unread = prev
                        messageStore[msg.key] = current
                        reverted.append(current)
                        rollbackDeltas[msg.folderID, default: 0] += prev ? 1 : -1
                    }
                }
                if !reverted.isEmpty {
                    cache.store(reverted, account: accountID, replace: false)
                }
                if !rollbackDeltas.isEmpty {
                    adjustCachedFolderUnread(accountID: accountID, folderDeltas: rollbackDeltas)
                } else if !optimisticDeltas.isEmpty {
                    adjustCachedFolderUnread(accountID: accountID, folderDeltas: optimisticDeltas.mapValues { -$0 })
                }
            }
            let message = (error as? IMAPClientError)?.safeMutationMessage ?? (error as? MailFailure)?.label ?? "请稍后重试"
            status = "\(actionLabel(action))失败：\(message)"
        }
        guard active() else { return }
        rebuildRows()
    }

    private func actionLabel(_ action: MailAction) -> String {
        switch action {
        case .read: return "已标记为已读"
        case .unread: return "已标记为未读"
        case .archive: return "已归档"
        case .unarchive: return "已取消归档"
        case .trash: return "已移到回收站"
        case .move: return "已移动"
        case .flag: return "已更新标记"
        case .spam: return "已标记为垃圾邮件"
        case .notSpam: return "已标记为非垃圾邮件"
        case .pin(let value): return value ? "已置顶" : "已取消置顶"
        case .snooze(let date): return date == nil ? "已取消延迟" : "已延迟"
        case .label(_, let add): return add ? "已添加标签" : "已移除标签"
        }
    }

    private func applyLocal(_ action: MailAction, _ messages: [MailMessage]) {
        for message in messages {
            if action == .archive || action == .unarchive,
               accounts.first(where: { $0.id == message.accountID })?.isIMAPSMTP == true {
                // IMAP archive/unarchive is a real move, not a folder-local
                // archive flag. The destination will issue its own UID.
                readingRemovalRevisions[message.key, default: 0] &+= 1
                messageStore.removeValue(forKey: message.key)
                if !fixture { cache.removeMessage(message.key) }
                continue
            }
            switch action {
            case .trash, .move, .spam, .notSpam:
                readingRemovalRevisions[message.key, default: 0] &+= 1
            default: break
            }
            guard var current = messageStore[message.key] else { continue }
            switch action {
            case .read: current.unread = false
            case .unread: current.unread = true
            case .archive: current.archived = true
            case .unarchive: current.archived = false
            case .flag(let flag): current.flag = flag
            case .pin(let value): current.pinned = value
            case .snooze(let date): current.snoozedUntil = date
            case .label(let id, let add):
                var labels = current.labels ?? []
                if add, !labels.contains(id) { labels.append(id) }
                if !add { labels.removeAll { $0 == id } }
                current.labels = labels
            case .trash, .move, .spam, .notSpam:
                messageStore.removeValue(forKey: message.key)
                if !fixture { cache.removeMessage(message.key) }
                continue
            }
            messageStore[current.key] = current
            if !fixture { cache.store([current], account: current.accountID, replace: false) }
        }
        if let activeKey, messageStore[activeKey] == nil { closeReader() }
    }

    func moveTargets(_ targets: [MailMessage], to folder: MailFolder, accountID: String) {
        perform(.move(folder.id), on: targets)
    }

    func toggleFlag(_ message: MailMessage) {
        perform(.flag(message.hasFlag ? "flag_not_set" : "important"), on: [message])
    }

    func togglePin(_ message: MailMessage) {
        perform(.pin(!(message.pinned == true)), on: [message])
    }

    func snooze(_ message: MailMessage, until date: Date) {
        perform(.snooze(date), on: [message])
    }

    func unsnooze(_ message: MailMessage) {
        perform(.snooze(nil), on: [message])
    }

    func toggleLabel(_ message: MailMessage, label: MailLabel) {
        let active = (message.labels ?? []).contains(label.id)
        perform(.label(label.id, !active), on: [message])
    }

    func emptyTrash(_ account: MailAccount) {
        guard let folder = foldersByAccount[account.id]?.first(where: { $0.systemName == "Trash" }) else { return }
        emptyFolder(account, folder)
    }

    func emptyFolder(_ account: MailAccount, _ folder: MailFolder) {
        guard !fixture, !stopped else { return }
        let lifetime = syncLifetime
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if account.isIMAPSMTP {
                    let (config, password) = try self.imapCredentials(for: account)
                    let context = try await IMAPClient.discover(account: account, config: config, password: password)
                    guard let role = folder.systemName, ["Trash", "Spam"].contains(role),
                          let current = context.folders.first(where: { $0.id == folder.id && $0.type == folder.type && $0.systemName == role }),
                          current.imapRoleVerified == true else { throw IMAPClientError.unsafePurgeFolder }
                    try await IMAPClient.emptyFolder(mailbox: current.type, config: config, password: password)
                } else {
                    let context = try await self.mailbox(account)
                    if let credential = ZohoOAuthCredential.find(email: context.email) {
                        try await self.api.oauthEmptyFolder(id: folder.id, context: context, credential: credential)
                    } else {
                        let session = self.session(account)
                        try await session.ready()
                        try await self.api.emptyFolder(id: folder.id, context: context, store: session.store, browser: session.webView)
                    }
                }
                guard self.acceptsReply(accountID: account.id, lifetime: lifetime,
                                        revision: self.mutationRevisions[account.id, default: 0]) else { return }
                self.acknowledgedMutation(accountID: account.id)
                for (key, message) in self.messageStore where message.accountID == account.id && message.folderID == folder.id {
                    self.readingRemovalRevisions[key, default: 0] &+= 1
                    self.messageStore.removeValue(forKey: key)
                    self.cache.removeMessage(key)
                }
                self.rebuildRows()
                self.status = "已清空\(folder.title)"
            } catch {
                self.status = "清空失败：\((error as? IMAPClientError)?.safeMutationMessage ?? (error as? MailFailure)?.label ?? "请稍后重试")"
            }
        }
    }

    func blockSender(_ address: String, accountID: String) {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        performBlock(address, account: account, block: true)
    }

    func unblockSender(_ address: String, accountID: String) {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        performBlock(address, account: account, block: false)
    }

    private func performBlock(_ address: String, account: MailAccount, block: Bool) {
        guard !fixture else { status = "测试模式"; return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let context = try await self.mailbox(account)
                let session = self.session(account)
                try await session.ready()
                if block {
                    try await self.api.blockSender(address, context: context, store: session.store, browser: session.webView)
                } else {
                    try await self.api.unblockSender(address, context: context, store: session.store, browser: session.webView)
                }
                self.status = block ? "已阻止 \(address)" : "已取消阻止 \(address)"
            } catch {
                self.status = "阻止设置未确认：\((error as? MailFailure)?.label ?? "服务器未接受此请求")"
            }
        }
    }

    func setVacation(_ account: MailAccount, enabled: Bool, message: String) {
        guard !fixture else { status = "测试模式"; return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let context = try await self.mailbox(account)
                let session = self.session(account)
                try await session.ready()
                try await self.api.setVacation(enabled: enabled, message: message, context: context,
                                               store: session.store, browser: session.webView)
                self.preferences.value.vacationEnabled[account.id] = enabled
                self.preferences.value.vacationMessage[account.id] = message
                self.preferences.save()
                self.status = enabled ? "假期自动回复已开启" : "假期自动回复已关闭"
            } catch {
                self.status = "假期回复设置未确认：\((error as? MailFailure)?.label ?? "服务器未接受此请求")"
            }
        }
    }

    func clearBodyCache() {
        cache.clearDetails()
        status = "已清除本机正文缓存"
        detail = nil
    }

    func reportPhishing(_ message: MailMessage) {
        perform(.spam, on: [message])
        status = "已移入垃圾邮件；如需向 Zoho 报告，请在网页邮箱中使用“报告网络钓鱼”"
    }

    func unsubscribe(_ detail: MailDetail) {
        let account = accounts.first(where: { $0.id == detail.message.accountID })
        guard let account else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let context = try await self.mailbox(account)
                let headers: [String: String]
                if let credential = ZohoOAuthCredential.find(email: context.email),
                   credential.accountID == detail.message.remoteID {
                    headers = try await self.api.oauthHeaders(detail.message, credential: credential)
                } else {
                    let session = self.session(account)
                    try await session.ready()
                    headers = try await self.api.headers(detail.message, store: session.store, browser: session.webView)
                }
                guard let raw = headers["list-unsubscribe"] ?? headers["List-Unsubscribe"] else {
                    self.status = "这封邮件没有提供退订方式"
                    return
                }
                let targets = raw.components(separatedBy: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " <>")) }
                if let http = targets.first(where: { $0.lowercased().hasPrefix("http") }), let url = URL(string: http), Trust.outside(url) {
                    let alert = NSAlert()
                    alert.messageText = "确认向外部地址发送退订请求？"
                    alert.informativeText = "将向 \(url.host ?? url.absoluteString) 发送退订请求，请确认该发件人可信后再继续。"
                    alert.addButton(withTitle: "取消")
                    alert.addButton(withTitle: "确认退订")
                    guard alert.runModal() == .alertSecondButtonReturn else {
                        self.status = "已取消退订"
                        return
                    }
                    var request = URLRequest(url: url)
                    request.httpShouldHandleCookies = false
                    if (headers["list-unsubscribe-post"] ?? "").lowercased().contains("one-click") {
                        request.httpMethod = "POST"
                        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                        request.httpBody = "List-Unsubscribe=One-Click".data(using: .utf8)
                    }
                    let config = URLSessionConfiguration.ephemeral
                    config.httpShouldSetCookies = false
                    config.httpCookieStorage = nil
                    config.urlCache = nil
                    config.timeoutIntervalForRequest = 15
                    let unsubSession = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
                    defer { unsubSession.finishTasksAndInvalidate() }
                    _ = try? await unsubSession.data(for: request)
                    self.status = "已发送退订请求"
                } else if let mailto = targets.first(where: { $0.lowercased().hasPrefix("mailto:") }),
                          let address = MailAddresses.extract(mailto).first {
                    self.composeNew(accountID: account.id, to: address, subject: "unsubscribe", body: "")
                    self.status = "已打开退订邮件"
                } else {
                    self.status = "退订链接格式不受支持"
                }
            } catch { self.status = "退订失败：\((error as? MailFailure)?.label ?? "请稍后重试")" }
        }
    }

    func toggleOffline(_ message: MailMessage) {
        if preferences.value.offlineSaved.contains(message.key) {
            guard cache.setPinned(message.key, false) else { status = "离线保存状态写入失败"; return }
            preferences.value.offlineSaved.removeAll { $0 == message.key }
            preferences.save(); status = "已取消离线保存"
            if scope.kind == .offline { rebuildRows() }
            return
        }
        guard offlineSavePending.insert(message.key).inserted else { return }
        // Pin before download so cache trimming cannot race the saved body.
        guard cache.setPinned(message.key, true) else { offlineSavePending.remove(message.key); status = "离线保存失败"; return }
        func complete(_ detail: MailDetail?) {
            offlineSavePending.remove(message.key)
            guard let detail, detail.message.key == message.key, accounts.contains(where: { $0.id == message.accountID }) else {
                _ = cache.setPinned(message.key, false); status = "正文下载失败，未标记为离线保存"; return
            }
            cache.store(detail)
            guard cache.detail(message) != nil else { _ = cache.setPinned(message.key, false); status = "正文保存失败"; return }
            if !preferences.value.offlineSaved.contains(message.key) { preferences.value.offlineSaved.append(message.key) }
            preferences.save(); status = "正文已离线保存"
            if scope.kind == .offline { rebuildRows() }
        }
        if let saved = cache.detail(message) { complete(saved) }
        else {
            status = "正在下载离线正文…"
            Task { @MainActor in complete(await self.loadDetail(message)) }
        }
    }

    func isOfflineSaved(_ message: MailMessage) -> Bool {
        preferences.value.offlineSaved.contains(message.key)
    }

    // MARK: - Search

    func search(_ raw: String) {
        let query = raw.trimmed
        guard !query.isEmpty else { clearSearch(); return }
        var history = preferences.value.searchHistory.filter { $0 != query }
        history.insert(query, at: 0)
        preferences.value.searchHistory = Array(history.prefix(12))
        preferences.save()
        searchText = query
        searchResults = []
        select(Scope(kind: .search, query: query))
    }

    func clearSearch() {
        searchText = ""
        searchResults = []
        showAllInbox()
    }

    func saveSearch(name: String, query: String) {
        preferences.value.savedSearches.append(SavedSearch(name: name, query: query))
        preferences.save()
    }

    func deleteSavedSearch(_ value: SavedSearch) {
        preferences.value.savedSearches.removeAll { $0.id == value.id }
        preferences.save()
    }

    // MARK: - Accounts

    func addAccount(name: String, region: Region) {
        #if ATLAS_PREVIEW
        status = "Atlas Desk 测试版只使用本地测试邮箱。"
        return
        #endif
        let account = MailAccount(id: UUID().uuidString.lowercased(),
                                  name: name.nonEmpty ?? "账号 \(accounts.count + 1)", region: region.id)
        accounts.append(account)
        preferences.value.accounts.append(account)
        preferences.save()
        totalAccounts = accounts.count
        Task { @MainActor in
            let session = self.session(account)
            let ok = await session.authenticate(presenting: nil)
            if ok {
                self.accountErrors[account.id] = nil
                self.status = "已添加 \(account.name)"
                self.refresh()
                await self.loadLabels(account)
            } else {
                self.accountErrors[account.id] = "登录未完成"
            }
        }
    }

    func addIMAPSMTPAccount(name: String, config: IMAPSMTPConfig, password: String) {
        #if ATLAS_PREVIEW
        status = "Atlas Desk 测试版只使用本地测试邮箱。"
        return
        #endif
        let id = UUID().uuidString.lowercased()
        let cleanName = Trust.text(name, limit: 80).nonEmpty ?? config.email
        let account = MailAccount(id: id, name: cleanName, region: "imap", kind: .imapSmtp, imapSmtp: config)
        guard MailAccountKeychain.savePassword(password, for: id) else {
            status = "未添加账号：无法写入本地凭据库，请检查文件权限或从备份恢复后重试"
            return
        }
        accounts.append(account)
        preferences.value.accounts.append(account)
        preferences.save()
        expandedAccounts.insert(id)
        totalAccounts = accounts.count
        accountErrors[id] = nil
        status = "正在连接 \(cleanName)…"
        refresh()
    }

    func updateIMAPSMTPAccount(_ account: MailAccount, name: String, config: IMAPSMTPConfig, password: String) {
        #if ATLAS_PREVIEW
        status = "Atlas Desk 测试版只使用本地测试邮箱。"
        return
        #endif
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        guard let oldConfig = accounts[index].imapSmtp, oldConfig.sameIncomingMailbox(as: config) else {
            status = "登录邮箱或收件服务器已变更，请添加为新账号。旧邮件、草稿和待发送邮件不会迁移。"
            return
        }
        guard MailAccountKeychain.savePassword(password, for: account.id) else {
            status = "未更新账号：无法写入本地凭据库，请检查文件权限或从备份恢复后重试"
            return
        }
        let cleanName = Trust.text(name, limit: 80).nonEmpty ?? config.email
        accounts[index].name = cleanName
        accounts[index].kind = .imapSmtp
        accounts[index].imapSmtp = config
        if let prefIndex = preferences.value.accounts.firstIndex(where: { $0.id == account.id }) {
            preferences.value.accounts[prefIndex] = accounts[index]
            preferences.save()
        }
        sessions[account.id] = nil
        accountErrors[account.id] = nil
        sendAuthRequiredAccounts.remove(account.id)
        sendAuthVerifiedAccounts.remove(account.id)
        status = "已更新 \(cleanName) 配置，正在重新同步…"
        refresh()
    }

    func addZohoOAuthAccount(initialRegion: Region = Region.all[0]) {
        #if ATLAS_PREVIEW
        status = "Atlas Desk 测试版只使用本地测试邮箱。"
        return
        #endif
        status = "正在打开 Zoho OAuth 登录窗口…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await ZohoOAuthLogin.authenticate(initialRegionDomain: initialRegion.domain)
                guard !self.stopped, !self.preferences.readError else { return }
                let credential = try ZohoOAuthStore.shared.save(result.credential)
                let email = credential.email
                let regionID = result.credential.regionID
                let account: MailAccount
                if let existingIndex = self.accounts.firstIndex(where: {
                    guard let target = self.verifiedOAuthMailbox($0) else { return false }
                    return target.email.caseInsensitiveCompare(email) == .orderedSame &&
                        target.remoteID == credential.accountID && target.region == credential.region
                }) {
                    self.accounts[existingIndex].region = regionID
                    self.accounts[existingIndex].oauthMailboxEmail = credential.email
                    self.accounts[existingIndex].oauthMailboxID = credential.accountID
                    if let prefIndex = self.preferences.value.accounts.firstIndex(where: { $0.id == self.accounts[existingIndex].id }) {
                        self.preferences.value.accounts[prefIndex] = self.accounts[existingIndex]
                        self.preferences.save()
                    }
                    account = self.accounts[existingIndex]
                } else {
                    let created = MailAccount(id: UUID().uuidString.lowercased(), name: email, region: regionID,
                                              oauthMailboxEmail: credential.email, oauthMailboxID: credential.accountID)
                    self.accounts.append(created)
                    self.preferences.value.accounts.append(created)
                    self.preferences.save()
                    self.expandedAccounts.insert(created.id)
                    self.totalAccounts = self.accounts.count
                    account = created
                }
                self.accountErrors[account.id] = nil
                self.sendAuthVerifiedAccounts.insert(account.id)
                self.sendAuthRequiredAccounts.remove(account.id)
                self.status = "已通过 OAuth 连接 \(email)"
                await ZohoOAuthManager.shared.primeToken(result.accessToken, for: credential.email, expiresIn: result.expiresIn)
                self.refresh()
                await self.loadLabels(account)
            } catch let error as ZohoOAuthLoginError {
                self.status = error.localizedDescription
            } catch {
                self.status = "Zoho OAuth 登录失败：\((error as? MailFailure)?.label ?? error.localizedDescription)"
            }
        }
    }

    func reauthorizeZohoOAuth(_ account: MailAccount, retryOutboxID: String? = nil) {
        guard !preferences.readError, verifiedOAuthMailbox(account) != nil,
              let prior = oauthCredential(for: account) else {
            status = "无法确认原 Zoho 邮箱，未发起重新授权。"
            return
        }
        status = "正在打开 Zoho OAuth 窗口重新授权 \(account.name)…"
        let lifetime = contextActionLifetime()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await ZohoOAuthLogin.authenticate(initialRegionDomain: prior.region)
                guard self.acceptsLifetimeReply(accountID: account.id, lifetime: lifetime),
                      self.oauthCredential(for: account) == prior else { return }
                guard prior.isSameMailbox(as: result.credential) else {
                    self.status = "登录的不是原 Zoho 邮箱，未保存授权，也未重试待发邮件。"
                    return
                }
                let credential = try ZohoOAuthStore.shared.save(result.credential)
                await ZohoOAuthManager.shared.primeToken(result.accessToken, for: credential.email, expiresIn: result.expiresIn)
                guard self.acceptsLifetimeReply(accountID: account.id, lifetime: lifetime) else { return }
                self.primarySenderSync.invalidate(accountID: account.id)
                self.accountErrors[account.id] = nil
                self.sendAuthVerifiedAccounts.insert(account.id)
                self.sendAuthRequiredAccounts.remove(account.id)
                self.status = "已完成 \(credential.email) 的 OAuth 重新授权"
                if let retryOutboxID {
                    self.retryOutbox(retryOutboxID)
                } else {
                    self.refresh()
                    await self.loadLabels(account)
                }
            } catch let error as ZohoOAuthLoginError {
                self.status = error.localizedDescription
            } catch {
                self.status = "重新授权未完成：\((error as? MailFailure)?.label ?? error.localizedDescription)"
            }
        }
    }

    func relogin(_ account: MailAccount) {
        if isZohoOAuth(account) {
            reauthorizeZohoOAuth(account)
            return
        }
        primarySenderSync.invalidate(accountID: account.id)
        accountErrors[account.id] = nil
        Task { @MainActor in
            let ok = await self.session(account).authenticate(presenting: nil)
            if ok {
                self.sendAuthVerifiedAccounts.insert(account.id)
                self.sendAuthRequiredAccounts.remove(account.id)
                self.refresh()
                await self.loadLabels(account)
            }
        }
    }

    func reloginAndRetryOutbox(_ id: String) {
        guard let item = outboxStore.all().first(where: { $0.id == id && $0.state == "failed" }),
              let account = accounts.first(where: { $0.id == item.accountID }) else { return }
        if isZohoOAuth(account) {
            reauthorizeZohoOAuth(account, retryOutboxID: id)
            return
        }
        primarySenderSync.invalidate(accountID: account.id)
        accountErrors[account.id] = nil
        Task { @MainActor in
            let ok = await self.session(account).authenticate(presenting: NSApp.keyWindow)
            if ok {
                self.sendAuthVerifiedAccounts.insert(account.id)
                self.sendAuthRequiredAccounts.remove(account.id)
                self.retryOutbox(id)
            } else {
                self.status = "登录未完成，邮件仍保留在发件箱"
            }
        }
    }

    func renameAccount(_ account: MailAccount, to name: String) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        let clean = Trust.text(name, limit: 80)
        accounts[index].name = clean.isEmpty ? account.name : clean
        if let prefIndex = preferences.value.accounts.firstIndex(where: { $0.id == account.id }) {
            preferences.value.accounts[prefIndex].name = accounts[index].name
            preferences.save()
        }
    }

    // Refuse removal while there is unsent work the user can still recover.
    func accountRemovalBlocker(_ account: MailAccount) -> String? {
        if preferences.readError { return "无法读取本机设置。请恢复后再移除账号。" }
        if composeControllers.contains(where: { $0.draft.accountID == account.id }) ||
            inlineReplyModel?.draft.accountID == account.id {
            return "请先关闭或保存此账号的写信窗口。"
        }
        if let error = outboxStore.persistenceError { return "无法确认此账号是否有待发邮件：\(error)" }
        if outboxStore.all().contains(where: { $0.accountID == account.id && !["sent", "cancelled"].contains($0.state) }) {
            return "此账号还有待发或结果未确认的邮件。请先到发件箱处理，避免丢失。"
        }
        if !draftStore.all(accounts: [account.id]).isEmpty {
            return "此账号仍有本机草稿。请先复制需要的内容并处理草稿，再移除账号。"
        }
        return nil
    }

    func removeAccount(_ account: MailAccount) {
        #if ATLAS_PREVIEW
        status = "Atlas Desk 测试版只使用本地测试邮箱。"
        return
        #endif
        if let message = accountRemovalBlocker(account) { status = message; return }
        guard !invalidatedAccounts.contains(account.id) else { return }
        invalidateAccount(account.id)
        Task { @MainActor in await self.removeAccountAndWait(account) }
    }

    private func invalidateAccount(_ accountID: String) {
        if invalidatedAccounts.insert(accountID).inserted {
            primarySenderSync.invalidate(accountID: accountID)
            mutationRevisions[accountID, default: 0] &+= 1
            mutationQueue.invalidate(accountID: accountID)
            signatureAccountEpoch[accountID, default: 0] &+= 1
            imageBytes.removeAll()
            atlasInboxHeads.removeValue(forKey: accountID)
            rebuildAtlasCandidates()
        }
    }

    func removeAccountAndWait(_ account: MailAccount) async {
        guard accounts.contains(where: { $0.id == account.id }) else { return }
        var success = false
        defer { if !success { invalidatedAccounts.remove(account.id) } }
        if let message = accountRemovalBlocker(account) { status = message; return }
        var oauthEmail: String?
        if !fixture, !account.isIMAPSMTP {
            do {
                let stored = try ZohoOAuthStore.shared.checkedCredentials()
                if let expected = verifiedOAuthMailbox(account) {
                    if let credential = stored[expected.email] {
                        guard credential.accountID == expected.remoteID, credential.region == expected.region,
                              credential.email.caseInsensitiveCompare(expected.email) == .orderedSame else {
                            status = "账号未移除：本机授权与此 Zoho 邮箱身份不一致。"
                            return
                        }
                        let shared = accounts.contains { other in
                            guard other.id != account.id, let mailbox = verifiedOAuthMailbox(other) else { return false }
                            return mailbox == expected
                        }
                        if !shared { oauthEmail = credential.email }
                    }
                } else if !stored.isEmpty {
                    status = "账号未移除：无法确认旧版 Zoho 邮箱身份。请先登录原邮箱重新同步，再重试。"
                    return
                }
            } catch {
                status = "账号未移除：无法检查本机 Zoho 凭据库。请恢复凭据库后重试。"
                return
            }
        }
        invalidateAccount(account.id)
        guard mailReminderStore.removeAccount(accountID: account.id) else {
            status = "账号未移除：无法清理本机提醒。"
            return
        }
        if !fixture, account.isIMAPSMTP, !MailAccountKeychain.deletePassword(for: account.id) {
            status = "账号未移除：无法清除本机密码。请检查凭据库后重试。"
            return
        }
        if !fixture, let oauthEmail {
            guard ZohoOAuthStore.shared.delete(email: oauthEmail) else {
                status = "账号未移除：无法清除本机 OAuth 凭据。请检查凭据库后重试。"
                return
            }
            await ZohoOAuthManager.shared.invalidate(oauthEmail)
        }
        if !fixture, !account.isIMAPSMTP {
            if let session = accountSessions[account.id] { await session.clearData() }
            else {
                let store = WKWebsiteDataStore(forIdentifier: account.dataIdentifier)
                await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            }
        }
        accountSessions[account.id] = nil
        sessions[account.id] = nil
        guard cache.removeAccount(account.id) else {
            status = "账号未移除：清理本机邮件缓存失败，登录状态可能已清除。请重试。"
            return
        }
        let previousPreferences = preferences.value
        preferences.value.accounts.removeAll { $0.id == account.id }
        preferences.value.accountSignatures.removeValue(forKey: account.id)
        preferences.value.defaultSignatureByAccount.removeValue(forKey: account.id)
        preferences.value.signatures?.removeValue(forKey: account.id)
        preferences.value.senderDisplayNames.removeValue(forKey: account.id)
        preferences.value.defaultBccByAccount.removeValue(forKey: account.id)
        preferences.value.vacationEnabled.removeValue(forKey: account.id)
        preferences.value.vacationMessage.removeValue(forKey: account.id)
        preferences.value.offlineSaved.removeAll { $0.hasPrefix(account.id + ":") }
        guard preferences.save() else {
            preferences.value = previousPreferences
            status = "账号移除未保存；登录状态和邮件缓存可能已清除。请检查本机设置文件后重试。"
            return
        }
        counterSyncedAt[account.id] = nil
        counterRefreshPending.remove(account.id)
        adoptedCatalogSerial[account.id] = nil
        viewWindows = viewWindows.filter { $0.key.accountID != account.id }
        accountErrors[account.id] = nil
        sendAuthRequiredAccounts.remove(account.id)
        sendAuthVerifiedAccounts.remove(account.id)
        labelsByAccount[account.id] = nil
        foldersByAccount[account.id] = nil
        for (key, message) in messageStore where message.accountID == account.id {
            messageStore.removeValue(forKey: key)
        }
        accounts.removeAll { $0.id == account.id }
        signatureAccountEpoch[account.id, default: 0] &+= 1
        remoteSignatureCache = remoteSignatureCache.filter { !$0.key.hasPrefix(account.id + "\u{1f}") }
        signaturesVersion += 1
        reloadOutbox()
        if scope.accountID == account.id { showAllInbox() } else { refresh() }
        foldersVersion += 1
        totalAccounts = accounts.count
        rebuildRows()
        status = "已移除 \(account.name)；服务器邮件不受影响。"
        success = true
    }

    // MARK: - Folders and labels

    func folders(_ accountID: String) -> [MailFolder] {
        foldersByAccount[accountID] ?? []
    }

    func createFolder(accountID: String, name: String, parent: String?) {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if account.isIMAPSMTP {
                    let (config, password) = try self.imapCredentials(for: account)
                    try await IMAPClient.createFolder(name: name, config: config, password: password)
                } else {
                    let context = try await self.mailbox(account)
                    if let credential = ZohoOAuthCredential.find(email: context.email) {
                        try await self.api.oauthCreateFolder(name: name, parent: parent, credential: credential)
                    } else {
                        let session = self.session(account)
                        try await session.ready()
                        try await self.api.createFolder(name: name, parent: parent, context: context, store: session.store, browser: session.webView)
                    }
                }
                try await self.reloadFolders(account)
                self.status = "已创建文件夹“\(name)”"
            } catch { self.status = "创建文件夹失败：\((error as? MailFailure)?.label ?? error.localizedDescription)" }
        }
    }

    func renameFolder(accountID: String, folder: MailFolder, name: String) {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if account.isIMAPSMTP {
                    let (config, password) = try self.imapCredentials(for: account)
                    try await IMAPClient.renameFolder(oldMailbox: folder.type, newName: name, config: config, password: password)
                } else {
                    let context = try await self.mailbox(account)
                    if let credential = ZohoOAuthCredential.find(email: context.email) {
                        try await self.api.oauthRenameFolder(id: folder.id, name: name, credential: credential)
                    } else {
                        let session = self.session(account)
                        try await session.ready()
                        try await self.api.renameFolder(id: folder.id, name: name, context: context, store: session.store, browser: session.webView)
                    }
                }
                try await self.reloadFolders(account)
                self.status = "文件夹已重命名"
            } catch { self.status = "重命名失败：\((error as? MailFailure)?.label ?? error.localizedDescription)" }
        }
    }

    func deleteFolder(accountID: String, folder: MailFolder) {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if account.isIMAPSMTP {
                    let (config, password) = try self.imapCredentials(for: account)
                    try await IMAPClient.deleteFolder(mailbox: folder.type, config: config, password: password)
                } else {
                    let context = try await self.mailbox(account)
                    if let credential = ZohoOAuthCredential.find(email: context.email) {
                        try await self.api.oauthDeleteFolder(id: folder.id, context: context, credential: credential)
                    } else {
                        let session = self.session(account)
                        try await session.ready()
                        try await self.api.deleteFolder(id: folder.id, context: context, store: session.store, browser: session.webView)
                    }
                }
                try await self.reloadFolders(account)
                if self.scope.folderID == folder.id { self.showAllInbox() }
                self.status = "文件夹已删除"
            } catch { self.status = "删除文件夹失败：\((error as? MailFailure)?.label ?? error.localizedDescription)" }
        }
    }

    private func reloadFolders(_ account: MailAccount) async throws {
        guard !stopped, !invalidatedAccounts.contains(account.id), accounts.contains(where: { $0.id == account.id }) else { throw CancellationError() }
        acknowledgedMutation(accountID: account.id)
        let fence = captureViewReplyFence(accountID: account.id)
        let serial = nextCatalogSerial()
        let context: MailboxSession
        if account.isIMAPSMTP {
            let (config, password) = try imapCredentials(for: account)
            context = try await IMAPClient.discover(account: account, config: config, password: password)
        } else if let credential = oauthCredential(for: account) {
            context = try await api.oauthDiscover(account: account, credential: credential)
        } else {
            let session = self.session(account)
            try await session.ready()
            context = try await api.discover(account: account, store: session.store, origin: session.origin, browser: session.webView)
        }
        guard acceptsReply(accountID: account.id, lifetime: fence.lifetime, revision: fence.mutationRevision) else { throw CancellationError() }
        adopt(context, account: account, observationSerial: serial)
        handleSyncEvent(.manual, isActive: true)
    }

    func loadLabels(_ account: MailAccount) async {
        if account.isIMAPSMTP { labelsByAccount[account.id] = []; return }
        guard !fixture else { return }
        if let credential = oauthCredential(for: account) {
            labelsByAccount[account.id] = (try? await api.oauthLabels(credential: credential)) ?? []
            return
        }
        guard let context = sessions[account.id] else { return }
        do {
            let session = session(account)
            try await session.ready()
            let labels = try await api.labels(context: context, store: session.store, browser: session.webView)
            labelsByAccount[account.id] = labels
        } catch {
            labelsByAccount[account.id] = []
        }
    }

    func loadLabelsForAllAccounts() async {
        labelsLoading = true
        for account in accounts { await loadLabels(account) }
        labelsLoading = false
    }

    func createLabel(accountID: String, name: String) {
        guard let account = accounts.first(where: { $0.id == accountID }), !fixture else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let context = try await self.mailbox(account)
                if let credential = ZohoOAuthCredential.find(email: context.email) {
                    try await self.api.oauthCreateLabel(name: name, credential: credential)
                } else {
                    let session = self.session(account)
                    try await session.ready()
                    try await self.api.createLabel(name: name, context: context, store: session.store, browser: session.webView)
                }
                await self.loadLabels(account)
                self.status = "已创建标签"
            } catch { self.status = "创建标签失败：\((error as? MailFailure)?.label ?? "服务器未接受此请求")" }
        }
    }

    func deleteLabel(accountID: String, label: MailLabel) {
        guard let account = accounts.first(where: { $0.id == accountID }), !fixture else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let context = try await self.mailbox(account)
                if let credential = ZohoOAuthCredential.find(email: context.email) {
                    try await self.api.oauthDeleteLabel(id: label.id, credential: credential)
                } else {
                    let session = self.session(account)
                    try await session.ready()
                    try await self.api.deleteLabel(id: label.id, context: context, store: session.store, browser: session.webView)
                }
                await self.loadLabels(account)
                self.status = "已删除标签"
            } catch { self.status = "删除标签失败：\((error as? MailFailure)?.label ?? "服务器未接受此请求")" }
        }
    }

    // MARK: - Compose

    func defaultBcc(for accountID: String?, from: String?) -> String {
        var targets: [String] = []

        func appendAddresses(from text: String) {
            let extracted = MailAddresses.extract(text)
            if !extracted.isEmpty {
                for addr in extracted {
                    if !targets.contains(where: { $0.caseInsensitiveCompare(addr) == .orderedSame }) {
                        targets.append(addr)
                    }
                }
            } else {
                for part in text.split(whereSeparator: { $0 == "," || $0 == ";" }) {
                    let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !targets.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                        targets.append(trimmed)
                    }
                }
            }
        }

        // 1. Auto-BCC myself if enabled
        if preferences.value.autoBccMyself {
            if let from = from, !from.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                appendAddresses(from: from)
            }
        }

        // 2. Account-specific default BCC (if configured)
        if let accountID = accountID,
           let accountBcc = preferences.value.defaultBccByAccount[accountID],
           !accountBcc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendAddresses(from: accountBcc)
        }

        // 3. Global default BCC address (if configured)
        let globalBcc = preferences.value.defaultBccAddress
        if !globalBcc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendAddresses(from: globalBcc)
        }

        return targets.joined(separator: ", ")
    }

    func composeNew(accountID: String? = nil, to: String = "", subject: String = "", body: String = "") {
        let id = accountID ?? scope.accountID ?? accounts.first?.id
        guard let id, let account = accounts.first(where: { $0.id == id }) else { return }
        let from = sessions[id]?.addresses.first ?? account.name
        var draft = MailDraft(accountID: id, from: from, mode: ComposeMode.new.rawValue, source: nil,
                              to: to, subject: subject, body: body)
        let autoBcc = defaultBcc(for: id, from: from)
        draft.trackingEnabled = tracking.defaultEnabled
        if !autoBcc.isEmpty { draft.bcc = autoBcc }
        openCompose(draft)
    }

    // Form-notification replies open a normal editable draft. They deliberately
    // do not use provider reply-by-ID, or inherit the account's automatic Bcc.
    func composeAtlasDraft(accountID: String, address: String, subject: String, body: String) -> Bool {
        guard let checked = AtlasIntake.safeAddress(address),
              let account = accounts.first(where: { $0.id == accountID }) else { return false }
        let from = sessions[accountID]?.addresses.first ?? account.name
        var draft = MailDraft(accountID: accountID, from: from, mode: ComposeMode.new.rawValue, source: nil,
                              to: checked, subject: subject, body: body)
        draft.trackingEnabled = false
        openCompose(draft)
        return true
    }

    func composeAtlasQuote(_ quote: AtlasQuote, pdf: Data, accountID: String, address: String, subject: String, body: String, source: MailDetail? = nil) throws {
        guard quote.ready, let checked = AtlasIntake.safeAddress(address),
              let account = accounts.first(where: { $0.id == accountID }) else { throw AtlasError.invalid }
        let from = sessions[accountID]?.addresses.first ?? account.name
        var draft = MailDraft(accountID: accountID, from: from, mode: ComposeMode.new.rawValue, source: nil,
                              to: checked, subject: subject, body: body)
        if let source, source.message.accountID == accountID {
            draft.atlasReplyTo = MailAddresses.safeHeaderValue(source.rfcMessageID)
            draft.atlasReferences = MailAddresses.safeHeaderValue(source.rfcReferences)
        }
        draft.trackingEnabled = false
        draft.atlasQuote = try .init(quoteID: quote.id, revision: quote.revision(),
                                     pdfDigest: AtlasQuoteAttachment.digest(pdf), filename: quote.pdfName, recipient: checked)
        let temp = try draftStore.folder(draft.id).appendingPathComponent("quote-prepare", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = temp.appendingPathComponent(quote.pdfName)
            try pdf.write(to: url, options: .atomic)
            draft.files = [try draftStore.importFile(url, id: draft.id).path]
            try FileManager.default.removeItem(at: temp)
            try draftStore.save(draft)
            draftsVersion += 1
            openCompose(draft)
        } catch {
            try? draftStore.remove(draft.id)
            throw error
        }
    }
    func atlasQuoteReceipts() -> [AtlasQuoteReceipt] {
        outboxStore.all().compactMap(\.verifiedAtlasQuoteReceipt)
    }

    func composeReply(_ detail: MailDetail, mode: ComposeMode) {
        let key = detail.message.key
        guard !composeSourcePending.contains(key) else { return }
        composePreparationFailure = nil; composePreparationRetry = nil
        // Old caches may have lost Reply-To; resolve the original headers before
        // creating a reply instead of silently addressing the website or ourselves.
        if mode != .forward, !fixture, detail.replyHeadersChecked != true {
            guard accounts.contains(where: { $0.id == detail.message.accountID }) else { return }
            composeSourcePending.insert(key)
            status = "正在核对回复地址…"
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let loaded = try await self.fetchReadingDetail(detail.message)
                    self.cache.store(loaded)
                    self.threadDetails[detail.message.key] = loaded
                    if self.activeKey == detail.message.key { self.detail = loaded }
                    self.status = ""
                    self.composeSourcePending.remove(key)
                    self.openReplyDraft(loaded, mode: mode)
                } catch {
                    self.composeSourcePending.remove(key)
                    self.status = "回复地址读取失败，请重新打开邮件后重试"
                    self.composePreparationRetry = { [weak self] in self?.composeReply(detail, mode: mode) }
                    self.composePreparationFailure = self.status
                }
            }
            return
        }
        openReplyDraft(detail, mode: mode)
    }

    func openReplyDraft(_ detail: MailDetail, mode: ComposeMode) {
        guard let account = accounts.first(where: { $0.id == detail.message.accountID }) else { return }
        let context = sessions[account.id]
        let own = context?.email ?? account.name
        let identities = (context?.addresses ?? []) + [own]
        // Use the addressed alias where possible, keeping the original account.
        let recipients = MailAddresses.extract(detail.to + "," + detail.cc).map { $0.lowercased() }
        let from = identities.first { recipients.contains($0.lowercased()) } ?? own
        var value = MailDraft(accountID: account.id, from: from, mode: mode.rawValue, source: detail)
        value.trackingEnabled = tracking.defaultEnabled
        if mode != .forward {
            let addresses = MailAddresses.reply(detail, own: identities, all: mode == .replyAll)
            value.to = addresses.to; value.cc = addresses.cc
        }
        let prefix = mode == .forward ? "Fwd: " : "Re: "
        value.subject = detail.message.subject.lowercased().hasPrefix(prefix.lowercased()) ? detail.message.subject : prefix + detail.message.subject
        let autoBcc = defaultBcc(for: account.id, from: from)
        if !autoBcc.isEmpty { value.bcc = autoBcc }
        prepareCompose(value, preferInline: true)
    }

    func editDraft(_ original: MailDraft) {
        var draft = original
        if let existing = composeControllers.first(where: { $0.model.draft.id == draft.id }) { existing.show(); return }
        if let item = outboxStore.all().first(where: { ($0.draftID == draft.id || $0.id == draft.queuedItemID) && $0.state != "cancelled" }) {
            if item.state == "sent" {
                try? draftStore.remove(draft.id)
                draftsVersion += 1
                status = "此草稿已经发送"
                return
            }
            if item.state == "failed" {
                let previousError = item.error
                cancelOutbox(item.id)
                if let restored = draftStore.all(accounts: [draft.accountID]).first(where: { $0.id == draft.id }) {
                    openCompose(restored)
                    if let previousError, !previousError.isEmpty {
                        status = "上次发送失败（\(previousError)），已恢复为可编辑草稿"
                    }
                    return
                }
            }
            showOutbox(accountID: draft.accountID)
            status = "此草稿已在发件箱，请先查看或取消已有任务"
            return
        }
        if draft.state == "queued", let id = draft.queuedItemID,
           !outboxStore.all().contains(where: { $0.id == id && $0.state == "cancelled" }) {
            status = "关联发送记录缺失，请先核对已发送邮件；草稿仍保留在本机"; return
        }
        draft.state = "editing"; draft.queuedItemID = nil
        openCompose(draft)
    }

    private func prepareCompose(_ draft: MailDraft, preferInline: Bool = false) {
        composePreparationFailure = nil; composePreparationRetry = nil
        guard MailComposeSource.needsPreparation(draft) else { openCompose(draft, preferInline: preferInline); return }
        let key = draft.source?.message.key ?? draft.id
        guard !composeSourcePending.contains(key) else { return }
        composeSourcePending.insert(key); status = "正在保留原邮件内容与附件…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.composeSourcePending.remove(key) }
            do {
                let prepared = try await MailComposeSource.prepare(draft, state: self)
                self.openCompose(prepared, preferInline: preferInline); self.status = ""
            } catch {
                self.status = (error as? MailComposeSource.Failure)?.label
                    ?? (error as? MailInlineImageSend.Failure)?.label ?? "原邮件内容准备失败，请重试"
                self.composePreparationRetry = { [weak self] in self?.prepareCompose(draft, preferInline: preferInline) }
                self.composePreparationFailure = self.status
            }
        }
    }

    func editServerDraft(_ detail: MailDetail) {
        guard isDraft(detail.message) else { status = "请选择草稿文件夹中的邮件"; return }
        let allowed = sessions[detail.message.accountID]?.addresses ?? []
        guard let sourceFrom = MailAddresses.extract(detail.from).first,
              let from = allowed.first(where: { $0.caseInsensitiveCompare(sourceFrom) == .orderedSame }) else {
            status = "原草稿发件地址当前不可用，请先检查账号与别名"; return
        }
        var draft = MailDraft(accountID: detail.message.accountID, from: from, mode: ComposeMode.edit.rawValue,
                              source: detail, to: detail.to, cc: detail.cc, bcc: detail.bcc ?? "",
                              subject: detail.message.subject, body: MailHTML.plainText(detail.html))
        draft.cloudID = detail.message.id
        prepareCompose(draft)
    }

    func saveAsNew(_ detail: MailDetail) {
        var value = MailDraft(accountID: detail.message.accountID,
                              from: sessions[detail.message.accountID]?.addresses.first ?? "",
                              mode: ComposeMode.new.rawValue, source: nil,
                              to: "", subject: detail.message.subject, body: MailHTML.plainText(detail.html))
        let autoBcc = defaultBcc(for: detail.message.accountID, from: value.from)
        if !autoBcc.isEmpty { value.bcc = autoBcc }
        value.body = MailHTML.plainText(detail.html)
        value.trackingEnabled = tracking.defaultEnabled
        openCompose(value)
    }

    private func openCompose(_ draft: MailDraft, preferInline: Bool = false) {
        if preferInline && preferences.value.inlineReply && activeKey != nil && (!fixture || activeKey == draft.source?.message.key) {
            if let existing = inlineReplyModel {
                disposeInlineReply(existing, save: true)
            }
            let model = ComposeModel(state: self, draft: draft)
            model.onClose = { [weak self, weak model] in
                guard let self, let model else { return }
                if self.inlineReplyModel === model { self.inlineReplyModel = nil }
                model.stopBackgroundWork()
            }
            self.inlineReplyModel = model
            return
        }
        let controller = ComposeController(state: self, draft: draft)
        composeControllers.append(controller)
        composeCount = composeControllers.count
        controller.show()
    }

    private func disposeInlineReply(_ model: ComposeModel, save: Bool, afterFlush: (@MainActor (ComposeModel) -> Void)? = nil) {
        if inlineReplyModel === model { inlineReplyModel = nil }
        guard save else {
            model.stopBackgroundWork()
            afterFlush?(model)
            return
        }
        model.editor.setEditingEnabled(false)
        Task { @MainActor in
            if afterFlush != nil {
                _ = await model.persistDraftFlushed()
            } else {
                _ = await model.persistUnlessUntouchedFlushed()
            }
            afterFlush?(model)
            model.stopBackgroundWork()
        }
    }

    func popOutInlineReply() {
        guard let model = inlineReplyModel else { return }
        disposeInlineReply(model, save: true) { [weak self] flushedModel in
            guard let self else { return }
            let controller = ComposeController(state: self, draft: flushedModel.draft)
            self.composeControllers.append(controller)
            self.composeCount = self.composeControllers.count
            controller.show()
        }
    }

    func closeInlineReply(save: Bool = true) {
        guard let model = inlineReplyModel else { return }
        if save {
            disposeInlineReply(model, save: true)
        } else {
            model.discard()
        }
    }

    func composeClosed(_ controller: ComposeController) {
        composeControllers.removeAll { $0 === controller }
        composeCount = composeControllers.count
        draftsVersion += 1
    }

    func showDraftsWindow() {
        if let existing = draftsController { existing.window.makeKeyAndOrderFront(nil); return }
        let controller = DraftsWindowController(state: self)
        draftsController = controller
        controller.show()
    }

    func showSettings() {
        #if ATLAS_PREVIEW
        status = "Atlas Desk 测试版只使用本地测试邮箱。"
        return
        #endif
        if let existing = settingsController { existing.window.makeKeyAndOrderFront(nil); return }
        let controller = SettingsWindowController(state: self)
        settingsController = controller
        controller.show()
    }

    // MARK: - Outbox

    func reloadOutbox() {
        let activeAccountIDs = Set(accounts.map(\.id))
        outbox = outboxStore.all().filter { activeAccountIDs.contains($0.accountID) && !["sent", "cancelled"].contains($0.state) }.sorted { ($0.scheduledAt ?? $0.createdAt) < ($1.scheduledAt ?? $1.createdAt) }
        let nonIMAPIDs = Set(accounts.filter { !$0.isIMAPSMTP }.map(\.id))
        let failedAuthAccounts = Set(outbox.compactMap { item -> String? in
            guard item.state == "failed", nonIMAPIDs.contains(item.accountID),
                  (item.error ?? "").contains(MailFailure.auth.label),
                  !sendAuthVerifiedAccounts.contains(item.accountID) else { return nil }
            return item.accountID
        })
        for id in failedAuthAccounts {
            sendAuthRequiredAccounts.insert(id)
        }
        for id in Array(sendAuthRequiredAccounts) {
            if !nonIMAPIDs.contains(id) || sendAuthVerifiedAccounts.contains(id) {
                sendAuthRequiredAccounts.remove(id)
            } else if !outbox.contains(where: { $0.accountID == id && $0.state == "failed" && ($0.error ?? "").contains(MailFailure.auth.label) }) {
                sendAuthRequiredAccounts.remove(id)
            }
        }
    }

    @discardableResult func enqueueSend(_ item: OutboxItem) -> Bool {
        guard outboxStore.enqueue(item) else { status = outboxStore.persistenceError ?? "此草稿已经加入发件箱"; return false }
        reloadOutbox()
        if item.scheduledAt == nil || (item.scheduledAt ?? .distantFuture) <= Date() {
            Task { @MainActor in await self.sendOutbox(item.id) }
        } else {
            status = "已安排稍后发送：\(item.scheduledAt?.mailFull ?? "")"
        }
        return true
    }

    func processOutbox() {
        guard !fixture else { return }
        let due = outbox.filter { $0.state == "queued" && ($0.scheduledAt ?? .distantPast) <= Date() }
        guard !due.isEmpty else { return }
        Task { @MainActor in
            for item in due { await self.sendOutbox(item.id) }
        }
    }

    func sendNow(_ id: String) {
        guard outboxStore.all().contains(where: { $0.id == id && $0.state == "queued" }),
              outboxStore.update(id, { $0.scheduledAt = Date() }) else { status = outboxStore.persistenceError ?? "当前任务无法发送"; return }
        reloadOutbox()
        Task { @MainActor in await self.sendOutbox(id) }
    }

    func cancelOutbox(_ id: String) {
        guard let item = outboxStore.all().first(where: { $0.id == id }), ["queued", "failed"].contains(item.state) else {
            status = "发送中或结果未确认的邮件不能直接删除，请先核对已发送邮件"; return
        }
        var draft = draftStore.all(accounts: Set(accounts.map(\.id))).first { $0.id == item.draftID || $0.queuedItemID == id }
        let unverifiedLegacyRecovery = draft == nil && item.attachmentManifest == nil
        do {
            if draft == nil {
                var recovered = MailDraft(accountID: item.accountID, from: item.from, mode: "new", source: nil,
                                          to: item.to, cc: item.cc, bcc: item.bcc, subject: item.subject,
                                          body: MailHTML.plainText(item.html))
                recovered.htmlBody = item.html
                recovered.trackingEnabled = item.trackingEnabled
                recovered.atlasQuote = item.atlasQuote
                if item.atlasQuote != nil {
                    recovered.atlasReplyTo = item.inReplyTo
                    recovered.atlasReferences = item.referencesHeader
                }
                let files: [URL]
                if unverifiedLegacyRecovery {
                    files = try outboxStore.legacyAttachmentsForDraftRecovery(id)
                } else {
                    files = try outboxStore.verifiedAttachments(item, legacyFiles: nil).map { $0.url }
                }
                for file in files {
                    let name = OutboxStore.attachmentName(file)
                    let temporary = try draftStore.folder(recovered.id).appendingPathComponent("recover-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    let source = temporary.appendingPathComponent(name)
                    try FileManager.default.copyItem(at: file, to: source)
                    recovered.files.append(try draftStore.importFile(source, id: recovered.id).path)
                }
                draft = recovered
            }
            guard var saved = draft else { return }
            saved.state = "queued"; saved.queuedItemID = id
            try draftStore.save(saved)
            guard outboxStore.cancel(id) else { status = outboxStore.persistenceError ?? "取消失败"; return }
            saved.state = "editing"; saved.queuedItemID = nil
            try draftStore.save(saved)
            outboxStore.releaseAttachments(id)
            reloadOutbox(); draftsVersion += 1
            status = unverifiedLegacyRecovery ? "已取消发送并恢复旧草稿，重新发送前请核对附件" : "已取消发送，草稿已保留"
        } catch { reloadOutbox(); status = "草稿恢复未完成，原发件箱内容仍保留在本机，请重试" }
    }

    func confirmOutboxSent(_ id: String) {
        guard !fixture, var item = outboxStore.all().first(where: { $0.id == id && $0.state == "uncertain" }) else { return }
        let alert = NSAlert()
        alert.messageText = "已在已发送邮件中找到这封邮件？"
        alert.informativeText = "确认后将结束本机待发任务，不会再次发送。"
        alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "确认已发送")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        item.serverDraft = nil
        _ = finishAcknowledgedSend(item)
    }

    func retryOutbox(_ id: String) {
        guard let item = outboxStore.all().first(where: { $0.id == id }), ["failed", "uncertain"].contains(item.state) else { return }
        if item.state == "uncertain" {
            guard !fixture else { status = "请先核对已发送邮件"; return }
            let alert = NSAlert()
            alert.messageText = "请先核对已发送邮件"
            alert.informativeText = "上次发送结果未确认。如果邮件已发出，再试会重复发送。"
            alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "已核对，重新发送")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        guard outboxStore.update(id, { $0.state = "queued"; $0.error = nil; $0.serverFailure = nil; $0.failureStage = nil; $0.uploadDiagnostic = nil; $0.sendDiagnostic = nil; $0.postStarted = false }) else { status = outboxStore.persistenceError ?? "保存失败"; return }
        reloadOutbox()
        Task { @MainActor in await self.sendOutbox(id) }
    }

    func sendOutbox(_ id: String) async {
        guard var item = outboxStore.all().first(where: { $0.id == id }) else { return }
        guard item.state == "queued", !fixture || outboxSendHook != nil else { return }
        guard let account = accounts.first(where: { $0.id == item.accountID }) else {
            outboxStore.update(id) { $0.state = "failed"; $0.error = "账号已移除" }
            reloadOutbox(); return
        }
        let conversationFence = captureVisibleConversationSend(accountID: account.id, replyToMessageID: item.replyToMessageID)
        item.state = "sending"; item.attempts += 1; item.postStarted = false
        guard outboxStore.save(item) else { status = outboxStore.persistenceError ?? "保存失败，邮件未发送"; return }
        reloadOutbox()
        var postStarted = false
        var failureStage = "准备邮件"
        defer { uploadProgress.removeValue(forKey: id) }
        do {
            failureStage = "核对附件"
            var legacyFiles: [String]? = nil
            if item.attachmentManifest == nil, let draftID = item.draftID,
               let legacyDraft = draftStore.all(accounts: [item.accountID]).first(where: { $0.id == draftID && $0.queuedItemID == id }) {
                legacyFiles = legacyDraft.files.map { URL(fileURLWithPath: $0).lastPathComponent }
            }
            let attachmentFiles: [(url: URL, snapshot: OutboxAttachment)]
            if fixture, item.attachmentManifest == nil {
                attachmentFiles = []
            } else {
                attachmentFiles = try outboxStore.verifiedAttachments(item, legacyFiles: legacyFiles)
            }
            failureStage = "准备邮件"
            item.atlasQuoteAttachmentVerified = nil
            if fixture, let hook = outboxSendHook {
                guard outboxStore.update(id, { $0.postStarted = true }) else { throw MailFailure.response }
                postStarted = true
                for (file, snapshot) in attachmentFiles where item.atlasQuote != nil {
                    let data = try outboxStore.readAttachment(file, snapshot: snapshot)
                    if item.atlasQuote?.matches(filename: OutboxStore.attachmentName(file), data: data) == true {
                        item.atlasQuoteAttachmentVerified = true
                    }
                }
                try await hook(item)
                finishAcknowledgedSend(item, messageID: item.atlasQuote == nil ? nil : "fixture-\(item.id)", context: sessions[item.accountID])
                return
            }
            // Validate the durable self-contained draft before any network IO.
            // Only a transient copy receives provider-returned inline URLs.
            if item.trackingEnabled == true && !tracking.connected { throw MailTrackingFailure.disconnected }
            let preparedBody = try MailInlineImageSend.prepare(MailTrackingHTML.withoutOwnedPixels(item.html, records: tracking.records))
            guard let addresses = MailAddresses.validated(item.to), !addresses.isEmpty,
                  let copies = MailAddresses.validated(item.cc), let blind = MailAddresses.validated(item.bcc) else { throw MailFailure.rejected }
            let sendLifetime = contextActionLifetime()
            guard acceptsContextAction(accountID: account.id, lifetime: sendLifetime), !Task.isCancelled else { throw CancellationError() }
            let context = try await mailbox(account)
            @MainActor func checkSendContext() throws {
                guard !Task.isCancelled,
                      acceptsContextAction(accountID: account.id, lifetime: sendLifetime),
                      MailInlineImageSend.sameContext(sessions[account.id], expected: context),
                      outboxStore.all().contains(where: { $0.id == id && $0.state == "sending" }) else { throw CancellationError() }
                _ = try MailSenderWire.fromAddress(item: item, allowedAddresses: sessions[account.id]?.addresses ?? [])
            }
            try checkSendContext()
            let providerReplyID = item.providerReplyID(in: context)
            if let inReplyTo = item.inReplyTo {
                guard let safe = MailAddresses.safeHeaderValue(inReplyTo) else { throw MailFailure.rejected }
                item.inReplyTo = safe
            }
            if let references = item.referencesHeader {
                guard let safe = MailAddresses.safeHeaderValue(references) else { throw MailFailure.rejected }
                item.referencesHeader = safe
            }
            // If neither an account-bound provider ID nor portable RFC
            // headers are available, do not guess a reply target.
            if item.replyToMessageID != nil, providerReplyID == nil, item.inReplyTo == nil {
                throw MailFailure.folder
            }
            if account.isIMAPSMTP {
                let (config, password) = try imapCredentials(for: account)
                guard context.accountID == item.accountID else { throw MailFailure.rejected }
                let from = item.from
                var htmlForSMTP = preparedBody.html
                var inlineParts: [OutgoingMIMEAttachment] = []
                if !preparedBody.images.isEmpty {
                    var replacements: [String: String] = [:]
                    for (idx, img) in preparedBody.images.enumerated() {
                        let cid = "inline-\(idx + 1)-\(UUID().uuidString.lowercased())@mail-lite.local"
                        for src in img.sources { replacements[src] = "cid:\(cid)" }
                        inlineParts.append(OutgoingMIMEAttachment(name: img.name, mimeType: MIMECodec.mimeType(for: img.name), data: img.data, cid: cid))
                    }
                    if let rewritten = SignatureHTML.replacingBodyImages(htmlForSMTP, replacements: replacements) {
                        htmlForSMTP = rewritten
                    }
                }
                failureStage = "读取附件"
                var fileParts: [OutgoingMIMEAttachment] = []
                for (file, snapshot) in attachmentFiles {
                    let data = try outboxStore.readAttachment(file, snapshot: snapshot)
                    if item.atlasQuote?.matches(filename: OutboxStore.attachmentName(file), data: data) == true {
                        item.atlasQuoteAttachmentVerified = true
                    }
                    let name = OutboxStore.attachmentName(file)
                    fileParts.append(OutgoingMIMEAttachment(name: name, mimeType: MIMECodec.mimeType(for: name), data: data, cid: nil))
                }
                if item.trackingEnabled == true {
                    failureStage = "登记邮件追踪"
                    let registered = try await tracking.prepare(item, context: context)
                    try checkSendContext()
                    guard let fragment = registered.fragment else { throw MailTrackingFailure.response }
                    htmlForSMTP = MailTrackingHTML.append(fragment, to: htmlForSMTP, tid: registered.tid)
                }
                let domain = from.split(separator: "@").last.map(String.init) ?? "mail-lite.local"
                let built = MIMECodec.build(
                    from: from,
                    senderDisplayName: item.senderDisplayName,
                    to: addresses,
                    cc: copies,
                    subject: Trust.text(item.subject, limit: 1000),
                    html: htmlForSMTP,
                    inlineImages: inlineParts,
                    attachments: fileParts,
                    inReplyTo: item.inReplyTo,
                    references: item.referencesHeader,
                    priority: item.priority,
                    receipt: item.receipt,
                    domain: domain
                )
                try checkSendContext()
                failureStage = "通过 SMTP 发送"
                try await SMTPClient.send(
                    config: config,
                    password: password,
                    envelopeFrom: from,
                    recipients: addresses + copies + blind,
                    rawMessage: built.raw
                ) {
                    try checkSendContext()
                    guard outboxStore.update(id, { $0.postStarted = true }) else { throw MailFailure.response }
                    postStarted = true
                }
                guard finishAcknowledgedSend(item, messageID: built.messageID, context: context) else { return }
                if let source = item.replySource {
                    markMessageReplied(source.key, id: source.id, threadID: source.threadID)
                } else if let replyID = item.replyToMessageID {
                    markMessageReplied("", id: replyID)
                }
                // Save copy to Sent via IMAP APPEND for providers that do not auto-save SMTP submissions.
                let lowerHost = config.smtpHost.lowercased()
                let autoSavesSent = lowerHost.contains("gmail.com") || lowerHost.contains("zoho.") || lowerHost.contains("office365.com")
                if !autoSavesSent, let sentFolder = context.sent {
                    Task { await IMAPClient.appendSent(rawMessage: built.raw, sentMailbox: sentFolder.type, config: config, password: password) }
                }
                if let original = item.archiveAfterSend,
                   original.accountID == account.id, original.remoteID == context.remoteID,
                   original.origin == context.origin {
                    perform(.archive, on: [original], quiet: true)
                }
                Task { @MainActor in self.refresh(silent: true) }
                return
            }
            if let credential = ZohoOAuthCredential.find(email: context.email) {
                guard context.accountID == item.accountID, credential.accountID == context.remoteID,
                      context.origin.host?.lowercased() == "mail.\(credential.region.lowercased())" else { throw MailFailure.auth }
                let from = try MailSenderWire.fromAddress(item: item, allowedAddresses: context.addresses)
                let fileCount = preparedBody.images.count + attachmentFiles.count
                let attachmentBytes = attachmentFiles.reduce(Int64(0)) { $0 + Int64($1.snapshot.byteCount) }
                let totalBytes = preparedBody.images.reduce(Int64(0)) { $0 + Int64($1.data.count) } + attachmentBytes
                let replying = item.replyToMessageID != nil
                if let providerReplyID, item.inReplyTo == nil, let source = item.replySource {
                    failureStage = "读取回复关联"
                    guard source.accountID == account.id, source.remoteID == context.remoteID,
                          source.origin == context.origin, source.id == providerReplyID else { throw MailFailure.auth }
                    if let headers = try? await api.oauthHeaders(source, credential: credential) {
                        try checkSendContext()
                        let parent = MailAddresses.safeHeaderValue(headers["message-id"])
                        item.inReplyTo = parent
                        item.referencesHeader = MailAddresses.safeHeaderValue(headers["references"])
                        _ = outboxStore.update(id, { $0.inReplyTo = parent; $0.referencesHeader = item.referencesHeader; $0.replySource = source })
                    }
                }
                var uploadIndex = 0, uploadedBytes: Int64 = 0
                let hasAttachments = !attachmentFiles.isEmpty
                let showProgress = hasAttachments || totalBytes >= 512 * 1024
                func recordProgress(_ name: String, bytes: Int64, loaded: Int64) {
                    guard showProgress,
                          self.acceptsContextAction(accountID: account.id, lifetime: sendLifetime),
                          MailInlineImageSend.sameContext(self.sessions[account.id], expected: context) else { return }
                    self.uploadProgress[id] = MailUploadProgress(fileName: name, fileIndex: uploadIndex,
                        fileCount: fileCount, completedBytes: uploadedBytes, fileBytes: bytes,
                        uploadedBytes: loaded, totalBytes: totalBytes, hasAttachments: hasAttachments)
                }
                failureStage = "上传正文图片"
                let inlineBody = try await MailInlineImageSend.transport(preparedBody, context: context) { data, name in
                    try checkSendContext()
                    uploadIndex += 1
                    let size = Int64(data.count)
                    recordProgress("正文图片", bytes: size, loaded: 0)
                    let uploaded = try await ZohoOAuthManager.shared.uploadAttachment(data: data, fileName: name, isInline: true, credential: credential)
                    try checkSendContext()
                    recordProgress("正文图片", bytes: size, loaded: size)
                    uploadedBytes += size
                    return uploaded
                }
                var oauthAttachments = inlineBody.attachments
                failureStage = "上传附件"
                for (file, snapshot) in attachmentFiles {
                    let data = try outboxStore.readAttachment(file, snapshot: snapshot)
                    if item.atlasQuote?.matches(filename: OutboxStore.attachmentName(file), data: data) == true {
                        item.atlasQuoteAttachmentVerified = true
                    }
                    let name = OutboxStore.attachmentName(file)
                    try checkSendContext()
                    uploadIndex += 1
                    let size = Int64(data.count)
                    recordProgress(name, bytes: size, loaded: 0)
                    let uploaded = try await ZohoOAuthManager.shared.uploadAttachment(data: data, fileName: name, isInline: false, credential: credential)
                    try checkSendContext()
                    recordProgress(name, bytes: size, loaded: size)
                    uploadedBytes += size
                    oauthAttachments.append(uploaded)
                }
                var finalHTML = inlineBody.html
                if item.trackingEnabled == true {
                    failureStage = "登记邮件追踪"
                    let registered = try await tracking.prepare(item, context: context)
                    try checkSendContext()
                    guard let fragment = registered.fragment else { throw MailTrackingFailure.response }
                    finalHTML = MailTrackingHTML.append(fragment, to: finalHTML, tid: registered.tid)
                }
                var payload: [String: Any] = [
                    "fromAddress": from,
                    "toAddress": addresses.joined(separator: ","),
                    "ccAddress": copies.joined(separator: ","),
                    "bccAddress": blind.joined(separator: ","),
                    "subject": Trust.text(item.subject, limit: 1000),
                    "content": finalHTML,
                    "mailFormat": "html",
                    "encoding": "UTF-8",
                    "askReceipt": item.receipt ? "yes" : "no"
                ]
                if !oauthAttachments.isEmpty { payload["attachments"] = oauthAttachments }
                if item.priority != 3 { payload["priority"] = item.priority == 1 ? "high" : "low" }
                if let inReplyTo = item.inReplyTo, !inReplyTo.isEmpty { payload["inReplyTo"] = inReplyTo }
                if let ref = item.referencesHeader, !ref.isEmpty { payload["refHeader"] = ref }
                let forwardSourceID = item.providerForwardID(in: context)
                let route = forwardSourceID.map(OutboxOAuthRoute.forward) ?? providerReplyID.map(OutboxOAuthRoute.reply) ?? .new
                var diagnostic = try MailSendDiagnostic(body: payload, reply: replying, inlineImages: preparedBody.images.count,
                    ordinaryAttachments: attachmentFiles.count, uploadedBytes: uploadedBytes)
                diagnostic.protocolKind = forwardSourceID != nil ? "zoho-oauth-rest-forward" : "zoho-oauth-rest"
                try checkSendContext()
                failureStage = "通过 OAuth 发送"
                if var progress = uploadProgress[id] { progress.awaitingSend = true; uploadProgress[id] = progress }
                guard outboxStore.update(id, { $0.postStarted = true; $0.sendDiagnostic = diagnostic }) else { throw MailFailure.response }
                postStarted = true
                let acknowledgedID = try await route.submit(payload, to: addresses) { body, messageID in
                    try await ZohoOAuthManager.shared.sendMessage(body: body, replyMessageID: messageID, credential: credential)
                }
                guard finishAcknowledgedSend(item, messageID: acknowledgedID, context: context) else { return }
                if let source = item.replySource {
                    markMessageReplied(source.key, id: source.id, threadID: source.threadID)
                } else if let replyID = item.replyToMessageID {
                    markMessageReplied("", id: replyID)
                }
                guard acceptsContextAction(accountID: account.id, lifetime: sendLifetime),
                      MailInlineImageSend.sameContext(sessions[account.id], expected: context) else { return }
                let cloudIDs = Set((item.cloudDraftIDs ?? []) + (item.serverDraft.map { [$0.id] } ?? []))
                var cleanupFailed = false
                for draftID in cloudIDs {
                    do {
                        try checkSendContextAfterAcknowledgement(accountID: account.id, context: context, lifetime: sendLifetime)
                        try await api.oauthRemoveDraftCopy(draftID, context: context, credential: credential)
                    } catch { cleanupFailed = true }
                }
                if cleanupFailed { status = "邮件已发送；部分 Zoho 草稿副本未能清理" }
                refreshVisibleConversationAfterSend(conversationFence)
                if let original = item.archiveAfterSend,
                   original.accountID == account.id, original.remoteID == context.remoteID,
                   original.origin == context.origin {
                    perform(.archive, on: [original], quiet: true)
                }
                Task { @MainActor in self.refresh(silent: true) }
                return
            }
            let session = session(account)
            try checkSendContext()
            do {
                try await session.ready()
                if !fixture {
                    _ = try await api.csrf(session.store, origin: context.origin)
                }
            } catch MailFailure.auth where !fixture || sendAuthPromptHook != nil {
                sendAuthVerifiedAccounts.remove(account.id)
                sendAuthRequiredAccounts.insert(account.id)
                status = "发信需要验证 \(account.name)，请在弹出的窗口完成登录…"
                let ok: Bool
                if let prompt = sendAuthPromptHook {
                    ok = await prompt(account)
                } else {
                    ok = await session.authenticate(presenting: NSApp.keyWindow)
                }
                guard ok else { throw MailFailure.auth }
                sendAuthVerifiedAccounts.insert(account.id)
                sendAuthRequiredAccounts.remove(account.id)
                if !fixture {
                    try await session.ready()
                    _ = try await api.csrf(session.store, origin: context.origin)
                }
            }
            sendAuthVerifiedAccounts.insert(account.id)
            sendAuthRequiredAccounts.remove(account.id)
            try checkSendContext()
            guard context.messageReference() != nil else { throw MailFailure.folder }
            guard context.accountID == item.accountID else { throw MailFailure.rejected }
            // Reject revoked aliases, malformed bare identities and bad names
            // before uploads or send. Never fall back to another account/name.
            _ = try MailSenderWire.fromAddress(item: item, allowedAddresses: context.addresses)
            let fileCount = preparedBody.images.count + attachmentFiles.count
            let attachmentBytes = attachmentFiles.reduce(Int64(0)) { $0 + Int64($1.snapshot.byteCount) }
            let totalBytes = preparedBody.images.reduce(Int64(0)) { $0 + Int64($1.data.count) } + attachmentBytes
            let replying = item.replyToMessageID != nil
            if let providerReplyID, item.inReplyTo == nil, let source = item.replySource {
                failureStage = "读取回复关联"
                guard source.accountID == account.id, source.remoteID == context.remoteID,
                      source.origin == context.origin, source.id == providerReplyID else { throw MailFailure.auth }
                let headers: [String: String]
                if let credential = ZohoOAuthCredential.find(email: context.email),
                   credential.accountID == source.remoteID,
                   let oauth = try? await api.oauthHeaders(source, credential: credential) {
                    headers = oauth
                } else {
                    headers = try await api.headers(source, store: session.store, browser: session.webView)
                }
                try checkSendContext()
                let parent = MailAddresses.safeHeaderValue(headers["message-id"])
                item.inReplyTo = parent; item.referencesHeader = MailAddresses.safeHeaderValue(headers["references"])
                guard outboxStore.update(id, { $0.inReplyTo = parent; $0.referencesHeader = item.referencesHeader; $0.replySource = source }) else { throw MailFailure.response }
            }
            // Preserve the documented remote-ID reply route as a complete
            // transaction for a confirmed same-account source with no RFC ID.
            let publicReplyFallback = providerReplyID != nil && item.inReplyTo == nil
            failureStage = "获取上传配置"
            let domains = fileCount > 0 && !publicReplyFallback ? try await api.officialDomains(context: context, store: session.store, browser: session.webView) : nil
            try checkSendContext()
            var uploadIndex = 0, uploadedBytes: Int64 = 0
            let hasAttachments = !attachmentFiles.isEmpty
            let showProgress = hasAttachments || totalBytes >= 512 * 1024
            func progress(_ name: String, bytes: Int64) -> (Int64, Int64) -> Void {
                uploadIndex += 1
                let currentIndex = uploadIndex, completed = uploadedBytes
                return { loaded, _ in
                    guard showProgress,
                          self.acceptsContextAction(accountID: account.id, lifetime: sendLifetime),
                          MailInlineImageSend.sameContext(self.sessions[account.id], expected: context) else { return }
                    self.uploadProgress[id] = MailUploadProgress(fileName: name, fileIndex: currentIndex,
                        fileCount: fileCount, completedBytes: completed, fileBytes: bytes,
                        uploadedBytes: loaded, totalBytes: totalBytes, hasAttachments: hasAttachments)
                }
            }
            failureStage = "上传正文图片"
            var publicUploads: [[String: String]] = []
            let transportHTML: String
            if publicReplyFallback {
                let body = try await MailInlineImageSend.transport(preparedBody, context: context) { data, name in
                    try checkSendContext()
                    let uploaded = try await api.uploadInline(data, name: name,
                        message: context.messageReference()!, store: session.store, browser: session.webView,
                        onProgress: progress("正文图片", bytes: Int64(data.count)))
                    try checkSendContext(); uploadedBytes += Int64(data.count)
                    return uploaded
                }
                transportHTML = body.html; publicUploads = body.attachments
            } else {
                transportHTML = try await MailInlineImageSend.officialTransport(preparedBody, context: context) { data, name in
                    try checkSendContext()
                    guard let domains else { throw MailFailure.response }
                    let update = progress("正文图片", bytes: Int64(data.count))
                    let uploaded = try await api.officialUpload(data, name: name, inline: true, context: context, domains: domains,
                                                               store: session.store, browser: session.webView, onProgress: update)
                    try checkSendContext()
                    uploadedBytes += Int64(data.count)
                    return uploaded
                }
            }
            try checkSendContext()
            var uploads: [MailOfficialProtocol.UploadedFile] = []
            failureStage = "上传附件"
            for (file, snapshot) in attachmentFiles {
                let data = try outboxStore.readAttachment(file, snapshot: snapshot)
                if item.atlasQuote?.matches(filename: OutboxStore.attachmentName(file), data: data) == true {
                    item.atlasQuoteAttachmentVerified = true
                }
                let name = OutboxStore.attachmentName(file)
                try checkSendContext()
                let update = progress(name, bytes: Int64(data.count))
                if publicReplyFallback {
                    publicUploads.append(try await api.upload(data, name: name, message: context.messageReference()!,
                        store: session.store, browser: session.webView, onProgress: update))
                } else {
                    guard let domains else { throw MailFailure.response }
                    uploads.append(try await api.officialUpload(data, name: name, inline: false, context: context, domains: domains,
                                                               store: session.store, browser: session.webView, onProgress: update))
                }
                try checkSendContext()
                uploadedBytes += Int64(data.count)
            }
            let from = try MailSenderWire.fromAddress(item: item, allowedAddresses: context.addresses)
            var finalHTML = transportHTML
            if item.trackingEnabled == true {
                failureStage = "登记邮件追踪"
                let registered = try await tracking.prepare(item, context: context)
                try checkSendContext()
                guard let fragment = registered.fragment else { throw MailTrackingFailure.response }
                finalHTML = MailTrackingHTML.append(fragment, to: transportHTML, tid: registered.tid)
            }
            let sendDiagnostic: MailSendDiagnostic
            let transmit: @MainActor () async throws -> String?
            if publicReplyFallback {
                guard let reference = item.replySource else { throw MailFailure.response }
                var payload: [String: Any] = ["action": "reply", "fromAddress": from, "toAddress": addresses.joined(separator: ","),
                    "ccAddress": copies.joined(separator: ","), "bccAddress": blind.joined(separator: ","), "subject": Trust.text(item.subject, limit: 1000),
                    "content": finalHTML, "mailFormat": "html", "encoding": "UTF-8", "askReceipt": item.receipt ? "yes" : "no"]
                if !publicUploads.isEmpty { payload["attachments"] = publicUploads }
                if item.priority != 3 { payload["priority"] = item.priority == 1 ? "high" : "low" }
                var diagnostic = try MailSendDiagnostic(body: payload, reply: true, inlineImages: preparedBody.images.count,
                    ordinaryAttachments: attachmentFiles.count, uploadedBytes: uploadedBytes)
                diagnostic.protocolKind = "zoho-rest-headerless-reply"
                sendDiagnostic = diagnostic
                let frozenPayload = payload
                transmit = {
                    try await self.api.send(message: reference, store: session.store, browser: session.webView, body: frozenPayload, reply: true)
                }
            } else {
                let fields = try MailOfficialProtocol.sendFields(accountID: context.remoteID, from: from,
                    to: addresses.joined(separator: ","), cc: copies.joined(separator: ","), bcc: blind.joined(separator: ","),
                    subject: Trust.text(item.subject, limit: 1000), html: finalHTML, files: uploads,
                    receipt: item.receipt, priority: item.priority, inReplyTo: item.inReplyTo, references: item.referencesHeader)
                let multipart = try MailOfficialProtocol.multipart(fields: fields)
                sendDiagnostic = MailSendDiagnostic(officialFields: fields, requestBytes: multipart.body.count, reply: replying,
                    inlineImages: preparedBody.images.count, files: uploads, uploadedBytes: uploadedBytes)
                transmit = {
                    let receipt = try await self.api.officialSend(fields: fields, multipart: multipart, context: context,
                        store: session.store, browser: session.webView)
                    return receipt.messageID
                }
            }
            try checkSendContext()
            failureStage = "提交发送"
            if var progress = uploadProgress[id] { progress.awaitingSend = true; uploadProgress[id] = progress }
            guard outboxStore.update(id, { $0.postStarted = true; $0.sendDiagnostic = sendDiagnostic }) else { throw MailFailure.response }
            postStarted = true
            let acknowledgedID = try await transmit()
            guard finishAcknowledgedSend(item, messageID: acknowledgedID, context: context) else { return }
            if let source = item.replySource {
                markMessageReplied(source.key, id: source.id, threadID: source.threadID)
            } else if let replyID = item.replyToMessageID {
                markMessageReplied("", id: replyID)
            }
            guard acceptsContextAction(accountID: account.id, lifetime: sendLifetime),
                  MailInlineImageSend.sameContext(sessions[account.id], expected: context) else { return }
            let cloudIDs = Set((item.cloudDraftIDs ?? []) + (item.serverDraft.map { [$0.id] } ?? []))
            var cleanupFailed = false
            for draftID in cloudIDs {
                do { try checkSendContextAfterAcknowledgement(accountID: account.id, context: context, lifetime: sendLifetime)
                    try await api.removeDraftCopy(draftID, context: context, store: session.store, browser: session.webView)
                } catch { cleanupFailed = true }
            }
            if cleanupFailed { status = "邮件已发送；部分 Zoho 草稿副本未能清理" }
            refreshVisibleConversationAfterSend(conversationFence)
            // Archive only after the server acknowledged sending, never because
            // an item disappeared from the queue (it may have been cancelled).
            if let original = item.archiveAfterSend,
               original.accountID == account.id, original.remoteID == context.remoteID,
               original.origin == context.origin {
                perform(.archive, on: [original], quiet: true)
            }
            Task { @MainActor in self.refresh(silent: true) }
        } catch {
            let failure = error as? MailFailure
            let imageFailure = error as? MailInlineImageSend.Failure
            let serverFailure = error as? MailServerRejection
            let uploadFailure = error as? MailUploadFailure
            let responseFailure = error as? MailUploadResponseFailure
            let officialFailure = error as? MailOfficialFailure
            let smtpFailure = error as? SMTPSendFailure
            if let smtpFailure { failureStage = smtpFailure.stage.rawValue }
            let rejected = smtpFailure.map { !$0.acceptanceUncertain } ?? (!postStarted || imageFailure != nil || serverFailure?.definitelyRejected == true || (failure.map { [.auth, .rate, .rejected, .folder].contains($0) } ?? false))
            let localFailure = (error as? OutboxAttachmentError)?.errorDescription ?? (error as? MailTrackingFailure)?.errorDescription
            let providerFailure = officialFailure?.label ?? responseFailure?.label ?? serverFailure?.label ?? uploadFailure?.label
            let reason = smtpFailure?.label ?? localFailure ?? providerFailure ?? imageFailure?.label ?? failure?.label
            let failureLabel = failureStage + "：" + (reason ?? MailFailure.network.label)
            let saved = outboxStore.update(id) {
                $0.state = rejected ? "failed" : "uncertain"
                if smtpFailure != nil, rejected { $0.postStarted = false }
                $0.error = failureLabel
                $0.serverFailure = serverFailure
                $0.failureStage = failureStage
                $0.uploadDiagnostic = responseFailure?.diagnostic
            }
            if failure == .auth, !account.isIMAPSMTP {
                sendAuthVerifiedAccounts.remove(account.id)
                sendAuthRequiredAccounts.insert(account.id)
            }
            if !saved { status = outboxStore.persistenceError ?? "发送状态保存失败，请核对已发送邮件"; reloadOutbox(); return }
            reloadOutbox()
            status = rejected ? "发送失败：\(failureLabel)" : "发送结果未确认，请在发件箱核对后再重试"
        }
    }

    private func checkSendContextAfterAcknowledgement(accountID: String, context: MailboxSession, lifetime: UInt64) throws {
        guard acceptsContextAction(accountID: accountID, lifetime: lifetime),
              MailInlineImageSend.sameContext(sessions[accountID], expected: context) else { throw MailFailure.auth }
    }

    @discardableResult private func finishAcknowledgedSend(_ item: OutboxItem, messageID: String? = nil, context: MailboxSession? = nil) -> Bool {
        guard outboxStore.update(item.id, {
            $0.state = "sent"; $0.error = nil; $0.sentMessageID = messageID
            // A manual reconciliation has no transport timestamp. Never invent
            // one from queue creation or the time the user confirms delivery.
            if let context, context.accountID == item.accountID {
                $0.sentAt = Date(); $0.sentRemoteID = context.remoteID; $0.sentOrigin = context.origin
                $0.atlasQuoteAttachmentVerified = item.atlasQuoteAttachmentVerified
            }
        }) else {
            reloadOutbox(); status = "服务器已接收邮件，但本机状态保存失败。请勿重试，请先核对已发送邮件。"
            return false
        }
        if let draftID = item.draftID { try? draftStore.remove(draftID) }
        if let source = item.forwardOf { markMessageForwarded(source) }
        if item.trackingEnabled == true { tracking.acknowledged(item.id, messageID: messageID) }
        outboxStore.releaseAttachments(item.id)
        // Keep a durable terminal receipt: missing queue data is never success.
        _ = outboxStore.update(item.id) { $0.html = "" }
        sendAuthVerifiedAccounts.insert(item.accountID)
        sendAuthRequiredAccounts.remove(item.accountID)
        reloadOutbox(); draftsVersion += 1; status = "邮件已发送"
        if context != nil {
            NotificationCenter.default.post(name: Notification.Name("AtlasConfirmedMailReply"), object: item.replySource?.key ?? "")
        }
        if item.atlasQuote != nil && context != nil {
            NotificationCenter.default.post(name: .atlasQuoteAcknowledged, object: nil)
        }
        return true
    }

    // MARK: - Menu commands

    func activeMessage() -> MailMessage? {
        if let activeKey, let message = messageStore[activeKey] { return message }
        if let row = rows.first(where: { selectedKeys.contains($0.key) }) { return row }
        return rows.first
    }

    func selectedMessages() -> [MailMessage] {
        let selected = rows.filter { selectedKeys.contains($0.key) }
        if !selected.isEmpty { return selected }
        if let activeKey, let message = messageStore[activeKey] { return [message] }
        return []
    }

    var isDraftsScope: Bool {
        if scope.kind == .folder, let folderID = scope.folderID, let accountID = scope.accountID {
            return folders(accountID).first { $0.id == folderID }?.systemName == "Drafts"
        }
        return false
    }

    func selectAllDrafts() {
        let drafts: [MailDraft]
        if let accountID = scope.accountID {
            drafts = draftStore.all(accounts: [accountID])
        } else {
            drafts = draftStore.all(accounts: Set(accounts.map { $0.id }))
        }
        selectedDraftIDs = Set(drafts.map { $0.id })
    }

    func clearDraftSelection() {
        selectedDraftIDs = []
        selectedKeys = []
    }

    @discardableResult func deleteDraft(_ draft: MailDraft) -> Bool {
        if let item = outboxStore.all().first(where: { ($0.draftID == draft.id || $0.id == draft.queuedItemID) && !["sent", "cancelled"].contains($0.state) }) {
            guard ["queued", "failed"].contains(item.state) else {
                status = "邮件正在发送或待核对，请先在发件箱处理"
                return false
            }
            if outboxStore.cancel(item.id) {
                outboxStore.releaseAttachments(item.id)
                reloadOutbox()
            }
        }
        try? draftStore.remove(draft.id)
        selectedDraftIDs.remove(draft.id)
        draftsVersion += 1
        status = "已删除草稿"
        return true
    }

    func deleteSelectedDrafts() {
        let allDrafts = draftStore.all(accounts: Set(accounts.map(\.id)))
        let byID = Dictionary(uniqueKeysWithValues: allDrafts.map { ($0.id, $0) })
        var count = 0
        for id in Array(selectedDraftIDs) {
            if let draft = byID[id] {
                if deleteDraft(draft) { count += 1 }
            } else {
                try? draftStore.remove(id)
                selectedDraftIDs.remove(id)
                count += 1
            }
        }
        draftsVersion += 1
        if count > 0 { status = "已删除 \(count) 封草稿" }
    }

    /// Strip `data-ml-signature` and `data-ml-quote` sections from HTML,
    /// then return trimmed plain text of the remaining authored body.
    func authoredPlainText(from html: String) -> String {
        MailHTML.authoredPlainText(from: html)
    }

    func deleteEmptyDrafts() {
        let drafts: [MailDraft]
        if let accountID = scope.accountID {
            drafts = draftStore.all(accounts: [accountID])
        } else {
            drafts = draftStore.all(accounts: Set(accounts.map { $0.id }))
        }
        var count = 0
        for draft in drafts {
            let hasTo = !draft.to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasCc = !draft.cc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasSubject = !draft.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasFiles = !draft.files.isEmpty
            // Check body, excluding signature and quote sections
            let isBodyEmpty: Bool
            if let html = draft.htmlBody, !html.isEmpty {
                isBodyEmpty = MailHTML.authoredPlainText(from: html).isEmpty
            } else {
                var plainBody = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
                if let sig = draft.managedSignature?.text, !sig.isEmpty {
                    plainBody = plainBody.replacingOccurrences(of: sig.trimmingCharacters(in: .whitespacesAndNewlines), with: "")
                }
                isBodyEmpty = plainBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            // Reply/forward fields are filled in automatically: an untouched reply
            // has recipients and "Re:" subject but nothing the user wrote. A forward
            // carries the original attachments, so it counts as blank until it is
            // addressed.
            let blank: Bool
            switch ComposeMode(rawValue: draft.mode) ?? .new {
            case .reply, .replyAll: blank = isBodyEmpty && !hasFiles
            case .forward: blank = isBodyEmpty && !hasTo && !hasCc
            case .new, .edit: blank = !hasTo && !hasCc && !hasSubject && !hasFiles && isBodyEmpty
            }
            let open = Set(composeControllers.map(\.model.draft.id) + [inlineReplyModel?.draft.id].compactMap { $0 })
            guard draft.state == "editing", draft.queuedItemID == nil, draft.cloudID == nil, !open.contains(draft.id) else { continue }
            if blank {
                try? draftStore.remove(draft.id)
                count += 1
            }
        }
        if count > 0 {
            selectedDraftIDs = []
            draftsVersion += 1
            status = "已清理 \(count) 封空白草稿"
        } else {
            status = "没有需要清理的空白草稿"
        }
    }

    func markMessageReplied(_ key: String, id: String? = nil, threadID: String? = nil) {
        let msg = messageStore[key]
        let realID = id ?? msg?.id ?? ""
        let realThreadID = threadID ?? msg?.threadID
        if !key.isEmpty || !realID.isEmpty {
            repliedStore.markReplied(key: key, id: realID, threadID: realThreadID)
        }
        var updatedMessages: [MailMessage] = []
        if var m = msg {
            m.status2 = m.forwarded ? "3" : "1"
            messageStore[key] = m
            updatedMessages.append(m)
        }
        for i in rows.indices {
            if rows[i].key == key ||
               (!realID.isEmpty && rows[i].id == realID) ||
               (realThreadID != nil && rows[i].threadID == realThreadID) {
                rows[i].status2 = rows[i].forwarded ? "3" : "1"
            }
        }
        if !updatedMessages.isEmpty, let accountID = updatedMessages.first?.accountID {
            cache.store(updatedMessages, account: accountID, replace: false)
        }
    }

    func markMessageForwarded(_ source: MailMessage) {
        guard accounts.contains(where: { $0.id == source.accountID }), Trust.accountOrigin(source.origin),
              Trust.numericID(source.remoteID) != nil, Trust.numericID(source.id) != nil else { return }
        repliedStore.markForwarded(key: source.key, id: source.id)
        func matches(_ message: MailMessage) -> Bool {
            message.accountID == source.accountID && message.remoteID == source.remoteID &&
            message.origin == source.origin && message.id == source.id
        }
        var updated: [MailMessage] = []
        for (key, var message) in messageStore where matches(message) {
            repliedStore.applyStatus(to: &message)
            messageStore[key] = message; updated.append(message)
        }
        if updated.isEmpty { var original = source; repliedStore.applyStatus(to: &original); updated = [original] }
        cache.store(updated, account: source.accountID, replace: false)
        if var current = detail, matches(current.message) {
            repliedStore.applyStatus(to: &current.message); detail = current
        }
        for index in threadRows.indices where matches(threadRows[index]) { repliedStore.applyStatus(to: &threadRows[index]) }
        for (key, var current) in threadDetails where matches(current.message) {
            repliedStore.applyStatus(to: &current.message); threadDetails[key] = current
        }
        rebuildRows()
    }

    func selectAllRows() {
        if isDraftsScope {
            selectAllDrafts()
            return
        }
        selectedKeys = Set(rows.map { $0.key })
    }
    func archiveSelection() { perform(.archive, on: selectedMessages()) }
    func unarchiveSelection() { perform(.unarchive, on: selectedMessages()) }
    func deleteSelection() {
        if isDraftsScope && !selectedDraftIDs.isEmpty {
            deleteSelectedDrafts()
            return
        }
        perform(.trash, on: selectedMessages())
    }
    func markReadSelection(_ unread: Bool) { perform(unread ? .unread : .read, on: selectedMessages()) }
    func flagSelection() {
        guard let message = activeMessage() else { return }
        toggleFlag(message)
    }
    func replyActive() {
        guard let message = activeMessage() else { return }
        if let detail, detail.message.key == message.key { composeReply(detail, mode: .reply); return }
        open(message)
        Task { @MainActor in
            for _ in 0..<40 {
                if let detail = self.detail, detail.message.key == message.key { self.composeReply(detail, mode: .reply); return }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }
    func forwardActive() {
        guard let message = activeMessage() else { return }
        if let detail, detail.message.key == message.key { composeReply(detail, mode: .forward); return }
        open(message)
        Task { @MainActor in
            for _ in 0..<40 {
                if let detail = self.detail, detail.message.key == message.key { self.composeReply(detail, mode: .forward); return }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }
    func nextMessage(_ delta: Int) {
        guard !rows.isEmpty else { return }
        let index = activeConversationIndex() ?? -1
        let next = min(rows.count - 1, max(0, index + delta))
        selectedKeys = [rows[next].key]
        open(rows[next], preferLatest: true)
    }

    // MARK: - Fixture data (tests only)

    #if MAIL_LITE_TESTS

    func seedFixture() {
        guard messageStore.isEmpty else { return }
        let subjects = ["设计评审：Aurora 导航层级", "本周发布清单", "Re: 合同附件（第 3 版）", "订阅确认 · Northwind Studio",
                        "周五午餐", "Your invoice is ready", "团队周报 42", "Re: 字体授权问题", "新的品牌指南",
                        "欢迎使用 Mail Lite", "客户反馈汇总", "Re: 时间线确认"]
        let senders = ["林知遥", "Northwind Design", "Marta Ruiz", "Zoho Mail", "陈默", "Stripe", "周岚", "Type Foundry", "Brand Team", "Mail Lite", "客户成功组", "Alex Chen"]
        for (index, account) in accounts.enumerated() {
            var folders = [
                MailFolder(id: "500", name: "Inbox", path: "/Inbox", type: "Inbox"),
                MailFolder(id: "501", name: "Drafts", path: "/Drafts", type: "Drafts"),
                MailFolder(id: "502", name: "Sent", path: "/Sent", type: "Sent"),
                MailFolder(id: "503", name: "Snoozed", path: "/Snoozed", type: "Snoozed"),
                MailFolder(id: "504", name: "Trash", path: "/Trash", type: "Trash"),
                MailFolder(id: "505", name: "Spam", path: "/Spam", type: "Spam"),
                MailFolder(id: "506", name: "Studio", path: "/Studio", type: "Folder"),
                MailFolder(id: "507", name: "Receipts", path: "/Receipts", type: "Folder")
            ]
            folders[0].unread = 4 + index * 3
            let context = MailboxSession(accountID: account.id, remoteID: index == 0 ? "101" : "202",
                                         email: account.name,
                                         origin: URL(string: "https://mail.zoho.com")!, folders: folders,
                                         addresses: [account.name])
            sessions[account.id] = context
            foldersByAccount[account.id] = folders
            for item in 0..<26 {
                let date = Date().addingTimeInterval(-Double(item) * 3600 - Double(index) * 900)
                #if ATLAS_PREVIEW
                let atlasSubject = item < 4 ? "Atlas 测试询盘（\(index + 1)-\(item + 1)）" : subjects[(item + index) % subjects.count]
                #else
                let atlasSubject = subjects[(item + index) % subjects.count]
                #endif
                let row: [String: Any] = [
                    "messageId": "\(1000 + item + index * 100)", "folderId": "500",
                    "receivedTime": String(Int(date.timeIntervalSince1970 * 1000)),
                    "subject": atlasSubject,
                    "sender": senders[(item + index * 2) % senders.count],
                    "summary": "这是用于界面验收的本地测试正文，未连接真实邮箱。所有数据仅存在于本次运行的临时目录。",
                    "status": item < 5 ? "0" : "1", "hasAttachment": item % 4 == 0,
                    "threadId": item % 6 == 0 ? "900" : "0",
                    "isPinned": item == 2, "flagid": item % 7 == 0 ? "important" : "flag_not_set"
                ]
                if let message = MailMessage.parse(row, accountID: account.id, remoteID: context.remoteID,
                                                   folderID: "500", origin: context.origin) {
                    messageStore[message.key] = message
                }
            }
        }
        for account in accounts {
            if let context = sessions[account.id] {
                cache.store(context)
            }
        }
        labelsByAccount[accounts[0].id] = [MailLabel(id: "701", name: "设计", color: "#5B6CFF"),
                                           MailLabel(id: "702", name: "待办", color: "#F5A623")]
        labelsByAccount[accounts[1].id] = [MailLabel(id: "703", name: "个人", color: "#22B07D")]
        readyAccounts = accounts.count
        totalAccounts = accounts.count
        rebuildRows()
        status = "本地演示数据 · 不会访问网络"
    }

    private func fixtureSession(_ account: MailAccount) -> MailboxSession? { sessions[account.id] }

    private func fixtureDetail(_ message: MailMessage) -> MailDetail {
        #if ATLAS_PREVIEW
        if message.subject.hasPrefix("Atlas 测试询盘"), let number = Int(message.id) {
            let selector = number % 100
            if selector == 3 {
                return MailDetail(message: message, from: "Jordan Reed <jordan@northfield.example>",
                    to: "sales@inbox.example", cc: "", replyTo: "", html: """
                    <p>Could you send information on an HDPE pipe shredder, 300 kg/h?</p>
                    <p>Best regards,<br>Jordan Reed | Plant Technical Manager<br>Northfield Equipment, Inc.<br>
                    Work Cell: +1 (202) 555-0132<br>www.northfield.example</p>
                    """, attachments: [], inline: [])
            }
            let site = ["alpha.example", "beta.example", "gamma.example"][selector % 3]
            let contents = [
                "Name: Lina Park", "Company: Northfield Materials", "Email: lina@buyer.example",
                "Subject: PET bottle pre-washer", "Your message: We need a single pre-washer for PET bottles, 500 kg/h.",
                "This form submitted at: https://www.\(site)/contact/"
            ].map { "<p>\($0)</p>" }.joined()
            return MailDetail(message: message, from: "Website Forms <no-reply@forms.example>",
                              to: "sales@inbox.example", cc: "", replyTo: "lina@buyer.example", html: contents,
                              attachments: [], inline: [])
        }
        #endif
        let html = """
        <p>你好，</p><p>这是一封用于界面验证的本地邮件，正文来自内置夹具，不包含任何真实邮件内容。</p>
        <p>新的阅读器使用独立、禁脚本的 WebKit 文档渲染白名单 HTML，外部图片需要显式加载。</p>
        <p>谢谢！<br/>\(message.sender)</p>
        """
        var detail = MailDetail(message: message, from: "\(message.sender) <design@northwind.studio>",
                          to: "mira@aurora.mail", cc: "", replyTo: "", html: html,
                          attachments: message.attachment ? [MailAttachment(id: "1", name: "brief.pdf", size: 248_000, cid: "")] : [],
                          inline: [])
        if CommandLine.arguments.contains("--source-ip-preview") {
            detail.sourceIP = MailSourceIP.parse(["Received": "from fixture.example ([67.195.1.2]) by example.test; local fixture"])
        }
        return detail
    }
    #else
    func seedFixture() {}
    private func fixtureSession(_ account: MailAccount) -> MailboxSession? { nil }
    private func fixtureDetail(_ message: MailMessage) -> MailDetail {
        MailDetail(message: message, from: message.sender, to: "", cc: "", replyTo: "", html: "", attachments: [], inline: [])
    }
    #endif
}

extension AppState {
    func atlasHistoryPage(_ account: MailAccount, _ context: MailboxSession, _ folder: MailFolder, start: Int) async throws -> InboxPage {
        guard !fixture, !stopped, accounts.contains(where: { $0.id == account.id }), context.accountID == account.id else { throw MailFailure.auth }
        if account.isIMAPSMTP {
            let (config, secret) = try imapCredentials(for: account)
            return try await IMAPClient.fetchMessages(account: account, context: context, folder: folder, config: config, password: secret, start: start, filter: 0)
        }
        let web = session(account)
        return try await api.messages(context: context, folder: folder, store: web.store, browser: web.webView, start: start)
    }
    func atlasReadOnlyBody(_ message: MailMessage, context: MailboxSession) async throws -> MailDetail {
        guard !fixture, !stopped, context.accountID == message.accountID, context.remoteID == message.remoteID,
              context.origin == message.origin, let account = accounts.first(where: { $0.id == message.accountID }) else { throw MailFailure.auth }
        if let result = cache.detail(message), Self.sameReadingIdentity(result.message, message) { return result }
        if account.isIMAPSMTP {
            let (config, secret) = try imapCredentials(for: account)
            let folder = try Self.imapSourceFolder(for: message, in: context)
            return try await IMAPClient.fetchDetail(message: message, folder: folder, config: config, password: secret).detail
        }
        if let credential = oauthCredential(for: account) {
            return try await api.oauthDetail(message, credential: credential)
        }
        let web = session(account)
        try await web.ready()
        return try await api.detail(message, store: web.store, browser: web.webView)
    }
    func atlasScanTodayReplies(now: Date, links: [AtlasLink], inquiryDates: [UUID: Date],
                               inquiries: [AtlasInquiry] = [],
                               previous: AtlasReplyEvidence?,
                               progress: @MainActor (AtlasReplySnapshot) -> Void = { _ in }) async -> AtlasReplySnapshot {
        let day = AtlasBeijing.day(for: now)
        let currentAccounts = accounts
        let expected = Set(currentAccounts.map(\.id))
        var checked = Set<String>()
        var observed = [AtlasSentReply]()
        var historical = [AtlasSentReply]()
        var originals: [String: [String: Set<String>]] = [:]
        var threads: [String: [String: Set<String>]] = [:]
        let lifetime = syncLifetime

        let accountsByInquiry = Dictionary(grouping: links, by: \.inquiry).mapValues { Set($0.map(\.account)) }
        var recipientInquiries: [String: [String: [AtlasInquiryRef]]] = [:]
        for inquiry in inquiries where !inquiry.email.isEmpty {
            let email = inquiry.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !email.isEmpty else { continue }
            let ref = AtlasInquiryRef(id: inquiry.id, created: inquiry.created)
            for acc in accountsByInquiry[inquiry.id] ?? [] {
                recipientInquiries[acc, default: [:]][email, default: []].append(ref)
            }
            recipientInquiries["", default: [:]][email, default: []].append(ref)
        }
        func matchesKnownInquiry(account: String, recipients: Set<String>, date: Date) -> Bool {
            guard !recipients.isEmpty else { return false }
            let cutoff = date.addingTimeInterval(300)
            for email in recipients {
                if let refs = recipientInquiries[account]?[email], refs.contains(where: { $0.created <= cutoff }) { return true }
                if let refs = recipientInquiries[""]?[email], refs.contains(where: { $0.created <= cutoff }) { return true }
            }
            return false
        }

        func recordOriginal(_ message: MailMessage, _ detail: MailDetail?) {
            for id in AtlasSentReply.ids(detail?.rfcMessageID ?? message.imapMessageID) {
                originals[message.accountID, default: [:]][id, default: []].insert(message.key)
            }
            if let thread = message.threadID, !thread.isEmpty, thread != "0" {
                threads[message.accountID, default: [:]][thread, default: []].insert(message.key)
            }
        }

        for link in links {
            if link.stableID.hasPrefix("rfc:"),
               let prefix = link.stableID.dropFirst(4).firstIndex(of: ":"),
               let end = link.stableID[link.stableID.index(after: prefix)...].firstIndex(of: ">") {
                for id in AtlasSentReply.ids(String(link.stableID[link.stableID.index(after: prefix)...end])) {
                    originals[link.account, default: [:]][id, default: []].insert(link.key)
                }
            }
            if let cached = threadDetails[link.key] ?? messageStore[link.key].flatMap({ cache.detail($0) }),
               cached.message.key == link.key, cached.message.accountID == link.account {
                recordOriginal(cached.message, cached)
            } else if let message = messageStore[link.key], message.accountID == link.account {
                recordOriginal(message, nil)
            }
            // Seed historical replies from CRM-linked Sent messages even when headers/details
            // are not cached, so follow-ups to earlier-replied inquiries never appear as first replies.
            if let message = messageStore[link.key], message.accountID == link.account,
               let sentID = sessions[link.account]?.sent?.id, message.folderID == sentID,
               message.date < day.start {
                let cached = threadDetails[link.key] ?? cache.detail(message)
                var ids: Set<String> = ["remote:" + message.id]
                for id in AtlasSentReply.ids(cached?.rfcMessageID ?? message.imapMessageID) { ids.insert("rfc:" + id) }
                let parents = AtlasSentReply.ids(cached?.rfcInReplyTo ?? message.imapReplyHeader)
                    .union(AtlasSentReply.ids(cached?.rfcReferences ?? message.imapReferenceHeader))
                let recipients = Set(MailAddresses.extract(cached.map { $0.to + "," + $0.cc } ?? (message.recipientHeader ?? "")).map { $0.lowercased() })
                historical.append(.init(account: link.account, date: message.date, identifiers: ids,
                                        sourceKeys: [link.key], parentIDs: parents,
                                        threadID: message.threadID, recipients: recipients))
            }
        }

        var unknownLocalIDs = Set<String>()
        var recordedLocal = Set<String>()
        func recordNewLocalReceipts(through cutoff: Date) {
            for item in outboxStore.all() where item.state == "sent" && item.forwardOf == nil {
                guard expected.contains(item.accountID), let date = item.sentAt, date <= cutoff,
                      recordedLocal.insert(item.id).inserted else { continue }
                let recipients = Set(MailAddresses.extract(item.to + "," + item.cc).map { $0.lowercased() })
                let isThreadedReply = item.replySource != nil || item.replyToMessageID != nil || !AtlasSentReply.ids(item.inReplyTo).isEmpty
                let isInquiryReply = matchesKnownInquiry(account: item.accountID, recipients: recipients, date: date)
                guard isThreadedReply || isInquiryReply else { continue }
                var ids: Set<String> = ["local:" + item.id]
                if let rfc = AtlasSentReply.ids(item.sentMessageID).first { ids.insert("rfc:" + rfc) }
                else if let remote = item.sentMessageID, !remote.isEmpty { ids.insert("remote:" + remote) }
                else if day.contains(date) { unknownLocalIDs.insert(item.accountID) }
                let reply = AtlasSentReply(account: item.accountID, date: date, identifiers: ids,
                                           sourceKeys: Set(item.replySource.map { [$0.key] } ?? []),
                                           parentIDs: AtlasSentReply.ids(item.inReplyTo), threadID: item.replySource?.threadID,
                                           recipients: recipients)
                if day.contains(date) { observed.append(reply) }
                else if date < day.start { historical.append(reply) }
            }
        }

        func headerReply(_ message: MailMessage, _ replyHeader: String?, _ referenceHeader: String?, _ idHeader: String?, _ recipientHeader: String?) -> AtlasSentReply? {
            let subject = message.subject.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !subject.hasPrefix("fwd:"), !subject.hasPrefix("fw:") else { return nil }
            let parents = AtlasSentReply.ids(replyHeader).union(AtlasSentReply.ids(referenceHeader))
            let recipients = Set(MailAddresses.extract(recipientHeader ?? "").map { $0.lowercased() })
            guard !parents.isEmpty || matchesKnownInquiry(account: message.accountID, recipients: recipients, date: message.date) else { return nil }
            let ids = Set(["remote:" + message.id] + AtlasSentReply.ids(idHeader).map { "rfc:" + $0 })
            return .init(account: message.accountID, date: message.date, identifiers: ids, sourceKeys: [message.key],
                         parentIDs: parents, threadID: message.threadID, recipients: recipients)
        }

        let linkIDs = Dictionary(grouping: links, by: \.account).mapValues { rows in
            Dictionary(grouping: rows, by: \.key).mapValues { Set($0.map(\.inquiry)) }
        }

        let earliest = links.reduce(into: inquiryDates) { dates, link in
            if let date = dates[link.inquiry] { dates[link.inquiry] = min(date, link.date) }
        }
        recordNewLocalReceipts(through: now)

        func snapshot(refreshLocal: Bool = false) -> AtlasReplySnapshot {
            let valid = Set(accounts.map(\.id)).filter { acceptsLifetimeReply(accountID: $0, lifetime: lifetime) }
            let cutoff = Date()
            if refreshLocal { recordNewLocalReceipts(through: cutoff) }
            let checkedNow = checked.intersection(valid).subtracting(unknownLocalIDs)
            let evidence = AtlasReplyEvidence(day: day, lifetime: lifetime, expectedAccounts: expected,
                                              observed: observed, historical: historical, unknownLocalAccounts: unknownLocalIDs,
                                              firstVerifiedThrough: !expected.isEmpty && expected.isSubset(of: checkedNow) ? now : nil)
                .retaining(previous, checked: checkedNow, valid: valid)
            let result = evidence.normalized(through: cutoff)
            let verifiedFirst = AtlasReplyEvidence.verifiableFirstDates(earliest, day: day, through: evidence.firstVerifiedThrough)
            let buckets = AtlasReplyBuckets.classify(result.linked, today: day, links: linkIDs, originals: originals,
                                                     threads: threads, verifiedFirst: verifiedFirst,
                                                     verifiedThrough: evidence.firstVerifiedThrough ?? .distantPast,
                                                     recipientInquiries: recipientInquiries)
            return .init(day: day, replies: result.replies, checkedAccounts: checkedNow,
                         expectedAccounts: expected.intersection(accounts.map(\.id)), buckets: buckets, evidence: result.evidence)
        }
        func publish() {
            if !Task.isCancelled { progress(snapshot()) }
        }

        if !fixture {
            let cachedDetails = Set(cache.detailKeys())
            let knownMessages = Array(messageStore.values)
            var seededAccounts = Set<String>()
            func recordCachedSent(_ account: MailAccount, _ context: MailboxSession, _ sent: MailFolder) {
                guard seededAccounts.insert(account.id).inserted else { return }
                for message in knownMessages where message.date < day.end && message.accountID == account.id &&
                    message.remoteID == context.remoteID && message.origin == context.origin && message.folderID == sent.id {
                    let detail = threadDetails[message.key] ?? (cachedDetails.contains(message.key) ? cache.detail(message) : nil)
                    let recipients = detail.map { $0.to + "," + $0.cc } ?? message.recipientHeader
                    if let reply = headerReply(message, message.imapReplyHeader ?? detail?.rfcInReplyTo,
                                               message.imapReferenceHeader ?? detail?.rfcReferences,
                                               message.imapMessageID ?? detail?.rfcMessageID,
                                               recipients) {
                        if day.contains(message.date) { observed.append(reply) }
                        else { historical.append(reply) }
                    }
                }
            }
            for account in currentAccounts {
                if let context = sessions[account.id], let sent = context.sent {
                    recordCachedSent(account, context, sent)
                }
            }
            publish()
            var pendingHistory: [(MailAccount, MailMessage)] = []

            func providerHeaders(_ account: MailAccount, _ message: MailMessage) async throws -> [String: String] {
                if let credential = oauthCredential(for: account) {
                    return try await api.oauthHeaders(message, credential: credential)
                }
                let web = session(account)
                return try await api.headers(message, store: web.store, browser: web.webView)
            }

            for account in currentAccounts {
                guard !Task.isCancelled, acceptsLifetimeReply(accountID: account.id, lifetime: lifetime) else { continue }
                do {
                    let context = try await mailbox(account)
                    guard let sent = context.sent else { continue }
                    recordCachedSent(account, context, sent)
                    var start = 1, complete = false, missingHeaders = false
                    var generation: UInt32?
                    var seen = Set<String>()
                    let imapCredentials = account.isIMAPSMTP ? try self.imapCredentials(for: account) : nil
                    for _ in 0..<12 {
                        try Task.checkCancellation()
                        let page: InboxPage
                        if let (config, secret) = imapCredentials {
                            page = try await IMAPClient.fetchMessages(account: account, context: context, folder: sent,
                                                                      config: config, password: secret, start: start,
                                                                      sentSince: day.start.addingTimeInterval(-172800))
                        } else {
                            page = try await atlasHistoryPage(account, context, sent, start: start)
                        }
                        guard page.remoteID == context.remoteID, page.folderID == sent.id,
                              page.messages.allSatisfy({ $0.accountID == account.id && $0.remoteID == context.remoteID &&
                                                          $0.origin == context.origin && $0.folderID == sent.id }),
                              acceptsLifetimeReply(accountID: account.id, lifetime: lifetime) else { throw MailFailure.response }
                        if start == 1 { generation = page.imapUIDValidity }
                        else if generation != page.imapUIDValidity { throw MailFailure.response }
                        let messages = page.messages.filter { seen.insert($0.key).inserted }
                        for message in messages where message.date < day.end {
                            let today = message.date >= day.start
                            var replyHeader = message.imapReplyHeader
                            var referenceHeader = message.imapReferenceHeader
                            var idHeader = message.imapMessageID
                            var recipientHeader = message.recipientHeader
                            if !today && replyHeader == nil {
                                // Only inspect older provider headers on an already-linked thread, or match via known recipient header without network fetch.
                                if let thread = message.threadID, threads[account.id]?[thread] != nil {
                                    pendingHistory.append((account, message))
                                } else if let reply = headerReply(message, nil, nil, idHeader, recipientHeader) {
                                    historical.append(reply)
                                }
                                continue
                            }
                            try Task.checkCancellation()
                            if replyHeader == nil {
                                do {
                                    let fields = try await providerHeaders(account, message)
                                    guard !fields.isEmpty else { throw MailFailure.response }
                                    replyHeader = fields["in-reply-to"]
                                    referenceHeader = fields["references"]
                                    idHeader = fields["message-id"]
                                    let headerRecipients = [fields["to"], fields["cc"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
                                    if !headerRecipients.isEmpty { recipientHeader = headerRecipients }
                                } catch { if today { missingHeaders = true }; continue }
                            }
                            if let reply = headerReply(message, replyHeader, referenceHeader, idHeader, recipientHeader) {
                                if today {
                                    observed.append(reply)
                                    publish()
                                }
                                else { historical.append(reply) }
                            }
                        }
                        if !page.more || (!account.isIMAPSMTP && !messages.isEmpty && messages.allSatisfy({ $0.date < day.start })) {
                            complete = true; break
                        }
                        guard page.next > start, !messages.isEmpty else { throw MailFailure.response }
                        start = page.next
                    }
                    if complete && !missingHeaders && !unknownLocalIDs.contains(account.id) { checked.insert(account.id) }
                } catch {}
                publish()
            }

            // Older server lookups can be slow; never make today's confirmed counts wait for them.
            for (account, message) in pendingHistory {
                guard !Task.isCancelled else { break }
                guard acceptsLifetimeReply(accountID: account.id, lifetime: lifetime) else { continue }
                if let fields = try? await providerHeaders(account, message) {
                    let headerRecipients = [fields["to"], fields["cc"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
                    let recipients = headerRecipients.isEmpty ? message.recipientHeader : headerRecipients
                    if let reply = headerReply(message, fields["in-reply-to"], fields["references"], fields["message-id"], recipients) {
                        historical.append(reply)
                        publish()
                    }
                }
            }
        }
        return snapshot(refreshLocal: true)
    }

    func atlasConfirmedReplyKeys(in links: [AtlasLink]) -> Set<String> {
        Set(links.compactMap { link in
            if repliedStore.isRepliedExactly(key: link.key) { return link.key }
            guard let message = messageStore[link.key], message.accountID == link.account else { return nil }
            if message.replied || repliedStore.isReplied(key: link.key, id: message.id, threadID: message.threadID) {
                return link.key
            }
            if sessions[link.account]?.sent?.id == message.folderID { return link.key }
            return nil
        })
    }
    func atlasConfirmedSentRecipients() -> [String: [String: Date]] {
        var latestByAccount: [String: [String: Date]] = [:]
        func record(accountID: String, addresses: [String], date: Date) {
            for raw in addresses {
                let email = raw.lowercased()
                if let existing = latestByAccount[accountID]?[email], existing >= date { continue }
                latestByAccount[accountID, default: [:]][email] = date
            }
        }
        for item in outboxStore.all() where item.state == "sent" {
            let date = item.sentAt ?? item.createdAt
            let recipients = MailAddresses.extract(item.to + "," + item.cc)
            record(accountID: item.accountID, addresses: recipients, date: date)
        }
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        let cachedKeys = Set(cache.detailKeys())
        for message in messageStore.values {
            guard let sentID = sessions[message.accountID]?.sent?.id, message.folderID == sentID else { continue }
            let detail = threadDetails[message.key] ?? ((message.date >= cutoff && cachedKeys.contains(message.key)) ? cache.detail(message) : nil)
            let rawRecipients = detail.map { $0.to + "," + $0.cc } ?? (message.recipientHeader ?? "")
            let recipients = MailAddresses.extract(rawRecipients)
            record(accountID: message.accountID, addresses: recipients, date: message.date)
        }
        return latestByAccount
    }
    func atlasLatestThreadActivity(for links: [AtlasLink]) -> [UUID: Date] {
        var latestByThread: [String: Date] = [:]
        for message in messageStore.values {
            guard let tid = message.threadID, !tid.isEmpty, tid != "0" else { continue }
            let threadKey = "\(message.accountID)|\(tid)"
            if let existing = latestByThread[threadKey], existing >= message.date { continue }
            latestByThread[threadKey] = message.date
        }
        var replyDateBySourceKey: [String: Date] = [:]
        for item in outboxStore.all() where item.state == "sent" {
            if let key = item.replySource?.key, !key.isEmpty {
                let date = item.sentAt ?? item.createdAt
                if let existing = replyDateBySourceKey[key], existing >= date { continue }
                replyDateBySourceKey[key] = date
            }
        }
        var result: [UUID: Date] = [:]
        for link in links {
            var candidate: Date?
            if let replyDate = replyDateBySourceKey[link.key] {
                candidate = replyDate
            }
            if let msg = messageStore[link.key], let tid = msg.threadID, !tid.isEmpty, tid != "0",
               let latest = latestByThread["\(link.account)|\(tid)"],
               latest > link.date.addingTimeInterval(60) {
                if candidate == nil || latest > candidate! { candidate = latest }
            }
            if let candidate {
                if let existing = result[link.inquiry], existing >= candidate { continue }
                result[link.inquiry] = candidate
            }
        }
        return result
    }
    func atlasRememberLinkedMessages(_ rows: [MailMessage]) {
        for (id, messages) in Dictionary(grouping: rows, by: \.accountID) {
            let missing = messages.filter { messageStore[$0.key] == nil }
            for row in missing { messageStore[row.key] = row }
            if !missing.isEmpty { cache.store(missing, account: id, replace: false) }
        }
    }

    func atlasRecentUnrepliedEmails(
        accountIDs: Set<String>,
        links: [AtlasLink],
        inquiries: [AtlasInquiry],
        todayReplies: [AtlasSentReply],
        sentByAccount: [String: [String: Date]],
        now: Date,
        window: TimeInterval = 86_400
    ) -> [MailMessage] {
        guard !accountIDs.isEmpty else { return [] }
        var inboxFolderByAccount: [String: (folderID: String, remoteID: String, origin: URL)] = [:]
        var ownByAccount: [String: Set<String>] = [:]
        for account in accounts where accountIDs.contains(account.id) && !invalidatedAccounts.contains(account.id) {
            guard let context = sessions[account.id], let inbox = context.inbox else { continue }
            inboxFolderByAccount[account.id] = (inbox.id, context.remoteID, context.origin)
            var own = Set(context.addresses.map { $0.lowercased() })
            if !context.email.isEmpty { own.insert(context.email.lowercased()) }
            own.insert(account.name.lowercased())
            ownByAccount[account.id] = own
        }
        guard !inboxFolderByAccount.isEmpty else { return [] }

        let inquiryByID = Dictionary(uniqueKeysWithValues: inquiries.map { ($0.id, $0) })
        let linksByKey = Dictionary(grouping: links, by: \.key)
        var replySourceDate: [String: Date] = [:]
        var replyThreadDate: [String: Date] = [:]
        for item in outboxStore.all() where item.state == "sent" && item.forwardOf == nil {
            let date = item.sentAt ?? item.createdAt
            if let key = item.replySource?.key, !key.isEmpty {
                replySourceDate[key] = max(replySourceDate[key] ?? .distantPast, date)
            }
            if let tid = item.replySource?.threadID, !tid.isEmpty, tid != "0" {
                let k = "\(item.accountID)|\(tid)"
                replyThreadDate[k] = max(replyThreadDate[k] ?? .distantPast, date)
            }
        }
        var replyRecipientDate: [String: [String: Date]] = sentByAccount
        for reply in todayReplies {
            for key in reply.sourceKeys {
                replySourceDate[key] = max(replySourceDate[key] ?? .distantPast, reply.date)
            }
            if let tid = reply.threadID, !tid.isEmpty, tid != "0" {
                let k = "\(reply.account)|\(tid)"
                replyThreadDate[k] = max(replyThreadDate[k] ?? .distantPast, reply.date)
            }
            for email in reply.recipients {
                let lower = email.lowercased()
                replyRecipientDate[reply.account, default: [:]][lower] = max(
                    replyRecipientDate[reply.account]?[lower] ?? .distantPast,
                    reply.date
                )
            }
        }

        var result: [MailMessage] = []
        for message in messageStore.values {
            guard let inbox = inboxFolderByAccount[message.accountID],
                  message.folderID == inbox.folderID,
                  message.remoteID == inbox.remoteID,
                  message.origin == inbox.origin else { continue }
            guard AtlasBeijing.isRecentUnreplied(received: message.date, active: true, replied: false, now: now, window: window) else { continue }
            let fromRaw = message.fromAddress ?? ""
            let senderEmail = (MailAddresses.extract(fromRaw).first ?? MailAddresses.extract(message.sender).first ?? "").lowercased()
            if !senderEmail.isEmpty && ownByAccount[message.accountID]?.contains(senderEmail) == true { continue }
            if AtlasBeijing.isAutomatedNoise(subject: message.subject, from: fromRaw, sender: message.sender) { continue }

            var isReplied = message.replied || repliedStore.isRepliedExactly(key: message.key)
            if !isReplied, AtlasBeijing.isReplyTimestamp(replySourceDate[message.key], after: message.date) {
                isReplied = true
            }
            if !isReplied, let tid = message.threadID, !tid.isEmpty, tid != "0",
               AtlasBeijing.isReplyTimestamp(replyThreadDate["\(message.accountID)|\(tid)"], after: message.date) {
                isReplied = true
            }
            if !isReplied {
                let isForm = AtlasHistoryIntake.contains(AtlasHistoryIntake.forms, message.subject + " " + message.sender)
                if let linked = linksByKey[message.key]?.compactMap({ inquiryByID[$0.inquiry] }), !linked.isEmpty {
                    for inq in linked where !inq.email.isEmpty {
                        if AtlasBeijing.isReplyTimestamp(replyRecipientDate[message.accountID]?[inq.email.lowercased()], after: message.date) {
                            isReplied = true
                            break
                        }
                    }
                } else if !isForm, !senderEmail.isEmpty,
                          AtlasBeijing.isReplyTimestamp(replyRecipientDate[message.accountID]?[senderEmail], after: message.date) {
                    isReplied = true
                }
            }
            if !isReplied { result.append(message) }
        }
        return result.sorted { $0.date == $1.date ? $0.key < $1.key : $0.date > $1.date }
    }

    func atlasAwaitingFollowupReplies(
        inquiries: [AtlasInquiry],
        links: [AtlasLink],
        sentByAccount: [String: [String: Date]],
        todayReplies: [AtlasSentReply],
        now: Date = Date()
    ) -> [UUID: AtlasPendingCustomerReply] {
        let activeInquiries = inquiries.filter(\.active)
        guard !activeInquiries.isEmpty else { return [:] }
        let linksByInquiry = Dictionary(grouping: links, by: \.inquiry)
        let activeByID = Dictionary(uniqueKeysWithValues: activeInquiries.map { ($0.id, $0) })

        var excludedFoldersByAccount: [String: Set<String>] = [:]
        var ownAddressesByAccount: [String: Set<String>] = [:]
        for account in accounts {
            let excluded = Set(folders(account.id).filter {
                ["Sent", "Drafts", "Trash", "Spam"].contains($0.systemName ?? "")
            }.map(\.id))
            excludedFoldersByAccount[account.id] = excluded
            var own = Set((sessions[account.id]?.addresses ?? []).map { $0.lowercased() })
            if let email = sessions[account.id]?.email.lowercased(), !email.isEmpty { own.insert(email) }
            own.insert(account.name.lowercased())
            ownAddressesByAccount[account.id] = own
        }

        // Latest confirmed outgoing reply date per inquiry.
        var latestOutboundByInquiry: [UUID: Date] = [:]
        func recordOutbound(_ inquiryID: UUID, _ date: Date) {
            if let existing = latestOutboundByInquiry[inquiryID], existing >= date { return }
            latestOutboundByInquiry[inquiryID] = date
        }
        for row in activeInquiries where !row.email.isEmpty {
            let email = row.email.lowercased()
            let rowLinks = linksByInquiry[row.id] ?? []
            let linkedAccounts = Set(rowLinks.map(\.account))
            let candidateAccounts = linkedAccounts.isEmpty ? Set(sentByAccount.keys) : linkedAccounts
            for accID in candidateAccounts {
                if let sentDate = sentByAccount[accID]?[email], sentDate >= row.created.addingTimeInterval(-300) {
                    recordOutbound(row.id, sentDate)
                }
            }
        }
        let inquiryByLinkKey = Dictionary(grouping: links, by: \.key).mapValues { Set($0.map(\.inquiry)) }
        var inquiriesByThread: [String: Set<UUID>] = [:]
        var inquiriesByEmail: [String: [AtlasInquiry]] = [:]
        for row in activeInquiries {
            if !row.email.isEmpty {
                inquiriesByEmail[row.email.lowercased(), default: []].append(row)
            }
            for link in linksByInquiry[row.id] ?? [] {
                if let msg = messageStore[link.key], let tid = msg.threadID, !tid.isEmpty, tid != "0" {
                    inquiriesByThread["\(link.account)|\(tid)", default: []].insert(row.id)
                }
            }
        }
        for reply in todayReplies {
            for key in reply.sourceKeys {
                for id in inquiryByLinkKey[key] ?? [] { recordOutbound(id, reply.date) }
            }
            if let tid = reply.threadID, !tid.isEmpty, tid != "0" {
                for id in inquiriesByThread["\(reply.account)|\(tid)"] ?? [] { recordOutbound(id, reply.date) }
            }
            for email in reply.recipients {
                if let latest = (inquiriesByEmail[email] ?? []).filter({ $0.created <= reply.date.addingTimeInterval(300) }).max(by: { $0.created < $1.created }) {
                    recordOutbound(latest.id, reply.date)
                }
            }
        }
        // CRM links pointing at cached Sent messages confirm an outgoing reply even
        // when the sent message's full detail/recipient headers were never fetched.
        for link in links {
            guard activeByID[link.inquiry] != nil,
                  let msg = messageStore[link.key],
                  msg.accountID == link.account,
                  let sentID = sessions[link.account]?.sent?.id,
                  msg.folderID == sentID else { continue }
            recordOutbound(link.inquiry, msg.date)
        }

        // Gather newest incoming customer message per inquiry.
        var latestInboundByInquiry: [UUID: MailMessage] = [:]
        func considerInbound(_ message: MailMessage, for inquiryID: UUID) {
            guard let row = activeByID[inquiryID], message.date <= now.addingTimeInterval(300) else { return }
            guard message.date > row.created.addingTimeInterval(60) else { return }
            if let existing = latestInboundByInquiry[inquiryID] {
                if message.date > existing.date || (message.date == existing.date && message.unread && !existing.unread) {
                    latestInboundByInquiry[inquiryID] = message
                }
            } else {
                latestInboundByInquiry[inquiryID] = message
            }
        }

        for message in messageStore.values {
            if excludedFoldersByAccount[message.accountID]?.contains(message.folderID) == true { continue }
            let own = ownAddressesByAccount[message.accountID] ?? []
            let senderEmail = (message.fromAddress ?? MailAddresses.extract(message.sender).first ?? "").lowercased()
            if !senderEmail.isEmpty && own.contains(senderEmail) { continue }
            if message.replied || repliedStore.isRepliedExactly(key: message.key) { continue }

            var matched = Set<UUID>()
            if let ids = inquiryByLinkKey[message.key] { matched.formUnion(ids) }
            if let tid = message.threadID, !tid.isEmpty, tid != "0",
               let ids = inquiriesByThread["\(message.accountID)|\(tid)"] {
                matched.formUnion(ids)
            }
            if matched.isEmpty, !senderEmail.isEmpty, let rows = inquiriesByEmail[senderEmail] {
                if let latest = rows.filter({ $0.created <= message.date.addingTimeInterval(-60) }).max(by: { $0.created < $1.created }) {
                    matched.insert(latest.id)
                }
            }
            for id in matched { considerInbound(message, for: id) }
        }

        let recentCutoff = now.addingTimeInterval(-7 * 86400)
        var result: [UUID: AtlasPendingCustomerReply] = [:]
        for (inquiryID, msg) in latestInboundByInquiry {
            guard let row = activeByID[inquiryID] else { continue }
            let outDate = latestOutboundByInquiry[inquiryID]
            guard row.stage != .fresh || outDate != nil else { continue }
            if let outDate {
                guard msg.date > outDate.addingTimeInterval(30) else { continue }
                guard msg.unread || msg.date >= recentCutoff else { continue }
            } else {
                guard msg.unread else { continue }
            }
            result[inquiryID] = AtlasPendingCustomerReply(date: msg.date, unread: msg.unread, subject: msg.subject)
        }
        return result
    }
}

struct AtlasPendingCustomerReply: Equatable, Sendable {
    let date: Date
    let unread: Bool
    let subject: String
}
