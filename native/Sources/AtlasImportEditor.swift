import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct AtlasImportEditor: View {
    @ObservedObject var crm: AtlasWorkspace
    @ObservedObject var mail: AppState
    var allowAccount: (String) -> Bool = { _ in true }
    var sourceNames: [String] = []
    var classify: (AtlasIntake) -> String = { $0.inquiry.source }
    var seedDetails: [MailDetail] = []

    @Environment(\.dismiss) private var dismiss
    @State private var entries: [AtlasImport.Entry] = []
    @State private var warnings: [String] = []
    @State private var pasted = ""
    @State private var working = false
    @State private var selectFiles = false
    @State private var showPaste = false
    @State private var revision = UUID()
    @State private var seeded = false

    private var selected: [MailMessage] { mail.selectedMessages().filter { allowAccount($0.accountID) } }
    private var accepted: [AtlasImport.Entry] { entries.filter(\.included) }
    private var ready: Bool { !accepted.isEmpty && accepted.allSatisfy(\.valid) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("导入邮件").font(.title2.weight(.semibold))
            Text("逐封确认客户和项目后才写入 CRM。不会回复、移动邮件或保存附件。")
                .foregroundStyle(.secondary)
            HStack {
                Button("预览所选邮件（\(selected.count)）") { previewSelected() }.disabled(selected.isEmpty)
                Button("选择 .eml 文件") { selectFiles = true }
                Button("粘贴邮件") { showPaste.toggle() }
                Spacer()
                Text("\(entries.count)/\(AtlasImport.maxFiles)").foregroundStyle(.secondary).monospacedDigit()
            }.disabled(working || entries.count >= AtlasImport.maxFiles)
            if showPaste {
                TextEditor(text: $pasted).font(.body).frame(minHeight: 65, idealHeight: 95, maxHeight: 120)
                    .border(Color.secondary.opacity(0.3)).accessibilityLabel("待导入邮件正文")
                Button("解析并加入预览") { previewPaste() }
                    .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              working || entries.count >= AtlasImport.maxFiles)
            }
            if working { ProgressView("正在读取邮件…").controlSize(.small) }
            if !warnings.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(warnings.indices, id: \.self) { Text(warnings[$0]).font(.caption).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 72)
            }
            if entries.isEmpty {
                Spacer()
                Text("尚未选择邮件").foregroundStyle(.secondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach($entries) { entry in row(entry) }
                    }
                }
            }
            HStack {
                Text("选中 \(accepted.count) 封").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.disabled(crm.busy)
                Button("确认导入") {
                    let input = accepted
                    crm.change({ data in try AtlasImport.commit(input, into: &data) }, done: { dismiss() })
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!ready || working || crm.busy)
            }
        }
        .padding(22)
        .frame(minWidth: 620, idealWidth: 740, minHeight: 500, idealHeight: 670)
        .fileImporter(isPresented: $selectFiles, allowedContentTypes: [UTType(filenameExtension: "eml") ?? .data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): previewFiles(urls)
            case .failure: warnings.append("未能读取所选文件。请重新选择本地 .eml。")
            }
        }
        .task { await loadSeeds() }
        .onDisappear { revision = UUID() }
    }

    private func row(_ entry: Binding<AtlasImport.Entry>) -> some View {
        let value = entry.wrappedValue
        let duplicate = AtlasImport.duplicate(value, links: crm.data.links)
        var candidates = crm.data
        candidates.inquiries += entries.prefix(while: { $0.id != value.id })
            .filter { $0.included && $0.valid && $0.destination == nil }.map(\.item)
        let matches = AtlasImport.matching(value, data: candidates)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top) {
                Toggle(isOn: entry.included) { Text(value.title.isEmpty ? "未填写主题" : value.title).font(.headline) }
                    .disabled(duplicate != nil)
                Spacer()
                Text(value.displayAccount).foregroundStyle(.secondary).lineLimit(1)
                Button(role: .destructive) { entries.removeAll { $0.id == value.id } }
                    label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("移除此预览").accessibilityLabel("移除此预览")
            }
            if let duplicate { Text("已导入：\(duplicate.subject)").foregroundStyle(.secondary) }
            else { fields(entry, matches: matches) }
        }.padding(12).background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }

    private func fields(_ entry: Binding<AtlasImport.Entry>, matches: [AtlasInquiry]) -> some View {
        let value = entry.wrappedValue
        var seen = Set<String>()
        let sources = (sourceNames + [AtlasIntake.direct, AtlasIntake.unknown, value.item.source])
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return VStack(alignment: .leading, spacing: 8) {
            if !value.sender.isEmpty || !value.replyTo.isEmpty || !value.recipient.isEmpty {
                Text([("发件", value.sender), ("Reply-To", value.replyTo), ("收件", value.recipient)]
                    .filter { !$0.1.isEmpty }.map { "\($0.0): \($0.1)" }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if value.attachmentCount > 0 {
                Text("附件 \(value.attachmentCount) 个，本次不复制").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField("主题", text: entry.proposal.inquiry.title)
                TextField("客户邮箱", text: entry.proposal.inquiry.email)
                if !value.proposal.candidates.isEmpty {
                    Menu("候选地址") {
                        ForEach(value.proposal.candidates, id: \.self) { email in
                            Button(email) { entry.proposal.inquiry.email.wrappedValue = email }
                        }
                    }
                }
            }
            if value.proposal.conflict {
                Label("表单与 Reply-To 地址冲突，必须人工确认。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.caption)
            }
            HStack {
                TextField("公司", text: entry.proposal.inquiry.company)
                TextField("联系人", text: entry.proposal.inquiry.name)
                Picker("来源", selection: entry.proposal.inquiry.source) {
                    ForEach(sources, id: \.self) { Text($0).tag($0) }
                }.fixedSize()
            }
            if let signature = value.proposal.signature {
                HStack {
                    TextField("职位", text: Binding(get: { entry.proposal.inquiry.jobTitle.wrappedValue ?? "" }, set: { entry.proposal.inquiry.jobTitle.wrappedValue = $0 }))
                    TextField("电话 / WhatsApp", text: Binding(get: { entry.proposal.inquiry.phone.wrappedValue ?? "" }, set: { entry.proposal.inquiry.phone.wrappedValue = $0 }))
                    TextField("官网", text: entry.proposal.inquiry.website)
                }
                AtlasSignatureEvidence(signature: signature, previous: value.destination.flatMap { id in matches.first { $0.id == id } })
            }
            if !value.proposal.submissionURL.isEmpty {
                Text(value.proposal.submissionURL).font(.caption).lineLimit(2).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Picker("拟关联项目", selection: entry.destination) {
                Text(matches.isEmpty ? "新建询盘" : "同一客户另建项目").tag(nil as UUID?)
                ForEach(matches) { candidate in
                    Text(candidate.title + " · " + candidate.stage.label).tag(Optional(candidate.id))
                }
            }
            if !matches.isEmpty {
                Text("发现同邮箱的项目。请根据主题和阶段核对，不会自动合并。").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("已核对客户地址、来源和项目", isOn: entry.reviewed)
                .disabled(AtlasIntake.safeAddress(value.item.email) == nil)
        }
        .onChange(of: value.item.email) { _, _ in
            entry.reviewed.wrappedValue = false
            entry.destination.wrappedValue = nil
        }
        .onChange(of: value.destination) { _, _ in entry.reviewed.wrappedValue = false }
        .onChange(of: value.item.source) { _, _ in entry.reviewed.wrappedValue = false }
    }

    private func append(_ input: AtlasImport.Entry) {
        var entry = input
        entry.proposal.inquiry.source = classify(input.proposal)
        if AtlasImport.duplicate(entry, links: crm.data.links) != nil { entry.included = false }
        if let key = entry.proposal.key, entries.contains(where: {
            $0.proposal.key == key || ($0.proposal.account == entry.proposal.account &&
                                       $0.proposal.stableID == entry.proposal.stableID)
        }) {
            warnings.append("有一封邮件已在当前预览中，已跳过。")
        } else { entries.append(entry) }
    }

    private func permittedBatch<T>(_ list: [T]) -> [T] {
        let slots = max(0, AtlasImport.maxFiles - entries.count)
        if list.count > slots { warnings.append("本批最多再加入 \(slots) 封，其余未读取。") }
        return Array(list.prefix(slots))
    }

    private func previewFiles(_ urls: [URL]) {
        guard !working else { return }
        warnings = []
        let batch = permittedBatch(urls), run = revision
        working = true
        Task {
            let known = sourceNames
            for (index, url) in batch.enumerated() {
                let result = await Task.detached { Result { try AtlasImport.file(url, knownSources: known) } }.value
                guard run == revision else { return }
                switch result {
                case .success(let item): append(item)
                case .failure(let error):
                    warnings.append("文件 \(index + 1)：\((error as? AtlasImport.Invalid)?.errorDescription ?? "读取失败。")")
                }
            }
            working = false
        }
    }

    private func previewPaste() {
        guard !working else { return }
        warnings = []
        let input = pasted, known = sourceNames, run = revision
        working = true
        Task {
            let result = await Task.detached { Result { try AtlasImport.paste(input, knownSources: known) } }.value
            guard run == revision else { return }
            working = false
            switch result {
            case .success(let item): append(item); pasted = ""; showPaste = false
            case .failure(let error): warnings.append((error as? AtlasImport.Invalid)?.errorDescription ?? "解析失败。")
            }
        }
    }

    private func loadSeeds() async {
        guard !seeded, !seedDetails.isEmpty, !working else { return }
        seeded = true
        working = true
        let run = revision, known = sourceNames
        for detail in permittedBatch(seedDetails.filter({ allowAccount($0.message.accountID) })) {
            let proposal = await Task.detached { AtlasIntake.read(detail, knownSources: known) }.value
            guard run == revision, !Task.isCancelled else { return }
            if allowAccount(detail.message.accountID) { append(selectedEntry(detail, proposal: proposal)) }
        }
        working = false
    }

    private func selectedEntry(_ detail: MailDetail, proposal: AtlasIntake) -> AtlasImport.Entry {
        AtlasImport.Entry(proposal: proposal, displayAccount: mail.accounts.first {
            $0.id == detail.message.accountID
        }?.name ?? "本机邮箱", sender: detail.from, recipient: detail.to, replyTo: detail.replyTo)
    }

    private func previewSelected() {
        guard !working else { return }
        warnings = []
        let batch = permittedBatch(selected), known = sourceNames, run = revision
        working = true
        Task {
            for (index, message) in batch.enumerated() {
                guard run == revision else { return }
                guard allowAccount(message.accountID) else { continue }
                let cached = [mail.detail, mail.threadDetails[message.key], mail.cache.detail(message)]
                    .compactMap { $0 }.first { $0.message.key == message.key && $0.message.origin == message.origin }
                let detail: MailDetail?
                if let cached { detail = cached }
                else if mail.accounts.first(where: { $0.id == message.accountID })?.isIMAPSMTP == true {
                    // Existing IMAP read-through uses BODY.PEEK[]; it does not set Seen.
                    detail = await mail.loadDetail(message)
                } else { detail = nil }
                guard run == revision else { return }
                guard let detail else {
                    warnings.append("邮件 \(index + 1) 正文尚未缓存；可打开原信后重试，或粘贴正文。")
                    continue
                }
                let proposal = await Task.detached { AtlasIntake.read(detail, knownSources: known) }.value
                guard run == revision else { return }
                if allowAccount(message.accountID) { append(selectedEntry(detail, proposal: proposal)) }
            }
            working = false
        }
    }
}
