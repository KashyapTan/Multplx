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
    struct Delivery {
        let available: Bool
        let authorize: () async throws -> Bool
        let add: (UNNotificationRequest) async throws -> Void
        let remove: ([String]) -> Void

        static var system: Self {
            Self(available: Bundle.main.bundleURL.pathExtension == "app", authorize: {
                try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            }, add: {
                try await UNUserNotificationCenter.current().add($0)
            }, remove: {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0)
            })
        }
    }

    @Published private(set) var enabled: Bool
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
    private let defaults: UserDefaults
    private let delivery: Delivery
    private var delivered: [String]

    override convenience init() { self.init(defaults: .standard, delivery: .system) }

    init(defaults: UserDefaults, delivery: Delivery) {
        self.defaults = defaults
        self.delivery = delivery
        enabled = defaults.bool(forKey: "alertsEnabled")
        delivered = defaults.stringArray(forKey: "deliveredNotices") ?? []
        super.init()
    }

    func install() {
        if delivery.available { UNUserNotificationCenter.current().delegate = self }
    }

    func setEnabled(_ value: Bool) async {
        issue = nil
        var allowed = false
        if value {
            guard delivery.available else { issue = "Open the app bundle to enable notifications."; return }
            do {
                allowed = try await delivery.authorize()
                if !allowed { issue = "Allow Multplx in System Settings → Notifications." }
            } catch { issue = error.localizedDescription }
        }
        enabled = allowed
        defaults.set(allowed, forKey: "alertsEnabled")
        update(pending)
    }

    func update(_ items: [WorkspaceNotice]) {
        if delivery.available {
            let removed = Set(pending.map(\.key)).subtracting(items.map(\.key))
            if !removed.isEmpty {
                delivery.remove(Array(removed))
            }
        }
        pending = items
        guard enabled, delivery.available else { return }
        for item in items where !delivered.contains(item.key) && inFlight.insert(item.key).inserted {
            Task {
                defer { inFlight.remove(item.key) }
                let content = UNMutableNotificationContent()
                content.title = item.title
                content.body = String(item.body.prefix(160))
                content.sound = .default
                if let task = item.task { content.userInfo = ["task": task] }
                do {
                    try await delivery.add(.init(identifier: item.key, content: content, trigger: nil))
                    guard enabled, pending.contains(item) else {
                        delivery.remove([item.key])
                        return
                    }
                    delivered = Array((delivered + [item.key]).suffix(512))
                    defaults.set(delivered, forKey: "deliveredNotices")
                } catch { issue = error.localizedDescription }
            }
        }
    }

    func route(to task: String?) {
        if let navigate { navigate(task) }
        else { deferredRoute = { [weak self] in self?.navigate?(task) } }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        let task = response.notification.request.content.userInfo["task"] as? String
        await route(to: task)
    }
}
