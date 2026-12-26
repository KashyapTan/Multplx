import SwiftUI

struct WidgetResizeGrid: View {
    let area: TaskTileArea
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let rails = [area.rail(right: false), area.rail(right: true)]
        Canvas { context, _ in
            for rect in rails {
                // Show every eighth 4-point snap. Clip each half independently
                // so no stroke, including the outer border, enters the center.
                var rail = context
                rail.clip(to: Path(rect))
                var lines = Path(rect)
                let step: CGFloat = 32
                for x in stride(from: rect.minX + step, to: rect.maxX, by: step) {
                    lines.move(to: CGPoint(x: x, y: rect.minY))
                    lines.addLine(to: CGPoint(x: x, y: rect.maxY))
                }
                for y in stride(from: rect.maxY - step, to: rect.minY, by: -step) {
                    lines.move(to: CGPoint(x: rect.minX, y: y))
                    lines.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
                rail.stroke(lines, with: .color(AstraStyle.text.opacity(contrast == .increased ? 0.45 : 0.18)),
                            lineWidth: 0.75)
            }
        }
        .frame(width: area.size.width, height: area.size.height)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct WidgetSizeLabel: View {
    let placement: TaskTilePlacement

    var body: some View {
        Text(verbatim: placement.dimensions)
            .font(.astra(size: 12, weight: .semibold).monospacedDigit())
            .foregroundStyle(AstraStyle.base)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(AstraStyle.text, in: RoundedRectangle(cornerRadius: 6))
            .offset(y: -11)
            .accessibilityLabel(placement.spokenDimensions)
            .accessibilityIdentifier("widget-resize-size")
            .allowsHitTesting(false)
    }
}
