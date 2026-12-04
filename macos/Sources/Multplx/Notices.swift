import SwiftUI
import UserNotifications
import CryptoKit

struct WorkspaceNotice: Equatable {
    let key: String
    let title: String
    let body: String
    let task: String?

    static func prompt(_ prompt: ChatPrompt, home: URL?) -> Self {
        let thread = home.flatMap { ChatRuntime.target(home: $0)?.thread } ?? ""
        let identity = [thread, prompt.id, prompt.method, prompt.title, prompt.detail ?? ""].joined(separator: "\u{0}")
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self(key: key, title: "Orchestrator needs you", body: prompt.title, task: nil)
    }

    static func attention(_ item: PortfolioAttention) -> Self {
        let identity = [item.taskKey, item.id, item.decision?.id ?? "", item.text,
                        String(item.decision?.briefRevision ?? 0), item.decision?.workflowRevision ?? ""]
        let key = SHA256.hash(data: Data(identity.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
        return Self(key: key, title: item.kind == .question ? "Answer requested" : "Pull request to review",
                    body: item.title, task: item.taskKey)
    }
}

@MainActor
final class Notices: NSObject, UNUserNotificationCenterDelegate, ObservableObject {
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "alertsEnabled")
    @Published private(set) var issue: String?
    private var deferredRoute: (() -> Void)?
    var navigate: ((String?) -> Void)? {
        didSet {
            deferredRoute?()
            deferredRoute = nil
        }
    }
    private var pending: [WorkspaceNotice] = []
    private var inFlight = Set<String>()
    private var delivered = UserDefaults.standard.stringArray(forKey: "deliveredNotices") ?? []
    private var available: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    func install() {
        if available { UNUserNotificationCenter.current().delegate = self }
    }

    func setEnabled(_ value: Bool) async {
        issue = nil
        var allowed = false
        if value {
            guard available else { issue = "Open the app bundle to enable notifications."; return }
            do {
                allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                if !allowed { issue = "Allow Multplx in System Settings → Notifications." }
            } catch { issue = error.localizedDescription }
        }
        enabled = allowed
        UserDefaults.standard.set(allowed, forKey: "alertsEnabled")
        update(pending)
    }

    func update(_ items: [WorkspaceNotice]) {
        if available {
            let removed = Set(pending.map(\.key)).subtracting(items.map(\.key))
            if !removed.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(removed))
            }
        }
        pending = items
        guard enabled, available else { return }
        for item in items where !delivered.contains(item.key) && inFlight.insert(item.key).inserted {
            Task {
                defer { inFlight.remove(item.key) }
                let content = UNMutableNotificationContent()
                content.title = item.title
                content.body = String(item.body.prefix(160))
                content.sound = .default
                if let task = item.task { content.userInfo = ["task": task] }
                do {
                    try await UNUserNotificationCenter.current().add(.init(identifier: item.key, content: content, trigger: nil))
                    guard enabled, pending.contains(item) else {
                        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [item.key])
                        return
                    }
                    delivered = Array((delivered + [item.key]).suffix(512))
                    UserDefaults.standard.set(delivered, forKey: "deliveredNotices")
                } catch { issue = error.localizedDescription }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        let task = response.notification.request.content.userInfo["task"] as? String
        await MainActor.run {
            if let navigate { navigate(task) }
            else { deferredRoute = { [weak self] in self?.navigate?(task) } }
        }
    }
}
