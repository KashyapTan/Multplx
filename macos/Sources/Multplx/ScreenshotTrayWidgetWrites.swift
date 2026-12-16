import Foundation
import Observation

// The workspace owns this queue so dismissing a widget cannot cancel an accepted
// paste or make quit/update miss an in-flight write. Capture each paste's bytes
// immediately but persist one at a time, in the order the user requested.
@MainActor @Observable
final class CopyTrayWrites {
    private let handoff: WidgetHandoff
    var accepting: Bool { !handoff.pending }

    init(handoff: WidgetHandoff? = nil) { self.handoff = handoff ?? WidgetHandoff() }

    private var pending = 0
    @ObservationIgnored private var retainedBytes = 0
    @ObservationIgnored private var tail: Task<Void, Never>?

    var busy: Bool { pending > 0 }

    func drain() async { await tail?.value }

    func enqueue(bytes: Int = 0, _ operation: @escaping @MainActor () async -> Void) throws -> Task<Void, Never> {
        guard accepting else { throw CancellationError() }
        guard pending < 64, bytes <= 256 * 1024 * 1024 - retainedBytes else { throw CopyTrayError.queueFull }
        let previous = tail
        retainedBytes += bytes
        pending += 1
        let task = Task {
            defer {
                retainedBytes -= bytes
                pending -= 1
                if pending == 0 { tail = nil }
            }
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
        tail = task
        return task
    }
}
