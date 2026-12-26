import CoreGraphics
import Foundation

/// Independent of the graph clock. Inspection pauses both clocks without
/// resetting the disk angle or moving any hit target.
struct OrbitTurn {
    struct Pose: Equatable {
        let seconds: Double
        let dark: Bool
        let radius: Int
    }

    struct Frame {
        let pose: Pose
        let image: CGImage
    }

    private(set) var working = false
    private(set) var reduced = false
    private(set) var progress = 0.0
    // Each particle has its own angular velocity. Wrapping one angle
    // would snap all other trajectories at once.
    private var seconds = 0.0
    private var previous: Double?

    var animating: Bool { !reduced && (working || progress > 0) }

    mutating func update(working: Bool, reduced: Bool) {
        self.working = working
        self.reduced = reduced
        if reduced { freeze() }
    }

    mutating func pause() { previous = nil }

    mutating func freeze() {
        progress = 0
        pause()
    }

    /// Ease the rate of simulated time. Reversing during a ramp
    /// preserves both position and speed. Idle holds the last visible pose.
    mutating func advance(_ timestamp: Double) {
        guard animating else { return }
        let elapsed = max(0, min(0.1, timestamp - (previous ?? timestamp)))
        previous = timestamp
        // Integrate smoothstep exactly, including the portion after
        // the ramp ends. A dropped frame cannot snap the disk into a pose.
        let rate = working ? 1 / 1.45 : -1 / 1.90
        let next = min(1, max(0, progress + elapsed * rate))
        func integral(_ x: Double) -> Double {
            x * x * x * (1 - 0.5 * x)
        }
        let accelerating = (integral(next) - integral(progress)) / rate
        let cruising = next == 1 ? max(0, elapsed - (next - progress) / rate) : 0
        seconds += accelerating + cruising
        progress = next
        if !animating { pause() }
    }

    func pose(radius: Double, scale: Double, dark: Bool = true) -> Pose {
        // Filter the fine filaments even on a non-Retina display. Bucket
        // sizes to avoid allocating a new buffer on every zoom event.
        let pixels = min(192, max(32, ceil(radius * scale / 8) * 8))
        return Pose(seconds: seconds, dark: dark, radius: Int(pixels))
    }
}
