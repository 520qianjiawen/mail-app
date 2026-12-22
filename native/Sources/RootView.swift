import SwiftUI
import AppKit
import Combine

struct RootView: View {
    @ObservedObject var state: AppState
    @State private var dragBase: Double?

    @StateObject private var atlas: AtlasWorkspace
    @MainActor init(state: AppState) {
        self.state = state
        _atlas = StateObject(wrappedValue: AtlasWorkspace(directory: state.preferences.directory))
    }

    var body: some View {
        GeometryReader { geo in
            let room = geo.size.width - state.sidebarWidth - state.listWidth - 5
            let wide = room >= 750
            let current = state.detail.flatMap { atlas.linked($0.message.key) }
            Group {
                if atlas.opened {
                    AtlasDashboard(crm: atlas, mail: state)
                } else {
                    HStack(spacing: 0) {
                        SidebarView(state: state, atlas: atlas).frame(width: state.sidebarWidth)
                        MessageListView(state: state).frame(width: state.listWidth)
                        resizeHandle
                        VStack(spacing: 0) {
                            if let detail = state.detail {
                                HStack(spacing: 6) {
                                    if let current {
                                        Button { atlas.inspector.toggle() } label: {
                                            Label("客户资料", systemImage: "person.crop.rectangle")
                                        }
                                        AtlasStageBadge(stage: current.stage)
                                    } else {
                                        Button("转为询盘") { atlas.preview(detail) }
                                        Menu("更多") {
                                            Button("关联已有询盘") { atlas.preview(detail) }
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }.controlSize(.small).padding(.horizontal, 10).padding(.vertical, 5)
                                Divider()
                            }
                            ReaderPane(state: state).frame(maxWidth: .infinity)
                        }
                        if wide && atlas.inspector, let current {
                            Divider()
                            AtlasInquiryEditor(crm: atlas, mail: state, id: current.id, compact: true)
                                .id(current.id).frame(width: 329)
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(get: { atlas.inquiryID != nil || (atlas.inspector && !wide && current != nil && !atlas.opened) },
                                        set: { if !$0 { atlas.inquiryID = nil; atlas.inspector = false } })) {
                if let id = atlas.inquiryID ?? current?.id {
                    AtlasInquiryEditor(crm: atlas, mail: state, id: id)
                        .id(id).frame(minWidth: 500, idealWidth: 665, minHeight: 450, idealHeight: 630)
                }
            }
        }
        .sheet(item: $atlas.intake) { AtlasIntakeEditor(crm: atlas, seed: $0) }
        .sheet(isPresented: $atlas.importing, onDismiss: { atlas.candidateDetails = [] }) {
            let ownDomains = atlas.effectiveSourceDomains(mail: state)
            AtlasImportEditor(crm: atlas, mail: state, allowAccount: { atlas.data.configuration.includes($0) },
                sourceNames: atlas.data.configuration.effectiveSourceNames(extraDomains: ownDomains), classify: {
                    let perAccount = atlas.effectiveSourceDomains(for: $0.account, mail: state)
                    return atlas.data.configuration.category(submission: $0.submissionURL, mailbox: $0.account, original: $0.inquiry.source, extraDomains: perAccount)
                }, seedDetails: atlas.candidateDetails)
        }
        .sheet(isPresented: $atlas.settingUp) {
            AtlasSettings(accounts: state.accounts, initial: atlas.data.configuration,
                save: { candidate in atlas.change { $0.configuration = candidate } },
                export: { url in try await atlas.exportBackup(url) }, restore: { url in try await atlas.restoreBackup(url) })
        }
        .alert("Atlas CRM", isPresented: Binding(get: { atlas.error != nil }, set: { if !$0 { atlas.error = nil } })) {
            Button("确定") { atlas.error = nil }
        } message: { Text(atlas.error ?? "") }
         .task {
            if !atlas.loaded { atlas.reload() }
            atlas.reconcileQuoteReceipts(state.atlasQuoteReceipts())
        }
        .onReceive(NotificationCenter.default.publisher(for: .atlasQuoteAcknowledged)) { _ in
            atlas.reconcileQuoteReceipts(state.atlasQuoteReceipts())
        }
        .onChange(of: atlas.loaded) { _, loaded in
            if loaded { atlas.refreshReplyCounts(state) }
        }
        .onChange(of: atlas.revision) { _, _ in
            atlas.startPreviewIfNeeded(state)
            atlas.refreshReplyCounts(state)
            atlas.prepareProductionIntake(state)
            state.useAtlasConfiguration(atlas.data)
            atlas.automaticallyFile(state)
            atlas.reminders.update(atlas.data, enabled: state.preferences.value.notificationsEnabled, fixture: state.fixture)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("AtlasConfirmedMailReply"))) { event in
            atlas.reconcileReplyStages(state, confirmed: event.object as? String)
            atlas.refreshReplyCounts(state, force: true)
        }
        .onChange(of: atlas.opened) { _, opened in
            if opened { atlas.reconcileReplyStages(state); atlas.refreshReplyCounts(state, force: true) }
            else { atlas.stopReplyCheck() }
        }
        .onChange(of: state.accounts.map(\.id)) { _, _ in
            atlas.prepareProductionIntake(state)
            atlas.refreshReplyCounts(state, force: true)
        }
        .onChange(of: state.atlasCandidates.map(\.key)) { _, _ in atlas.automaticallyFile(state) }
        .onChange(of: state.atlasIntakeRefresh) { _, _ in atlas.automaticallyFile(state) }
        .onChange(of: atlas.busy) { _, busy in if !busy { atlas.automaticallyFile(state) } }
        .onChange(of: state.detail?.message.key) { _, _ in atlas.inspector = false }
        .environmentObject(state)
        .environment(\.atlasStages, atlas.cachedStages)
        .ignoresSafeArea()
        .background(Palette.elevated)
        .tint(Palette.brandFill)
    }

    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 5)
            .overlay(Rectangle().fill(Palette.hairline).frame(width: 0.5))
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragBase == nil { dragBase = state.listWidth }
                        let base: Double = dragBase ?? state.listWidth
                        state.listWidth = min(Metrics.listMax, max(Metrics.listMin, base + Double(value.translation.width)))
                    }
                    .onEnded { _ in dragBase = nil; state.saveLayout() }
            )
    }
}

private struct AtlasStagesKey: EnvironmentKey {
    static let defaultValue: [String: AtlasStage] = [:]
}

extension EnvironmentValues {
    var atlasStages: [String: AtlasStage] {
        get { self[AtlasStagesKey.self] }
        set { self[AtlasStagesKey.self] = newValue }
    }
}
