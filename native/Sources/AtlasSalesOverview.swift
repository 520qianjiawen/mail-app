import SwiftUI

/// Read-only scoped overview. Currency amounts are never combined across currencies.
struct AtlasSalesOverview: View {
    let inquiries: [AtlasInquiry]
    let quotes: [AtlasQuote]
    let showQuotes: () -> Void
    let chooseCountry: (String) -> Void
    let chooseStage: (AtlasStage) -> Void
    @Environment(\.colorScheme) private var scheme

    private struct CurrencyRow: Identifiable {
        var id: String
        var count: Int
        var amount: String
    }
    private var totals: [CurrencyRow] {
        let sent = quotes.filter { $0.sentAt != nil }
        let latest = Dictionary(grouping: sent, by: \.number).values.compactMap { versions in
            versions.max { $0.version < $1.version }
        }
        let byCurrency = Dictionary(grouping: latest, by: \.currency)
        return byCurrency.keys.sorted().compactMap { currency in
            guard let rows = byCurrency[currency], let sample = rows.first else { return nil }
            return CurrencyRow(id: currency, count: rows.count,
                               amount: sample.formatted(rows.reduce(Decimal.zero) { $0 + $1.total }))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    pipeline.frame(minWidth: 250)
                    geography.frame(minWidth: 250)
                }
                VStack(alignment: .leading, spacing: 12) {
                    pipeline
                    geography
                }
            }
            money
        }
    }
    private var pipeline: some View {
        let counts = Dictionary(grouping: inquiries, by: \.stage).mapValues(\.count)
        return card("销售阶段", note: "当前筛选内的未归档询盘", icon: "point.3.connected.trianglepath.dotted") {
            ForEach(AtlasStage.allCases) { stage in
                let count = counts[stage, default: 0]
                bar(stage.label, count: count, scale: inquiries.count,
                    tint: AtlasVisual.stageInk(stage, dark: scheme == .dark)) { chooseStage(stage) }
            }
        }
    }
    private var geography: some View {
        let known = inquiries.filter { !$0.country.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let grouped = Dictionary(grouping: known, by: \.country).mapValues(\.count)
        let ranked = grouped.keys.sorted {
            let l = grouped[$0, default: 0], r = grouped[$1, default: 0]
            return l == r ? $0 < $1 : l > r
        }
        return card("询盘地区", note: "\(grouped.count.formatted()) 个地区 · 未填写 \((inquiries.count - known.count).formatted()) 条", icon: "globe") {
            if ranked.isEmpty {
                Text("暂无可统计的地区").font(.caption).foregroundStyle(.secondary).padding(.vertical, 9)
            }
            ForEach(ranked, id: \.self) { region in
                let label = AtlasCountryBadge.flag(region).map { "\($0)  \(region)" } ?? region
                bar(label, count: grouped[region, default: 0], scale: inquiries.count,
                    tint: AtlasVisual.stageInk(.fresh, dark: scheme == .dark)) { chooseCountry(region) }
            }
        }
    }
    private var money: some View {
        let values = totals
        return card("已发报价", note: "每个报价编号仅统计最新已发版本；金额按币种分别合计。", icon: "doc.text") {
            if values.isEmpty {
                Text("当前范围没有已发送报价。草稿不计入金额。").font(.caption).foregroundStyle(.secondary).padding(.vertical, 9)
            }
            ForEach(values) { row in
                HStack(spacing: 10) {
                    Text(row.id).font(.caption.monospaced().weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(AtlasVisual.violet.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    Text("\(row.count.formatted()) 份").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 5)
                    Text(row.amount).font(.subheadline.monospacedDigit().weight(.semibold))
                }.padding(.vertical, 3)
            }
            if !values.isEmpty {
                Button("查看报价管理", systemImage: "arrow.up.right", action: showQuotes)
                    .buttonStyle(.link).font(.caption)
            }
        }
    }
    private func card<Content: View>(_ title: String, note: String, icon: String,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: icon).font(.headline).accessibilityAddTraits(.isHeader)
            Text(note).font(.caption).foregroundStyle(.secondary)
            Divider().padding(.vertical, 2)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.hairline, lineWidth: 0.75))
    }
    private func bar(_ label: String, count: Int, scale: Int, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                HStack(spacing: 5) {
                    Text(label).font(.subheadline).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(count.formatted()).font(.caption.monospacedDigit().weight(.semibold))
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
                GeometryReader { proxy in
                    Capsule().fill(tint.opacity(0.14))
                        .overlay(alignment: .leading) {
                            Capsule().fill(tint).frame(width: scale > 0 ? min(proxy.size.width, proxy.size.width * CGFloat(count) / CGFloat(scale)) : 0)
                        }
                }.frame(height: 4).accessibilityHidden(true)
            }.padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint("查看对应询盘")
    }
}
