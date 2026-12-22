import SwiftUI
import AppKit

struct MCPSettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject var server: MailMCPServer

    @State private var portText: String = ""
    @State private var tokenText: String = ""
    @State private var selectedClient = 0
    @State private var copiedNotice: String? = nil

    init(state: AppState) {
        self.state = state
        self.server = state.mcpServer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("MCP（AI 助手对接）")
                    .font(.system(size: 15, weight: .semibold))
                Text("内置本机 MCP 服务（仅监听本机回环地址），仅向你明确配置且持有令牌的本机 AI 客户端开放已登录邮箱。网页客户端不能直接连接。")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.secondaryText)
            }

            SettingsCard(title: "服务状态与端口", detail: "仅本机进程可访问，不暴露到局域网或公网。") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Toggle("启用本地 MCP 服务", isOn: Binding(
                            get: { state.preferences.value.mcpEnabled },
                            set: { enabled in
                                if enabled && state.preferences.value.allMCPTokenVerifiers.isEmpty {
                                    copiedNotice = "请先生成或保存令牌，再启用 MCP。"
                                    return
                                }
                                savePreferences { $0.mcpEnabled = enabled }
                            }
                        ))
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(server.isRunning ? Palette.mint : Palette.tertiaryText)
                                .frame(width: 7, height: 7)
                            Text(server.isRunning ? "运行中" : "已停止")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(server.isRunning ? Palette.mint : Palette.secondaryText)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill((server.isRunning ? Palette.mint : Palette.tertiaryText).opacity(0.12)))
                    }

                    HStack(spacing: 8) {
                        Text("监听端口")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.secondaryText)
                            .frame(width: 64, alignment: .leading)
                        TextField("53683", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 96)
                        Button("应用并重启") {
                            if let p = Int(portText.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(p) {
                                savePreferences { $0.mcpPort = p }
                            } else {
                                portText = "\(state.preferences.value.mcpPort)"
                            }
                        }
                        .buttonStyle(GhostButtonStyle(tint: Palette.accent))
                        .fixedSize()
                        Spacer(minLength: 4)
                        if server.requestCount > 0 {
                            Text("已响应 \(server.requestCount) 次请求")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Palette.tertiaryText)
                                .lineLimit(1)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("HTTP 地址")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.secondaryText)
                            .frame(width: 64, alignment: .leading)
                        Text(server.endpointURL)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 8)
                        Button("复制地址") {
                            copyToPasteboard(server.endpointURL, label: "已复制 HTTP 地址")
                        }
                        .buttonStyle(GhostButtonStyle())
                        .fixedSize()
                    }

                    if let err = server.lastError {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.rose)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SettingsCard(title: "AI 权限与访问控制", detail: "仅在你启用 MCP 并通过令牌验证后，可读取账号、邮件与附件；创建草稿和修改状态需分别开启，不提供自动发信。") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("允许 AI 创建草稿（仅保存至本机草稿，需人工检查后发送）", isOn: Binding(
                        get: { state.preferences.value.mcpAllowDrafts },
                        set: { val in
                            savePreferences { $0.mcpAllowDrafts = val }
                        }
                    ))

                    Toggle("允许 AI 修改邮件状态（标记已读/未读、归档、增删标签）", isOn: Binding(
                        get: { state.preferences.value.mcpAllowMutations },
                        set: { val in
                            savePreferences { $0.mcpAllowMutations = val }
                        }
                    ))

                    DividerLine().padding(.vertical, 2)

                    HStack(spacing: 8) {
                        Text("访问令牌")
                            .font(.system(size: 12))
                            .foregroundStyle(Palette.secondaryText)
                            .frame(width: 64, alignment: .leading)
                        SecureField("32–128 位，字母、数字、- 或 _", text: $tokenText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(minWidth: 120, maxWidth: .infinity)
                        Button("保存") {
                            let token = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let verifier = MailMCPAccess.verifier(for: token) else {
                                copiedNotice = "令牌应为 32–128 位，仅使用字母、数字、- 或 _。"
                                return
                            }
                            appendToken(token: token, verifier: verifier, notice: "已保存并添加到下方令牌列表，原有令牌继续有效。")
                        }
                        .buttonStyle(GhostButtonStyle(tint: Palette.accent))
                        .fixedSize()
                        Button("随机生成") {
                            let generated = "am_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                            if let verifier = MailMCPAccess.verifier(for: generated) {
                                appendToken(token: generated, verifier: verifier, notice: "已生成并添加到下方列表，之前配置的 AI 不会失效。")
                            }
                        }
                        .buttonStyle(GhostButtonStyle())
                        .fixedSize()
                    }

                    savedTokensSection
                }
            }

            SettingsCard(title: "本机 AI 客户端配置", detail: "配置包含访问令牌，请勿分享。令牌不会存入设置；重新打开设置后，输入原令牌或生成新令牌才能再次复制。") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("客户端", selection: $selectedClient) {
                        Text("Claude").tag(0)
                        Text("Gemini / IDE").tag(1)
                        Text("Codex (TOML)").tag(2)
                        Text("本机 HTTP").tag(3)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)

                    Text(clientHint)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    ScrollView(.horizontal, showsIndicators: true) {
                        Text(clientSnippet(includeSecret: false))
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.hairline, lineWidth: 0.5))

                    HStack(spacing: 10) {
                        Button {
                            copyToPasteboard(clientSnippet(includeSecret: true), label: "已复制配置（内含访问令牌）")
                        } label: {
                            Label("复制配置", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(!canCopyConfiguration || !state.preferences.value.mcpEnabled)

                        if let copiedNotice {
                            Text(copiedNotice)
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.mint)
                        }
                        Spacer()
                    }
                }
            }
        }
        .onAppear {
            portText = "\(state.preferences.value.mcpPort)"
        }
    }

    private var executablePath: String {
        Bundle.main.executablePath ?? "Atlas Mail"
    }

    private var clientHint: String {
        switch selectedClient {
        case 0:
            return "打开 Claude Desktop → 设置 → Developer → Edit Config，将配置合并到 mcpServers 后重启即可。"
        case 1:
            return "添加到 Gemini CLI（settings.json）或 Cursor / Windsurf / VS Code 的 MCP 配置中即可使用。"
        case 2:
            return "粘贴到 Codex 配置文件（config.toml）中，重启会话即可直接读取邮件、附件与图片。"
        default:
            return "适用于支持 Streamable HTTP MCP 的本机应用，网页和云端无法访问此地址。"
        }
    }

    @discardableResult
    private func savePreferences(_ change: (inout NativePreferences) -> Void) -> Bool {
        let snapshot = state.preferences.value
        change(&state.preferences.value)
        guard state.preferences.save() else {
            state.preferences.value = snapshot
            server.stop()
            copiedNotice = "无法保存设置，原配置未被替换。"
            return false
        }
        server.applyPreferencesAndRestart()
        state.objectWillChange.send()
        return true
    }

    private var canCopyConfiguration: Bool {
        guard let verifier = MailMCPAccess.verifier(for: tokenText) else { return false }
        return state.preferences.value.allMCPTokenVerifiers.contains(verifier)
    }

    private var selectedClientLabel: String {
        switch selectedClient {
        case 0: return "Claude"
        case 1: return "Gemini / IDE"
        case 2: return "Codex"
        default: return "本机 HTTP"
        }
    }

    private func maskedPrefix(for token: String) -> String {
        let head = String(token.prefix(8))
        let tail = String(token.suffix(4))
        return "\(head)…\(tail)"
    }

    private func appendToken(token: String, verifier: String, notice: String) {
        let alreadyExists = state.preferences.value.allMCPTokenVerifiers.contains(verifier)
        if alreadyExists {
            tokenText = token
            copiedNotice = "该令牌已在下方有效列表中，可直接复制配置。"
            return
        }
        let nextIndex = state.preferences.value.mcpTokens.count + 1
        let record = MCPTokenRecord(
            name: "\(selectedClientLabel) #\(nextIndex)",
            prefix: maskedPrefix(for: token),
            verifier: verifier
        )
        if savePreferences({ $0.mcpTokens.append(record) }) {
            tokenText = token
            copiedNotice = notice
        }
    }

    private func removeToken(id: String) {
        savePreferences {
            $0.mcpTokens.removeAll { $0.id == id }
            if $0.allMCPTokenVerifiers.isEmpty { $0.mcpEnabled = false }
        }
        copiedNotice = "已删除该令牌"
    }

    private func removeLegacyToken() {
        savePreferences {
            $0.mcpTokenVerifier = ""
            if $0.allMCPTokenVerifiers.isEmpty { $0.mcpEnabled = false }
        }
        copiedNotice = "已删除原有令牌"
    }

    @ViewBuilder
    private var savedTokensSection: some View {
        let records = state.preferences.value.mcpTokens
        let legacyVerifier = state.preferences.value.mcpTokenVerifier
        let hasLegacy = MailMCPAccess.validVerifier(legacyVerifier) && !records.contains(where: { $0.verifier == legacyVerifier })
        let total = records.count + (hasLegacy ? 1 : 0)
        if total > 0 {
            VStack(alignment: .leading, spacing: 6) {
                Text("已保存的令牌（\(total) 个有效，删除前不会失效）")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Palette.secondaryText)
                VStack(spacing: 0) {
                    if hasLegacy {
                        HStack(spacing: 8) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Palette.accent)
                            Text("原有主令牌")
                                .font(.system(size: 11.5, weight: .medium))
                            Text("已保存（早期版本）")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Palette.tertiaryText)
                            Spacer(minLength: 4)
                            Button("删除") { removeLegacyToken() }
                                .buttonStyle(GhostButtonStyle(tint: Palette.rose))
                                .fixedSize()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        if !records.isEmpty { DividerLine() }
                    }
                    ForEach(Array(records.enumerated()), id: \.element.id) { idx, record in
                        HStack(spacing: 8) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Palette.accent)
                            Text(record.name)
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                            Text(record.prefix)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Palette.secondaryText)
                            Spacer(minLength: 4)
                            Text(record.createdAt, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Palette.tertiaryText)
                            Button("删除") { removeToken(id: record.id) }
                                .buttonStyle(GhostButtonStyle(tint: Palette.rose))
                                .fixedSize()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        if idx + 1 < records.count { DividerLine() }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.035)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.hairline, lineWidth: 0.5))
            }
            .padding(.top, 2)
        }
    }

    private func clientSnippet(includeSecret: Bool) -> String {
        let token = includeSecret ? tokenText : "（令牌未显示）"
        if selectedClient == 2 {
            var lines = [
                "[mcp_servers.atlas-mail]",
                "url = \"\(server.endpointURL)\""
            ]
            if !token.isEmpty {
                lines.append("http_headers = { Authorization = \"Bearer \(token)\" }")
            }
            return lines.joined(separator: "\n")
        }
        let entry: [String: Any]
        if selectedClient == 0 || selectedClient == 1 {
            entry = [
                "command": executablePath,
                "args": ["--mcp-stdio"],
                "env": ["ATLAS_MAIL_MCP_TOKEN": token]
            ]
        } else {
            var httpEntry: [String: Any] = [
                "type": "http",
                "url": server.endpointURL
            ]
            if !token.isEmpty {
                httpEntry["headers"] = ["Authorization": "Bearer " + token]
            }
            entry = httpEntry
        }
        let root: [String: Any] = ["mcpServers": ["atlas-mail": entry]]
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text.replacingOccurrences(of: "\\/", with: "/")
    }

    private func copyToPasteboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedNotice = label
    }
}
