import CryptoKit
import Foundation

/// Existing root preference stays local to this Mac. Worker preferences belong
/// to the exact workspace and conversation, never a recycled name or graph slot.
enum BusyFollowUp {
    static func preferenceKey(for target: NativeTarget) -> String {
        if target.taskID == "main" { return MacPreference.busyFollowUp.rawValue }
        let fields = [target.homeID, target.conversationID, target.taskID]
        let scope = fields.map { "\($0.utf8.count):\($0)" }.joined()
        let digest = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        return "busyFollowUp." + digest
    }

    static func mode(for target: NativeTarget, defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: preferenceKey(for: target)) == "steer" ? "steer" : "queue"
    }
}
