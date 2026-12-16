import AppKit
import Observation

/// Close admission synchronously, before inspecting pending writes. The same
/// gate covers every workspace window, including editors mounted during a wait.
@MainActor @Observable final class WidgetHandoff {
    private(set) var pending = false

    func requestQuit(_ review: () -> NSApplication.TerminateReply) -> NSApplication.TerminateReply {
        guard !pending else { return .terminateLater }
        pending = true
        let reply = review()
        if reply == .terminateCancel { cancelQuit() }
        return reply
    }

    func cancelQuit() { pending = false }

    /// Only the verified transition to the new app keeps writes closed.
    func requestUpdate(_ prepare: () async throws -> Bool) async throws {
        guard !pending else { throw UpdateIssue.busy }
        pending = true
        var transferred = false
        defer { if !transferred { pending = false } }
        transferred = try await prepare()
    }
}
