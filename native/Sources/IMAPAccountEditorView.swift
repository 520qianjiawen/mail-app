import SwiftUI
import AppKit

/// Modal sheet for adding or editing a generic IMAP + SMTP email account.
struct IMAPAccountEditorView: View {
    let existingAccount: MailAccount?
    let onSave: (String, IMAPSMTPConfig, String) -> Void
    let onCancel: () -> Void

    @State private var presetID: String = "custom"
    @State private var accountName: String = ""
    @State private var email: String = ""
    @State private var displayName: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var imapHost: String = ""
    @State private var imapPort: String = "993"
    @State private var imapSecurity: MailTransportSecurity = .sslTls
    @State private var smtpHost: String = ""
    @State private var smtpPort: String = "465"
    @State private var smtpSecurity: MailTransportSecurity = .sslTls
    @State private var smtpUsername: String = ""
    @State private var showAdvanced: Bool = false

    @State private var testing = false
    @State private var testStatus: String?
    @State private var testSucceeded = false
    @State private var presetHint: String = MailProviderPreset.all.first?.hint ?? ""

    init(existingAccount: MailAccount? = nil, onSave: @escaping (String, IMAPSMTPConfig, String) -> Void, onCancel: @escaping () -> Void) {
        self.existingAccount = existingAccount
        self.onSave = onSave
        self.onCancel = onCancel
        if let account = existingAccount, let cfg = account.imapSmtp {
            _accountName = State(initialValue: account.name)
            _email = State(initialValue: cfg.email)
            _displayName = State(initialValue: cfg.displayName)
            _username = State(initialValue: cfg.username)
            _password = State(initialValue: MailAccountKeychain.password(for: account.id) ?? "")
            _imapHost = State(initialValue: cfg.imapHost)
            _imapPort = State(initialValue: String(cfg.imapPort))
            _imapSecurity = State(initialValue: cfg.imapSecurity)
            _smtpHost = State(initialValue: cfg.smtpHost)
            _smtpPort = State(initialValue: String(cfg.smtpPort))
            _smtpSecurity = State(initialValue: cfg.smtpSecurity)
            _smtpUsername = State(initialValue: cfg.smtpUsername)
            if let detected = MailProviderPreset.detect(for: cfg.email) {
                _presetID = State(initialValue: detected.id)
                _presetHint = State(initialValue: detected.hint)
            }
        }
    }

    private var builtConfig: IMAPSMTPConfig {
        IMAPSMTPConfig(
            email: email.trimmingCharacters(in: .whitespacesAndNewlines),
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            imapHost: imapHost.trimmingCharacters(in: .whitespacesAndNewlines),
            imapPort: Int(imapPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? (imapSecurity == .sslTls ? 993 : 143),
            imapSecurity: imapSecurity,
            smtpHost: smtpHost.trimmingCharacters(in: .whitespacesAndNewlines),
            smtpPort: Int(smtpPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? (smtpSecurity == .sslTls ? 465 : 587),
            smtpSecurity: smtpSecurity,
            smtpUsername: smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private var canSubmit: Bool {
        let cfg = builtConfig
        return !cfg.email.isEmpty && cfg.email.contains("@")
            && !cfg.imapHost.isEmpty && !cfg.smtpHost.isEmpty
            && !password.isEmpty && !testing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(existingAccount == nil ? "添加通用邮箱（IMAP / SMTP）" : "编辑 IMAP / SMTP 账号")
                        .font(.system(size: 15, weight: .semibold))
                    Text("密码保存在此 Mac 上的加密凭据库中；默认阻止远程图片与追踪像素。")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.secondaryText)
                }
                Spacer()
            }
            .padding(18)

            DividerLine()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Provider preset
                    VStack(alignment: .leading, spacing: 6) {
                        Text("邮箱服务商预设").font(.system(size: 12, weight: .medium))
                        Picker("服务商", selection: $presetID) {
                            ForEach(MailProviderPreset.all) { preset in
                                Text(preset.name).tag(preset.id)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: presetID) { _, newValue in
                            if let preset = MailProviderPreset.all.first(where: { $0.id == newValue }) {
                                presetHint = preset.hint
                                if preset.id != "custom" {
                                    imapHost = preset.imapHost
                                    imapPort = String(preset.imapPort)
                                    imapSecurity = preset.imapSecurity
                                    smtpHost = preset.smtpHost
                                    smtpPort = String(preset.smtpPort)
                                    smtpSecurity = preset.smtpSecurity
                                }
                            }
                        }
                        if !presetHint.isEmpty {
                            Text(presetHint)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Palette.secondaryText)
                        }
                    }

                    // Basic credentials
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            fieldRow("邮箱地址") {
                                TextField("name@example.com", text: $email)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: email) { _, newValue in
                                        if existingAccount == nil, imapHost.isEmpty, smtpHost.isEmpty,
                                           let preset = MailProviderPreset.detect(for: newValue) {
                                            presetID = preset.id
                                            presetHint = preset.hint
                                            imapHost = preset.imapHost
                                            imapPort = String(preset.imapPort)
                                            imapSecurity = preset.imapSecurity
                                            smtpHost = preset.smtpHost
                                            smtpPort = String(preset.smtpPort)
                                            smtpSecurity = preset.smtpSecurity
                                        }
                                    }
                            }
                            fieldRow("密码 / 授权码") {
                                SecureField("邮箱密码或应用专用授权码", text: $password)
                                    .textFieldStyle(.roundedBorder)
                            }
                            fieldRow("账号备注名") {
                                TextField("可选，默认使用邮箱地址", text: $accountName)
                                    .textFieldStyle(.roundedBorder)
                            }
                            fieldRow("发件人显示名") {
                                TextField("可选，例如：Cavon / 公司名", text: $displayName)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        .padding(6)
                    } label: {
                        Text("账号信息").font(.system(size: 12, weight: .semibold))
                    }

                    // IMAP server
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            fieldRow("IMAP 服务器") {
                                TextField("imap.example.com", text: $imapHost)
                                    .textFieldStyle(.roundedBorder)
                            }
                            HStack(spacing: 12) {
                                Text("端口与加密").font(.system(size: 12)).frame(width: 92, alignment: .leading)
                                TextField("993", text: $imapPort)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 72)
                                Picker("IMAP 加密", selection: $imapSecurity) {
                                    ForEach(MailTransportSecurity.allCases) { sec in
                                        Text(sec.title).tag(sec)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 120)
                                .onChange(of: imapSecurity) { _, sec in
                                    if sec == .sslTls && imapPort == "143" { imapPort = "993" }
                                    else if sec != .sslTls && imapPort == "993" { imapPort = "143" }
                                }
                                Spacer()
                            }
                        }
                        .padding(6)
                    } label: {
                        Text("收件服务器（IMAP）").font(.system(size: 12, weight: .semibold))
                    }

                    // SMTP server
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            fieldRow("SMTP 服务器") {
                                TextField("smtp.example.com", text: $smtpHost)
                                    .textFieldStyle(.roundedBorder)
                            }
                            HStack(spacing: 12) {
                                Text("端口与加密").font(.system(size: 12)).frame(width: 92, alignment: .leading)
                                TextField("465", text: $smtpPort)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 72)
                                Picker("SMTP 加密", selection: $smtpSecurity) {
                                    ForEach(MailTransportSecurity.allCases) { sec in
                                        Text(sec.title).tag(sec)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 120)
                                .onChange(of: smtpSecurity) { _, sec in
                                    if sec == .sslTls && smtpPort == "587" { smtpPort = "465" }
                                    else if sec == .startTLS && smtpPort == "465" { smtpPort = "587" }
                                }
                                Spacer()
                            }
                        }
                        .padding(6)
                    } label: {
                        Text("发件服务器（SMTP）").font(.system(size: 12, weight: .semibold))
                    }

                    DisclosureGroup("高级选项（自定义登录用户名）", isExpanded: $showAdvanced) {
                        VStack(alignment: .leading, spacing: 8) {
                            fieldRow("IMAP 用户名") {
                                TextField("留空则默认使用邮箱地址", text: $username)
                                    .textFieldStyle(.roundedBorder)
                            }
                            fieldRow("SMTP 用户名") {
                                TextField("留空则与 IMAP 用户名相同", text: $smtpUsername)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(.system(size: 11.5))

                    if let testStatus {
                        HStack(spacing: 6) {
                            Image(systemName: testSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(testSucceeded ? Palette.mint : Palette.rose)
                            Text(testStatus)
                                .font(.system(size: 11.5))
                                .foregroundStyle(testSucceeded ? Palette.mint : Palette.rose)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill((testSucceeded ? Palette.mint : Palette.rose).opacity(0.08)))
                    }
                }
                .padding(18)
            }

            DividerLine()

            HStack(spacing: 10) {
                Button {
                    runConnectionTest()
                } label: {
                    HStack(spacing: 5) {
                        if testing { ProgressView().controlSize(.small) }
                        Text(testing ? "正在测试…" : "测试连接")
                    }
                }
                .buttonStyle(GhostButtonStyle(tint: Palette.accent))
                .disabled(!canSubmit)

                Spacer()

                Button("取消") { onCancel() }
                    .buttonStyle(GhostButtonStyle())

                Button(existingAccount == nil ? "添加并同步" : "保存设置") {
                    let cfg = builtConfig
                    let name = accountName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cfg.email : accountName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let old = existingAccount?.imapSmtp, !old.sameIncomingMailbox(as: cfg) {
                        testSucceeded = false
                        testStatus = "登录邮箱或收件服务器已变更。请取消后添加为新账号，以保留此账号的邮件和草稿。"
                        return
                    }
                    onSave(name, cfg, password)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canSubmit)
            }
            .padding(14)
        }
        .frame(width: 520, height: 610)
        .background(Palette.elevated)
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .frame(width: 92, alignment: .leading)
            content()
                .font(.system(size: 12))
        }
    }

    private func runConnectionTest() {
        let cfg = builtConfig
        let pwd = password
        testing = true
        testStatus = nil
        testSucceeded = false
        Task {
            do {
                try await IMAPClient.testConnection(config: cfg, password: pwd)
                try await SMTPClient.testConnection(config: cfg, password: pwd)
                await MainActor.run {
                    testing = false
                    testSucceeded = true
                    testStatus = "IMAP 收件与 SMTP 发件连接均验证通过"
                }
            } catch {
                await MainActor.run {
                    testing = false
                    testSucceeded = false
                    testStatus = error.localizedDescription
                }
            }
        }
    }
}
