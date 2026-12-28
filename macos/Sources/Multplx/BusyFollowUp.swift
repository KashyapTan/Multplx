import CryptoKit
import Foundation

extension NativeAgent {
    /// Explicit Stop pauses the queue. A Cursor follow-up keeps it running
    /// while the host verifies cancellation of the original request.
    var continuingCursorConversation: Bool { provider == "cursor" && state == "stopping" && !paused }
}

/// Existing root preference stays local to this Mac. Worker preferences belong
/// to the exact workspace and conversation, never a recycled name or graph slot.
enum BusyFollowUp {
    /// A wire action only. Keep the stored preference limited to Queue and Steer.
    static let interruptAndFollowUp = "interrupt_and_follow_up"
    static let cursorSteerDetail = "Cursor pauses briefly and cancels the current request. Once cancellation is confirmed, it sends your guidance in a new turn in this conversation."
    static let claudeSteerDetail = "Claude reads guidance between tool rounds or after its current response."

    static func preferenceKey(for target: NativeTarget) -> String {
        if target.taskID == "main" { return MacPreference.busyFollowUp.rawValue }
        let fields = [target.homeID, target.conversationID, target.taskID]
        let scope = fields.map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return "busyFollowUp." + digest
    }

    #if MULTPLX_UI_TESTS
    @MainActor static func mode(for target: NativeTarget) -> String {
        mode(for: target, defaults: NativeUITestHome.preferences)
    }
    #endif

    static func mode(for target: NativeTarget, defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: preferenceKey(for: target)) == "steer" ? "steer" : "queue"
    }

    /// Resolve the preference before the user submits. Never use Stop capability
    /// as proof of live input support, including when talking to an older host.
    static func effectiveMode(for agent: NativeAgent?, preference: String) -> String {
        guard preference == "steer", let agent, agent.state == "busy",
              !agent.archived, !agent.paused, agent.target.turnID?.isEmpty == false else { return "queue" }
        if agent.canSteer { return "steer" }
        guard agent.provider == "cursor", agent.canInterruptAndFollowUp,
              agent.target.sessionID?.isEmpty == false else { return "queue" }
        return interruptAndFollowUp
    }

    static func title(for mode: String) -> String {
        mode == "steer" || mode == interruptAndFollowUp ? "Steer" : "Queue"
    }

    /// Preserve the exact action the user reviewed across asynchronous work.
    /// A lost native capability must never turn a live send into cancellation.
    static func isCurrent(_ mode: String, for agent: NativeAgent) -> Bool {
        mode == "queue" || mode == effectiveMode(for: agent, preference: "steer")
    }

    static func help(for agent: NativeAgent?, preference: String) -> String {
        guard agent?.canInterrupt == true else { return "Press Return to send." }
        let mode = effectiveMode(for: agent, preference: preference)
        if mode == interruptAndFollowUp {
            return "Press Return to steer. " + cursorSteerDetail
        }
        if mode == "steer" {
            let instruction = "Press Return to add guidance without stopping the current turn."
            if agent?.provider == "claude" {
                return instruction + " " + claudeSteerDetail
            }
            return instruction
        }
        if preference == "steer", agent?.provider == "cursor", agent?.state == "busy" {
            return "Steer is unavailable on this Cursor connection. Press Return to queue a message for the next turn."
        }
        let reason = preference == "steer" ? "Steer is unavailable for this turn. " : ""
        return reason + "Press Return to queue a message for the next turn."
    }
}
