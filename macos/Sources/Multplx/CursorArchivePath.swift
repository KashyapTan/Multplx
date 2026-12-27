import Foundation
import Network

/// Observe the existing route only while an automatic Cursor adoption might
/// need a public release archive. This does not contact any endpoint.
final class CursorArchivePath {
    enum Status: Sendable {
        case offline, restricted, available

        init(connected: Bool, expensive: Bool, constrained: Bool) {
            self = !connected ? .offline : (expensive || constrained ? .restricted : .available)
        }
    }

    private let monitor = NWPathMonitor()

    init(_ changed: @escaping @MainActor @Sendable (Status) -> Void) {
        monitor.pathUpdateHandler = { path in
            let status = Status(connected: path.status == .satisfied, expensive: path.isExpensive, constrained: path.isConstrained)
            Task { @MainActor in changed(status) }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }
}
