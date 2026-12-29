import SwiftUI
import UserNotifications
import CryptoKit

struct WorkspaceNotice: Equatable {
    let key: String
    let title: String
    let body: String
    let task: String?

    var inboxRoute: String?

    static func prompt(_ prompt: NativeQuestion, home: URL?) -> Self {
        let target = prompt.target
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(prompt)) ?? Data()
        let key = SHA256.hash(data: Data((home?.path ?? "").utf8) + data)
            .map { String(format: "%02x", $0) }.joined()
        let main = target.taskID == "main"
        let approval = prompt.kind == "permission"
        let title = approval ? (main ? "Orchestrator needs you" : "Agent needs permission") : "Answer requested"
        return Self(key: key, title: title,
                    body: approval ? "Review the permission request in Inbox." : "Review the question in Inbox.",
                    task: main ? nil : PortfolioTask.key(for: target), inboxRoute: "inbox-\(prompt.kind):" + key)
    }

    static func application(home: String, id: String) -> Self {
        decision(home: home, id: id, category: "permission", kind: "application",
                 title: "Change requested", body: "Review the proposed change in Inbox.")
    }

    static func model(_ request: NativeModelRequest) -> Self {
        decision(home: request.target.homeID, id: request.id, category: "question", kind: "model",
                 title: "Model selection requested", body: "Choose models for pending tasks in Inbox.")
    }

    private static func decision(home: String, id: String, category: String, kind: String,
                                 title: String, body: String) -> Self {
        let digest = SHA256.hash(data: Data((home + "\u{0}" + id).utf8)).map { String(format: "%02x", $0) }.joined()
        let key = kind + "-" + digest
        return Self(key: key, title: title, body: body, task: nil, inboxRoute: "inbox-" + category + ":" + key)
    }

    static func results(home: String) -> Self {
        let digest = SHA256.hash(data: Data(home.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self(key: "results-" + digest, title: "Results ready to review",
                    body: "Open Inbox to review the evidence.", task: nil, inboxRoute: "inbox-result:" + digest)
    }

    static func attention(_ item: PortfolioAttention) -> Self {
        if let question = item.nativeQuestion { return prompt(question, home: nil) }
        let identity = [item.taskKey, item.id, item.decision?.id ?? "", item.text,
                        String(item.decision?.briefRevision ?? 0), item.decision?.workflowRevision ?? ""]
        let key = SHA256.hash(data: Data(identity.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
        return Self(key: key, title: item.kind == .question ? "Answer requested" : "Pull request to review",
                    body: item.title, task: item.taskKey == GraphModel.rootID ? nil : item.taskKey)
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
    @Published private(set) var requestingAuthorization = false
    private var authorization = UUID()
    private var deferredRoute: (() -> Void)?
    var navigate: ((String?) -> Void)? {
        didSet {
            deferredRoute?()
            deferredRoute = nil
        }
    }
    private var workspace: [WorkspaceNotice] = []
    private var applications: [WorkspaceNotice]?
    private var models: [WorkspaceNotice]?
    private var results: WorkspaceNotice?
    private var reviews: [WorkspaceNotice] = []
    private var currentResults: () -> Bool = { true }
    private var github: [WorkspaceNotice] = []
    private var pending: [WorkspaceNotice] = []
    private var inFlight = Set<String>()
    private let defaults: UserDefaults
    private let delivery: Delivery
    private var delivered: [String]

    override convenience init() { self.init(defaults: .standard, delivery: .system) }

    init(defaults: UserDefaults, delivery: Delivery) {
        self.defaults = defaults
        self.delivery = delivery
        enabled = defaults.bool(forKey: MacPreference.alertsEnabled.rawValue)
        delivered = defaults.stringArray(forKey: "deliveredNotices") ?? []
        super.init()
    }

    // Keep the previous audible behavior until the user chooses silence.
    var soundsEnabled: Bool {
        let key = MacPreference.notificationSounds.rawValue
        return defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }

    func setSoundsEnabled(_ enabled: Bool) {
        objectWillChange.send()
        defaults.set(enabled, forKey: MacPreference.notificationSounds.rawValue)
    }

    func install() {
        if delivery.available { UNUserNotificationCenter.current().delegate = self }
    }

    func setEnabled(_ value: Bool) async {
        // A second window can request the same permission while macOS has
        // the first dialog open. Turning alerts off supersedes that dialog.
        guard !value || (!requestingAuthorization && !enabled) else { return }
        let token = UUID()
        authorization = token
        requestingAuthorization = value
        defer { if authorization == token { requestingAuthorization = false } }
        issue = nil
        var allowed = false
        if value {
            guard delivery.available else { issue = "Open the app bundle to enable notifications."; return }
            do {
                allowed = try await delivery.authorize()
                guard token == authorization else { return }
                guard !Task.isCancelled else { issue = "Notification change cancelled."; return }
                if !allowed { issue = "Allow Multplx in System Settings → Notifications." }
            } catch {
                guard token == authorization else { return }
                issue = error.localizedDescription
            }
        }
        enabled = allowed
        defaults.set(allowed, forKey: MacPreference.alertsEnabled.rawValue)
        reconcile()
    }

    /// One explicitly reviewed notification. No task route, external URL,
    /// badge or widget-supplied title is accepted.
    func postWidgetRequest(id: UUID, text: String, current: @escaping () -> Bool = { true }) -> Bool {
        guard enabled, delivery.available, !text.isEmpty, text.utf8.count <= 1024 else { return false }
        let key = "widget-" + id.uuidString
        let token = authorization
        Task {
            guard enabled, authorization == token, current() else { return }
            let content = UNMutableNotificationContent()
            content.title = "Widget notification"
            content.body = text
            if soundsEnabled { content.sound = .default }
            do {
                try await delivery.add(.init(identifier: key, content: content, trigger: nil))
                if !enabled || authorization != token || !current() { delivery.remove([key]) }
            } catch { issue = error.localizedDescription }
        }
        return true
    }

    func update(_ items: [WorkspaceNotice]) {
        workspace = items
        reconcile()
    }

    /// One quiet notification for an unread batch. Paging, restarts and
    /// unrelated cursor changes do not announce the same results again.
    func updateResults(home: String, unread: Int, reviews: [WorkspaceNotice] = [],
                       current: @escaping () -> Bool = { true }) {
        currentResults = current
        let notice = WorkspaceNotice.results(home: home)
        if unread == 0, delivered.contains(notice.key) {
            delivered.removeAll { $0 == notice.key }
            defaults.set(delivered, forKey: "deliveredNotices")
            if delivery.available, results == nil { delivery.remove([notice.key]) }
        }
        let next = unread > 0 ? notice : nil
        let needsDelivery = (reviews + [next].compactMap { $0 }).contains { !delivered.contains($0.key) }
        guard next != results || reviews != self.reviews || needsDelivery else { return }
        self.reviews = reviews
        results = next
        reconcile()
    }

    func clearReviewGroups() {
        reviews = []
        results = nil
        currentResults = { false }
        reconcile()
    }

    func updateApplications(_ items: [WorkspaceNotice]) {
        guard items != applications else { return }
        if applications == nil { removeClosed("application-", keeping: items) }
        applications = items
        reconcile()
    }

    func updateModels(_ items: [WorkspaceNotice]) {
        guard items != models else { return }
        if models == nil { removeClosed("model-", keeping: items) }
        models = items
        reconcile()
    }

    // Reconcile decisions that settled while the app was closed. Other
    // notification groups are refreshed independently.
    private func removeClosed(_ prefix: String, keeping items: [WorkspaceNotice]) {
        let closed = Set(delivered.filter { $0.hasPrefix(prefix) }).subtracting(items.map(\.key))
        guard !closed.isEmpty else { return }
        if delivery.available { delivery.remove(Array(closed)) }
        delivered.removeAll { closed.contains($0) }
        defaults.set(delivered, forKey: "deliveredNotices")
    }

    func updateGitHub(_ items: [WorkspaceNotice]) {
        github = items
        reconcile()
    }

    private func reconcile() {
        let decisions = (applications ?? []) + (models ?? [])
        let items = workspace + github + decisions + reviews + [results].compactMap { $0 }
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
                let isResult = item == results || reviews.contains(item)
                guard enabled, pending.contains(item), !isResult || currentResults() else { return }
                let content = UNMutableNotificationContent()
                content.title = item.title
                content.body = String(item.body.prefix(160))
                if !isResult && self.soundsEnabled { content.sound = .default }
                if let task = item.inboxRoute ?? item.task { content.userInfo = ["task": task] }
                do {
                    try await delivery.add(.init(identifier: item.key, content: content, trigger: nil))
                    guard enabled, pending.contains(item), !isResult || currentResults() else {
                        delivery.remove([item.key])
                        return
                    }
                    let keep = Set(reviews.map(\.key))
                    let history = delivered + [item.key]
                    delivered = history.filter { keep.contains($0) } + history.filter { !keep.contains($0) }.suffix(512)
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
        // A widget alert carries no authority to navigate or change chats.
        guard !response.notification.request.identifier.hasPrefix("widget-") else { return }
        let task = response.notification.request.content.userInfo["task"] as? String
        await route(to: task)
    }
}
