import SwiftUI

/// A static face in setup. During a run, only the enclosing one-second timeline
/// changes the progress angle. No display-link or particle animation.
private struct StayAwakeArc: View {
    let fraction: Double?

    var body: some View {
        Canvas { context, size in
            let unit = min(size.width / 260, size.height / (fraction == nil ? 128 : 203))
            let radius = 105 * unit
            let center = CGPoint(x: size.width / 2, y: 111 * unit)
            let start = fraction == nil ? 178.0 : 145.0
            let sweep = fraction == nil ? 184.0 : 250.0
            let tip = start + sweep * (fraction ?? 0.696)
            func point(_ angle: Double, inset: Double = 0) -> CGPoint {
                let radians = angle * .pi / 180
                return CGPoint(x: center.x + cos(radians) * (radius - inset * unit),
                               y: center.y + sin(radians) * (radius - inset * unit))
            }
            func arc(_ end: Double) -> Path {
                Path { path in
                    path.addArc(center: center, radius: radius, startAngle: .degrees(start),
                                endAngle: .degrees(end), clockwise: false)
                }
            }
            for i in 0..<18 {
                let x = CGFloat(i * 31 % 101) * size.width / 101
                let y = CGFloat(i * 47 % 83) * size.height / 83
                guard hypot(center.x - x, center.y - y) > radius + 6 else { continue }
                let diameter = i.isMultiple(of: 3) ? 1.7 : 1
                context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: diameter, height: diameter)),
                             with: .color(AstraStyle.text.opacity(0.32)))
            }
            let rim = arc(start + sweep)
            let sheen = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [AstraStyle.text.opacity(0.95), AstraStyle.text.opacity(0.04)]),
                startPoint: CGPoint(x: center.x, y: center.y - radius), endPoint: center)
            context.drawLayer { glow in
                glow.addFilter(.blur(radius: 8 * unit))
                glow.opacity = 0.17
                glow.stroke(rim, with: sheen, lineWidth: 14 * unit)
            }
            context.stroke(rim, with: fraction == nil ? sheen : .color(AstraStyle.text.opacity(0.18)), lineWidth: 1)
            let ticks = fraction == nil ? 50 : 60
            for i in 0...ticks {
                let angle = start + sweep * Double(i) / Double(ticks)
                let major = i.isMultiple(of: 5)
                let tick = Path { path in
                    path.move(to: point(angle, inset: 6))
                    path.addLine(to: point(angle, inset: major ? 12 : 9))
                }
                context.stroke(tick, with: .color(AstraStyle.text.opacity(major ? 0.3 : 0.14)), lineWidth: 0.65)
            }
            if fraction != nil {
                context.stroke(arc(tip), with: .color(AstraStyle.text.opacity(0.92)), lineWidth: 1.5)
            }
            let pin = point(tip)
            let halo = CGRect(origin: pin, size: .zero).insetBy(dx: -16 * unit, dy: -16 * unit)
            context.fill(Path(ellipseIn: halo), with: .radialGradient(
                Gradient(colors: [AstraStyle.text.opacity(0.65), .clear]), center: pin, startRadius: 0, endRadius: 16 * unit))
            let dot = CGRect(origin: pin, size: .zero).insetBy(dx: -3 * unit, dy: -3 * unit)
            context.fill(Path(ellipseIn: dot), with: .color(AstraStyle.text))
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Montserrat's tabular digit advance is 0.7 em. Reserve both digits plus
/// padding for the AppKit field editor, arrow buttons, gaps and colon.
struct StayAwakeDialMetrics {
    let font: CGFloat
    let fieldWidth: CGFloat
    let showsArrows: Bool

    init(width: CGFloat, preferred: CGFloat) {
        showsArrows = width >= 145
        let controls: CGFloat = showsArrows ? 44 + 4 : 2
        let available = width - controls - 2 * (6 + 1)
        font = min(preferred, max(1, available / 3.15))
        fieldWidth = ceil(1.4 * font) + 6
    }
}

struct StayAwakeDial: View {
    @Binding var hours: String
    @Binding var minutes: String
    let size: CGSize

    private var scale: CGFloat {
        min(1.4, size.width / 260, max(0.72, (size.height - 120) / 128))
    }

    var body: some View {
        let diameterFits = size.width >= 156 && size.height >= 225
        let preferred = diameterFits ? 50 * scale : min(size.height < 156 ? 25 : 34, size.width / 5.3)
        let metrics = StayAwakeDialMetrics(width: size.width, preferred: preferred)
        let font = metrics.font
        HStack(alignment: .top, spacing: 1) {
            if metrics.showsArrows { arrows($hours, unit: "hours", limit: 23, font: font) }
            field($hours, label: "Hours", caption: "HRS", metrics: metrics)
            Text(":").font(.astra(size: font * 0.7, weight: .medium))
                .foregroundStyle(.secondary).frame(height: font * 1.17)
            field($minutes, label: "Minutes", caption: "MIN", metrics: metrics)
            if metrics.showsArrows { arrows($minutes, unit: "minutes", limit: 59, font: font) }
        }
        .padding(.top, diameterFits ? 38 * scale : 0)
        .frame(maxWidth: .infinity)
        .frame(height: diameterFits ? 128 * scale : nil)
        .background { if diameterFits { StayAwakeArc(fraction: nil) } }
    }

    private func field(_ value: Binding<String>, label: String, caption: String, metrics: StayAwakeDialMetrics) -> some View {
        let font = metrics.font
        return VStack(spacing: 0) {
            TextField("00", text: value)
                .textFieldStyle(.plain).astraKeyboardFocus().multilineTextAlignment(.center)
                .font(.astra(size: font, weight: .medium).monospacedDigit())
                .frame(width: metrics.fieldWidth)
                .help("Enter timer " + label.lowercased())
                .accessibilityLabel(label).accessibilityIdentifier("awake." + label.lowercased())
            Text(caption).font(.astra(size: max(8, font * 0.18), weight: .semibold))
                .tracking(1.2).foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }

    private func arrows(_ value: Binding<String>, unit: String, limit: Int, font: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach([1, -1], id: \.self) { delta in
                Button {
                    let current = max(0, min(limit, Int(value.wrappedValue) ?? 0))
                    value.wrappedValue = String(format: "%02d", (current + limit + 1 + delta) % (limit + 1))
                } label: {
                    AstraIcon(delta > 0 ? "chevron-up" : "chevron-down", size: 13)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: max(20, font * 0.48)).contentShape(Rectangle())
                }
                .help((delta > 0 ? "Increase " : "Decrease ") + unit)
                .accessibilityLabel((delta > 0 ? "Increase " : "Decrease ") + unit)
            }
        }.frame(height: max(40, font * 1.17))
    }
}

struct StayAwakeCountdown: View {
    let size: CGSize
    let remaining: Int
    let duration: StayAwakeDuration

    var body: some View {
        let scale = min(1.4, size.width / 260, (size.height - 110) / 203)
        let time = StayAwakeDuration.countdown(remaining)
        let end = Date.now.addingTimeInterval(Double(remaining))
        VStack(spacing: max(6, 9 * scale)) {
            Text("REMAINING").font(.astra(size: max(8, 9 * scale), weight: .semibold))
                .tracking(1.35).foregroundStyle(.secondary)
            HStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { i in
                    if i > 0 {
                        Text(":").foregroundStyle(.secondary).font(.astra(size: 31 * scale))
                    }
                    let digits = remaining / [3600, 60, 1][i] % 60
                    Text(String(format: "%02d", digits))
                }
            }
            .font(.astra(size: 39 * scale, weight: .medium).monospacedDigit())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Stay Awake, \(time) remaining")
            .accessibilityIdentifier("awake.remaining")
            Text("Ends at " + end.formatted(date: .omitted, time: .shortened))
                .font(.astra(.caption)).foregroundStyle(.secondary)
        }
        .padding(.top, 20 * scale)
        .frame(maxWidth: .infinity)
        .frame(height: 203 * scale)
        .background { StayAwakeArc(fraction: Double(remaining) / Double(duration.seconds)) }
    }
}
