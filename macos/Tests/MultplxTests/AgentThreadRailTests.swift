import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct AgentThreadRailTests {
    private func scope(_ snapshot: PortfolioSnapshot, thread: String = GraphModel.rootID) throws -> AgentWorkspaceScope {
        let model = GraphModel(snapshot)
        let node = try #require(model.byID[thread])
        return AgentWorkspaceScope(agent: try #require(node.hostAgent), node: node, model: model,
                                   snapshot: snapshot, changed: false, readOnly: false)
    }

    @Test func hiddenAndCompletedTasksStayInEveryThreadWithOnlyRecordedTimes() throws {
        var state = AgentFixture.snapshot()
        state.agents[2].graphHidden = true
        state.agents[2].messages = [.init(id: "m", role: "assistant", text: "Update",
                                          status: "completed", timestampMs: 60_000)]
        state.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Dates", role: "reviewer",
                                      provider: "codex", state: "completed", parentID: "main",
                                      completedAtMs: 120_000)
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let now = Date(timeIntervalSince1970: 180)
        for thread in [GraphModel.rootID] + snapshot.tasks.map(\.key) {
            let rows = AgentRailTask.rows(scope: try scope(snapshot, thread: thread), state: state)
            #expect(rows.map { $0.task.nativeTarget?.conversationID } == ["other", "leaf", "scope"])
            #expect(rows.map { $0.age(at: now) } == ["1m", "2m", nil])
            #expect(rows.first?.age(at: Date(timeIntervalSince1970: 100)) == nil)
            #expect(rows.first?.task.isHistory == true)
            #expect(rows.first?.status == .done)
        }
    }

    @Test(arguments: [false, true])
    func narrowGitRowsKeepPullNumbersVisibleWithoutTitles(loading: Bool) throws {
        var images = Set<Data>()
        // Only the number differs. Check both ends of multi-digit numbers too.
        for number in [1, 2, 3, 123456, 223456, 223457] {
            let pull = try #require(GitHubPull("https://github.com/example-owner/long-repository-name/pull/\(number)"))
            let row = GitPullRequestRow(id: pull, agent: nil, summary: nil, stale: false, issue: nil, loading: loading)
            let view = AgentRailPull(row: row, icon: loading ? "clock-3" : "circle-help", compact: loading)
                .frame(width: 248)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            let pixels = try #require(NSBitmapImageRep(cgImage: image).tiffRepresentation)
            #expect(images.insert(pixels).inserted, "Indistinguishable pull request #\(number)")
        }
    }

    @Test func disabledBoardStillHasLiveSessionPullsAndAnIndependentTaskJump() async throws {
        let fixture = try await PanelFixture(demo: false)
        defer { fixture.close() }
        let peer = ChangesPeer(pulls: [.init(pull: fixture.pull, conversationID: "leaf")])
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let key = WidgetPreferences.key(AgentFixture.snapshot().homeID)
        var layout = WidgetLayout()
        layout[.tasks].collapsed = true
        layout[.tasks].hidden = true
        layout[.gitPullRequests].enabled = false
        let saved = try #require(layout.data)
        fixture.defaults.set(saved, forKey: key)
        let workspace = Workspace(demo: false, host: host, github: fixture.reader, welcomeDefaults: fixture.defaults)
        await host.refresh()
        try await fixture.restore(confirm: false)
        fixture.reader.confirm(discoverAccess: true)
        await fixture.reader.operation?.value
        try #require(fixture.reader.canRead(fixture.pull))
        #expect(GitWidgetSurface.home.isVisible(in: workspace))
        #expect(!GitWidgetSurface.thread.isVisible(in: workspace))
        workspace.showPrimaryChat()
        let origin = try #require(workspace.sheet?.agent)
        #expect(GitWidgetSurface.thread.isVisible(in: workspace))
        #expect(!GitWidgetSurface.home.isVisible(in: workspace))

        let scope = try scope(try #require(workspace.store.snapshot))
        var selection: NativeTarget?
        var closed = false
        let rail = RailFixture(workspace: workspace, scope: scope, select: { selection = $0 }, close: { closed = true })
        // Mount the actual chat accessibility container and workspace scale around the rail.
        let view = HostedView(rail.agentWindow(scale: 1)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active),
            width: 1024, height: 740)
        defer { view.close() }
        let label = "View " + fixture.pull.label
        try await view.wait(for: "foreground PR resolves without opening Home") {
            view.widgetElements().contains { $0.label == label && $0.value.contains("Draft") }
        }
        #expect(await fixture.peer.requests.filter { $0.url?.path == "/repos/org/demo/pulls/8" }.count == 1)
        func control(_ id: String) -> HostedWidgetElement? { view.widgetElements().first { $0.id == id } }
        let subagents = try #require(control("chat-subagents"))
        #expect(subagents.value == "Collapsed")
        let childID = "chat-subagent-" + PortfolioTask.key(for: AgentFixture.target("scope"))
        #expect(control(childID) == nil)
        try subagents.press()
        try await view.wait(for: "direct subagent in right sidebar") { control(childID) != nil }
        #expect(control("chat-subagent-" + PortfolioTask.key(for: AgentFixture.target("leaf"))) == nil)
        #expect(control(childID)?.value.contains("Codex") == true)
        try #require(control(childID)).press()
        try await view.wait(for: "direct subagent destination") { selection == AgentFixture.target("scope") }
        try #require(control("chat-subagents")).press()
        try await view.wait(for: "subagents closed") { control(childID) == nil }
        try await view.pressWidget("Details")
        try await view.wait(for: "exact worker target") { selection == AgentFixture.target("leaf") }
        #expect(workspace.selected == nil && workspace.sheet?.agent === origin)
        try await view.selectAstraMenu("agent-rail-git-filter", option: "Merged · 0")
        let merged = GitHubPullSummary(pull: fixture.pull, state: .merged, title: "Merged change",
                                       author: "test", source: "feature", destination: "main", updated: "2026-01-03T00:01:02Z",
                                       sha: String(repeating: "b", count: 40), draft: false, additions: 5,
                                       deletions: 2, changedFiles: 1, commits: 1, observed: Date())
        fixture.reader.live.record(merged)
        try await view.wait(for: "live update enters the selected filter") {
            view.widgetElements().contains { $0.label == label && $0.value.contains("Merged change") }
        }
        try await view.pressWidget(label)
        try await view.wait(for: "reader covers the chat") {
            let elements = view.widgetElements()
            return elements.contains { $0.id == "pr-viewer-close" } && !elements.contains { $0.id == "agent-rail-close" }
        }
        try view.checkPullInspectorBounds()
        try await view.pressWidget("Close viewer")
        try await view.wait(for: "rail restored") { view.widgetElements().contains { $0.id == "agent-rail-close" } }
        #expect(workspace.sheet?.agent === origin)
        workspace.showGitHubPanel()
        #expect(!GitWidgetSurface.thread.isVisible(in: workspace))
        #expect(!GitWidgetSurface.home.isVisible(in: workspace))
        workspace.closeSettings()
        #expect(workspace.sheet?.agent === origin)
        try await view.pressWidget("Close Tasks and Git")
        try await view.wait(for: "panel close") { closed }
        #expect(fixture.defaults.data(forKey: key) == saved)
        #expect(await peer.reads == 0)
    }
}

private struct RailFixture: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let select: (NativeTarget) -> Void
    let close: () -> Void
    @State private var inspector: WidgetInspector?

    var body: some View {
        AgentThreadRail(workspace: workspace, scope: scope, inspector: $inspector, select: select, close: close)
            .frame(width: 268)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .agentThreadInspector($inspector, workspace: workspace)
    }
}
