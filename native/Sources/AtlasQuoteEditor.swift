import SwiftUI
import AppKit
import PDFKit
import CoreText
import UniformTypeIdentifiers

struct AtlasQuotesView: View {
    @ObservedObject var crm: AtlasWorkspace
    @ObservedObject var mail: AppState
    let inquiries: [AtlasInquiry]
    var restrictTo: UUID?
    @State private var edited: AtlasQuote?
    @State private var external: AtlasQuote?
    @State private var outgoing: AtlasQuote?
    @State private var previewed: AtlasPDFPreview?
    private var allowed: Set<UUID> { Set(inquiries.map(\.id)) }
    private var visible: [AtlasQuote] {
        let rows = Dictionary(uniqueKeysWithValues: inquiries.map { ($0.id, $0) })
        let index = AtlasCRMIndex(crm.data)
        return crm.data.quotes.filter { q in
            guard allowed.contains(q.inquiry), let row = rows[q.inquiry],
                  restrictTo == nil || restrictTo == q.inquiry else { return false }
            return restrictTo != nil || AtlasCRMIndex.matches(crm.search, row.searchFields + index.sources(row) + [q.number, q.seller, q.buyer] + q.lines.map(\.equipment))
        }.sorted { ($0.number, $0.version) > ($1.number, $1.version) }
    }
    private func draft(_ inquiry: AtlasInquiry) -> AtlasQuote {
        var item = AtlasQuote(inquiry: inquiry.id)
        item.buyer = inquiry.customer == "未命名客户" ? "" : inquiry.customer
        item.lines = [.init(equipment: inquiry.equipment)]
        return item
    }
    @State private var filter: QuoteFilter = .all
    @State private var deadlineFirst = false
    @Environment(\.colorScheme) private var scheme

    private enum QuoteFilter: String, CaseIterable, Identifiable {
        case all = "全部", draft = "草稿", pending = "待客户回复", answered = "已回复", expiring = "即将到期"
        var id: String { rawValue }
        func includes(_ quote: AtlasQuote) -> Bool {
            switch self {
            case .all: return true
            case .draft: return quote.sentAt == nil
            case .pending: return quote.sentAt != nil && quote.response == nil
            case .answered: return quote.response != nil
            case .expiring: return quote.dueSoon
            }
        }
    }
    private func currentRows(_ source: [AtlasQuote]) -> [AtlasQuote] {
        let filtered = source.filter { restrictTo != nil || filter.includes($0) }
        return deadlineFirst ? filtered.sorted {
            if $0.expires != $1.expires { return $0.expires < $1.expires }
            return ($0.number, $0.version) > ($1.number, $1.version)
        } : filtered
    }

    var body: some View {
        let candidates = visible
        let rows = currentRows(candidates)
        VStack(alignment: .leading, spacing: 12) {
            if restrictTo == nil {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(QuoteFilter.allCases) { item in
                            Button { filter = item } label: {
                                HStack(spacing: 5) {
                                    Text(item.rawValue).fontWeight(filter == item ? .semibold : .regular)
                                    Text(candidates.filter { item.includes($0) }.count.formatted())
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .font(.caption).lineLimit(1).fixedSize()
                                .padding(.horizontal, 9).padding(.vertical, 7)
                                .foregroundStyle(filter == item ? AtlasVisual.stageInk(.fresh, dark: scheme == .dark) : .primary)
                                .background(AtlasVisual.cobalt.opacity(filter == item ? 0.15 : 0.04), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(filter == item ? .isSelected : [])
                        }
                    }.padding(.vertical, 2)
                }.scrollIndicators(.hidden)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "doc.text").foregroundStyle(AtlasVisual.stageInk(.fresh, dark: scheme == .dark))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(restrictTo != nil ? "报价历史" : "报价单")
                            .font(.headline).accessibilityAddTraits(.isHeader)
                        Text("\(rows.count.formatted()) 个版本").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 3)
                    if restrictTo == nil {
                        Menu {
                            Button("按编号与版本") { deadlineFirst = false }
                            Button("按有效期从近到远") { deadlineFirst = true }
                        } label: {
                            Image(systemName: "arrow.up.arrow.down").accessibilityLabel("报价排序")
                        }.fixedSize().help(deadlineFirst ? "按有效期排序" : "按编号和版本排序")
                    }
                    Menu {
                        ForEach(inquiries.filter { !$0.archived }) { item in
                            Button(item.title) { edited = draft(item) }
                        }
                    } label: {
                        Label("新建报价", systemImage: "plus").lineLimit(1)
                    }.fixedSize().disabled(!inquiries.contains { !$0.archived } || crm.busy)
                }.padding(12)
                Divider()
                if rows.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass").font(.title2).foregroundStyle(.secondary)
                        Text(candidates.isEmpty ? "暂无报价" : "此筛选没有报价").font(.headline)
                        Text(candidates.isEmpty ? "从询盘新建报价，草稿不会计为已发送。" : "选择其他状态即可查看报价。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(26)
                }
                ForEach(rows) { quote in
                    quoteRow(quote)
                    if quote.id != rows.last?.id { Divider().padding(.leading, 12) }
                }
            }
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.hairline, lineWidth: 0.75))
        }
        .sheet(item: $edited) { AtlasQuoteEditor(crm: crm, quote: $0) }
        .sheet(item: $previewed) { AtlasQuotePDFSheet(preview: $0) }
        .sheet(item: $outgoing) { AtlasQuoteSendSheet(crm: crm, mail: mail, quote: $0) }
        .confirmationDialog("手动登记已发送？", isPresented: Binding(get: { external != nil }, set: { if !$0 { external = nil } }), titleVisibility: .visible, presenting: external) { quote in
            Button("确认该版本已在外部发送") {
                crm.change { try $0.markQuoteSentExternally(quote.id, at: Date()) }
            }
        } message: { quote in
            Text("只有确认 \(quote.number) V\(quote.version) 已经实际发给客户时才登记。登记后此版本将锁定。")
        }
    }
    private func quoteRow(_ quote: AtlasQuote) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Button { edited = quote } label: {
                    Text("\(quote.number) · V\(quote.version)").font(.subheadline.weight(.semibold)).lineLimit(1)
                }.buttonStyle(.plain).help(quote.sentAt == nil ? "编辑草稿" : "查看快照")
                Text(quote.buyer.isEmpty ? "未填写客户" : quote.buyer)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if restrictTo == nil, let row = crm.data.inquiry(quote.inquiry) { AtlasCustomerLine(item: row) }
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 5) {
                Text(quote.formatted(quote.total)).font(.subheadline.monospacedDigit().weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
                HStack(spacing: 4) {
                    Text(quote.status).font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(AtlasVisual.violet.opacity(0.12), in: Capsule())
                    if AtlasBeijing.calendar.startOfDay(for: quote.expires) < AtlasBeijing.calendar.startOfDay(for: Date()) {
                        Text("已过期").font(.caption2).foregroundStyle(AtlasVisual.stageInk(.pricing, dark: scheme == .dark))
                    } else if quote.dueSoon {
                        Text("七天内到期").font(.caption2).foregroundStyle(AtlasVisual.stageInk(.pricing, dark: scheme == .dark))
                    }
                }.lineLimit(1)
            }
            Menu {
                Button(quote.sentAt == nil ? "编辑草稿" : "查看快照") { edited = quote }
                if quote.sentAt == nil {
                    Button("确认已在外部发送") { external = quote }.disabled(!quote.ready)
                } else {
                    Button("创建新版本") {
                        var next = quote
                        next.id = UUID(); next.sentAt = nil; next.response = nil; next.receipt = nil
                        next.version = (crm.data.quotes.filter { $0.number == quote.number }.map(\.version).max() ?? quote.version) + 1
                        edited = next
                    }
                    ForEach(AtlasQuote.Response.allCases, id: \.rawValue) { response in
                        Button(response.rawValue) { crm.change { try $0.setQuoteResponse(quote.id, response: response) } }
                    }
                }
                Button("预览 PDF") {
                    do { previewed = .init(data: try AtlasPDF.make(quote)) }
                    catch { crm.error = "无法生成报价预览。请检查报价资料。" }
                }.disabled(!quote.ready)
                Button("导出 PDF") { export(quote) }.disabled(!quote.ready)
                if quote.sentAt == nil {
                    Button("加入原生邮件草稿") { outgoing = quote }.disabled(!quote.ready || mail.accounts.isEmpty)
                }
            } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("报价操作") }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    @MainActor private func export(_ quote: AtlasQuote) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(quote.number)-V\(quote.version).pdf"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try AtlasPDF.export(quote, to: url) }
            catch { crm.error = "无法导出报价 PDF。请检查目标文件权限和磁盘空间。" }
        }
    }
}

private struct AtlasQuoteEditor: View {
    @ObservedObject var crm: AtlasWorkspace
    @State var quote: AtlasQuote
    @Environment(\.dismiss) private var dismiss
    @AppStorage("atlas.quote.sellers.v1") private var sellerData: Data = Data()
    @State private var showingSellers = false
    private var sellers: [String] { (try? JSONDecoder().decode([String].self, from: sellerData)) ?? [] }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(quote.number) · V\(quote.version)").font(.title2.bold())
                Spacer()
                Text(quote.status).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let item = crm.data.inquiry(quote.inquiry) {
                        let missing = [item.kind.isEmpty ? "客户身份" : "", item.material.isEmpty ? "物料" : "",
                                       item.photos.isEmpty ? "实际物料照片或视频" : "", item.capacity.isEmpty ? "产能" : ""].filter { !$0.isEmpty }
                        if !missing.isEmpty { Label("询盘待确认：\(missing.joined(separator: "、"))", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    }
                    GroupBox("报价资料") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                TextField("公司抬头", text: $quote.seller)
                                Menu("选择抬头") {
                                    ForEach(sellers, id: \.self) { seller in Button(seller) { quote.seller = seller } }
                                    if !sellers.isEmpty { Divider() }
                                    Button("管理报价主体") { showingSellers = true }
                                }.fixedSize()
                                TextField("客户抬头", text: $quote.buyer)
                            }
                            HStack {
                                Picker("币种", selection: $quote.currency) { ForEach(AtlasQuote.currencies, id: \.self) { Text($0) } }
                                TextField("贸易条款", text: $quote.tradeTerm); TextField("港口", text: $quote.port)
                            }
                            HStack { TextField("交期", text: $quote.delivery); TextField("付款", text: $quote.payment); TextField("保修", text: $quote.warranty) }
                            DatePicker("有效期", selection: $quote.expires, displayedComponents: .date)
                        }.padding(5)
                    }
                    ForEach($quote.lines) { $line in
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    TextField("设备 / 选配名称", text: $line.equipment)
                                    TextField("数量", value: $line.quantity, format: .number).frame(width: 67)
                                    TextField("单价", value: $line.unitPrice, format: .number).frame(width: 115)
                                    Button(role: .destructive) { let id = line.id; quote.lines.removeAll { $0.id == id } } label: {
                                        Image(systemName: "trash").accessibilityLabel("删除该行")
                                    }.disabled(quote.lines.count <= 1)
                                }
                                TextField("规格", text: $line.specification, axis: .vertical).lineLimit(1...4)
                                Text("小计 \(quote.formatted(quote.subtotal(line)))").font(.caption.monospacedDigit())
                            }.padding(5)
                        }
                    }
                    Button("添加行", systemImage: "plus") { quote.lines.append(.init()) }
                    TextField("备注", text: $quote.notes, axis: .vertical).lineLimit(2...5)
                }.disabled(quote.sentAt != nil)
            }
            Divider()
            HStack {
                Text("总计 \(quote.formatted(quote.total))").font(.headline.monospacedDigit())
                Spacer()
                Button(quote.sentAt == nil ? "取消" : "关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if quote.sentAt == nil {
                    Button("保存草稿") {
                        let saved = quote
                        crm.change({ try $0.saveQuote(saved) }) { dismiss() }
                    }.buttonStyle(.borderedProminent).disabled(crm.busy)
                }
            }
        }.textFieldStyle(.roundedBorder).padding(20).frame(width: 620, height: 575)
        .sheet(isPresented: $showingSellers) { AtlasQuoteSellerSettings(sellerData: $sellerData) }
    }
}

@MainActor
enum AtlasPDF {
    /// Draw the quote into a new PDF only; this never marks it as sent.
    static func export(_ q: AtlasQuote, to url: URL) throws { try make(q).write(to: url, options: .atomic) }
    static func make(_ q: AtlasQuote) throws -> Data {
        guard q.ready else { throw AtlasError.invalid }
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw AtlasError.invalid }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let regular: [NSAttributedString.Key:Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.black, .paragraphStyle: paragraph]
        let strong: [NSAttributedString.Key:Any] = [.font: NSFont.boldSystemFont(ofSize: 13), .foregroundColor: NSColor.black, .paragraphStyle: paragraph]
        let width: CGFloat = 507
        var y: CGFloat = 0
        var page = 0
        var table = false
        func tableHeader() {
            context.setFillColor(NSColor(calibratedRed: 0.91, green: 0.94, blue: 1, alpha: 1).cgColor)
            context.fill(CGRect(x: 37, y: y - 3, width: 521, height: 23))
            draw("设备 / 规格    ·    数量 × 单价    ·    小计", attrs: strong, height: 19)
        }
        func draw(_ string: String, attrs: [NSAttributedString.Key:Any], height: CGFloat) {
            (string as NSString).draw(with: CGRect(x: 44, y: y, width: width, height: height), options: [.usesLineFragmentOrigin,.usesFontLeading], attributes: attrs)
            y += height + 5
        }
        func begin() {
            context.beginPDFPage(nil)
            context.saveGState()
            context.translateBy(x: 0, y: 842); context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            y = 44
            page += 1
            draw("报价单  \(q.number) · V\(q.version)", attrs: strong, height: 29)
            if table { tableHeader() }
        }
        func end() {
            ("\(q.number)  ·  V\(q.version)  ·  \(page)" as NSString).draw(at: NSPoint(x: 44, y: 807), withAttributes: regular)
            NSGraphicsContext.restoreGraphicsState()
            context.restoreGState()
            context.endPDFPage()
        }
        func write(_ full: String, attrs: [NSAttributedString.Key:Any]) {
            // Create each line with the same typesetter that draws it into the PDF
            // so page breaks preserve the original glyphs and selectable text.
            var lineAttrs = attrs
            lineAttrs.removeValue(forKey: .foregroundColor)
            lineAttrs[NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)] = true
            for paragraphText in full.components(separatedBy: .newlines) {
                let attributed = NSAttributedString(string: paragraphText.isEmpty ? " " : paragraphText, attributes: lineAttrs)
                let source = attributed.string as NSString
                let typesetter = CTTypesetterCreateWithAttributedString(attributed as CFAttributedString)
                var index = 0
                while index < source.length {
                    let suggested = CTTypesetterSuggestLineBreak(typesetter, index, Double(width))
                    let length = suggested > 0 ? suggested : source.rangeOfComposedCharacterSequence(at: index).length
                    let line = CTTypesetterCreateLine(typesetter, CFRange(location: index, length: length))
                    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                    CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                    let height = max(14, ceil(ascent + descent + max(0, leading)))
                    if y + height > 792 { end(); begin() }
                    context.saveGState()
                    context.translateBy(x: 44, y: y + ceil(ascent))
                    context.scaleBy(x: 1, y: -1)
                    context.setFillColor(NSColor.black.cgColor)
                    context.textMatrix = .identity
                    context.textPosition = .zero
                    CTLineDraw(line, context)
                    context.restoreGState()
                    y += height
                    index += length
                }
            }
            y += 7
        }
        begin()
        write("报价方：\(q.seller)\n客户：\(q.buyer)\n贸易条款：\(q.tradeTerm) \(q.port)\n有效期：\(q.expires.formatted(date: .abbreviated, time: .omitted))", attrs: regular)
        table = true
        if y + 45 > 792 { end(); begin() } else { tableHeader() }
        for (index, line) in q.lines.enumerated() {
            if y + 38 > 792 { end(); begin() }
            write("\(index + 1). \(line.equipment)  ·  \(line.quantity) × \(q.formatted(line.unitPrice))  ·  \(q.formatted(q.subtotal(line)))", attrs: strong)
            if !line.specification.isEmpty { write(line.specification, attrs: regular) }
        }
        table = false
        write("总计：\(q.formatted(q.total))", attrs: strong)
        write("交期：\(q.delivery)\n付款：\(q.payment)\n保修：\(q.warranty)\n\(q.notes)", attrs: regular)
        end()
        context.closePDF()
        return data as Data
    }
}

private struct AtlasPDFPreview: Identifiable {
    let id = UUID()
    let data: Data
}

private struct AtlasQuotePDFSheet: View {
    let preview: AtlasPDFPreview
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).padding(12)
            AtlasNativePDFView(data: preview.data)
        }.frame(minWidth: 540, idealWidth: 720, minHeight: 520, idealHeight: 720)
    }
}
private struct AtlasNativePDFView: NSViewRepresentable {
    let data: Data
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = PDFDocument(data: data)
        view.autoScales = true
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {}
}

private struct AtlasQuoteSellerSettings: View {
    @Binding var sellerData: Data
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss
    private var values: [String] { (try? JSONDecoder().decode([String].self, from: sellerData)) ?? [] }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func update(_ names: [String]) { if let data = try? JSONEncoder().encode(names) { sellerData = data } }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("报价主体").font(.title2.bold())
            Text("仅用于新草稿选择，不会修改已有报价抬头。").foregroundStyle(.secondary)
            List {
                ForEach(values, id: \.self) { value in
                    HStack { Text(value); Spacer(); Button("移除", role: .destructive) { update(values.filter { $0 != value }) } }
                }
            }
            HStack {
                TextField("公司抬头", text: $name)
                Button("添加") { update(values + [cleanName]); name = "" }
                    .disabled(cleanName.isEmpty || cleanName.count > 250 || values.count >= 50 || values.contains(cleanName))
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 480, height: 320)
    }
}

private struct AtlasQuoteSendSheet: View {
    @ObservedObject var crm: AtlasWorkspace
    @ObservedObject var mail: AppState
    let quote: AtlasQuote
    @Environment(\.dismiss) private var dismiss
    @State private var accountID = ""
    @State private var failure: String?
    private var inquiry: AtlasInquiry? { crm.data.inquiry(quote.inquiry) }
    private var recipient: String? { inquiry.flatMap { AtlasIntake.safeAddress($0.email) } }
    private var accounts: [MailAccount] {
        let linked = Set(crm.data.links.filter { $0.inquiry == quote.inquiry }.map(\.account))
        return mail.accounts.filter { linked.isEmpty || linked.contains($0.id) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("将报价加入邮件草稿").font(.title2.bold())
            Text("\(quote.number) · V\(quote.version) · \(quote.formatted(quote.total))").monospacedDigit()
            Text("收件人：\(recipient ?? "请先在询盘中核对客户邮箱")")
            Picker("发件账号", selection: $accountID) {
                Text("请选择").tag("")
                ForEach(accounts, id: \.id) { account in Text(account.name).tag(account.id) }
            }
            if accounts.isEmpty { Text("该询盘关联的邮箱账号不可用。").foregroundStyle(.orange) }
            Text("邮件会在原生编辑器中打开，确认后手动发送。移除或替换 PDF、修改收件人或添加抄送，不会自动登记该版本。").foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("打开草稿") { open() }.buttonStyle(.borderedProminent)
                    .disabled(recipient == nil || !accounts.contains(where: { $0.id == accountID }))
            }
        }.padding(20).frame(width: 480)
    }
    private func open() {
        guard let recipient, let inquiry,
              accounts.contains(where: { $0.id == accountID }),
              crm.data.quotes.contains(where: { $0.id == quote.id && $0.sentAt == nil }) else { return }
        let detail = mail.detail.flatMap { active in
            crm.data.links.contains(where: { $0.key == active.message.key && $0.inquiry == inquiry.id }) ? active : nil
        }
        var subject = inquiry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        while subject.lowercased().hasPrefix("re:") { subject = String(subject.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines) }
        if subject.isEmpty { subject = "Quotation \(quote.number)" }
        let greeting = inquiry.name.isEmpty ? "Hello," : "Hello \(inquiry.name),"
        do {
            let pdf = try AtlasPDF.make(quote)
            try mail.composeAtlasQuote(quote, pdf: pdf, accountID: accountID, address: recipient,
                                      subject: "RE: \(subject)", body: "\(greeting)\n\nPlease find our quotation attached. Let me know if you would like to discuss any of the details.", source: detail)
            dismiss()
        } catch { failure = "无法创建带报价 PDF 的草稿，请检查报价资料和本机磁盘权限。" }
    }
}
