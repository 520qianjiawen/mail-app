import SwiftUI

struct AtlasIntakeEditor: View {
    @ObservedObject var crm: AtlasWorkspace
    let seed: AtlasIntake
    @State private var row: AtlasInquiry
    @State private var existing: UUID?
    @State private var reuse: UUID?
    @State private var pasted = ""
    @State private var reviewed = false
    @State private var parsed: AtlasIntake
    init(crm: AtlasWorkspace, seed: AtlasIntake) {
        self.crm = crm; self.seed = seed
        _row = State(initialValue: seed.inquiry)
        _parsed = State(initialValue: seed)
    }
    private var candidates: [AtlasInquiry] {
        guard let email = AtlasIntake.safeAddress(row.email) else { return [] }
        return crm.data.inquiries.filter { $0.email.caseInsensitiveCompare(email) == .orderedSame }.sorted { $0.created > $1.created }
    }
    private var invalid: Bool {
        if parsed.key != nil {
            guard AtlasIntake.safeAddress(row.email) != nil, reviewed else { return true }
            if let existing, !candidates.contains(where: { $0.id == existing }) { return true }
        } else if !row.email.isEmpty, AtlasIntake.safeAddress(row.email) == nil { return true }
        return (existing == nil && row.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || crm.busy
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack { Text(seed.key == nil ? "新建询盘" : "确认邮件与询盘").font(.title2.bold()); Spacer(); Button("取消") { crm.intake = nil }.keyboardShortcut(.cancelAction) }
                .padding(18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    if seed.key == nil {
                        DisclosureGroup("粘贴邮件内容") {
                            TextEditor(text: $pasted).frame(minHeight: 95).accessibilityLabel("邮件纯文本")
                            Button("解析预览") {
                                parsed = AtlasIntake.parse(pasted)
                                row = parsed.inquiry; reviewed = false; existing = nil; reuse = nil
                            }.disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    if parsed.conflict {
                        Label("客户地址与 Reply-To 不一致，请人工核对。", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        ForEach(parsed.candidates, id: \.self) { email in Button(email) { row.email = email } }
                    }
                    AtlasFields(row: $row, sourceNames: crm.data.configuration.sourceNames, showsContactFields: existing == nil)
                    if let signature = parsed.signature {
                        AtlasSignatureEvidence(signature: signature, previous: existing.flatMap { crm.data.inquiry($0) } ?? reuse.flatMap { id in candidates.first { $0.contactID == id } })
                    }
                    if !candidates.isEmpty {
                        GroupBox("此邮箱存在历史项目") {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("仅按邮箱提示，不会自动合并。").font(.caption).foregroundStyle(.secondary)
                                if parsed.key != nil {
                                    Picker("关联已有询盘", selection: $existing) {
                                        Text("不关联，创建新项目").tag(UUID?.none)
                                        ForEach(candidates) { Text($0.title).tag(Optional($0.id)) }
                                    }
                                }
                                if existing == nil {
                                    Picker("新项目的客户", selection: $reuse) {
                                        Text("新建客户").tag(UUID?.none)
                                        ForEach(Array(Set(candidates.map(\.contactID))).sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                                            Text(candidates.first(where: { $0.contactID == id })?.customer ?? "现有客户").tag(Optional(id))
                                        }
                                    }
                                }
                            }.padding(5)
                        }
                    }
                    if parsed.key != nil {
                        Toggle("我已核对客户邮箱和来源", isOn: $reviewed)
                    }
                    if let error = crm.error { Text(error).foregroundStyle(.red) }
                }.padding(18)
            }
            Divider()
            HStack { Spacer(); Button(existing == nil ? "保存询盘" : "确认关联") { save() }.buttonStyle(.borderedProminent).disabled(invalid).keyboardShortcut(.defaultAction) }
                .padding(16)
        }
        .frame(minWidth: 530, idealWidth: 620, maxWidth: 680, minHeight: 470, idealHeight: 630, maxHeight: 710)
        .onChange(of: row.email) { _, _ in reviewed = false; existing = nil; reuse = nil }
        .onChange(of: row.source) { _, _ in reviewed = false }
    }
    private func save() {
        guard !invalid else { return }
        var item = row
        if let reuse, candidates.contains(where: { $0.contactID == reuse }) { item.contactID = reuse }
        if let existing, let previous = candidates.first(where: { $0.id == existing }) { item = previous }
        let target = item
        let matchExisting = existing != nil
        let link = parsed.link(to: target, source: row.source)
        crm.change({ try $0.save(target, link: link, existingOnly: matchExisting) }) {
            crm.intake = nil
            if crm.opened { crm.inquiryID = target.id }
            else { crm.inspector = true }
        }
    }
}

private struct AtlasFields: View {
    @Binding var row: AtlasInquiry
    var sourceNames: [String] = []
    var showsContactFields = true
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("询盘主题", text: $row.title)
            TextField("客户邮箱", text: $row.email)
            Picker("网站来源", selection: $row.source) {
                ForEach(sourceNames + [AtlasIntake.direct, AtlasIntake.unknown], id: \.self) { Text($0) }
                if !(sourceNames + [AtlasIntake.direct, AtlasIntake.unknown]).contains(row.source) {
                    Text(row.source.isEmpty ? "来源待确认" : row.source).tag(row.source)
                }
            }
            if showsContactFields {
                HStack { TextField("公司", text: $row.company); TextField("联系人", text: $row.name) }
                HStack {
                    TextField("职位", text: Binding(get: { row.jobTitle ?? "" }, set: { row.jobTitle = $0 }))
                    TextField("电话 / WhatsApp", text: Binding(get: { row.phone ?? "" }, set: { row.phone = $0 }))
                }
                HStack { TextField("公司网站", text: $row.website); TextField("国家或地区", text: Binding(get: { row.country }, set: { row.country = $0; row.countryIsEstimated = nil })) }
                Picker("客户身份", selection: $row.kind) {
                    Text("待确认").tag(""); Text("终端用户").tag("终端用户"); Text("贸易商").tag("贸易商")
                }
                GroupBox("设备与技术需求") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack { TextField("设备或型号", text: $row.equipment); TextField("物料", text: $row.material) }
                        HStack { TextField("进料尺寸及厚度", text: $row.feed); TextField("产能与单位", text: $row.capacity) }
                        HStack { TextField("目标出料", text: $row.output); TextField("电压与频率", text: $row.power) }
                        HStack { TextField("预算", text: $row.budget); TextField("交期", text: $row.delivery) }
                        Picker("物料照片或视频", selection: $row.photos) {
                            Text("待确认／未收到").tag("")
                            Text("已收到").tag("已收到")
                            Text("客户暂无法提供").tag("客户暂无法提供")
                        }
                    }.padding(5)
                }
                TextField("备注", text: $row.notes, axis: .vertical).lineLimit(2...4)
            }
        }.textFieldStyle(.roundedBorder)
    }
}

struct AtlasInquiryEditor: View {
    @ObservedObject var crm: AtlasWorkspace
    @ObservedObject var mail: AppState
    var id: UUID
    var compact = false
    @State private var edited: AtlasInquiry?
    @State private var task: AtlasFollowup?
    @State private var unlink: AtlasLink?
    @State private var composeLink: AtlasLink?
    @State private var companyAnalysisRow: AtlasInquiry?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                AtlasMailMark(size: 16)
                Text("Atlas CRM").font(.headline)
                Spacer()
                Button {
                    crm.inquiryID = nil; crm.inspector = false
                } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("关闭").accessibilityLabel("关闭询盘详情")
            }.padding(13)
            Divider()
            if let row = crm.data.inquiry(id) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(row.displayName.isEmpty ? "未识别姓名" : row.displayName).font(.title2.bold()).textSelection(.enabled)
                        Text(row.title).font(.headline).textSelection(.enabled)
                        AtlasStageBadge(stage: row.stage)
                        if !row.company.isEmpty { Text(row.company).font(.subheadline.weight(.medium)).textSelection(.enabled) }
                        HStack(spacing: 12) {
                            AtlasRegionLabel(item: row)
                            Text(row.created, style: .date).foregroundStyle(.secondary)
                        }.font(.caption)
                        if !row.website.isEmpty { Text(row.website).foregroundStyle(.secondary).textSelection(.enabled) }
                        if let title = row.jobTitle, !title.isEmpty { Text(title).foregroundStyle(.secondary).textSelection(.enabled) }
                        if !row.email.isEmpty { Text(row.email).foregroundStyle(.secondary).textSelection(.enabled) }
                        if let phone = row.phone, !phone.isEmpty { Text(phone).foregroundStyle(.secondary).textSelection(.enabled) }
                        Text(crm.data.sources(row).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        ViewThatFits(in: .horizontal) {
                            HStack { Button("编辑资料") { edited = row }; Button("公司分析录入") { companyAnalysisRow = row }; Button("记录跟进") { task = AtlasFollowup(inquiry: id) }; actions(row) }
                            VStack(alignment: .leading) { Button("编辑资料") { edited = row }; Button("公司分析录入") { companyAnalysisRow = row }; Button("记录跟进") { task = AtlasFollowup(inquiry: id) }; actions(row) }
                        }
                        if let analysis = row.companyAnalysis, !analysis.isEmpty {
                            GroupBox("公司分析") {
                                Text(analysis).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        GroupBox("已知参数") {
                            VStack(alignment: .leading, spacing: 5) {
                                fact("设备", row.equipment); fact("物料", row.material); fact("产能", row.capacity); fact("出料", row.output)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        GroupBox("待确认") {
                            let missing = [
                                (row.website, "公司官网"), (row.kind, "客户身份"), (row.photos, "实际物料照片或视频"),
                                (row.material, "物料"), (row.feed, "进料尺寸及厚度"), (row.capacity, "产能"), (row.output, "目标出料")
                            ].filter { $0.0.isEmpty }.map(\.1)
                            Text(missing.isEmpty ? "所列关键资料已齐" : missing.joined(separator: "、"))
                                .foregroundStyle(missing.isEmpty ? Color.secondary : Color.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text("跟进安排").font(.headline)
                        ForEach(crm.data.tasks(row)) { item in
                            Button { task = item } label: {
                                HStack {
                                    Image(systemName: item.done ? "checkmark.circle" : "calendar")
                                    Text(item.title); Spacer(); Text(item.due, style: .date)
                                }
                            }.buttonStyle(.plain)
                        }
                        Text("关联邮件").font(.headline)
                        ForEach(crm.data.links.filter { $0.inquiry == id }.sorted { $0.date > $1.date }) { link in
                            AtlasMailLink(crm: crm, mail: mail, link: link)
                            HStack {
                                Button("生成筛选回复草稿") { composeLink = link }.disabled(AtlasIntake.safeAddress(row.email) == nil || !mail.accounts.contains { $0.id == link.account })
                                Spacer(minLength: 0)
                                Button("解除关联", role: .destructive) { unlink = link }.controlSize(.small)
                            }
                            Divider()
                        }
                        AtlasQuotesView(crm: crm, mail: mail, inquiries: [row], restrictTo: row.id)
                        Text("历史记录").font(.headline)
                        ForEach(crm.data.history.filter { $0.inquiry == id }.reversed()) { event in
                            HStack { Text(event.text); Spacer(); Text(event.date, style: .date).foregroundStyle(.secondary) }.font(.caption)
                        }
                        if let error = crm.error { Text(error).foregroundStyle(.red) }
                    }.padding(compact ? 13 : 20)
                }
            } else { Text("询盘暂不可用").padding() }
        }
        .sheet(item: $edited) { row in AtlasEditSheet(crm: crm, row: row) }
        .sheet(item: $companyAnalysisRow) { row in AtlasCompanyAnalysisSheet(crm: crm, row: row) }
        .sheet(item: $task) { value in AtlasTaskEditor(crm: crm, task: value) }
        .confirmationDialog("解除该邮件的关联？", isPresented: Binding(get: { unlink != nil }, set: { if !$0 { unlink = nil } }), titleVisibility: .visible, presenting: unlink) { link in
            Button("解除关联", role: .destructive) {
                crm.change { data in
                    data.links.removeAll { $0.key == link.key && $0.inquiry == id }
                    data.history.append(.init(inquiry: id, text: "解除邮件关联"))
                }
            }
        } message: { _ in Text("只移除 CRM 关联，不会删除邮件。") }
        .confirmationDialog("在写信窗口打开草稿？", isPresented: Binding(get: { composeLink != nil }, set: { if !$0 { composeLink = nil } }), titleVisibility: .visible, presenting: composeLink) { link in
            Button("打开草稿") {
                guard let row = crm.data.inquiry(id) else { return }
                let (subject, body) = AtlasIntake.reply(for: row)
                if !mail.composeAtlasDraft(accountID: link.account, address: row.email, subject: subject, body: body) {
                    crm.error = AtlasError.invalid.errorDescription
                }
            }
        } message: { link in
            Text("收件人：\(crm.data.inquiry(id)?.email ?? "")\n发件账号：\(mail.email(for: link.account))\n只打开可编辑草稿，不会发送。")
        }
    }
    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(label).foregroundStyle(.secondary); Text(value.isEmpty ? "待确认" : value) }
    }
    private func actions(_ row: AtlasInquiry) -> some View {
        Menu("阶段与归档") {
            ForEach(AtlasStage.allCases) { phase in
                Button(phase.label) { var value = row; value.stage = phase; save(value) }
            }
            Divider()
            Button(row.archived ? "恢复询盘" : "归档询盘") { var value = row; value.archived.toggle(); save(value) }
        }
    }
    private func save(_ value: AtlasInquiry) { crm.change { try $0.save(value, link: nil, existingOnly: false) } }
}

private struct AtlasEditSheet: View {
    @ObservedObject var crm: AtlasWorkspace
    @State var row: AtlasInquiry
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading) {
            Text("编辑询盘").font(.title2.bold())
            ScrollView { AtlasFields(row: $row, sourceNames: crm.data.configuration.sourceNames) }
            HStack {
                Spacer(); Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    let value = row
                    crm.change({ try $0.save(value, link: nil, existingOnly: false) }) { dismiss() }
                }.buttonStyle(.borderedProminent)
                 .disabled(crm.busy || row.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!row.email.isEmpty && AtlasIntake.safeAddress(row.email) == nil))
            }
        }.padding(20).frame(width: 550, height: 480)
    }
}

private struct AtlasTaskEditor: View {
    @ObservedObject var crm: AtlasWorkspace
    @State var task: AtlasFollowup
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("跟进任务").font(.title2.bold())
            TextField("下一步行动", text: $task.title)
            DatePicker("跟进日期", selection: $task.due, displayedComponents: [.date,.hourAndMinute])
            TextField("沟通结果或备注", text: $task.result, axis: .vertical).lineLimit(2...4)
            Toggle("已完成", isOn: $task.done)
            HStack {
                Spacer(); Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    let value = task
                    crm.change({ data in
                        guard data.inquiry(value.inquiry) != nil else { throw AtlasError.invalid }
                        if let i = data.followups.firstIndex(where: { $0.id == value.id }) { data.followups[i] = value }
                        else { data.followups.append(value) }
                        data.history.append(.init(inquiry: value.inquiry, text: value.done ? "完成跟进" : "更新跟进计划"))
                    }) { dismiss() }
                }.buttonStyle(.borderedProminent)
                    .disabled(crm.busy || task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.textFieldStyle(.roundedBorder).padding(20).frame(width: 420)
    }
}


struct AtlasSignatureEvidence: View {
    let signature: AtlasSignature
    var previous: AtlasInquiry? = nil

    var body: some View {
        DisclosureGroup("邮件签名识别") {
            VStack(alignment: .leading, spacing: 8) {
                if previous == nil {
                    Text("已填入表单，可直接修改。原文仅供核对。").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("关联已有项目不会覆盖旧资料。差异可在客户资料中手动修改。").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(AtlasSignature.Field.allCases) { field in
                    if let value = signature.values[field] {
                        let old = previous.map { AtlasSignature.value(field, in: $0) } ?? ""
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(field.rawValue)：\(value.text)").font(.subheadline)
                            if !old.isEmpty, old.caseInsensitiveCompare(value.text) != .orderedSame {
                                Text("已有：\(old)").font(.caption).foregroundStyle(.orange)
                            }
                            Text("签名原文：\(value.evidence)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
        }
    }
}
