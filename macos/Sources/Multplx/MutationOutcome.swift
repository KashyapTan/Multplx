import Foundation

/// Presentation state for a write. Only an explicit rejection (or cancellation
/// before dispatch) makes it safe to assume the effect didn't happen.
enum MutationOutcome: Equatable, Sendable {
    case pending
    case confirmed
    case failed
    case uncertain
    case cancelled

    static func afterDispatch(_ error: Error) -> Self {
        if error is WorkspaceFailure { return .failed }
        guard let host = error as? NativeHostError else { return .uncertain }
        switch host.code {
        case "stale_target", "invalid_state", "unsupported", "overloaded", "frame_too_large",
             "hello_required", "not_sent", "busy", "conflict", "blocked", "unsafe", "unavailable",
             "permission", "account_changed", "workspace_changed":
            return .failed
        default:
            // Cancelling an observer after sending doesn't undo a commit.
            return .uncertain
        }
    }
}
