import SwiftUI

enum AtlasVisual {
    static let navy = Color(red: 16/255, green: 28/255, blue: 54/255)
    static let cobalt = Color(red: 39/255, green: 85/255, blue: 221/255)
    static let lightBlue = Color(red: 146/255, green: 178/255, blue: 255/255)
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
        case .won: return .indigo
        case .lost: return Color(red: 0.42, green: 0.47, blue: 0.56)
        }
    }
    static func sources(_ domain: String) -> Color {
        switch domain {
        case "energycle.com": return Color(red: 0.27, green: 0.46, blue: 1)
        case "rumtoo.com": return Color(red: 0.63, green: 0.48, blue: 0.98)
        case "recyclemachine.net": return Color(red: 0.95, green: 0.61, blue: 0.30)
        default: return lightBlue.opacity(0.76)
        }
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
                context.stroke(path, with: .color(AtlasVisual.lightBlue.opacity(ring.isMultiple(of: 4) ? 0.29 : 0.14)), lineWidth: 0.75)
            }
            var sight = Path()
            sight.move(to: CGPoint(x: center.x - 9, y: center.y))
            sight.addLine(to: CGPoint(x: center.x + 9, y: center.y))
            sight.move(to: CGPoint(x: center.x, y: center.y - 9))
            sight.addLine(to: CGPoint(x: center.x, y: center.y + 9))
            context.stroke(sight, with: .color(.white.opacity(0.55)), lineWidth: 0.75)
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct AtlasPipelineCard: View {
    let counts: [AtlasStage: Int]
    let selected: AtlasStage?
    let date: Date
    let source: String
    let choose: (AtlasStage) -> Void
    private var total: Int { counts.values.reduce(0, +) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("销售管线", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(AtlasVisual.lightBlue)
                    Text(source.isEmpty ? "全渠道询盘" : source)
                        .font(.system(size: 31, weight: .semibold)).lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Text("按阶段查看当前询盘")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.75))
                }
                Spacer(minLength: 8)
                Text(date, format: .dateTime.month().day().weekday(.abbreviated))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced)).lineLimit(1)
                    .foregroundStyle(.white.opacity(0.80)).padding(.horizontal, 10).padding(.vertical, 7)
                    .background(.black.opacity(0.19), in: Capsule())
            }
            HStack(spacing: 3) {
                ForEach(AtlasStage.allCases) { stage in
                    let count = counts[stage, default: 0]
                    GeometryReader { geometry in
                        Capsule().fill(.white.opacity(0.12)).overlay(alignment: .leading) {
                            if count > 0 {
                                Capsule().fill(AtlasVisual.lightBlue.opacity(stage == selected ? 1 : 0.70))
                                    .frame(width: max(3, geometry.size.width * CGFloat(count) / CGFloat(max(1, total))))
                            }
                        }
                    }.frame(height: 3)
                }
            }.accessibilityHidden(true)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(AtlasStage.allCases) { item in
                        Button { choose(item) } label: {
                            HStack(spacing: 6) {
                                Text(item.label).lineLimit(1)
                                Text(counts[item, default: 0].formatted()).monospacedDigit().fontWeight(.semibold)
                            }.font(.system(size: 11))
                                .padding(.horizontal, 9).padding(.vertical, 7)
                                .background(item == selected ? .white.opacity(0.25) : .white.opacity(0.09), in: Capsule())
                                .overlay(Capsule().strokeBorder(.white.opacity(item == selected ? 0.6 : 0.12)))
                        }.buttonStyle(.plain).accessibilityAddTraits(item == selected ? .isSelected : [])
                    }
                }
            }
        }.padding(21)
            .foregroundStyle(.white)
            .background {
                ZStack {
                    LinearGradient(colors: [AtlasVisual.navy, Color(red: 0.085, green: 0.18, blue: 0.38)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    AtlasContours()
                    LinearGradient(colors: [AtlasVisual.navy.opacity(0.86), AtlasVisual.navy.opacity(0.04)],
                                   startPoint: .leading, endPoint: .trailing)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.09)))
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
