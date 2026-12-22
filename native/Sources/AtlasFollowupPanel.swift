import SwiftUI

struct AtlasFollowupPanel: ViewModifier {
    var surface: Color
    var border: Color
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius)
        content.background(surface, in: shape).clipShape(shape)
            .overlay { shape.strokeBorder(border).allowsHitTesting(false) }
    }
}

struct AtlasFollowupSectionLabelStyle: LabelStyle {
    var tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.foregroundStyle(tint).accessibilityHidden(true)
            configuration.title
        }
    }
}
