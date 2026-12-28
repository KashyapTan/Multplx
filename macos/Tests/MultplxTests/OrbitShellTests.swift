import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

/// Only projection reads are supported. A render, selection or dismissal that
/// attempts to submit to the host is a test failure even on a rejected request.
private actor OrbitShellPeer: NativeHostTransport {
    var generation: UInt64 = 1
    var offline = false
    private(set) var operations: [String] = []

    func replaceWorker() { generation += 1 }
    func setOffline(_ value: Bool) { offline = value }

    func exchange(_ data: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Request: Decodable { let op: String }
        struct Reply: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        let op = try JSONDecoder().decode(Request.self, from: data).op
        operations.append(op)
        guard !offline else { throw NativeHostError.disconnected }
        // Only opening a conversation should read the selected worker's feed.
        if op == "read_events" {
            struct Read: Decodable {
                let target: NativeTarget
                let scoped: Bool
                let limit: Int
            }
            struct Events: Encodable {
                let v = 1
                let type = "events"
                let id: String
                let page: NativeEventPage
            }
            let request = try JSONDecoder().decode(Read.self, from: data)
            try #require(request.scoped && request.limit == 40)
            try #require(request.target == AgentFixture.target("leaf", generation: generation))
            let page = NativeEventPage(ownerID: "owner", homeID: "home-main", cursor: generation,
                                       counts: NativeEventCounts(), events: [])
            return try JSONEncoder().encode(Events(id: id, page: page))
        }
        guard ["hello", "snapshot"].contains(op) else {
            Issue.record("Unexpected host operation \(op)")
            throw NativeHostError.invalidFrame
        }
        let fixture = AgentFixture.snapshot(generation: generation)
        let snapshot = NativeHostSnapshot(ownerID: fixture.ownerID, homeID: fixture.homeID, cursor: generation,
                                          service: fixture.service, readOnly: false, observedAtMs: fixture.observedAtMs,
                                          agents: fixture.agents, questions: fixture.questions,
                                          evidence: fixture.evidence, projects: fixture.projects)
        return try JSONEncoder().encode(Reply(id: id, snapshot: snapshot))
    }
}

@MainActor
private func withOrbitWorkspace(_ run: (Workspace, OrbitShellPeer) async throws -> Void) async throws {
    try #require(Bundle.main.bundleURL.pathExtension != "app")
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let peer = OrbitShellPeer()
    let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
    // Zoom persists on every change. A recenter test must never set the next
    // workspace's starting scale, including on repeated test runs.
    let domain = "OrbitShell.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { defaults.removePersistentDomain(forName: domain) }
    let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
    await workspace.reconcile()
    try #require(workspace.store.snapshot != nil)
    try await run(workspace, peer)
}

private extension ChatPeer {
    func publishDockUpdate(_ update: NativeHostSnapshot) { snapshot = update }
}

private extension HostedView {
    // The title bar queues a main-thread resize to the display's visible
    // frame on attachment. On compact desktops it can move both the graph
    // and the toolbar after their first synchronous layout.
    func settleWorkspaceFrame() async {
        host.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        window.displayIfNeeded()
    }
}

@Test func orbitShellDockPreservesSpaceForGraphAndShortDisplays() {
    let compact = WorkspaceDockLayout(availableHeight: 480, demo: false)
    #expect(480 - compact.inset >= 325)
    #expect(compact.height >= 144)
    let standard = WorkspaceDockLayout(availableHeight: 740, demo: false)
    #expect(standard.height >= 200 && standard.gutter == 24)
    #expect(WorkspaceDockLayout(availableHeight: 1200, demo: false).inset == 320)
    #expect(WorkspaceDockLayout(availableHeight: 740, demo: true).inset == 0)
    for height: CGFloat in [0, 80, 240, 480, 740, 1200] {
        let dock = WorkspaceDockLayout(availableHeight: height, demo: false)
        #expect(dock.height >= 0 && dock.height + dock.gutter == dock.inset)
        #expect(dock.inset <= height / 3)
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitShellGraphStaysAnchoredDuringMessagesQueueAndWrappedTyping() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "Dock.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var main = ChatFixture.agent()
        let worker = ChatFixture.agent("reviewer")
        let peer = ChatPeer(ChatFixture.projection([main, worker]))
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        try #require(workspace.store.hasLiveProjection)
        let body = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(body, width: 1080, height: 740)
        defer { view.close() }
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.isEditable && $0.accessibilityIdentifier() == "chat-composer" }
        }
        try await view.wait(for: "graph and home composer") {
            view.views(OrbitSurface.self).first?.scene != nil
                && (editor()?.enclosingScrollView?.frame.height ?? 0) >= ComposerMetrics.minimumEditorHeight
        }
        await view.settleWorkspaceFrame()
        let surface = try #require(view.views(OrbitSurface.self).first)
        let input = try #require(editor())
        let scroll = try #require(input.enclosingScrollView)
        func graph() -> CGRect {
            view.host.layoutSubtreeIfNeeded()
            return surface.convert(surface.bounds, to: view.host)
        }
        // Freeze orbital time, then compare actual host-space placements.
        // A camera change can move the artwork even if its surface stays put.
        func positions() -> [CGPoint] {
            let points = surface.scene?.project(at: 0, camera: surface.camera, size: surface.bounds.size) ?? []
            return points.map { point in
                surface.convert(CGPoint(x: point.center.x, y: point.center.y), to: view.host)
            }
        }
        let original = graph()
        let anchored = positions()
        try #require(anchored.count == 2)
        let initialInputHeight = scroll.frame.height
        func check(_ expected: CGRect) {
            #expect(view.views(OrbitSurface.self).first === surface)
            #expect(editor() === input)
            let actual = graph()
            #expect(actual == expected)
            let current = positions()
            #expect(current.count == anchored.count)
            for (before, after) in zip(anchored, current) {
                #expect(abs(after.y - before.y) < 0.5)
                #expect(abs((after.x - actual.midX) - (before.x - original.midX)) < 0.5)
            }
            let field = scroll.convert(scroll.visibleRect, to: view.host)
            #expect(!field.isEmpty && !actual.intersects(field))
            #expect(abs(field.midX - actual.midX) < 12)
        }

        main.messages = [.init(id: "reply", role: "assistant", text: "I found the first item.", status: "completed")]
        await peer.publishDockUpdate(ChatFixture.projection([main, worker], cursor: 3))
        await host.refresh()
        try await view.wait(for: "incoming message") { !view.views(ChatMessageHitArea.Area.self).isEmpty }
        check(original)

        main.queue = [NativeQueueItem(id: "followup", text: "Check the second item.", held: false)]
        main.messages.append(.init(id: "followup", role: "user", text: main.queue[0].text, status: "queued"))
        await peer.publishDockUpdate(ChatFixture.projection([main, worker], cursor: 4))
        await host.refresh()
        try await view.wait(for: "queued follow-up") {
            workspace.chat.main?.queue.count == 1 && view.views(ChatMessageHitArea.Area.self).count >= 2
        }
        check(original)

        let draft = workspace.chat.drafts.drafts(for: main.target).draft
        draft.text = String(repeating: "A longer request that wraps while typing. ", count: 14)
        try await view.wait(for: "wrapped composer") {
            input.string == draft.text && scroll.frame.height > initialInputHeight + 30
        }
        check(original)
        var frame = view.window.frame
        frame.size.width = 850
        view.window.setFrame(frame, display: true)
        try await view.wait(for: "narrower workspace") { graph().width < original.width - 100 }
        let narrow = graph()
        #expect(narrow.midY == original.midY && narrow.height == original.height)
        #expect(abs(narrow.midX - view.host.bounds.midX) < 1)
        check(narrow)
        draft.text = ""
        try await view.wait(for: "resting composer") {
            input.string.isEmpty && scroll.frame.height == initialInputHeight
        }
        check(narrow)
        #expect(await peer.writes.isEmpty)
    }


    @Test @MainActor func orbitShellGalleryFitsLongNamesAndNavigationInNarrowSettings() async throws {
        let index = try #require(OrbitCatalog.names.firstIndex(of: "Communications satellite"))
        for width: CGFloat in [270, 362] {
            let gallery = OrbitGallery(index: index, availableWidth: width)
                .environment(\.accessibilityEnabled, true)
            let view = HostedView(gallery, width: width, height: 382)
            defer { view.close() }
            #expect(view.host.fittingSize == CGSize(width: width, height: 382))
            try await view.clickButton("Next")
            try await view.wait(for: "next gallery entry") {
                view.widgetElements().contains { $0.label == "Rotate " + OrbitCatalog.name(index: index + 1) }
            }
            try await view.clickButton("Previous")
            try await view.wait(for: "full long name") {
                view.widgetElements().contains { $0.label == "Rotate " + OrbitCatalog.name(index: index) }
            }
        }
    }

    @Test @MainActor func orbitShellExactRouteRejectsEveryStaleLinkAndDoesNotSend() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let target = AgentFixture.target("leaf")
            let root = AgentFixture.target("main")
            workspace.chat.drafts.drafts(for: root).draft.text = "Orchestrator draft"
            workspace.chat.drafts.drafts(for: target).draft.text = "Worker draft"
            workspace.findingAgent = true
            workspace.showInbox()
            #expect(!workspace.findingAgent)
            #expect(workspace.attentionCount == 1)
            for stale in [AgentFixture.target("leaf", revision: 1), AgentFixture.target("leaf", owner: "other"),
                          AgentFixture.target("leaf", generation: 2), AgentFixture.target("leaf", execution: "ex"),
                          AgentFixture.target("leaf", turn: "another"), AgentFixture.target("unavailable")] {
                #expect(!workspace.showAgent(stale))
                #expect(workspace.sheet?.id == WorkspaceSheet.activity.id)
            }
            #expect(workspace.showAgent(target))
            let selected = try #require(workspace.sheet?.agent)
            #expect(selected.node.hostAgent?.target == target)
            #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget == target)
            workspace.sheet = .modelSetup
            #expect(workspace.settingsTarget == target)
            workspace.sheet = .setup
            #expect(workspace.settingsTarget == target)
            workspace.showHistory()
            #expect(workspace.settingsTarget == nil)
            #expect(workspace.sheet?.id == "conversations-codex")
            #expect(workspace.showAgent(root))
            #expect(workspace.sheet?.agent?.node.isRoot == true)
            #expect(workspace.chatSelection.selectedWorker == nil)
            workspace.sheet = .setup
            #expect(workspace.settingsTarget == nil)
            workspace.sheet = nil
            #expect(workspace.chat.drafts.drafts(for: root).draft.text == "Orchestrator draft")
            #expect(workspace.chat.drafts.drafts(for: target).draft.text == "Worker draft")
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellReconnectNeverAttachesAnswersToANewerAssignment() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let snapshot = try #require(workspace.store.snapshot)
            let node = try #require(GraphModel(snapshot).nodes.first { $0.hostAgent?.id == "leaf" })
            let question = try #require(node.attention.first)
            let key = GraphQuestionIdentity(question)
            workspace.showAgent(node)
            let original = try #require(workspace.sheet?.agent)
            original.answers[key] = "For generation one"
            workspace.sheet = nil
            workspace.showAgent(node)
            #expect(workspace.sheet?.agent?.answers[key] == "For generation one")
            await peer.setOffline(true)
            await workspace.reconcile()
            #expect(workspace.store.isStale)
            #expect(workspace.startupError != nil)
            await #expect(throws: WorkspaceFailure.self) {
                try await workspace.send("Stale", to: .orchestrator, attachments: [])
            }
            await peer.replaceWorker()
            await peer.setOffline(false)
            await workspace.reconcile()
            let updated = try #require(workspace.store.snapshot)
            let revised = try #require(GraphModel(updated).byID[node.id])
            #expect(!original.matches(revised))
            #expect(workspace.sheet?.agent?.id == original.id)
            workspace.sheet = .modelSetup
            #expect(workspace.settingsTarget == AgentFixture.target("leaf"))
            #expect(!workspace.showAgent(AgentFixture.target("leaf")))
            #expect(workspace.showAgent(AgentFixture.target("leaf", generation: 2)))
            #expect(workspace.sheet?.agent?.answers.isEmpty == true)
            #expect(workspace.sheet?.agent?.matches(revised) == true)
            #expect(original.answers[key] == "For generation one")
            #expect(await peer.operations == ["hello", "snapshot", "hello"])
        }
    }

    @Test @MainActor func orbitShellRecenterAndGitHubSettingsAreScopedToTheirWorkspace() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let sample = Workspace(demo: true)
            #expect(sample.sheet == nil)
            workspace.centerAgent("worker")
            #expect(workspace.graphFocus == GraphFocusRequest(nodeID: "worker", sequence: 1))
            #expect(workspace.zoom.percent == 100)
            workspace.zoom.increase()
            workspace.recenter()
            workspace.recenter()
            #expect(workspace.graphFocus == nil)
            #expect(workspace.resetSequence == 2)
            #expect(workspace.zoom.percent == 110)
            #expect(workspace.widgetDefaults.integer(forKey: MacPreference.workspaceZoom.rawValue) == 110)
            #expect(sample.resetSequence == 0)
            workspace.showGitHubPanel()
            #expect(workspace.sheet?.id == WorkspaceSheet.githubSetup.id && workspace.sheet?.isNativeSheet == false)
            #expect(sample.sheet == nil)
            workspace.showTasks()
            #expect(workspace.sheet?.id == WorkspaceSheet.tasks.id)
            workspace.showTask(PortfolioTask.key(for: AgentFixture.target("leaf")))
            #expect(workspace.selected == PortfolioTask.key(for: AgentFixture.target("leaf")))
            #expect(!workspace.history)
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellHomeMountsAndRecoversWithoutActivatingAgents() async throws {
        try await withOrbitWorkspace { workspace, peer in
            var registered = false
            let view = HostedView(WorkspaceView(workspace: workspace, registerWindow: { _ in registered = true },
                                                restoreStatusItem: { "" })
                .defaultAppStorage(workspace.widgetDefaults))
            defer { view.close() }
            try await view.wait(for: "shared home and draft") {
                registered && view.views(NSTextView.self).contains(where: \.isEditable)
            }
            let draft = workspace.chat.drafts.drafts(for: AgentFixture.target("main"))
            draft.draft.text = "Retain while reconnecting"
            await peer.setOffline(true)
            await workspace.reconcile()
            #expect(workspace.host.connectionState == .recovering && workspace.displayedStartupError == nil)
            try await view.wait(for: "connection warning") {
                view.displayedText(matching: { $0.contains("Read-only history") }) != nil
            }
            #expect(workspace.host.connectionState == .unavailable)
            #expect(await peer.operations == ["hello", "snapshot", "hello", "hello"])
            await peer.setOffline(false)
            await workspace.reconcile()
            try await view.wait(for: "restored projection") {
                view.displayedText(matching: { $0.contains("Read-only history") }) == nil
            }
            #expect(draft.draft.text == "Retain while reconnecting")
            #expect(workspace.sheet == nil)
            #expect(await peer.operations == ["hello", "snapshot", "hello", "hello", "hello"])
        }
    }

    @Test @MainActor func orbitShellHeaderHitTargetsKeepTheInboxCenteredAtTwoWidths() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let snapshot = try #require(workspace.store.snapshot)
            #expect(PortfolioCounts(snapshot).label == "3 agents")
            let defaults = workspace.widgetDefaults
            // Preferences saved by older releases must never recreate retired tools.
            defaults.set(true, forKey: "showTerminalShortcut")
            defaults.set(true, forKey: "showBrowserShortcut")
            #expect(AstraResources.icon("new-session") != nil)
            for width: CGFloat in [850, 1440] {
                let header = OrbitHeader(workspace: workspace)
                    .environment(workspace).environment(workspace.host).environment(workspace.store)
                    .environmentObject(workspace.chat)
                    .defaultAppStorage(defaults)
                    .environment(\.accessibilityEnabled, true)
                let view = HostedView(header, width: width, height: 60)
                defer { view.close() }
                @MainActor func actions() -> [String] {
                    view.widgetElements().filter { $0.id.hasPrefix("workspace-") && $0.role == .button }
                        .sorted { ($0.frame?.midX ?? 0) < ($1.frame?.midX ?? 0) }.map { $0.id }
                }
                let core = ["workspace-recenter", "workspace-new-session", "workspace-new-thread", "workspace-find-agent",
                            "workspace-history", "workspace-setup"]
                try await view.wait(for: "Wordmark and five toolbar actions") { actions() == core }
                let recenter = try #require(view.widgetElements().first { $0.id == "workspace-recenter" })
                #expect(recenter.label == "Recenter" && recenter.value == "Multplx")
                let brand = try #require(recenter.frame)
                let add = try #require(view.widgetElements().first { $0.id == "workspace-new-thread" })
                let target = try #require(add.frame)
                #expect(add.label == "New Thread")
                let inbox = try #require(view.widgetElements().first { $0.id == "orbit-inbox-button" }?.frame)
                #expect(brand.maxX < inbox.minX && inbox.maxX < target.minX)
                #expect(abs(target.midY - brand.midY) < 2)
                #expect(target.width == WorkspaceToolbarLayout.actionWidth && target.height == WorkspaceToolbarLayout.actionHeight)
                #expect(!view.widgetElements().contains { $0.id == "workspace-agent-menu" })
                try view.click(CGPoint(x: width - 190, y: 30))
                try await view.wait(for: "New session") { workspace.sheet?.id == WorkspaceSheet.newSession.id }
                workspace.sheet = nil
                try view.click(CGPoint(x: width - 118, y: 30))
                try await view.wait(for: "Search agents") { workspace.findingAgent }
                workspace.findingAgent = false
                let resets = workspace.resetSequence
                let mark = view.host.convert(view.window.convertFromScreen(brand), from: nil)
                try view.click(CGPoint(x: mark.minX + 12, y: mark.midY))
                try await view.wait(for: "Recenter by logo") { workspace.resetSequence == resets + 1 }
                try view.click(CGPoint(x: mark.maxX - 12, y: mark.midY))
                try await view.wait(for: "Recenter by text") { workspace.resetSequence == resets + 2 }
                try view.click(CGPoint(x: width - 82, y: 30))
                try await view.wait(for: "Chat history") { workspace.sheet?.id == "conversations-codex" }
                workspace.sheet = nil
                try view.click(CGPoint(x: width - 46, y: 30))
                try await view.wait(for: "Settings") { workspace.sheet?.id == WorkspaceSheet.setup.id }
                workspace.closeSettings()
                try view.click(CGPoint(x: width / 2, y: 30))
                try await view.wait(for: "Inbox") { workspace.sheet?.id == WorkspaceSheet.activity.id }
                #expect(workspace.inbox.routeKey == "inbox-permission:")
                workspace.sheet = nil
                #expect(actions() == core)
            }
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellSettingsKeepsAgentAndDraftAcrossRoutesButNeverAcrossSessions() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let target = AgentFixture.target("leaf")
            let draft = workspace.chat.drafts.drafts(for: target).draft
            draft.text = "Resume without sending"
            try #require(workspace.showAgent(target))
            let origin = try #require(workspace.sheet?.agent)
            workspace.centerAgent(origin.node.id)
            let focus = workspace.graphFocus
            workspace.sheet = .modelSetup
            workspace.sheet = .githubSetup
            #expect(workspace.mountedAgent === origin)
            #expect(workspace.sheet?.isNativeSheet == false)
            #expect(workspace.settingsTarget == target)
            workspace.closeSettings()
            #expect(workspace.sheet?.agent === origin)
            #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget == target)
            #expect(workspace.graphFocus == focus && workspace.resetSequence == 0)
            #expect(draft.text == "Resume without sending")
            workspace.sheet = .setup
            workspace.orbitFilters.includeHistory = true
            workspace.displayedSessionID = "another-session"
            #expect(workspace.mountedAgent == nil && workspace.orbitFilters == OrbitFilters())
            workspace.closeSettings()
            #expect(workspace.sheet == nil)
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellGraphRestoreHelpPointsToSearchWithoutChangingVisibility() async throws {
        var snapshot = AgentFixture.snapshot()
        let index = try #require(snapshot.agents.firstIndex { $0.target == AgentFixture.target("leaf") })
        snapshot.agents[index].graphHidden = true
        snapshot.agents[index].retirementBlocker = "Finish outstanding work."
        let peer = ChatPeer(snapshot)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        await host.refresh()
        let control = AgentGraphControl(agent: snapshot.agents[index], readOnly: false, compact: true)
            .environment(host)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(control, width: 120, height: 60)
        defer { view.close() }
        try await view.wait(for: "restore guidance") {
            view.widgetElements().contains {
                $0.id == "agent-toolbar-visibility" && $0.isEnabled &&
                    $0.label == "Restore to graph" && $0.help.contains("Search agents") &&
                    !$0.help.contains("graph history")
            }
        }
        #expect(host.graphVisibility.pending.isEmpty)
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: ["mouse", "Return", "accessibility"])
    @MainActor func orbitShellFilteredFinderOpensOnlyTheVisibleAgent(using activation: String) async throws {
        try await withOrbitWorkspace { workspace, peer in
            let snapshot = try #require(workspace.store.snapshot)
            let target = AgentFixture.target("leaf")
            let key = PortfolioTask.key(for: target)
            let model = GraphModel(snapshot, visibility: [target: true])
            let filters = OrbitFilters(collapsed: [GraphModel.rootID])
            workspace.orbitFilters = filters
            workspace.findingAgent = true
            let finder = OrbitFinder(model: model,
                                     presented: Binding(get: { workspace.findingAgent }, set: { workspace.findingAgent = $0 }),
                                     open: { workspace.openSearchResult($0, in: snapshot) })
            let view = HostedView(finder.environment(\.accessibilityEnabled, true), width: 530, height: 408)
            defer { view.close() }
            @MainActor func rows() -> [HostedWidgetElement] {
                view.widgetElements().filter { $0.role == .button && $0.id.hasPrefix("orbit-open-") }
            }
            try await view.wait(for: "unfiltered search results") { rows().count == model.nodes.count }
            let field = try #require(view.views(NSTextField.self).first { $0.isEditable })
            try #require(view.window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText("Detai", replacementRange: NSRange(location: 0, length: 0))
            try await view.wait(for: "accessible filtered result") {
                rows().map { $0.id } == ["orbit-open-" + key]
            }
            let row = try #require(rows().first)
            #expect(row.label == "Details" && row.isEnabled)
            #expect(field.currentEditor() === editor)
            #expect(workspace.sheet == nil && workspace.findingAgent)
            switch activation {
            case "mouse":
                let frame = view.host.convert(view.window.convertFromScreen(try #require(row.frame)), from: nil)
                try view.click(CGPoint(x: frame.maxX - 12, y: frame.midY))
            case "Return":
                editor.insertNewline(nil)
            default:
                try row.press()
            }
            try await view.wait(for: "filtered worker Chat") {
                workspace.sheet?.agent?.node.hostAgent?.target == target && !workspace.findingAgent
            }
            #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
            #expect(workspace.orbitFilters == filters && workspace.host.graphVisibility.pending.isEmpty)
            #expect(workspace.resetSequence == 0 && workspace.graphFocus == nil)
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellSearchOwnsFocusAndAccessibilityAboveNativeGraph() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let target = AgentFixture.target("leaf")
            let key = PortfolioTask.key(for: target)
            let draft = workspace.chat.drafts.drafts(for: AgentFixture.target("main")).draft
            draft.text = "Keep in Home"
            let root = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
                .defaultAppStorage(workspace.widgetDefaults).environment(\.accessibilityEnabled, true)
            let view = HostedView(root, width: 1512, height: 949)
            defer { view.close() }
            @MainActor func searchButton() -> HostedWidgetElement? {
                view.widgetElements().first { $0.id == "workspace-find-agent" && $0.isEnabled }
            }
            @MainActor func rows() -> [HostedWidgetElement] {
                view.widgetElements(scanVisibleContent: true).filter { $0.id.hasPrefix("orbit-open-") }
            }
            try await view.wait(for: "Search button") { searchButton() != nil }
            let surface = try #require(view.views(OrbitSurface.self).first)
            let composer = try #require(view.views(NSTextView.self).first { $0.isEditable && !$0.isFieldEditor })
            try #require(view.window.makeFirstResponder(composer))
            for escape in [true, false, true] {
                try #require(searchButton()).press()
                try await view.wait(for: "Search over graph") { rows().count == 4 }
                let field = try #require(view.views(NSTextField.self).first { $0.isEditable })
                // No synthetic Tab or click. Typing must work immediately.
                try await view.wait(for: "automatic search focus") {
                    field.currentEditor() != nil && field.currentEditor() === view.window.firstResponder
                }
                let editor = try #require(field.currentEditor() as? NSTextView)
                editor.insertText("Detai", replacementRange: NSRange(location: 0, length: 0))
                try await view.wait(for: "only requested result") { rows().map { $0.id } == ["orbit-open-" + key] }
                #expect(view.window.firstResponder === editor)
                #expect(!workspace.canOpenHistory && workspace.findingAgent)
                #expect(!view.widgetElements().contains { $0.id == "orbit-graph" || $0.id.hasPrefix("workspace-") })
                if escape {
                    let event = try #require(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                        context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
                    ))
                    try #require(AstraModalMonitor.route(event))
                } else {
                    try #require(rows().first).press()
                    try await view.wait(for: "correct worker chat") {
                        workspace.sheet?.agent?.node.hostAgent?.target == target && !workspace.findingAgent
                    }
                    #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
                    workspace.sheet = nil
                }
                try await view.wait(for: "Home responder restored") {
                    searchButton() != nil && !workspace.findingAgent && view.window.firstResponder === composer
                }
                #expect(workspace.sheet == nil && view.views(OrbitSurface.self).first === surface)
                #expect(draft.text == "Keep in Home")
                #expect(await peer.operations.allSatisfy { ["hello", "read_events"].contains($0) })
            }
        }
    }

    @Test @MainActor func orbitShellGraphFocusReturnsWithoutOverridingLaterInput() async throws {
        let view = HostedView(Color.clear)
        defer { view.close() }
        let graph = OrbitSurface(frame: view.host.bounds)
        defer { graph.stop() }
        view.host.addSubview(graph)
        let model = GraphModel(try AgentFixture.portfolio())
        let scene = OrbitFilters().scene(model)
        graph.update(model: model, scene: scene, paused: false, reduced: true, focus: nil, resetSequence: 0)
        let focus = WorkspaceOverlayFocus()
        focus.anchor = view.host
        try #require(view.window.makeFirstResponder(graph))
        let down = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: view.window.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125
        ))
        graph.keyDown(with: down)
        let selected = try #require(graph.keyboardSelection)
        try #require(selected.id != GraphModel.rootID)
        focus.remember()
        try #require(view.window.makeFirstResponder(nil))
        focus.restore()
        try await view.wait(for: "same graph selection") {
            view.window.firstResponder === graph && graph.keyboardSelection == selected
        }

        let newer = NSTextView(frame: CGRect(x: 0, y: 0, width: 90, height: 28))
        view.host.addSubview(newer)
        focus.remember()
        try #require(view.window.makeFirstResponder(nil))
        focus.restore()
        try #require(view.window.makeFirstResponder(newer))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(view.window.firstResponder === newer)
    }

    @Test @MainActor func orbitShellFinderOpensHiddenAgentWithoutRevealingOrSending() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let snapshot = try #require(workspace.store.snapshot)
            let target = AgentFixture.target("leaf")
            let key = PortfolioTask.key(for: target)
            let model = GraphModel(snapshot, visibility: [target: true])
            #expect(OrbitFilters.matches(model, query: " dETaIL ").map(\.id) == [key])
            #expect(OrbitFilters.matches(model, query: "Main").contains { $0.isRoot })
            #expect(OrbitFilters.matches(model, query: "missing agent 987").isEmpty)
            let draft = workspace.chat.drafts.drafts(for: target).draft
            draft.text = "Keep this hidden worker draft"
            let saved = OrbitFilters(collapsed: [GraphModel.rootID])
            workspace.orbitFilters = saved
            workspace.findingAgent = true
            let finder = OrbitFinder(model: model,
                                     presented: Binding(get: { workspace.findingAgent }, set: { workspace.findingAgent = $0 }),
                                     open: { workspace.openSearchResult($0, in: snapshot) })
            let view = HostedView(finder.environment(\.accessibilityEnabled, true), width: 530, height: 460)
            defer { view.close() }
            @MainActor func button() -> HostedWidgetElement? {
                view.widgetElements().first { $0.id == "orbit-open-" + key && $0.role == .button }
            }
            try await view.wait(for: "hidden agent in results") { button() != nil }
            let elements = view.widgetElements()
            #expect(!elements.contains { $0.id.hasPrefix("agent-branch-") || $0.id.hasPrefix("orbit-scope-")
                || ["Show history on graph", "Expand all"].contains($0.label) })
            for id in [GraphModel.rootID, key] {
                let row = try #require(elements.first { $0.id == "orbit-open-" + id && $0.role == .button })
                #expect((row.frame?.width ?? 0) > 460)
                #expect(row.label == model.byID[id]?.title)
            }
            let results = OrbitFilters.matches(model, query: "Details")
            #expect(OrbitFinder.result(in: results, selected: nil)?.hostAgent?.target == target)
            #expect(OrbitFinder.result(in: model.nodes, selected: key)?.hostAgent?.target == target)
            #expect(OrbitFinder.result(in: results, selected: "removed") == nil)
            try #require(button()).press()
            try await view.wait(for: "same agent") { workspace.sheet?.agent?.node.hostAgent?.target == target }
            #expect(workspace.sheet?.agent?.node.graphHidden == true)
            #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
            #expect(!workspace.findingAgent && workspace.orbitFilters == saved)
            #expect(workspace.host.graphVisibility.pending.isEmpty)
            #expect(workspace.sheet?.agent?.resumeVisit == nil)
            #expect(workspace.graphFocus == nil && workspace.resetSequence == 0)
            #expect(draft.text == "Keep this hidden worker draft")
            #expect(await peer.operations == ["hello"])
            workspace.sheet = nil
            await peer.replaceWorker()
            await workspace.host.refresh()
            workspace.openSearchResult(try #require(model.byID[key]), in: snapshot)
            #expect(workspace.sheet == nil && workspace.orbitFilters == saved)
        }
    }

    @Test @MainActor func orbitShellWorkerTaskActionsStayAccessibleAcrossSettings() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let root = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
                .defaultAppStorage(workspace.widgetDefaults).environment(\.accessibilityEnabled, true)
            let view = HostedView(root, width: 1104, height: 736)
            defer { view.close() }
            try #require(workspace.showAgent(AgentFixture.target("leaf")))
            let selection = try #require(workspace.sheet?.agent)
            selection.workspaceTab = .task
            @MainActor func controls() -> [HostedWidgetElement] {
                view.widgetElements(scanVisibleContent: true)
            }
            @MainActor func actions(_ state: String) -> HostedWidgetElement? {
                controls().first { $0.role == .button && $0.label == "Task actions" && $0.value == state && $0.isEnabled }
            }
            @MainActor func expanded() -> Bool {
                actions("Expanded") != nil && controls().contains { $0.id == "agent-check-delivery" && $0.isEnabled }
            }
            try await view.wait(for: "worker Task disclosure") { actions("Collapsed") != nil }
            try #require(actions("Collapsed")).press()
            try await view.wait(for: "worker actions") { expanded() }
            workspace.sheet = .setup
            try await view.wait(for: "Settings covers worker") {
                controls().contains { $0.id == "settings-close" && $0.isEnabled }
            }
            let covered = controls()
            #expect(!covered.contains {
                $0.id.hasPrefix("agent-") || $0.id == "graph-message-recipient" ||
                    ["Task actions", "Check delivery", "Open in Tasks", "Close conversation"].contains($0.label)
            })
            try #require(covered.first { $0.id == "settings-close" }).press()
            try await view.wait(for: "worker disclosure preserved") { expanded() }
            #expect(workspace.sheet?.agent === selection && selection.workspaceTab == .task)
            try #require(actions("Expanded")).press()
            try await view.wait(for: "worker disclosure still interactive") { actions("Collapsed") != nil }
            #expect(await peer.operations.allSatisfy { ["hello", "read_events"].contains($0) })
        }
    }

    @Test @MainActor func orbitShellSettingsCoversCurrentWindowAndPreservesGraphCamera() async throws {
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let root = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .environment(\.accessibilityEnabled, true)
        // Model a foreground click without activating the hidden test window.
        // The backdrop is a tap gesture and rejects activation clicks by default.
        @ViewBuilder func foregroundContent() -> some View {
            if #available(macOS 15, *) { root.allowsWindowActivationEvents(true) }
            else { root }
        }
        let view = HostedView(foregroundContent(), width: 1100, height: 740)
        defer { view.close() }
        try await view.wait(for: "graph") { view.views(OrbitSurface.self).first?.scene != nil }
        await view.settleWorkspaceFrame()
        let surface = try #require(view.views(OrbitSurface.self).first)
        let scene = try #require(surface.scene)
        surface.update(model: GraphModel(snapshot), scene: scene, paused: false, reduced: true,
                       focus: nil, resetSequence: 0)
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                         wheel1: 5, wheel2: 1, wheel3: 0))
        surface.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        wheel.flags = .maskShift
        surface.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        let camera = surface.camera
        try #require(camera.pan != .zero && camera.zoom > 1)
        let frame = view.window.frame
        func element(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        // The hosting view extends behind the title bar. Measure the live
        // button before the overlay hides Home from accessibility.
        let recenter = try #require(element("workspace-recenter"))
        try #require(recenter.isEnabled)
        let target = view.window.convertFromScreen(try #require(recenter.frame))
        // Probe the same point on the wordmark before and after closing Chat.
        let point = CGPoint(x: target.midX, y: target.midY)
        try #require(view.window.contentLayoutRect.contains(point))
        func clickRecenterPoint() throws {
            try #require(view.window.frame == frame && view.window.contentLayoutRect.contains(point))
            let parent = try #require(view.host.superview)
            let hit = try #require(view.host.hitTest(parent.convert(point, from: nil)))
            try #require(hit.window === view.window && view.window.attachedSheet == nil)
            try view.clickMessage(view.host.convert(point, from: nil))
        }
        workspace.showPrimaryChat()
        let origin = try #require(workspace.sheet?.agent)
        try await view.wait(for: "agent overlay") { element("agent-window") != nil }
        workspace.sheet = .setup
        try await view.wait(for: "settings overlay") { element("settings-window") != nil }
        await view.settleWorkspaceFrame()
        let settings = try #require(element("settings-window")?.frame)
        #expect(abs(settings.width - view.host.bounds.width) < 2)
        #expect(view.window.frame == frame && view.window.attachedSheet == nil)
        #expect(element("agent-window") == nil)
        workspace.closeSettings()
        await view.settleWorkspaceFrame()
        try await view.wait(for: "same conversation after Settings") {
            element("agent-window") != nil && element("settings-window") == nil
        }
        #expect(workspace.sheet?.agent === origin)
        let agentFrame = try #require(element("agent-window")?.frame)
        #expect(abs(agentFrame.width - settings.width) < 2 && abs(agentFrame.height - settings.height) < 2)
        let close = try #require(view.widgetElements().first { $0.label == "Close conversation" })
        let closeFrame = try #require(close.frame)
        let screenPoint = view.window.convertPoint(toScreen: point)
        try #require(agentFrame.contains(screenPoint) && !closeFrame.contains(screenPoint))
        try clickRecenterPoint()
        await view.settleWorkspaceFrame()
        #expect(workspace.sheet?.agent === origin && element("workspace-recenter") == nil)
        try close.press()
        try await view.wait(for: "conversation closed") { workspace.sheet == nil }
        #expect(view.views(OrbitSurface.self).first === surface)
        #expect(surface.camera.zoom == camera.zoom && surface.camera.pan == camera.pan)
        #expect(view.window.frame == frame && workspace.resetSequence == 0)
        // The very same click must reach Recenter once Chat is gone.
        await view.settleWorkspaceFrame()
        try await view.wait(for: "Recenter enabled on Home") {
            element("workspace-recenter")?.isEnabled == true && element("agent-window") == nil
        }
        let uncovered = try #require(element("workspace-recenter")?.frame)
        try #require(uncovered.contains(view.window.convertPoint(toScreen: point)))
        try clickRecenterPoint()
        try await view.wait(for: "uncovered Recenter") { workspace.resetSequence == 1 }
    }

    @Test @MainActor func orbitShellApprovedInboxSettingsUsesFullWindowAndReturnsOnce() async throws {
        try await withOrbitWorkspace { workspace, peer in
            workspace.showInbox()
            workspace.showApprovedSettings(.section(.appearance))
            #expect(workspace.sheet?.id == WorkspaceSheet.approvedSettings.id)
            #expect(workspace.sheet?.isNativeSheet == false)
            #expect(workspace.settingsReturnsToInbox)
            let root = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
                .defaultAppStorage(workspace.widgetDefaults)
                .environment(\.accessibilityEnabled, true)
            let view = HostedView(root, width: 1280, height: 800)
            do {
                defer { view.close() }
                try await view.wait(for: "deep-linked appearance in the full workspace") {
                    let elements = view.widgetElements()
                    guard let frame = elements.first(where: { $0.id == "settings-window" })?.frame else { return false }
                    return abs(frame.width - view.host.bounds.width) < 2 &&
                        elements.contains { $0.id == "appearance-reset" } && workspace.settingsHandoff == nil
                }
                #expect(view.window.attachedSheet == nil)
                #expect(workspace.takeSettingsHandoff() == nil)
            }
            workspace.closeSettings()
            #expect(workspace.sheet?.id == WorkspaceSheet.activity.id)
            #expect(!workspace.settingsReturnsToInbox)
            workspace.closeSettings()
            #expect(workspace.sheet?.id == WorkspaceSheet.activity.id)
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellInboxHandoffCannotReplayOrReplaceAnotherConversation() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let target = AgentFixture.target("leaf")
            try #require(workspace.showAgent(target))
            let origin = try #require(workspace.sheet?.agent)
            workspace.showApprovedSettings(.section(.tools))
            #expect(workspace.settingsHandoff == nil && workspace.sheet?.agent === origin)
            workspace.sheet = .setup
            // An Inbox opened from Preferences already has a full Settings host.
            workspace.showApprovedSettings(.connection(.codex))
            #expect(workspace.sheet?.id == WorkspaceSheet.setup.id && !workspace.settingsReturnsToInbox)
            #expect(workspace.takeSettingsHandoff() == .connection(.codex))
            #expect(workspace.takeSettingsHandoff() == nil)
            workspace.closeSettings()
            #expect(workspace.sheet?.agent === origin)
            workspace.showInbox()
            workspace.showApprovedSettings(.section(.appearance))
            workspace.showTasks()
            #expect(workspace.settingsHandoff == nil && !workspace.settingsReturnsToInbox)
            workspace.sheet = .setup
            #expect(workspace.takeSettingsHandoff() == nil)
            workspace.closeSettings()
            #expect(workspace.sheet == nil)
            workspace.showInbox()
            workspace.showApprovedSettings(.section(.projects))
            workspace.sheet = .modelSetup
            #expect(workspace.takeSettingsHandoff() == nil && !workspace.settingsReturnsToInbox)
            workspace.showInbox()
            workspace.showApprovedSettings(.session(target))
            workspace.displayedSessionID = "changed"
            #expect(!workspace.settingsReturnsToInbox && workspace.takeSettingsHandoff() == nil)
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellTaskAndHistorySheetsFollowViewportAndKeepSelection() async throws {
        for size in [CGSize(width: 850, height: 540), CGSize(width: 1440, height: 900),
                     CGSize(width: 3440, height: 1440)] {
            let result = OrbitSheet.size(in: size)
            #expect(abs(result.width - size.width * 0.92) < 1)
            #expect(abs(result.height - size.height * 0.92) < 1)
        }
        try await withOrbitWorkspace { workspace, peer in
            let key = PortfolioTask.key(for: AgentFixture.target("leaf"))
            workspace.showTask("retired-assignment")
            #expect(workspace.missingTask)
            let sheet = OrbitSheet(workspace: workspace, viewport: CGSize(width: 1200, height: 800),
                                   hasDraft: false, restoreStatusItem: { "" })
                .environment(workspace).environment(workspace.host).environment(workspace.store)
                .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
            let view = HostedView(sheet, width: 1104, height: 736)
            defer { view.close() }
            try await view.wait(for: "missing task without fallback") {
                view.displayedText("Task no longer available") != nil
            }
            workspace.showTasks()
            #expect(workspace.selected == nil)
            workspace.showTask(key)
            #expect(!workspace.missingTask)
            try await view.wait(for: "selected task card and inline actions") {
                // Each lane owns a scroll document. The model is static
                // text, while the title and chat arrow are enabled buttons.
                guard view.views(NSScrollView.self).count >= 2 else { return false }
                let elements = view.widgetElements(scanVisibleContent: true)
                guard let row = elements.first(where: { $0.id == "task-row-" + key }),
                      let model = elements.first(where: { $0.id == "task-model-" + key }),
                      let chat = elements.first(where: { $0.id == "task-view-agent" }) else { return false }
                return row.isEnabled && row.label == "Details" && model.role == .staticText &&
                    (model.value == "Claude, observed" || model.label == "Claude, observed") &&
                    chat.isEnabled && chat.label == "Open chat"
            }
            // Keep dismissal and focus observers attached without placing
            // an invisible native view over the accessible card controls.
            let focus = try #require(view.views(AstraPresentationFocus.Anchor.self).first)
            let modal = try #require(view.views(AstraModalAnchor.Anchor.self).first)
            #expect(focus.window === view.window && focus.bounds.isEmpty)
            #expect(modal.window === view.window && modal.bounds.isEmpty)
            // Scrolling or selecting cards does not open an event stream for each agent.
            #expect(await peer.operations == ["hello"])
            try view.click(CGPoint(x: view.host.bounds.maxX - 40, y: 31))
            try await view.wait(for: "close tasks") { workspace.sheet == nil }
            workspace.showHistory()
            try await view.wait(for: "saved sessions unavailable on an older service") {
                view.widgetElements().contains { $0.id == "workspace-session-update" }
            }
            #expect(view.inboxButton("history-browse") == nil)
            #expect(!view.views(NSTextField.self).contains { $0.placeholderString == "Search conversations" })
            #expect(workspace.selected == key)
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellColdStartAndOfflineRoutesRecoverWithOneHandshake() async throws {
        try #require(Bundle.main.bundleURL.pathExtension != "app")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = OrbitShellPeer()
        await peer.setOffline(true)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host)
        do {
            var registered = false
            let home = HostedView(WorkspaceView(workspace: workspace, registerWindow: { _ in registered = true },
                                                restoreStatusItem: { "" }))
            defer { home.close() }
            try await home.wait(for: "opening workspace") { registered }
            #expect(workspace.store.snapshot == nil)
            workspace.showPrimaryChat()
            #expect(workspace.sheet == nil)
            await workspace.reconcile()
            #expect(workspace.displayedStartupError == nil)
            #expect(host.connectionState == .recovering)
            try await home.wait(for: "unavailable workspace") {
                home.displayedText(NativeHostError.disconnected.message) != nil
            }
            #expect(!workspace.showAgent(AgentFixture.target("main")))
        }

        workspace.showTasks()
        let sheet = OrbitSheet(workspace: workspace, viewport: CGSize(width: 1200, height: 800),
                               hasDraft: false, restoreStatusItem: { "" })
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
        let view = HostedView(sheet, width: 1104, height: 736)
        defer { view.close() }
        try await view.wait(for: "offline recovery controls") {
            view.displayedText("Workspace unavailable") != nil &&
            view.displayedText(NativeHostError.disconnected.message) != nil
        }
        await peer.setOffline(false)
        await workspace.reconcile()
        let key = PortfolioTask.key(for: AgentFixture.target("leaf"))
        try await view.wait(for: "reconnected tasks") {
            view.widgetElements(scanVisibleContent: true).contains {
                $0.id == "task-row-" + key && $0.isEnabled && $0.label == "Details"
            }
        }
        #expect(workspace.sheet?.id == WorkspaceSheet.tasks.id)
        // Initial attempt, two automatic retries, then one verified manual recovery.
        #expect(await peer.operations == ["hello", "hello", "hello", "hello"])
    }

    @Test @MainActor func orbitShellPreservesWorkerWhenItsDraftGoesMissing() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let snapshot = try #require(workspace.store.snapshot)
            let model = GraphModel(snapshot)
            let target = AgentFixture.target("leaf")
            let root = try #require(model.byID[GraphModel.rootID])
            let other = try #require(model.nodes.first { $0.hostAgent?.id == "other" })
            let draft = workspace.chat.drafts.drafts(for: target)
            draft.draft.text = "Recover only here"
            try #require(workspace.showAgent(target))
            workspace.sheet = nil
            let directory = workspace.host.home.deletingLastPathComponent().appending(path: "Drafts")
            ChatDrafts.flushPendingWrites()
            let archive = try ChatDraftKey(target).file(in: directory)
            let backup = directory.appending(path: "saved")
            try FileManager.default.moveItem(at: archive, to: backup)
            workspace.showAgent(other)
            #expect(workspace.sheet == nil)
            #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget == target)
            let problem = try #require(workspace.navigationProblem)
            do {
                let view = HostedView(WorkspaceView(workspace: workspace, registerWindow: { _ in },
                                                    restoreStatusItem: { "" }))
                defer { view.close() }
                try await view.wait(for: "draft recovery warning") { view.displayedText(problem) != nil }
            }
            try FileManager.default.moveItem(at: backup, to: archive)
            workspace.showAgent(other)
            #expect(workspace.sheet?.agent?.node.id == other.id)
            #expect(workspace.navigationProblem == nil)
            workspace.showAgent(root)
            #expect(workspace.sheet?.agent?.node.isRoot == true)
            #expect(workspace.chatSelection.selectedWorker == nil)
            #expect(workspace.chat.drafts.drafts(for: target).draft.text == "Recover only here")
            #expect(await peer.operations == ["hello"])
        }
    }

    @Test @MainActor func orbitShellReadOnlyRoutesCanReturnToSettingsWithoutOpeningAProvider() async throws {
        let peer = OrbitShellPeer()
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let workspace = Workspace(demo: true, host: NativeHostStore(home: home, transport: peer))
        let snapshot = try #require(workspace.store.snapshot)
        let root = try #require(GraphModel(snapshot).byID[GraphModel.rootID])
        workspace.showAgent(root)
        let sheet = OrbitSheet(workspace: workspace, viewport: CGSize(width: 1200, height: 800),
                               hasDraft: false, restoreStatusItem: { "" })
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat)
        let view = HostedView(sheet, width: 1104, height: 736)
        defer { view.close() }
        view.window.displayIfNeeded()
        let editable = view.views(NSTextView.self).contains(where: \.isEditable)
        #expect(!editable)
        workspace.showHistory()
        try await view.wait(for: "no history without a workspace") {
            view.displayedText("Workspace unavailable") != nil
        }
        workspace.sheet = .setup
        try await view.wait(for: "offline settings navigation") { !view.views(NSScrollView.self).isEmpty }
        workspace.sheet = .modelSetup
        view.window.displayIfNeeded()
        #expect(workspace.settingsTarget == nil)
        #expect(workspace.sheet?.agent == nil)
        #expect(await peer.operations.isEmpty)
    }
}
