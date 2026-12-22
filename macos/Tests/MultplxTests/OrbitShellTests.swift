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
        // A mounted TaskDetail follows blocker reports for the selected
        // task. This is a scoped read, separate from the workspace handshake.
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

extension NativeSessionTests {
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

    @Test @MainActor func orbitShellRecenterAndCompanionVisibilityAreScopedToTheirWorkspace() async throws {
        try await withOrbitWorkspace { workspace, peer in
            let sample = Workspace(demo: true)
            sample.showTool(.terminal)
            sample.showTool(.browser)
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
            workspace.showTool(.browser)
            #expect(workspace.companionTools.selection == .browser && workspace.companionTools.visible)
            workspace.showTool(.github)
            #expect(workspace.companionTools.selection == .github && workspace.companionTools.visible)
            workspace.showTasks()
            #expect(!workspace.companionTools.visible)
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
            // One orchestrator and three delegated agents.
            let snapshot = try #require(workspace.store.snapshot)
            #expect(OrbitHeader.agentCount(snapshot) == "3 agents")
            for width: CGFloat in [850, 1440] {
                let header = OrbitHeader(workspace: workspace)
                    .environment(workspace).environment(workspace.host).environment(workspace.store)
                    .environmentObject(workspace.chat)
                let view = HostedView(header, width: width, height: 60)
                defer { view.close() }
                view.window.displayIfNeeded()
                let resets = workspace.resetSequence
                try view.click(CGPoint(x: width - 154, y: 30))
                try await view.wait(for: "Recenter") { workspace.resetSequence == resets + 1 }
                try view.click(CGPoint(x: width - 82, y: 30))
                try await view.wait(for: "Browser") { workspace.companionTools.visible }
                #expect(workspace.companionTools.selection == .browser)
                workspace.sheet = nil
                try view.click(CGPoint(x: width - 46, y: 30))
                try await view.wait(for: "Settings") { workspace.sheet?.id == WorkspaceSheet.setup.id }
                try view.click(CGPoint(x: width / 2, y: 30))
                try await view.wait(for: "All Inbox") { workspace.sheet?.id == WorkspaceSheet.activity.id }
                workspace.sheet = nil
            }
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
                .environmentObject(workspace.chat)
            let view = HostedView(sheet, width: 1104, height: 736)
            defer { view.close() }
            try await view.wait(for: "missing task without fallback") {
                view.displayedText("Task no longer available") != nil
            }
            workspace.showTasks()
            #expect(workspace.selected == nil)
            workspace.showTask(key)
            #expect(!workspace.missingTask)
            try await view.wait(for: "task sidebar and details") {
                view.views(NSScrollView.self).count >= 2 && view.displayedText("Details") != nil
            }
            for _ in 0..<100 where await peer.operations.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
            try view.click(CGPoint(x: view.host.bounds.maxX - 34, y: 24))
            try await view.wait(for: "close tasks") { workspace.sheet == nil }
            workspace.showHistory()
            try await view.wait(for: "history search") {
                view.views(NSTextField.self).contains { $0.placeholderString == "Search conversations" }
            }
            #expect(workspace.selected == key)
            #expect(await peer.operations == ["hello", "read_events"])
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
            .environmentObject(workspace.chat)
        let view = HostedView(sheet, width: 1104, height: 736)
        defer { view.close() }
        try await view.wait(for: "offline recovery controls") {
            view.displayedText("Workspace unavailable") != nil &&
            view.displayedText(NativeHostError.disconnected.message) != nil
        }
        await peer.setOffline(false)
        await workspace.reconcile()
        try await view.wait(for: "reconnected tasks") { view.displayedText("Details") != nil }
        #expect(workspace.sheet?.id == WorkspaceSheet.tasks.id)
        for _ in 0..<100 where await peer.operations.count < 5 { try await Task.sleep(for: .milliseconds(5)) }
        // Initial attempt, two automatic retries, then one verified manual recovery.
        #expect(await peer.operations == ["hello", "hello", "hello", "hello", "read_events"])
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
