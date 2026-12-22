import SwiftUI

enum AtlasVisual {
    static let navy = Palette.accentDeep
    static let cobalt = Palette.brandFill
    static let lightBlue = Palette.label("#D7CAFF")
    static let amber = Color(red: 194/255, green: 102/255, blue: 19/255)
    static let violet = Color(red: 122/255, green: 79/255, blue: 218/255)

    static func stage(_ stage: AtlasStage) -> Color {
        switch stage {
        case .fresh: return cobalt
        case .qualify: return amber
        case .followup: return Color(red: 0.24, green: 0.51, blue: 0.85)
        case .pricing: return Color(red: 0.75, green: 0.45, blue: 0.22)
        case .quoted: return violet
        case .negotiation: return Color(red: 0.49, green: 0.38, blue: 0.84)
        case .won: return Color(red: 0.18, green: 0.43, blue: 0.30)
        case .lost: return Color(red: 0.42, green: 0.47, blue: 0.56)
        }
    }
    static func stageInk(_ stage: AtlasStage, dark: Bool) -> Color {
        guard dark else { return Self.stage(stage) }
        switch stage {
        case .fresh, .quoted: return Palette.label("#D7CAFF")
        case .qualify, .pricing: return Palette.label("#F0CA86")
        case .followup: return Palette.label("#A8DCE6")
        case .negotiation: return Palette.label("#B4CBFA")
        case .won: return Palette.label("#A7DCB7")
        case .lost: return Palette.label("#C1C4D2")
        }
    }
    private static let sourcePalette: [Color] = [
        Color(red: 0.27, green: 0.46, blue: 1.00),
        Color(red: 0.63, green: 0.48, blue: 0.98),
        Color(red: 0.95, green: 0.61, blue: 0.30),
        Color(red: 0.20, green: 0.66, blue: 0.56),
        Color(red: 0.87, green: 0.38, blue: 0.52),
        Color(red: 0.30, green: 0.62, blue: 0.90)
    ]

    static func sources(_ domain: String) -> Color {
        guard !domain.isEmpty, domain != AtlasIntake.direct, domain != AtlasIntake.unknown else {
            return lightBlue.opacity(0.76)
        }
        let hash = domain.lowercased().utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }
        return sourcePalette[Int(hash % UInt64(sourcePalette.count))]
    }
}

private struct AtlasContours: View {
    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let center = CGPoint(x: size.width * 0.86, y: size.height * 0.41)
            for ring in 0..<18 {
                let base = 24 + CGFloat(ring) * 13
                var path = Path()
                for point in 0...100 {
                    let angle = Double(point) / 100 * Double.pi * 2
                    let wave = 1 + 0.16 * sin(angle * 3 + 0.08 * Double(ring)) + 0.09 * cos(angle * 5 - 0.44)
                    let radius = base * CGFloat(wave)
                    let x = center.x + CGFloat(cos(angle)) * radius * 1.41
                    let y = center.y + CGFloat(sin(angle)) * radius * 0.73 + (x - center.x) * -0.14
                    if point == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                path.closeSubpath()
                context.stroke(path, with: .color(AtlasVisual.lightBlue.opacity(ring.isMultiple(of: 4) ? 0.18 : 0.09)), lineWidth: 0.75)
            }
            var sight = Path()
            sight.move(to: CGPoint(x: center.x - 9, y: center.y))
            sight.addLine(to: CGPoint(x: center.x + 9, y: center.y))
            sight.move(to: CGPoint(x: center.x, y: center.y - 9))
            sight.addLine(to: CGPoint(x: center.x, y: center.y + 9))
            context.stroke(sight, with: .color(.white.opacity(0.30)), lineWidth: 0.75)
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct AtlasPipelineCard: View {
    let counts: [AtlasStage: Int]
    let selected: AtlasStage?
    let date: Date
    let source: String
    var columns: Int = 8
    let choose: (AtlasStage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("销售管线 · 全部日期", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                Text(source.isEmpty ? "全部网站来源" : source)
                    .font(.caption).monospacedDigit().lineLimit(1)
                    .foregroundStyle(.white.opacity(0.83))
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 55), spacing: 5), count: columns), spacing: 5) {
                ForEach(AtlasStage.allCases) { item in
                    Button { choose(item) } label: {
                        HStack(spacing: 3) {
                            Text(item.label).lineLimit(1).minimumScaleFactor(0.78)
                            Spacer(minLength: 0)
                            Text(counts[item, default: 0].formatted())
                                .monospacedDigit().fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 6).frame(height: 30)
                        .background(.white.opacity(item == selected ? 0.26 : 0.10), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(item == selected ? 0.58 : 0.10)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == selected ? .isSelected : [])
                }
            }
        }.padding(12)
            .foregroundStyle(.white)
            .background {
                ZStack {
                    LinearGradient(colors: [AtlasVisual.navy, Palette.brandFill],
                                   startPoint: .leading, endPoint: .trailing)
                    AtlasContours()
                    LinearGradient(colors: [AtlasVisual.navy.opacity(0.88), AtlasVisual.navy.opacity(0.06)],
                                   startPoint: .leading, endPoint: .trailing)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.white.opacity(0.09)))
    }
}

struct AtlasTrace: View {
    let values: [Int]
    let accent: Color
    var body: some View {
        Canvas { context, size in
            guard values.count > 1, let peak = values.max(), peak > 0, size.width > 0 else { return }
            let points = values.enumerated().map { index, count in
                CGPoint(x: CGFloat(index) / CGFloat(values.count - 1) * size.width,
                        y: size.height - 3 - (size.height - 7) * CGFloat(count) / CGFloat(peak))
            }
            var area = Path()
            var line = Path()
            for (index, point) in points.enumerated() {
                if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            area.closeSubpath()
            context.fill(area, with: .color(accent.opacity(0.10)))
            context.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }.frame(width: 56, height: 27).accessibilityHidden(true).allowsHitTesting(false)
    }
}
