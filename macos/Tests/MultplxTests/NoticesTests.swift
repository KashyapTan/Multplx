import Foundation
import Testing
import UserNotifications
@testable import Multplx

@Test func noticeKeysIncludeTypedPromptAndDecisionRevisions() throws {
    let main = NativeQuestion(id: "19", target: AgentFixture.target("main"), kind: "permission",
                              text: "Private approval details", status: "pending")
    let worker = NativeQuestion(id: main.id, target: AgentFixture.target("leaf"), kind: main.kind,
                                text: main.text, status: main.status)
    let prompt = WorkspaceNotice.prompt(main, home: nil)
    let other = WorkspaceNotice.prompt(worker, home: nil)
    #expect(prompt == WorkspaceNotice.prompt(main, home: nil))
    #expect(prompt.key != other.key)
    #expect(other.task == PortfolioTask.key(for: worker.target))
    #expect(prompt.title == "Orchestrator needs you")
    #expect(!prompt.body.contains(main.text))
    #expect(prompt.task == nil)

    func attention(brief: Int, revision: String, kind: PortfolioAttention.Kind = .question) -> WorkspaceNotice {
        let decision = PortfolioDecision(id: "q1", question: "Continue?", answer: nil, state: "pending",
                                         source: nil, briefRevision: brief, workflowRevision: revision,
                                         waitingSince: nil, isOpen: true, parentRoute: nil)
        let item = PortfolioAttention(id: "attention-1", taskKey: "project/task", title: "Review this decision",
                                      text: "Continue?", kind: kind, decision: decision, url: nil)
        return WorkspaceNotice.attention(item)
    }
    let question = attention(brief: 1, revision: "a")
    #expect(question.task == "project/task")
    #expect(question.title == "Answer requested")
    #expect(question.body == "Review this decision")
    #expect(question.key != attention(brief: 2, revision: "a").key)
    #expect(question.key != attention(brief: 1, revision: "b").key)
    #expect(attention(brief: 1, revision: "a", kind: .pullRequest).title == "Pull request to review")
}

@Test @MainActor func noticesRespectAuthorizationAndDeduplicateAcrossLaunches() async throws {
    let domain = "Multplx.NoticeTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    var allowed = false
    var sent: [UNNotificationRequest] = []
    var removed: [String] = []
    let delivery = Notices.Delivery(available: true, authorize: { allowed }, add: { sent.append($0) },
                                    remove: { removed += $0 })
    let notices = Notices(defaults: defaults, delivery: delivery)
    let item = WorkspaceNotice(key: "attention", title: "Answer requested", body: String(repeating: "a", count: 190),
                               task: "project/task")
    notices.update([item])
    await notices.setEnabled(true)
    #expect(!notices.enabled)
    #expect(notices.issue == "Allow Multplx in System Settings → Notifications.")
    #expect(sent.isEmpty)

    allowed = true
    await notices.setEnabled(true)
    notices.update([item, item])
    try #require(await noticeEventually { defaults.stringArray(forKey: "deliveredNotices") == ["attention"] })
    #expect(notices.enabled)
    #expect(notices.issue == nil)
    #expect(sent.count == 1)
    let request = try #require(sent.first)
    #expect(request.identifier == "attention")
    #expect(request.content.sound != nil)
    notices.setSoundsEnabled(false)
    #expect(notices.enabled && !notices.soundsEnabled)
    #expect(request.content.title == "Answer requested")
    #expect(request.content.body.count == 160)
    #expect(request.content.userInfo["task"] as? String == "project/task")

    let restarted = Notices(defaults: defaults, delivery: delivery)
    restarted.update([item])
    restarted.update([])
    #expect(removed == ["attention"])
    let fresh = WorkspaceNotice(key: "new", title: "Orchestrator needs you", body: "Command approval", task: nil)
    restarted.update([item, fresh])
    try #require(await noticeEventually { defaults.stringArray(forKey: "deliveredNotices") == ["attention", "new"] })
    #expect(sent.map(\.identifier) == ["attention", "new"])
    #expect(sent.last?.content.userInfo.isEmpty == true)
    #expect(!restarted.soundsEnabled)
    #expect(sent.last?.content.sound == nil)
    await restarted.setEnabled(false)
    #expect(!restarted.enabled)
    #expect(!defaults.bool(forKey: "alertsEnabled"))
}

@Test @MainActor func noticesRemoveRetiredInFlightAlertsAndRouteDeferredClicks() async throws {
    let domain = "Multplx.NoticeTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    var inFlight: CheckedContinuation<Void, Never>?
    var removed: [String] = []
    let delivery = Notices.Delivery(available: true, authorize: { true }, add: { _ in
        await withCheckedContinuation { inFlight = $0 }
    }, remove: { removed += $0 })
    let notices = Notices(defaults: defaults, delivery: delivery)
    await notices.setEnabled(true)
    notices.update([WorkspaceNotice(key: "retired", title: "Answer requested", body: "Continue?", task: nil)])
    try #require(await noticeEventually { inFlight != nil })
    notices.update([])
    inFlight?.resume()
    try #require(await noticeEventually { removed == ["retired", "retired"] })
    #expect(defaults.stringArray(forKey: "deliveredNotices") == nil)

    var routes: [String?] = []
    notices.route(to: "project/task")
    #expect(routes.isEmpty)
    notices.navigate = { routes.append($0) }
    notices.route(to: nil)
    notices.navigate = { routes.append($0) }
    #expect(routes == ["project/task", nil])
}

@MainActor private func noticeEventually(_ ready: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    while !ready() && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return ready()
}
