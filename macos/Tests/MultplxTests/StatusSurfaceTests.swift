import SwiftUI
import Testing
@testable import Multplx

/// A single snapshot, with no effectful command or provider behind it.
private actor ActivityPeer: NativeHostTransport {
    private let snapshot: NativeHostSnapshot
    private(set) var operations: [String] = []

    init(_ snapshot: NativeHostSnapshot) { self.snapshot = snapshot }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Operation: Decodable { let op: String }
        struct Response: Encodable {
            let v = 1
            let id: String
            let type = "snapshot"
            let snapshot: NativeHostSnapshot
        }
        let operation = try JSONDecoder().decode(Operation.self, from: request).op
        operations.append(operation)
        guard operation == "hello" || operation == "snapshot" else { throw NativeHostError.stale }
        return try JSONEncoder().encode(Response(id: id, snapshot: snapshot))
    }
}

private func activitySnapshot() -> NativeHostSnapshot {
    var snapshot = AgentFixture.snapshot()
    snapshot.questions = []
    snapshot.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Dates", role: "researcher",
                                     provider: "cursor", state: "completed", parentID: "main")
    return snapshot
}

@Test func statusSurfaceRecoveryExcludesArchivedStaleAndAlreadyQuestionedAttempts() throws {
    var native = AgentFixture.snapshot()
    native.agents[2] = NativeAgent(target: AgentFixture.target("leaf"), name: "Needs a decision",
                                   role: "reviewer", provider: "claude", state: "failed", parentID: "scope")
    for (id, state) in [("interrupted", "interrupted"), ("missing", "unavailable"), ("uncertain", "uncertain"),
                        ("archived", "failed"), ("previous", "failed")] {
        let target = AgentFixture.target(id, owner: id == "previous" ? "old" : "owner")
        native.agents.append(NativeAgent(target: target, name: id, role: "worker", provider: "codex",
                                         state: state, parentID: "main", archived: id == "archived"))
    }
    let projection = try PortfolioSnapshot(native: native, home: AgentFixture.home)
    #expect(projection.attention.count == 1)
    #expect(StatusScope.attention.tasks(in: projection).map(\.title) == ["interrupted", "missing", "uncertain"])
    #expect(StatusScope.completed.tasks(in: projection).isEmpty)
    #expect(StatusScope.allCases.allSatisfy { $0.tasks(in: nil).isEmpty })
}

// These tests own invisible AppKit hosts. No test registers a menu item,
// opens an OS notification, activates the app, or presses the final Quit.
@MainActor
@Suite(.serialized)
struct StatusSurfaceTests {
    private typealias Panel = HostedView<AnyView>

    private func withPanel(_ snapshot: NativeHostSnapshot,
                           run: (Workspace, Panel, Notices, @escaping () -> Int) async throws -> Void) async throws {
        try #require(Bundle.main.bundleURL.pathExtension != "app")
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let peer = ActivityPeer(snapshot)
        let host = NativeHostStore(home: folder.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host)
        let domain = "Multplx.StatusSurface." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let notices = Notices(defaults: defaults, delivery: .init(available: true, authorize: { false },
            add: { _ in Issue.record("Denied notifications cannot be delivered") }, remove: { _ in }))
        var returns = 0
        workspace.start { _ in Issue.record("Opening activity cannot send a notification") }
        let size = StatusPanel.preferredSize
        let panel = StatusPanel(workspace: workspace, notices: notices) { returns += 1 }
        let view = HostedView(AnyView(panel.environment(\.accessibilityEnabled, true)),
                              width: size.width, height: size.height)
        defer { view.close() }
        try await view.wait(for: "verified activity list") {
            host.isReady && !workspace.opening && self.scrollFrame(view) != nil
        }
        try await run(workspace, view, notices, { returns })
        #expect(await peer.operations == ["hello"])
    }

    private func scrollFrame(_ view: Panel) -> CGRect? {
        guard let scroll = view.views(NSScrollView.self).first(where: { $0.bounds.width > 250 }) else { return nil }
        return view.host.convert(scroll.bounds, from: scroll)
    }

    private func firstRow(_ view: Panel) throws {
        let frame = try #require(scrollFrame(view))
        try view.click(CGPoint(x: frame.midX, y: frame.minY + 23))
    }

    @Test func dockActivityIsLocalAndClosingTheLastWindowDoesNotQuit() throws {
        try #require(Bundle.main.bundleURL.pathExtension != "app")
        let app = NSApplication.shared
        let delegate = StatusMenu()
        #expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(app))
        #expect(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: true))
        #expect(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false))
        let dock = try #require(delegate.applicationDockMenu(app))
        let action = try #require(dock.item(withTitle: "Workspace Activity"))
        #expect(action.target === delegate)
        #expect(action.action != nil)
        #expect(delegate.workspace.host.snapshot == nil)
        // Query the delegate only. Never ask NSApplication to terminate.
        #expect(delegate.applicationShouldTerminate(app) == .terminateNow)
    }

    @Test func emptyPopupPlacementDoesNotConstructContentOrCaptureEscape() throws {
        _ = NSApplication.shared
        let popup = StatusPopupWindow()
        defer { popup.close() }
        var built = false
        func content() -> Text { built = true; return Text("Unexpected popup") }
        popup.present(at: .zero, anchor: .zero, statusWindow: nil) { content() }
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popup.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        popup.sendEvent(escape)
        popup.dismiss()
        #expect(!built && !popup.isVisible)
        #expect(popup.contentViewController == nil)
        #expect(!popup.canBecomeMain)
    }

    @Test(arguments: [false, true])
    func activityRowsDistinguishSameNameThreadsAcrossScopes(recovery: Bool) async throws {
        var snapshot = activitySnapshot()
        snapshot.agents = snapshot.agents.filter { $0.id == "main" }
        let threads = [1234, 5678].map { number in
            NativeAgent(target: IndividualThreadGraphTests.thread(number).target,
                        name: "New conversation", role: "worker", provider: "codex",
                        state: recovery && number == 1234 ? "failed" : "idle")
        }
        snapshot.agents += threads
        try await withPanel(snapshot) { workspace, view, _, returns in
            let expected = PortfolioTask.key(for: threads[0].target)
            let identifier = (recovery ? "status-recovery-" : "status-task-") + expected
            try await view.wait(for: "first activity row") { view.inboxButton(identifier) != nil }
            let row = try #require(view.inboxButton(identifier))
            let help = try #require(row.accessibilityHelp?())
            #expect(help.hasPrefix("New conversation · 1234\n"))
            if !recovery {
                let other = try #require(view.inboxButton("status-task-" + PortfolioTask.key(for: threads[1].target)))
                let detail = try #require(other.accessibilityHelp?())
                #expect(detail.hasPrefix("New conversation · 5678\n"))
            }
            try #require(row.accessibilityPerformPress?() == true)
            try await view.wait(for: "original recipient") { returns() == 1 }
            #expect(workspace.selected == expected)
        }
    }

    @Test func activityActionsStayAccessibleWhileTabbing() async throws {
        try await withPanel(activitySnapshot()) { _, view, notices, returns in
            view.window.simulatesKeyWindow = true
            let alerts = notices.enabled ? "Turn alerts off" : "Enable alerts"
            for _ in 0..<3 {
                let previous = view.window.firstResponder
                view.window.selectNextKeyView(nil)
                try #require(view.window.firstResponder !== previous)
                try await view.wait(for: "Activity actions remain accessible") {
                    let controls = view.widgetElements().filter { $0.role == .button && $0.isEnabled }
                    return [alerts, "Quit Multplx"].allSatisfy { name in
                        controls.contains { $0.label == name && $0.frame?.isEmpty == false }
                    }
                }
            }
            #expect(returns() == 0)
        }
    }

    @Test func permissionOpensExactWorkerAndReturningToMainKeepsItsDraft() async throws {
        var snapshot = activitySnapshot()
        let owner = AgentFixture.target("leaf")
        snapshot.questions = [NativeQuestion(id: "permit", target: owner, kind: "permission",
                                              text: "Private details", status: "pending")]
        try await withPanel(snapshot) { workspace, view, _, returns in
            #expect(workspace.prompts.count == 1)
            try self.firstRow(view)
            try await view.wait(for: "permission recipient") { returns() == 1 }
            #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget == owner)
            let draft = workspace.chat.drafts.drafts(for: owner)
            draft.draft.text = "Private draft"
            workspace.chatSelection.hasWorkerDraft = true
            let list = try #require(self.scrollFrame(view))
            // The conversation summary sits immediately above the three scope segments.
            try view.click(CGPoint(x: list.midX, y: list.minY - 76))
            try await view.wait(for: "main conversation") { returns() == 2 }
            #expect(workspace.chatSelection.selectedWorker == nil)
            #expect(workspace.chat.drafts.drafts(for: owner).draft.text == "Private draft")
            #expect(workspace.chat.drafts.drafts(for: AgentFixture.target("other")).draft.text.isEmpty)
        }
    }

    @Test func answerAndRecoveryRowsOpenTheirOwnTaskWithoutAnswering() async throws {
        try await withPanel(AgentFixture.snapshot()) { workspace, view, _, returns in
            try self.firstRow(view)
            try await view.wait(for: "open decision") { returns() == 1 }
            #expect(workspace.tab == .tasks)
            #expect(workspace.selected == PortfolioTask.key(for: AgentFixture.target("leaf")))
            #expect(workspace.attentionCount == 1)
        }
        var failed = activitySnapshot()
        failed.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Dates", role: "researcher",
                                       provider: "cursor", state: "failed", reason: "Connection lost", parentID: "main")
        try await withPanel(failed) { workspace, view, _, returns in
            try self.firstRow(view)
            try await view.wait(for: "failed attempt") { returns() == 1 }
            #expect(workspace.selected == PortfolioTask.key(for: AgentFixture.target("other")))
            #expect(workspace.history)
        }
    }

    @Test func completedSegmentRoutesToRetainedHistory() async throws {
        try await withPanel(activitySnapshot()) { workspace, view, _, returns in
            let initial = try #require(view.views(NSScrollView.self).first)
            let frame = try #require(self.scrollFrame(view))
            try view.click(CGPoint(x: frame.midX + 55, y: frame.minY - 27))
            try await view.wait(for: "completed activity list") {
                guard let scroll = view.views(NSScrollView.self).first else { return false }
                return scroll !== initial
            }
            try self.firstRow(view)
            try await view.wait(for: "completed task history") { returns() == 1 }
            #expect(workspace.history)
            #expect(workspace.selected == PortfolioTask.key(for: AgentFixture.target("other")))
        }
    }

    @Test func deniedAlertConsentKeepsWorkspaceReturnAvailable() async throws {
        try await withPanel(activitySnapshot()) { workspace, view, notices, returns in
            let footer = view.host.bounds.maxY - 31
            try view.click(CGPoint(x: view.host.bounds.maxX - 71, y: footer))
            try await view.wait(for: "denied simulated authorization") { notices.issue != nil }
            #expect(!notices.enabled)
            #expect(returns() == 0)
            let issue = try #require(notices.issue)
            let options = HostedView(NotificationOptions(notices: notices).textSelection(.enabled),
                                     width: 680, height: 280)
            defer { options.close() }
            try await options.wait(for: "denial visible in settings") { options.displayedText(issue) != nil }
            workspace.tab = .agents
            try view.click(CGPoint(x: 80, y: footer))
            try await view.wait(for: "workspace return") { returns() == 1 }
            #expect(workspace.tab == .agents)
        }
    }

    @Test func quitChallengeCanBeCancelledWithoutStoppingBackgroundWork() async throws {
        let current = activitySnapshot()
        let running = AgentFixture.target("leaf", turn: "ongoing")
        var service = NativeHostSnapshot(ownerID: current.ownerID, homeID: current.homeID,
            cursor: current.cursor, service: "background", readOnly: false, observedAtMs: current.observedAtMs)
        service.agents = current.agents
        service.agents[2] = NativeAgent(target: running, name: "Background review", role: "reviewer",
                                       provider: "claude", state: "busy", parentID: "scope")
        try await withPanel(service) { workspace, view, _, returns in
            let bounds = view.host.bounds
            try view.click(CGPoint(x: bounds.maxX - 31, y: bounds.maxY - 31))
            try await view.wait(for: "quit confirmation replaces activity") {
                view.views(NSScrollView.self).isEmpty
            }
            // The confirmation's only cancel-key equivalent belongs to Cancel.
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            _ = view.window.performKeyEquivalent(with: escape)
            try await view.wait(for: "activity restored after Cancel") { self.scrollFrame(view) != nil }
            #expect(returns() == 0 && workspace.host.isReady && !workspace.host.draining)
            #expect(workspace.host.snapshot?.affectedAttempts.map(\.target) == [running])
        }
    }
}
