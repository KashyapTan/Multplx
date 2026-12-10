import SwiftUI

/// Native rendering of Xpdite's black-hole loader (MIT, © 2025 Kashyap Tanuku).
struct ChatActivityIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var start = Date.now

    var body: some View {
        Group {
            if reduceMotion || scenePhase != .active {
                blackHole(elapsed: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    blackHole(elapsed: timeline.date.timeIntervalSince(start))
                }
            }
        }
        .frame(width: 68, height: 34)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Orchestrator is working")
        .accessibilityIdentifier("chat-activity")
    }

    private func blackHole(elapsed: TimeInterval) -> some View {
        Canvas { context, size in
            let dark = colorScheme == .dark
            let pulse = 0.78 + 0.19 * sin(elapsed * .pi / 2)
            let warp = 1 + 0.05 * sin(elapsed * .pi / 4)
            let halo = dark ? Color.white : Color(white: 0.42)
            let rim = dark ? Color.white : Color(white: 0.20)
            var centered = context
            centered.translateBy(x: size.width / 2, y: size.height / 2)

            // A warped halo and a narrow rim make the dark center legible on both appearances.
            var lens = centered
            lens.scaleBy(x: warp, y: 0.82 / warp)
            lens.fill(circle(20), with: .radialGradient(Gradient(stops: [
                .init(color: .clear, location: 0.42),
                .init(color: halo.opacity(0.14 * pulse), location: 0.63),
                .init(color: .clear, location: 1)
            ]), center: .zero, startRadius: 0, endRadius: 20))

            centered.fill(circle(9), with: .color(Color(white: dark ? 0.035 : 0.12)))
            var glow = centered
            glow.addFilter(.blur(radius: 1.7))
            glow.stroke(circle(9.5), with: .color(halo.opacity(0.72 * pulse)), lineWidth: 1.8)
            centered.stroke(circle(9.5), with: .color(rim.opacity(0.85 * pulse)), lineWidth: 0.65)

            // Tilt the rotating disk to the same 65° inclination as Xpdite.
            var disk = centered
            disk.scaleBy(x: 1, y: cos(65 * .pi / 180))
            disk.fill(circle(27), with: .radialGradient(Gradient(stops: [
                .init(color: .clear, location: 0.27),
                .init(color: halo.opacity(0.52 * pulse), location: 0.50),
                .init(color: halo.opacity(0.29 * pulse), location: 0.70),
                .init(color: .clear, location: 1)
            ]), center: .zero, startRadius: 0, endRadius: 27))

            var stream = circle(17)
            stream.addPath(circle(12))
            disk.addFilter(.blur(radius: 1.1))
            disk.fill(stream, with: .conicGradient(Gradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: rim.opacity(0.66 * pulse), location: 0.21),
                .init(color: .clear, location: 0.46),
                .init(color: rim.opacity(0.40 * pulse), location: 0.72),
                .init(color: .clear, location: 1)
            ]), center: .zero, angle: .radians(elapsed * 2 * .pi / 3)), style: FillStyle(eoFill: true))
        }
    }

    private func circle(_ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius))
    }
}
