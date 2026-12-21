import SwiftUI

@MainActor
struct AtlasAISettingsPanel: View {
    @State private var draft = AtlasAISettings()
    @State private var hasSaved = false
    @State private var status = ""
    @State private var failed = false

    var body: some View {
        GroupBox("AI API · 全局设置") {
            VStack(alignment: .leading, spacing: 9) {
                Text("Atlas Mail 的 AI 功能共用这项配置。支持兼容 Chat Completions 的 HTTPS API。密钥仅保存到当前 Mac 的钥匙串，不随 CRM 备份导出。")
                    .foregroundStyle(.secondary)
                TextField("API 地址", text: $draft.endpoint).accessibilityLabel("AI API 地址")
                TextField("模型 ID", text: $draft.model).accessibilityLabel("AI 模型 ID")
                SecureField(hasSaved ? "留空保留已保存的 API Key" : "API Key", text: $draft.key)
                    .accessibilityLabel("AI API Key")
                HStack {
                    Button("保存 AI API") { save() }
                    if hasSaved {
                        Button("移除 AI API", role: .destructive) {
                            do { try AtlasAISettings.remove(); draft = .init(); hasSaved = false; show("已移除 AI API。") }
                            catch { show(error.localizedDescription, failed: true) }
                        }
                    }
                }
                if !status.isEmpty { Text(status).foregroundStyle(failed ? Color.red : Color.secondary) }
            }.textFieldStyle(.roundedBorder).frame(maxWidth: .infinity, alignment: .leading)
        }.onAppear {
            do {
                if let saved = try AtlasAISettings.load() {
                    hasSaved = true; draft = .init(endpoint: saved.endpoint, model: saved.model, key: "")
                }
            } catch { show(error.localizedDescription, failed: true) }
        }
    }

    private func show(_ message: String, failed: Bool = false) {
        status = message; self.failed = failed
    }

    private func save() {
        do {
            var value = draft
            value.key = value.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.key.isEmpty, let old = try AtlasAISettings.load() {
                // Changing the receiving host always requires pasting a key explicitly.
                guard try value.requestURL().host?.lowercased() == old.requestURL().host?.lowercased(),
                      try value.requestURL().port == old.requestURL().port else {
                    show("API 服务地址已变更，请重新输入该服务的 API Key。", failed: true); return
                }
                value.key = old.key
            }
            try value.save()
            hasSaved = true; draft.key = ""; show("AI API 已保存。")
        } catch { show(error.localizedDescription, failed: true) }
    }
}

@MainActor
struct AtlasCompanyAnalysisSheet: View {
    @ObservedObject var crm: AtlasWorkspace
    let row: AtlasInquiry
    @Environment(\.dismiss) private var dismiss
    @State private var settings: AtlasAISettings?
    @State private var editingSettings = false
    @State private var evidence = ""
    @State private var company = ""
    @State private var website = ""
    @State private var kind = ""
    @State private var analysis = ""
    @State private var error: String?
    @State private var analyzed = false
    @State private var running: Task<Void, Never>?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("公司分析录入", systemImage: "building.2").font(.title2.bold())
            if editingSettings {
                AtlasAISettingsPanel()
                Button("返回分析") { editingSettings = false; loadSettings() }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("只提交下方列出的公司资料和你主动输入的补充内容。不读取邮件正文、完整邮箱地址或附件，也不会自动联网查企业。")
                            .foregroundStyle(.secondary)
                        if let settings, let target = try? settings.requestURL() {
                            Text("接收方：\(target.host ?? "") · \(settings.model)").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(AtlasCompanyInput(row).fields.sorted(by: { $0.key < $1.key }), id: \.key) { field in
                            LabeledContent(field.key, value: field.value)
                        }
                        TextField("可选：粘贴官网简介、签名中的公司资料或其他公开证据", text: $evidence, axis: .vertical)
                            .lineLimit(2...4).disabled(running != nil || saving)
                            .onChange(of: evidence) { _, value in if value.count > 4000 { evidence = String(value.prefix(4000)) } }
                        HStack {
                            Button(settings == nil ? "配置 AI API" : "AI API 设置") { editingSettings = true }.disabled(running != nil || saving)
                            Button(running == nil ? "发送资料并分析" : "分析中…") { analyze() }
                                .buttonStyle(.borderedProminent).disabled(settings == nil || running != nil || saving || input.fields.isEmpty)
                        }
                        if input.fields.isEmpty { Text("没有可用的公司资料，请先粘贴公司简介或其他来源。").foregroundStyle(.secondary) }
                        if analyzed {
                            Divider()
                            Text("核对后录入").font(.headline)
                            Text("公司、官网、客户身份只补空字段；不会覆盖你已经填写的资料。")
                                .foregroundStyle(.secondary)
                            TextField("公司名称", text: $company)
                            TextField("公司官网（完整 URL）", text: $website)
                            Picker("客户身份", selection: $kind) {
                                Text("不填").tag("")
                                Text("终端用户").tag("终端用户")
                                Text("贸易商").tag("贸易商")
                            }
                            TextField("公司分析", text: $analysis, axis: .vertical).lineLimit(3...10)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textFieldStyle(.roundedBorder)
                }
                if let error { Text(error).foregroundStyle(.red) }
                HStack {
                    Button("关闭", role: .cancel) { running?.cancel(); dismiss() }.disabled(saving)
                    Spacer()
                    if analyzed {
                        Button("录入 CRM") { record() }.buttonStyle(.borderedProminent)
                            .disabled(running != nil || saving || analysis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }.padding(22).frame(width: 560, height: editingSettings ? 380 : 585)
            .onAppear(perform: loadSettings).onDisappear { running?.cancel() }
    }

    private var input: AtlasCompanyInput {
        var value = AtlasCompanyInput(row)
        value.evidence = evidence
        return value
    }

    private func loadSettings() {
        do { settings = try AtlasAISettings.load(); error = nil }
        catch { self.error = error.localizedDescription }
    }

    private func analyze() {
        guard let settings, running == nil else { return }
        let input = input
        error = nil
        running = Task {
            defer { running = nil }
            do {
                let result = try await AtlasCompanyAI.analyze(input, settings: settings)
                try Task.checkCancellation()
                company = result.company ?? ""
                website = result.website ?? ""
                kind = ["终端用户", "贸易商"].contains(result.kind ?? "") ? result.kind ?? "" : ""
                analysis = result.analysis
                analyzed = true
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    private func record() {
        let result = AtlasAIResult(company: company, website: website, kind: kind, analysis: analysis)
        saving = true; error = nil
        Task {
            defer { saving = false }
            do { try await crm.recordCompanyAnalysis(result, id: row.id); dismiss() }
            catch { self.error = error.localizedDescription }
        }
    }
}
