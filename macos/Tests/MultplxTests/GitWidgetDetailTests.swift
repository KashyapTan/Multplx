import SwiftUI
import Testing
@testable import Multplx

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
        try await widget.wait(for: "GitHub reader prompt") {
            widget.displayedText(matching: { $0.contains("Links work without signing in") }) != nil
        }
        #expect(widget.displayedText("feature-branch") == nil)
        try await widget.pressWidget("Show Git")
        try await widget.wait(for: "original checkout") { widget.displayedText("feature-branch") != nil }
        #expect(await fixture.peer.requests.isEmpty)
        #expect(await peer.reads == 4)

        try await widget.selectAstraMenu("widget-git-checkout", option: "Shop / Details")
        try await widget.wait(for: "Managed checkout and its comparison") {
            let controls = widget.widgetElements()
            return controls.contains { $0.id == "widget-git-checkout" && $0.role == .button && $0.value == "Shop / Details" }
                && controls.contains { $0.label == "Open Changes" && $0.value.hasPrefix("Base → working tree,") }
        }
        #expect(await peer.reads == 5)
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

    @Test func discoveryMergesMentionsAndKeepsOfflineDetailsOnlyUntilRevocation() async throws {
        let fixture = try await PanelFixture(demo: false, message: "Review org/demo#8")
        defer { fixture.close() }
        let agent = try #require(fixture.workspace.host.snapshot?.main)
        let view = HostedView(GitWidgetPulls(workspace: fixture.workspace, agent: agent, origin: "github.com/org/demo")
            .textSelection(.enabled).environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { _ in .discarded }))
        defer { view.close() }
        let link = "Open github.com/org/demo#8 on GitHub"
        try await view.wait(for: "signed-out mention") { view.widgetElements().contains { $0.label == link } }
        #expect(view.displayedText("Sign in to check pull requests. Links work without signing in.") != nil)
        #expect(await fixture.peer.requests.isEmpty)

        try await fixture.restore()
        try await view.pressWidget("Load open pull requests")
        try await view.wait(for: "open pull request") { view.displayedText("List preview") != nil }
        #expect(view.displayedText("Mentioned in conversation") != nil)
        #expect(view.widgetElements().filter { $0.label == link }.count == 1)
        #expect(view.widgetElements().contains { $0.label == "Refresh open pull requests" && $0.value == "org/demo" })
        #expect(await fixture.peer.requests.last?.url?.path == "/repos/org/demo/pulls")

        try await view.pressWidget("Refresh pull request details")
        try await view.wait(for: "expanded pull request") { view.displayedText("Report for account 17") != nil }
        #expect(view.displayedText("Draft · feature → main") != nil)
        #expect(view.displayedText("Observed head bbbbbbbbbb") != nil)
        #expect(view.displayedText("List preview") == nil)

        await fixture.peer.configure(status: 503)
        try await view.pressWidget("Refresh pull request details")
        try await view.wait(for: "stale details") {
            view.displayedText(matching: { $0.hasPrefix("Stale · Checked") }) != nil
        }
        #expect(view.displayedText(matching: { $0.contains("Couldn’t reach GitHub") }) != nil)
        #expect(view.displayedText("Report for account 17") != nil)

        await fixture.peer.configure(status: 401)
        try await view.pressWidget("Refresh pull request details")
        try await view.wait(for: "revoked account") {
            view.displayedText(matching: { $0.contains("Authorization expired") }) != nil
        }
        #expect(view.displayedText("Report for account 17") == nil)
        #expect(view.displayedText("List preview") == nil)
        #expect(view.widgetElements().contains { $0.label == link })
        #expect(!view.widgetElements().contains { $0.label == "Refresh pull request details" })
    }

    @Test func changedOrInvalidOriginCannotReuseAnotherRepositoryList() async throws {
        let fixture = try await PanelFixture(demo: false)
        defer { fixture.close() }
        try await fixture.restore()
        let repo = try #require(GitHubRepository("github.com/org/demo"))
        fixture.reader.discover(repo)
        await fixture.reader.operation?.value
        try #require(fixture.reader.discovery?.items.first?.id == fixture.pull)
        let count = await fixture.peer.requests.count
        let agent = try #require(fixture.workspace.host.snapshot?.main)
        for origin in ["github.com/org/other", "lab.ghe.com/org/demo", "github.com/org/.."] {
            let view = HostedView(GitWidgetPulls(workspace: fixture.workspace, agent: agent, origin: origin)
                .textSelection(.enabled).environment(\.accessibilityEnabled, true)
                .environment(\.openURL, OpenURLAction { _ in .discarded }))
            defer { view.close() }
            if origin == "github.com/org/other" {
                try await view.wait(for: "fresh discovery action") {
                    view.widgetElements().contains { $0.label == "Load open pull requests" && $0.value == "org/other" }
                }
            } else {
                try await view.wait(for: "checkout guidance") {
                    view.displayedText(matching: { $0.contains("Choose a checkout on this GitHub host") }) != nil
                }
                #expect(!view.widgetElements().contains { $0.label == "Load open pull requests" })
            }
            #expect(view.displayedText("List preview") == nil)
            #expect(!view.widgetElements().contains { $0.label == "Refresh pull request details" })
        }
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
