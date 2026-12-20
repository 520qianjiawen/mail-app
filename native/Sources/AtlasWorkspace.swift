import SwiftUI
import Combine

@MainActor
final class AtlasWorkspace: ObservableObject {
    enum Page: String, CaseIterable {
        case inquiries = "询盘管理", contacts = "客户资料", mail = "邮件往来", followups = "跟进任务", quotes = "报价管理", statistics = "销售统计"
        var icon: String {
            switch self {
            case .inquiries: return "tray"
            case .contacts: return "person.2"
            case .mail: return "envelope"
            case .followups: return "calendar"
            case .quotes: return "doc.text"
            case .statistics: return "chart.bar"
            }
        }
    }
    @Published private(set) var data = AtlasData() { didSet { revision &+= 1 } }
    @Published private(set) var revision: UInt64 = 0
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
    func linked(_ key: String) -> AtlasInquiry? {
        guard let link = data.links.first(where: { $0.key == key && data.configuration.includes($0.account) }) else { return nil }
        return data.inquiry(link.inquiry)
    }
}

private let atlasNavy = AtlasVisual.navy
private let atlasBlue = AtlasVisual.cobalt
private let atlasAmber = AtlasVisual.amber

struct AtlasDashboard: View {
    @ObservedObject var crm: AtlasWorkspace
    @ObservedObject var mail: AppState
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @AppStorage("atlas.ui.board") private var board = false
    @State private var sidebar = true
    @State private var category = "全部询盘"
    @State private var stage: AtlasStage?
    @State private var country = ""
    @State private var account = ""
    @State private var sort = "最新"
    @State private var index = 0
    @State private var now = Date()
    @State private var selectedContact: UUID?
    @State private var recentOnly = false
    private let ticker = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
    private var background: Color { scheme == .dark ? Color(red: 0.07, green: 0.10, blue: 0.16) : Color(red: 245/255, green: 247/255, blue: 251/255) }
    private var surface: Color { scheme == .dark ? Color(red: 0.12, green: 0.16, blue: 0.24) : .white }
    private var hairline: Color { scheme == .dark ? Color.white.opacity(0.095) : Color(red: 0.88, green: 0.91, blue: 0.95) }
    private var visiblePipeline: [AtlasStage: Int] {
        Dictionary(grouping: scope.filter { !$0.archived }, by: \.stage).mapValues(\.count)
    }
    private var scope: [AtlasInquiry] {
        crm.data.inquiries.filter { row in
            (!recentOnly || row.created >= (Calendar.current.date(byAdding: .day, value: -30, to: now) ?? .distantPast)) &&
            (crm.source.isEmpty || crm.data.sources(row).contains(crm.source)) &&
            (country.isEmpty || row.country.localizedCaseInsensitiveContains(country)) &&
            (account.isEmpty || crm.data.links.contains { $0.inquiry == row.id && $0.account == account })
        }
    }
    private var matches: [AtlasInquiry] {
        let text = crm.search.trimmingCharacters(in: .whitespacesAndNewlines)
        return scope.filter { row in
            (category == "已归档" ? row.archived : !row.archived) &&
            (category != "新询盘" || row.stage == .fresh) &&
            (category != "已星标" || row.starred) &&
            (category != "已报价" || row.stage == .quoted) &&
            (stage == nil || stage == row.stage) &&
            (text.isEmpty || ([row.company,row.name,row.email,row.country,row.title,row.equipment] + crm.data.sources(row))
                .contains { $0.localizedCaseInsensitiveContains(text) })
        }.sorted { lhs,rhs in
            if sort == "最早" { return lhs.created < rhs.created }
            if sort == "跟进日期" {
                let a = crm.data.tasks(lhs).first { !$0.done }?.due ?? .distantFuture
                let b = crm.data.tasks(rhs).first { !$0.done }?.due ?? .distantFuture
                if a != b { return a < b }
            }
            return lhs.created > rhs.created
        }
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                if sidebar { navigation.frame(width: geo.size.width < 1000 ? 198 : 232) }
                VStack(spacing: 0) {
                    toolbar
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            heading
                            switch crm.page {
                            case .inquiries:
                                AtlasPipelineCard(counts: visiblePipeline, selected: stage, date: now, source: crm.source) { picked in
                                    category = "全部询盘"; stage = stage == picked ? nil : picked; index = 0
                                }
                                metrics(columns: geo.size.width < 1100 ? 2 : 4)
                                filters
                                if board { kanban } else { list }
                            case .contacts: contacts
                            case .mail: messages
                            case .followups: followups
                            case .quotes: AtlasQuotesView(crm: crm, mail: mail, inquiries: scope)
                            case .statistics: statistics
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
        .background(atlasNavy)
        .tint(atlasBlue)
        .onChange(of: crm.search) { _, _ in index = 0 }
        .onChange(of: crm.source) { _, _ in index = 0; selectedContact = nil }
        .onReceive(ticker) { now = $0 }
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                AtlasMark().fill(AtlasVisual.lightBlue).frame(width: 20, height: 19)
                    .frame(width: 37, height: 37).background(.white.opacity(0.095), in: RoundedRectangle(cornerRadius: 11))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.10))).accessibilityHidden(true)
                Text("Atlas").font(.system(size: 24, weight: .bold))
                Text("CRM").font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
            }.padding(.bottom, 20).padding(.leading, 8).padding(.top, 12)
            ForEach(AtlasWorkspace.Page.allCases, id: \.self) { item in
                navButton(item.rawValue, icon: item.icon, selected: crm.page == item && crm.source.isEmpty,
                          count: item == .followups ? crm.data.dueTasks(now: now).count : nil) {
                    crm.source = ""; crm.page = item
                }
            }
            Divider().overlay(.white.opacity(0.16)).padding(.vertical, 8)
            Text("网站来源").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.65)).padding(.leading, 10)
            ForEach(crm.data.configuration.sourceNames + [AtlasIntake.direct, AtlasIntake.unknown], id: \.self) { domain in
                navButton(domain, icon: "circle.fill", selected: crm.source == domain,
                    count: crm.data.inquiries.filter { !$0.archived && crm.data.sources($0).contains(domain) }.count) {
                    crm.page = .inquiries; crm.source = domain
                }
            }
            Spacer(minLength: 8)
            navButton("工作区设置", icon: "gearshape", selected: false, count: nil) { crm.settingUp = true }
            navButton("返回邮件", icon: "arrow.left", selected: false, count: nil) { crm.opened = false }
        }
        .padding(12).background(atlasNavy).foregroundStyle(.white)
    }
    private func navButton(_ title: String, icon: String, selected: Bool, count: Int?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon).foregroundStyle(icon == "circle.fill" ? AtlasVisual.sources(title) : Color.white.opacity(selected ? 1 : 0.76)).font(.system(size: icon == "circle.fill" ? 8 : 14)).frame(width: 17)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
                if let count, count > 0 { Text(count.formatted()).font(.caption.monospacedDigit()).padding(5).background(.white.opacity(0.14), in: Capsule()) }
            }
            .padding(.horizontal, 11).frame(height: 37)
            .background(selected ? atlasBlue : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(alignment: .leading) {
                if selected { Capsule().fill(.white.opacity(0.9)).frame(width: 2, height: 15).padding(.leading, 3) }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    private var toolbar: some View {
        HStack(spacing: 12) {
            Button { sidebar.toggle() } label: { Image(systemName: "sidebar.left") }.help("收起或展开导航").accessibilityLabel("收起或展开导航")
            if !sidebar { Button("返回邮件") { crm.opened = false } }
            Text("Atlas CRM › \(crm.page.rawValue)").font(.subheadline).lineLimit(1)
            Spacer(minLength: 4)
            TextField("搜索客户、域名、主题或设备", text: $crm.search).textFieldStyle(.roundedBorder)
                .frame(maxWidth: 285).focused($searchFocused)
                .onSubmit { crm.page = .inquiries; category = "全部询盘"; index = 0 }
                .background(Button("") { searchFocused = true }.keyboardShortcut("k", modifiers: .command).opacity(0).accessibilityHidden(true))
            Button { crm.reload() } label: { Image(systemName: "arrow.clockwise") }.help("重新载入本地资料").accessibilityLabel("重新载入本地资料")
            Button { crm.show(.followups) } label: { Image(systemName: "bell") }.help("查看跟进任务").accessibilityLabel("查看跟进任务")
        }.padding(.horizontal, 20).frame(height: 60).background(surface)
    }
    private var heading: some View {
        HStack {
            Text(crm.page.rawValue).font(.system(size: 29, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if crm.page == .inquiries || crm.page == .mail {
                if !mail.atlasCandidates.isEmpty {
                    Button("待核对（\(mail.atlasCandidates.count)）") { crm.reviewNewMail(mail) }
                        .disabled(crm.checkingCandidates)
                }
                Button("导入邮件") { crm.importing = true }
                Button { crm.intake = AtlasIntake(inquiry: AtlasInquiry(source: AtlasIntake.unknown)) } label: {
                    Label("新建询盘", systemImage: "plus")
                }.buttonStyle(.borderedProminent)
            }
        }
    }
    private func metrics(columns: Int) -> some View {
        let base = scope.filter { !$0.archived }
        let ids = Set(base.map(\.id))
        let today = Set(crm.data.followups.filter {
            !$0.done && ids.contains($0.inquiry) && Calendar.current.isDate($0.due, inSameDayAs: now) && crm.data.inquiry($0.inquiry)?.active == true
        }.map(\.inquiry)).count
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: columns), spacing: 14) {
            metric("全部询盘", count: base.count, icon: "tray", color: atlasBlue, dates: base.map(\.created)) { category = "全部询盘"; stage = nil }
            metric("新询盘", count: base.filter { $0.stage == .fresh }.count, icon: "sparkle", color: .blue, dates: base.filter { $0.stage == .fresh }.map(\.created)) { category = "新询盘"; stage = nil }
            metric("今日跟进", count: today, icon: "calendar", color: atlasAmber) { crm.page = .followups }
            metric("已报价", count: base.filter { $0.stage == .quoted }.count, icon: "doc.text", color: AtlasVisual.violet, dates: crm.data.quotes.filter { ids.contains($0.inquiry) }.compactMap(\.sentAt)) { category = "已报价"; stage = nil }
        }
    }
    private func metric(_ name: String, count: Int, icon: String, color: Color, dates: [Date] = [], action: @escaping () -> Void) -> some View {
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
                    Text(count.formatted()).font(.system(size: 34, weight: .semibold)).monospacedDigit()
                    Spacer(minLength: 0)
                    if enoughHistory { AtlasTrace(values: bins, accent: color) }
                }
            }.padding(14)
                .frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
                .background(surface, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(hairline))
        }.buttonStyle(.plain).accessibilityElement(children: .combine)
    }
    private var filters: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                ForEach(["全部询盘", "新询盘", "已星标", "已报价", "已归档"], id: \.self) { tab in
                    Button(tab) { category = tab; index = 0 }
                        .buttonStyle(.plain).foregroundStyle(category == tab ? atlasBlue : Color.secondary)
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
                Picker("排序", selection: $sort) { ForEach(["最新","最早","跟进日期"], id: \.self) { Text($0) } }.frame(maxWidth: 150)
                Toggle("近 30 天", isOn: $recentOnly).toggleStyle(.checkbox)
                Button("清空") { crm.search = ""; crm.source = ""; stage = nil; account = ""; country = ""; recentOnly = false; index = 0 }
            }.onChange(of: stage) { _, _ in index = 0 }
             .onChange(of: account) { _, _ in index = 0 }
             .onChange(of: country) { _, _ in index = 0 }
        }.padding(14).background(surface, in: RoundedRectangle(cornerRadius: 13))
    }
    private var list: some View {
        let rows = matches
        let page = min(index, max(0, (rows.count - 1) / 10))
        return VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty { empty(crm.loaded ? "没有符合条件的询盘" : "载入本地资料", "可从邮件阅读区转为询盘，或手动新建。", icon: "tray") }
            ForEach(Array(rows.dropFirst(page * 10).prefix(10))) { item in
                HStack(spacing: 12) {
                    Button {
                        var next = item; next.starred.toggle()
                        let changed = next
                        crm.change { data in try data.save(changed, link: nil, existingOnly: false) }
                    } label: { Image(systemName: item.starred ? "star.fill" : "star").foregroundStyle(item.starred ? atlasAmber : Color.secondary) }
                    .buttonStyle(.plain).accessibilityLabel(item.starred ? "取消星标" : "添加星标")
                    Button { crm.inquiryID = item.id } label: {
                        HStack(spacing: 12) {
                            Text(String(item.customer.prefix(2)).uppercased()).font(.caption.bold()).frame(width: 35, height: 35)
                                .foregroundStyle(atlasBlue).background(atlasBlue.opacity(0.12), in: Circle())
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.customer).font(.subheadline.bold()).lineLimit(1)
                                Text(item.name.isEmpty ? item.email : item.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }.frame(minWidth: 90, maxWidth: .infinity, alignment: .leading)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                Text(item.created, style: .date).font(.caption).foregroundStyle(.secondary)
                            }.frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
                            Text(crm.data.sources(item).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(width: 110, alignment: .leading)
                            AtlasStageBadge(stage: item.stage)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.padding(.horizontal, 16).frame(minHeight: 67)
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
        }.background(surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(hairline))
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
                                        Text(item.customer).font(.caption).foregroundStyle(.secondary)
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
                    }.padding(12).frame(width: 250).background(atlasBlue.opacity(0.07), in: RoundedRectangle(cornerRadius: 13))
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
    private var contacts: some View {
        let query = crm.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = Dictionary(grouping: scope.filter { item in
            query.isEmpty || [item.customer,item.email,item.country].contains { $0.localizedCaseInsensitiveContains(query) }
        }, by: \.contactID).values.sorted { ($0.first?.customer ?? "") < ($1.first?.customer ?? "") }
        return VStack(alignment: .leading, spacing: 9) {
            if groups.isEmpty { empty("暂无客户资料", "将邮件转为询盘时可创建客户，或复用现有客户。", icon: "person.2") }
            ForEach(Array(groups.indices), id: \.self) { groupIndex in
                let rows = groups[groupIndex]
                if let first = rows.first {
                    Button {
                        selectedContact = selectedContact == first.contactID ? nil : first.contactID
                    } label: {
                        HStack { VStack(alignment: .leading) { Text(first.customer).font(.headline); Text(first.email).foregroundStyle(.secondary) }
                            Spacer(); Text("\(rows.count) 个项目"); Image(systemName: "chevron.right")
                        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(surface, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                    if selectedContact == first.contactID {
                        ForEach(rows) { row in
                            Button { crm.inquiryID = row.id } label: { Label(row.title, systemImage: "tray") }.padding(.leading, 16)
                        }
                    }
                }
            }
        }
    }
    private var messages: some View {
        let ids = Set(scope.map(\.id))
        let records = crm.data.links.filter { ids.contains($0.inquiry) && crm.data.configuration.includes($0.account) }.sorted { $0.date > $1.date }
        return VStack(alignment: .leading, spacing: 8) {
            if records.isEmpty { empty("暂无已关联邮件", "只显示已确认关联的邮件，不扫描现有邮箱。", icon: "envelope") }
            ForEach(records) { link in
                AtlasMailLink(crm: crm, mail: mail, link: link).padding(12).background(surface, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }
    private var followups: some View {
        let ids = Set(scope.map(\.id))
        let rows = crm.data.followups.filter { ids.contains($0.inquiry) }.sorted { $0.due < $1.due }
        let day = Calendar.current.startOfDay(for: now)
        let open = rows.filter { !$0.done && crm.data.inquiry($0.inquiry)?.active == true }
        return VStack(alignment: .leading, spacing: 16) {
            if rows.isEmpty { empty("暂无跟进任务", "打开一条询盘即可安排跟进日期。", icon: "calendar") }
            taskSection("已逾期", open.filter { $0.due < day })
            taskSection("今天", open.filter { Calendar.current.isDate($0.due, inSameDayAs: now) })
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
                    HStack { Text(task.title); Spacer(); Text(task.due, style: .date).foregroundStyle(.secondary); Image(systemName: "chevron.right") }
                        .padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain)
            }
        }
    }
    private var statistics: some View {
        let active = scope.filter { !$0.archived }
        let countries = Dictionary(grouping: active.filter { !$0.country.isEmpty }, by: \.country)
        let ids = Set(active.map(\.id))
        let delivered = crm.data.quotes.filter { ids.contains($0.inquiry) && $0.sentAt != nil }
        let latest = Dictionary(grouping: delivered, by: \.number).values.compactMap { $0.max { $0.version < $1.version } }
        let values = Dictionary(grouping: latest, by: \.currency)
        return VStack(alignment: .leading, spacing: 17) {
            HStack {
                Toggle("近 30 天", isOn: $recentOnly).toggleStyle(.checkbox)
                Picker("邮箱", selection: $account) {
                    Text("全部").tag("")
                    ForEach(mail.accounts.filter { crm.data.configuration.includes($0.id) }) { Text(mail.email(for: $0.id)).tag($0.id) }
                }.frame(maxWidth: 210)
            }
            metrics(columns: 2)
            if !values.isEmpty { Text("已发报价 · 按币种").font(.headline) }
            ForEach(values.keys.sorted(), id: \.self) { currency in
                if let rows = values[currency], let first = rows.first {
                    Button { crm.page = .quotes } label: {
                        HStack { Text(first.formatted(rows.reduce(Decimal.zero) { $0 + $1.total })); Spacer(); Text("\(rows.count) 份报价") }
                            .padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain)
                }
            }
            if !countries.isEmpty { Text("客户地区").font(.headline) }
            ForEach(countries.keys.sorted(), id: \.self) { region in
                Button { country = region; stage = nil; category = "全部询盘"; crm.page = .inquiries; index = 0 } label: {
                    HStack { Text(region); Spacer(); Text((countries[region]?.count ?? 0).formatted()) }
                        .padding(12).background(surface, in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain)
            }
            Text("销售阶段").font(.headline)
            ForEach(AtlasStage.allCases) { item in
                let count = scope.filter { !$0.archived && $0.stage == item }.count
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
            Image(systemName: icon).font(.title2).foregroundStyle(atlasBlue)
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
    var body: some View {
        Button {
            if let message = mail.messageStore[link.key], message.accountID == link.account {
                crm.inquiryID = nil; crm.opened = false; mail.open(message)
            } else { crm.error = AtlasError.unavailable.errorDescription }
        } label: {
            HStack {
                Image(systemName: "envelope")
                VStack(alignment: .leading) { Text(link.subject.isEmpty ? "（无主题）" : link.subject).lineLimit(2); Text(link.source).font(.caption).foregroundStyle(.secondary) }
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
