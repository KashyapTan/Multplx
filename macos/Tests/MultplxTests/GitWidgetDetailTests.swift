import SwiftUI
import Testing
@testable import Multplx

private struct DisplayChatLinks: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack {
            configuration.label
            configuration.content
        }
    }
}

@MainActor @Suite(.serialized)
struct GitWidgetDetailTests {
    @Test func openChangesShowsOnlyTextPatchesAndReturnsToTheFullList() async throws {
        let peer = ChangesPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let fixture = try await PanelFixture()
        defer { fixture.close() }
        let workspace = Workspace(demo: false, host: host, github: fixture.reader)
        var presented: WidgetContext.Inspector?
        let context = WidgetContext(workspace: workspace, snapshot: try AgentFixture.portfolio(),
                                    size: CGSize(width: 340, height: 360), collapsed: false, stale: false,
                                    present: { presented = $0 })
        let widget = HostedView(GitPullRequestsWidget(context: context)
            .textSelection(.enabled).environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { _ in .discarded }),
            width: context.size.width, height: context.size.height)
        defer { widget.close() }
        try await widget.pressWidget("Show Git")
        func exposesCommit() -> Bool { widget.widgetElements().contains { $0.label == "Copy full HEAD commit ID" } }
        try await widget.wait(for: "Commit details") { widget.widgetElements().contains { $0.label == "Commit IDs" } }
        #expect(!exposesCommit())
        try await widget.pressWidget("Commit IDs")
        try await widget.wait(for: "Copy commit ID") { exposesCommit() }
        try await widget.pressWidget("Commit IDs")
        try await widget.wait(for: "Collapse commit IDs") { !exposesCommit() }
        try await widget.pressWidget("Open Changes")
        try await widget.wait(for: "Changes inspector") { presented != nil }
        let inspector = try #require(presented)
        #expect(inspector.style == .sidebar)
        var closed = false
        let view = HostedView(inspector { closed = true }.textSelection(.enabled)
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.waitForFileList()
        #expect(view.displayedText("HEAD → working tree") != nil)
        #expect(view.displayedText("2 files changed") != nil)
        #expect(view.displayedText("Line totals exclude binary files.") != nil)
        #expect(view.displayedText("icon") != nil)
        #expect(view.displayedText("From old") != nil)
        #expect(view.widgetElements().contains { $0.label == "Copy file path" })
        #expect(view.widgetElements().contains { $0.label == "Copy previous file path" })
        for path in ["src/test", "lib/old", "assets/icon"] {
            #expect(view.displayedText { $0.contains(path) } == nil)
            #expect(!view.widgetElements().contains { ($0.label + $0.value).contains(path) })
        }
        #expect(view.widgetElements().allSatisfy { $0.label != "View changes to icon" })
        #expect(view.widgetElements().contains {
            $0.label == "View changes to test" && $0.value == "9911 additions, 4 deletions"
        })

        try await view.pressWidget("View changes to test")
        try await view.wait(for: "patch") { view.displayedText("+partial") != nil }
        #expect(view.displayedText("Partial preview. Inspect the checkout for the full patch.") != nil)
        #expect(view.displayedText("test") != nil)
        #expect(view.displayedText("Binary") == nil)
        #expect(view.displayedText("2 files changed") == nil)

        try await view.pressWidget("Show all changed files")
        try await view.waitForFileList()
        #expect(view.displayedText("+partial") == nil)
        #expect(view.displayedText("2 files changed") != nil)
        #expect(await peer.reads == 4)
        try await view.pressWidget("Close Changes")
        try await view.wait(for: "close callback") { closed }

        try await widget.pressWidget("Show pull requests")
        try await widget.wait(for: "session pull requests") {
            widget.displayedText("No pull requests in this session.") != nil
        }
        #expect(widget.displayedText("feature-branch") == nil)
        try await widget.pressWidget("Show Git")
        try await widget.wait(for: "original checkout") { widget.displayedText("feature-branch") != nil }
        try await widget.wait(for: "updated checkout") {
            widget.widgetElements().contains { $0.label == "Refresh local Git status" && $0.isEnabled }
        }
        #expect(await fixture.peer.requests.isEmpty)
        #expect(await peer.reads == 5)

        try await widget.selectAstraMenu("widget-git-checkout", option: "Shop / Details")
        try await widget.wait(for: "Managed checkout and its comparison") {
            let controls = widget.widgetElements()
            return controls.contains { $0.id == "widget-git-checkout" && $0.role == .button && $0.value == "Shop / Details" }
                && controls.contains { $0.label == "Open Changes" && $0.value.hasPrefix("Base → working tree,") }
        }
        #expect(await peer.reads == 6)
    }

    @Test func comparingCommitsClearsPatchAndAReplacedAssignmentHidesItsFiles() async throws {
        let peer = ChangesPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let scope = GitWidgetScope(target: AgentFixture.target("leaf"), projectID: "shop")
        let initial = try await scope.read(host, comparison: .status)
        let view = HostedView(GitChangesInspector(host: host, initial: initial, onClose: {})
            .textSelection(.enabled).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.waitForFileList()
        #expect(view.displayedText("Base " + String(repeating: "b", count: 40)) != nil)
        #expect(view.widgetElements().contains {
            $0.label == "Refresh changed files" && $0.value == "Base → working tree"
        })
        try await view.pressWidget("View changes to test")
        try await view.wait(for: "combined patch") { view.displayedText("+partial") != nil }
        let picker = try #require(view.widgetElements().first { $0.id == "widget-git-compare" })
        #expect(picker.role == .button && picker.isEnabled)
        #expect(picker.label == "Compare" && picker.value == "Base → working tree")
        try await view.selectAstraMenu("widget-git-compare", option: "Base → HEAD")
        try await view.waitForFileList()
        #expect(view.widgetElements().contains { $0.label == "Refresh changed files" && $0.value == "Base → HEAD" })
        #expect(view.displayedText("+partial") == nil)
        #expect(await peer.reads == 4)

        await peer.replaceDuringRead { await host.refresh() }
        try await view.pressWidget("View changes to test")
        try await view.wait(for: "assignment invalidation") {
            view.displayedText(matching: { $0.contains("Reopen Changes to continue") }) != nil
        }
        #expect(view.displayedText("feature-branch") == nil)
        #expect(view.displayedText("+partial") == nil)
        #expect(view.widgetElements().contains { $0.label == "Refresh changed files" && !$0.isEnabled })
        #expect(!scope.current(host))
    }

    @Test func sessionLinksOpenInternallyAndSurviveOfflineAndRevocation() async throws {
        let fixture = try await PanelFixture(demo: false)
        defer { fixture.close() }
        let peer = ChangesPeer(pulls: [.init(pull: fixture.pull, conversationID: "leaf")])
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let workspace = Workspace(demo: false, host: host, github: fixture.reader)
        var presented: WidgetContext.Inspector?
        let context = WidgetContext(workspace: workspace, snapshot: try AgentFixture.portfolio(),
                                    size: CGSize(width: 270, height: 174), collapsed: false, stale: false,
                                    present: { presented = $0 })
        func content(covered: Bool) -> some View {
            GitPullRequestsWidget(context: context).textSelection(.enabled)
                .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
                .disabled(covered)
        }
        let widget = HostedView(content(covered: true), width: context.size.width, height: context.size.height)
        defer { widget.close() }
        let label = "View " + fixture.pull.label
        try await widget.wait(for: "unverified reference from a grandchild") {
            widget.widgetElements().contains { $0.label == label && $0.value.contains("Details") }
        }
        #expect(widget.widgetElements().contains { $0.label == "Open" && $0.value == "0" })
        #expect(await fixture.peer.requests.isEmpty)
        #expect(await peer.reads == 0)

        try await fixture.restore(confirm: false)
        fixture.reader.confirm(discoverAccess: true)
        await fixture.reader.operation?.value
        try #require(fixture.reader.canRead(fixture.pull))
        try await widget.wait(for: "covered widget recognizes approved access") {
            widget.widgetElements().contains { $0.id == "widget-pr-refresh" && !$0.isEnabled }
        }
        #expect(await fixture.peer.requests.allSatisfy { $0.url?.path != "/repos/org/demo/pulls/8" })
        widget.host.rootView = content(covered: false)
        try await widget.wait(for: "automatically read draft") {
            widget.widgetElements().contains { $0.label == label && $0.value.contains("Draft") }
        }
        #expect(widget.widgetElements().contains { $0.label == "Open" && $0.value == "1" })
        #expect(await fixture.peer.requests.last?.url?.path == "/repos/org/demo/pulls/8")
        #expect(await fixture.peer.requests.allSatisfy { $0.url?.path != "/repos/org/demo/pulls" })

        try await widget.pressWidget(label)
        try await widget.wait(for: "native viewer") { presented != nil }
        let inspector = try #require(presented)
        #expect(inspector.style == .reader)
        var closed = false
        var opened: URL?
        let view = HostedView(inspector { closed = true }.textSelection(.enabled)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
            .environment(\.openURL, OpenURLAction { opened = $0; return .handled }),
            width: 318, height: 760)
        defer { view.close() }
        try await view.wait(for: "verified checks and reviews") {
            let labels = Set(view.widgetElements().flatMap { [$0.label, $0.value] })
            return labels.contains("CI · skipped") && labels.contains("reviewer · dismissed · older commit")
        }
        func hasViewerCloseButton() -> Bool {
            view.widgetElements().contains {
                $0.id == "pr-viewer-close" && $0.label == "Close viewer" && $0.help == "Close viewer"
            }
        }
        #expect(hasViewerCloseButton())
        #expect(view.displayedText("Report for account 17") != nil)
        #expect(opened == nil)
        try await view.pressWidget("Open " + fixture.pull.label + " on GitHub")
        try await view.wait(for: "normalized explicit link") { opened == fixture.pull.url }

        await fixture.peer.configure(status: 503)
        try await view.pressWidget("Refresh pull request")
        try await view.wait(for: "stale details") { view.displayedText("Stale · Draft") != nil }
        #expect(view.displayedText(matching: { $0.contains("Couldn’t reach GitHub") }) != nil)
        #expect(view.displayedText("Report for account 17") != nil)
        await fixture.peer.configure(status: 401)
        try await view.pressWidget("Refresh pull request")
        try await view.wait(for: "account revoked") {
            view.widgetElements().contains { $0.id == "pr-viewer-settings" }
        }
        #expect(view.displayedText("Report for account 17") == nil)
        #expect(!view.widgetElements().contains { $0.id == "pr-viewer-refresh" })

        workspace.displayedSessionID = "another"
        try await view.wait(for: "session invalidation") {
            view.displayedText(matching: { $0.contains("no longer available") }) != nil
        }
        #expect(!view.widgetElements().contains { $0.id == "pr-viewer-external" })
        #expect(!widget.widgetElements().contains { $0.label == label })
        #expect(hasViewerCloseButton())
        try await view.pressWidget("Close viewer")
        try await view.wait(for: "closed viewer") { closed }
    }

    @Test(arguments: [false, true])
    func indexedChatsRetainRepeatedLinksAndNeverRescanRejectedOnes(includeKnown: Bool) async throws {
        let main = ChatFixture.agent()
        var worker = ChatFixture.agent("worker")
        worker.messages = [.init(id: "1", role: "assistant", text: "org/demo#8", status: "completed"),
                           .init(id: "2", role: "system", text: "org/demo#7", status: "completed")]
        var snapshot = ChatFixture.projection([main, worker])
        snapshot.workspaceSessionID = main.id
        snapshot.workspaceSessions = [.init(id: main.id, title: "First", updatedAtMs: 1, activeCount: 0, pendingCount: 0)]
        let known = try #require(GitHubPull("https://github.com/org/demo/pull/8"))
        snapshot.sessionPullRequests = includeKnown ? [.init(pull: known, conversationID: main.id)] : []
        snapshot.sessionPullRequestCount = snapshot.sessionPullRequests.count
        snapshot.sessionPullRequestRevision = "index"
        let host = NativeHostStore(home: AgentFixture.home, transport: ChatPeer(snapshot))
        await host.refresh()
        let workspace = Workspace(demo: false, host: host)
        try #require(GitPullRequestScope(workspace) != nil)
        for agent in [main, worker] {
            let view = HostedView(VStack {
                Text("Chat")
                CompanionGitHubCards(workspace: workspace, agent: agent)
            }.disclosureGroupStyle(DisplayChatLinks()).textSelection(.enabled))
            defer { view.close() }
            try await view.wait(for: "chat mounted") { view.displayedText("Chat") != nil }
            #expect((view.displayedText("Pull requests (1)") != nil) == includeKnown)
            #expect((view.displayedText(known.label) != nil) == includeKnown)
            #expect(view.displayedText("github.com/org/demo#7") == nil)
        }
    }

    @Test func manualRepositoryDiscoveryCannotPopulateAnUnrelatedSession() async throws {
        let fixture = try await PanelFixture(demo: false)
        defer { fixture.close() }
        try await fixture.restore()
        let repo = try #require(GitHubRepository("github.com/org/demo"))
        fixture.reader.discover(repo)
        await fixture.reader.operation?.value
        try #require(fixture.reader.discovery?.items.first?.id == fixture.pull)
        let count = await fixture.peer.requests.count
        let context = WidgetContext(workspace: fixture.workspace, snapshot: try AgentFixture.portfolio(),
                                    size: CGSize(width: 290, height: 185), collapsed: false, stale: false)
        let view = HostedView(GitPullRequestsWidget(context: context).textSelection(.enabled)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active))
        defer { view.close() }
        try await view.wait(for: "empty session") { view.displayedText("No pull requests in this session.") != nil }
        #expect(view.displayedText("List preview") == nil)
        #expect(!view.widgetElements().contains { $0.label == "View " + fixture.pull.label })
        #expect(await fixture.peer.requests.count == count)
    }
}

private extension HostedView {
    func waitForFileList() async throws {
        try await wait(for: "enabled changed files") {
            displayedText("Binary") != nil && widgetElements().contains {
                $0.label == "View changes to test" && $0.isEnabled
            }
        }
    }
}
