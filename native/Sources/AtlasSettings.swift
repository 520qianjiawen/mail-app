import SwiftUI
import AppKit

@MainActor
struct AtlasSettings: View {
    let accounts: [MailAccount]
    let initial: AtlasConfiguration
    let save: (AtlasConfiguration) -> Void
    let export: (URL) async throws -> Void
    let restore: (URL) async throws -> URL

    @Environment(\.dismiss) private var dismiss
    @State private var draft = AtlasConfiguration()
    @State private var error: String?
    @State private var success: String?
    @State private var pendingRestore: URL?
    @State private var confirmRestore = false
    @State private var transferring = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Atlas CRM 设置").font(.title2.weight(.semibold))
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if let success { Text(success).font(.callout).foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    scopePanel
                    sourcePanel
                    AtlasAISettingsPanel()
                    backupPanel
                }
            }
            HStack {
                Spacer()
                Button("关闭", role: .cancel) { dismiss() }
                Button("保存设置") { saveSettings() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }.disabled(transferring)
        }
        .padding(22)
        .frame(minWidth: 610, idealWidth: 720, minHeight: 490, idealHeight: 650)
        .onAppear { draft = initial }
        .confirmationDialog("用备份替换本机 Atlas CRM 资料？", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("恢复并替换 Atlas 资料", role: .destructive) { performRestore() }
            Button("取消", role: .cancel) { pendingRestore = nil }
        } message: {
            Text("只会替换 Atlas CRM 的询盘、客户、任务、报价和设置。邮箱账户、正文缓存与草稿不变。系统会先保存当前 CRM 备份，并关闭自动识别。")
        }
    }

    private var scopePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CRM 邮箱范围").font(.headline)
            Text("自动识别只处理开启后收到的新邮件。明确询盘会自动建档，其他候选可手动核对。历史邮件可从询盘管理单独整理。关闭识别或退出范围不会移动邮件或删除已建记录。")
                .foregroundStyle(.secondary)
            if accounts.isEmpty { Text("尚未配置邮箱。").foregroundStyle(.secondary) }
            ForEach(accounts) { account in
                HStack {
                    Toggle(account.name, isOn: inclusion(account.id)).toggleStyle(.checkbox)
                    Spacer()
                    Toggle("识别新询盘", isOn: automatic(account.id)).toggleStyle(.checkbox)
                        .disabled(!draft.includes(account.id))
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.secondary.opacity(0.07)))
    }

    private var sourcePanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("网站来源").font(.headline)
                Spacer()
                Button("添加网站") { draft.sources.append(.init(domain: "")) }
                    .disabled(draft.sources.count >= 100)
            }
            Text("优先使用邮件明确标注的表单链接。没有链接时才参考已匹配邮箱；一个邮箱绑定多个网站时标为待确认。停用或删除设置不会删除历史来源。")
                .foregroundStyle(.secondary)
            ForEach($draft.sources) { source in
                siteRow(source)
                Divider()
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.secondary.opacity(0.07)))
    }

    private func siteRow(_ source: Binding<AtlasConfiguration.Source>) -> some View {
        let id = source.wrappedValue.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("网站域名，如 example.com", text: source.domain)
                Toggle("启用", isOn: source.active).toggleStyle(.checkbox)
                Toggle("含子域名", isOn: source.allowSubdomains).toggleStyle(.checkbox)
                Button(role: .destructive) { draft.sources.removeAll { $0.id == id } } label: {
                    Image(systemName: "minus.circle")
                }.buttonStyle(.borderless).accessibilityLabel("删除网站设置")
            }
            TextField("域名别名，用逗号分隔", text: Binding(get: {
                source.aliases.wrappedValue.joined(separator: ",")
            }, set: { string in
                // Preserve a trailing comma while editing so a new token can
                // be typed naturally. Empty tokens are discarded on save.
                source.aliases.wrappedValue = string.components(separatedBy: CharacterSet(charactersIn: ",，"))
            }))
            if accounts.contains(where: { draft.includes($0.id) }) {
                Menu("绑定邮箱（\(source.wrappedValue.accountIDs.count)）") {
                    ForEach(accounts.filter { draft.includes($0.id) }) { account in
                        Toggle(account.name, isOn: Binding(get: {
                            source.accountIDs.wrappedValue.contains(account.id)
                        }, set: { enabled in
                            var ids = source.accountIDs.wrappedValue
                            if enabled { ids.insert(account.id) } else { ids.remove(account.id) }
                            source.accountIDs.wrappedValue = ids
                        }))
                    }
                }.fixedSize()
            }
        }
    }

    private var backupPanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("本机资料备份与恢复").font(.headline)
            Text("备份含客户业务资料，请仅保存在受保护的位置。不包含邮箱密码、授权令牌、原始邮件正文或附件。")
                .foregroundStyle(.secondary)
            HStack {
                Button("导出 CRM 备份…") { showExport() }
                Button("从备份恢复…") { chooseRestore() }
                if transferring { ProgressView().controlSize(.small) }
            }.disabled(transferring)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.secondary.opacity(0.07)))
    }

    private func inclusion(_ id: String) -> Binding<Bool> {
        Binding(get: { draft.includes(id) }, set: { draft.setIncluded($0, accountID: id) })
    }
    private func automatic(_ id: String) -> Binding<Bool> {
        Binding(get: { draft.mailboxes[id]?.autoIntakeSince != nil },
                set: { draft.setAutoIntake($0, accountID: id) })
    }

    private func saveSettings() {
        do {
            var candidate = draft
            for i in candidate.sources.indices {
                candidate.sources[i].aliases = candidate.sources[i].aliases
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
            let now = Date()
            for id in Array(candidate.mailboxes.keys) {
                if candidate.mailboxes[id]?.autoIntakeSince != nil && initial.mailboxes[id]?.autoIntakeSince == nil {
                    // The automatic detection cutoff starts on save, not
                    // while the settings sheet is still being edited.
                    candidate.mailboxes[id]?.autoIntakeSince = now
                }
            }
            save(try candidate.validated())
            dismiss()
        } catch {
            self.error = (error as? AtlasConfigurationError)?.errorDescription ?? "未能保存设置。"
        }
    }

    private func showExport() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Atlas-Mail-CRM-\(ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate]))-\(UUID().uuidString.prefix(6)).atlasbackup"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            Task { @MainActor in
                transferring = true
                defer { transferring = false }
                error = nil; success = nil
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do { try await export(url); success = "备份已导出。" }
                catch { self.error = (error as? AtlasBackupError)?.errorDescription ?? "无法导出备份。" }
            }
        }
    }

    private func chooseRestore() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            Task { @MainActor in pendingRestore = url; confirmRestore = true }
        }
    }

    private func performRestore() {
        guard let url = pendingRestore else { return }
        pendingRestore = nil
        transferring = true
        Task {
            defer { transferring = false }
            error = nil; success = nil
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                _ = try await restore(url)
                // The workspace now owns the restored config. Discard this
                // sheet's stale draft rather than resaving older preferences.
                dismiss()
            } catch {
                self.error = (error as? AtlasBackupError)?.errorDescription ?? "无法恢复备份。现有资料未替换。"
            }
        }
    }
}
