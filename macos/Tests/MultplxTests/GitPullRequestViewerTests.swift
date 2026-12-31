import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct GitPullRequestViewerTests {
    private func row(_ number: Int, _ state: GitHubPullState?, draft: Bool = false) throws -> GitPullRequestRow {
        let pull = try #require(GitHubPull("https://github.com/tools/common/pull/\(number)"))
        let summary = state.map {
            GitHubPullSummary(pull: pull, state: $0, title: "Review workspace \(number)", author: "alex",
                              source: "desktop", destination: "main", updated: "2026-12-12T12:00:00Z",
                              sha: String(repeating: "a", count: 40), draft: draft, additions: 3, deletions: 2,
                              changedFiles: 2, commits: 1, observed: Date())
        }
        return GitPullRequestRow(id: pull, agent: "Nested worker", summary: summary, stale: false,
                                 issue: nil, loading: false)
    }

    @Test func mixedHeightTimelineKeepsItsExtentWhileScrolling() async throws {
        let item = try row(17, .open)
        let summary = try #require(item.summary)
        let account = GitHubAccount(registration: GitHubRegistration(cli: item.id.site), id: 1)
        let snapshot = summary.snapshot(account: account, checks: [], statuses: [], reviews: [], warnings: [])
        let longReview = String(repeating: "## Review\n\n- **Test** a case.\n\n", count: 10)
        let comments = (0..<43).map { index in
            GitHubPullComment(id: "comment-\(index)", author: "reviewer",
                              body: index % 9 == 0 ? longReview : "Comment \(index)",
                              created: summary.updated, path: nil, line: nil, reviewState: nil)
        }
        let details = GitHubPullDetails(summary: summary, snapshot: snapshot, body: "", files: [], comments: comments)
        let viewer = GitPullRequestViewer(row: item, details: details, canRead: true, settings: {},
                                          refresh: {}, openExternal: {}, close: {}, tab: .timeline)
        let view = HostedView(viewer.environment(\.accessibilityEnabled, true), width: 1220, height: 820)
        defer { view.close() }
        try await view.wait(for: "timeline") { view.views(NSScrollView.self).contains { ($0.documentView?.frame.height ?? 0) > 3000 } }
        let scroll = try #require(view.views(NSScrollView.self).first { ($0.documentView?.frame.height ?? 0) > 3000 })
        let document = try #require(scroll.documentView)
        let height = document.frame.height
        view.window.simulatesKeyWindow = true
        let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 405, y: 252),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
        for step in [4, 7, 2, 8, 5, 9, 1, 10] {
            let y = (height - scroll.contentView.bounds.height) * CGFloat(step) / 10
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            view.host.mouseMoved(with: event)
            try await Task.sleep(for: .milliseconds(40))
            view.host.layoutSubtreeIfNeeded()
            #expect(abs(document.frame.height - height) < 1)
        }
        try await view.pressWidget("Show more activity")
        try await view.wait(for: "remaining activity") { document.frame.height > height }
    }

    @Test func timelineCopiesTheFullCommitFromTheShortID() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sha = String(repeating: "0123456789", count: 4)
        let item = GitHubPullComment(id: "commit", author: "alex", body: "", created: "",
                                     path: nil, line: nil, reviewState: nil, event: "committed",
                                     detail: "Update tests", commitSHA: sha)
        let row = PullTimelineRow(item: item, date: "Today", first: true, last: true, pasteboard: board) { EmptyView() }
        let view = HostedView(row.environment(\.accessibilityEnabled, true), width: 530, height: 90)
        defer { view.close() }
        try await view.pressWidget("Copy commit 0123456")
        #expect(board.string(forType: .string) == sha)
    }

    @Test func unifiedPatchCountsBothSidesAndResetsBetweenHunks() {
        let lines = ["@@ -3,2 +8,2 @@", "-old", "+new", " context", "@@ -33 +48 @@", " next"]
        let positions = GitPatchPreview.positions(lines)
        #expect(positions.map(\.old) == [nil, 3, nil, 4, nil, 33])
        #expect(positions.map(\.new) == [nil, nil, 8, 9, nil, 48])
    }

    @Test func reviewRequestsPinTheAccountAndHead() throws {
        let item = try row(17, .open)
        let account = GitHubAccount(registration: GitHubRegistration(cli: item.id.site), id: 1)
        let key = GitHubSnapshot.Key(account: account, pull: item.id, sha: String(repeating: "a", count: 40))
        for (action, path, field) in [(PullAction.approve("LGTM"), "reviews", "commit_id"),
                                      (.merge("squash"), "merge", "sha"), (.update, "update-branch", "expected_head_sha")] {
            let write = try GitHubCLI.PullWrite(action, key: key)
            #expect(write.endpoint == "repos/tools/common/pulls/17/" + path)
            #expect(write.method == (path == "reviews" ? "POST" : "PUT"))
            let payload = try JSONDecoder().decode([String:String].self, from: write.body)
            #expect(payload[field] == key.sha)
            if path == "reviews" { #expect(payload["event"] == "APPROVE" && payload["body"] == "LGTM") }
        }
        #expect(throws: GitHubError.invalid) { try GitHubCLI.PullWrite(.merge("unsupported"), key: key) }
    }

    @Test func botCommentsRenderDisclosuresAndPreserveLiteralCode() {
        let sections = PullRequestMarkdown.sections("<!-- hidden -->\n<details>\n<summary>Results</summary>\n**Passed**\n</details>\n~~~html\n<!-- literal -->\n~~~")
        #expect(sections.map(\.title) == ["Results", nil])
        #expect(sections.first?.body == "**Passed**")
        #expect(sections.last?.body.contains("<!-- literal -->") == true)
    }

    @Test func persistentIdentityAndOfficialStateArtwork() throws {
        let widget = WidgetKind.gitPullRequests
        #expect(widget.title == "Git" && widget.briefTitle == "Git")
        #expect(widget.rawValue == "gitPullRequests")
        let icons = GitHubPullState.allCases.map(\.octicon)
        let draft = try #require(try row(1, .open, draft: true).summary)
        #expect(draft.state == .open && draft.statusLabel == "Draft")
        #expect(icons == ["octicons/git-pull-request-16", "octicons/git-merge-16", "octicons/git-pull-request-closed-16"])
        #expect(draft.statusIcon == "octicons/git-pull-request-draft-16")
        var artwork = Set<Data>()
        for icon in icons + [draft.statusIcon] {
            let image = try #require(AstraResources.image("Icons/\(icon).svg"))
            #expect(image.size == CGSize(width: 16, height: 16))
            let pixels = try #require(image.tiffRepresentation)
            #expect(artwork.insert(pixels).inserted)
        }
    }

    @Test(arguments: [CGFloat(148), 248, 396])
    func filtersExposeDistinctStatesAndKeepUnverifiedLinksReachable(width: CGFloat) async throws {
        let rows = try [row(1, .open), row(2, .merged), row(3, .closed), row(4, .open, draft: true), row(5, nil)]
        let size = CGSize(width: width, height: 268)
        var opened: GitHubPull?
        let list = GitPullRequestList(rows: rows, partial: false, size: size, canRefresh: true,
                                      showGit: {}, settings: {}, refresh: {}, open: { opened = $0 })
        let view = HostedView(list.environment(\.accessibilityEnabled, true), width: width, height: size.height)
        defer { view.close() }
        func visible() -> Set<String> {
            Set(view.widgetElements().filter { $0.id.hasPrefix("widget-pr-github.com/") }.map(\.label))
        }
        func labels(_ indices: [Int]) -> Set<String> { Set(indices.map { "View " + rows[$0 - 1].id.label }) }
        try await view.wait(for: "open, draft and pending only") { visible() == labels([1, 4, 5]) }
        for (name, count) in [("Open", "2"), ("Merged", "1"), ("Closed", "1")] {
            let control = try #require(view.widgetElements().first { $0.label == name })
            #expect(control.value == count)
            #expect(control.help.contains(name))
        }
        #expect(rows[0].matches("nested") && rows[0].matches("COMMON") && !rows[0].matches("missing"))
        try await view.pressWidget("Merged")
        try await view.wait(for: "merged only") { visible() == labels([2]) }
        try await view.pressWidget("View " + rows[1].id.label)
        try await view.wait(for: "opens selected PR") { opened == rows[1].id }
        try await view.pressWidget("Closed")
        try await view.wait(for: "closed only") { visible() == labels([3]) }
        try await view.pressWidget("Open")
        try await view.wait(for: "original view") { visible() == labels([1, 4, 5]) }
    }

    @Test func visibleRowsResolveAndLoseAccessWithoutReselectingOpen() async throws {
        let source = ReadingSource()
        let known = try [row(1, .open), row(2, .merged), row(3, .closed)]
        let loading = known.map {
            GitPullRequestRow(id: $0.id, agent: $0.agent, summary: nil, stale: false, issue: nil, loading: true)
        }
        source.rows = loading
        let view = HostedView(ReadingList(source: source).environment(\.accessibilityEnabled, true),
                              width: 198, height: 152)
        defer { view.close() }
        let id = "widget-pr-" + known[0].id.label
        func firstValue() -> String? {
            view.widgetElements(scanVisibleContent: true).first { $0.id == id }?.value
        }
        try await view.wait(for: "pending row") { firstValue() == "Checking status, Nested worker" }
        source.rows = known
        try await view.wait(for: "title and status update in the current filter") {
            firstValue() == "Open, Review workspace 1, Nested worker"
        }
        for label in ["Open", "Merged", "Closed"] {
            #expect(view.widgetElements().contains { $0.label == label && $0.value == "1" })
        }
        source.rows = try [row(1, nil), row(2, nil), row(3, nil)]
        try await view.wait(for: "revoked access removes the previous title") {
            firstValue() == "Status unavailable, Nested worker"
        }
    }

    @Test(arguments: [CGFloat(420), 1280])
    func readerUsesWindowSpaceWithRenderedDiscussionAndReadOnlyDiff(width: CGFloat) async throws {
        let row = try row(17, .open)
        let summary = try #require(row.summary)
        let account = GitHubAccount(registration: GitHubRegistration(cli: row.id.site), id: 1)
        let snapshot = GitHubSnapshot(key: .init(account: account, pull: row.id, sha: summary.sha),
                                      title: summary.title, state: "Open", source: summary.source, destination: "main",
                                      updated: summary.updated, checks: ["Build · success"], statuses: [],
                                      reviews: [.init(name: "Sam", state: "APPROVED", commit: summary.sha)],
                                      warnings: [], observed: Date())
        let file = GitHubPullFile(path: "Sources/A.swift", status: "modified", previous: nil,
                                  patch: "@@ -1 +1 @@\n-prev\n+new", additions: 1, deletions: 1, truncated: true)
        let image = GitHubPullFile(path: "logo.png", status: "renamed", previous: "old.png",
                                   patch: nil, additions: 0, deletions: 0, truncated: false)
        let comment = GitHubPullComment(id: "1", author: "sam", body: "Check this line.", created: summary.updated,
                                        path: file.path, line: 1, reviewState: nil)
        let text = "[Local file](file:///sample)"
        let details = GitHubPullDetails(summary: summary, snapshot: snapshot, body: text,
                                        files: [file, image], comments: [comment])
        let source = ReadingSource()
        source.details = details
        let content = WidgetContext.Inspector(style: .reader) { close in
            AnyView(GitPullRequestViewer(row: row, details: source.details, canRead: true, settings: {}, refresh: {},
                                         openExternal: { Issue.record("Unexpected external action") }, close: close))
        }
        let inspector = WidgetInspector(kind: .gitPullRequests, detail: content)
        let view = HostedView(WidgetInspectorOverlay(selection: .constant(inspector))
            .environment(\.accessibilityEnabled, true).textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { _ in .discarded }), width: width, height: 800)
        defer { view.close() }
        try await view.wait(for: "summary and rendered markdown") {
            view.displayedText("Local file") != nil && view.displayedText("Sam") != nil
        }
        try view.checkPullInspectorBounds()
        #expect(WidgetInspectorStyle.sidebar.width(in: CGSize(width: 1280, height: 800)) == 550.4)
        #expect(!view.widgetElements().contains { $0.role == .link })
        try await view.pressWidget("Timeline")
        try await view.wait(for: "inline review") { view.displayedText("Check this line.") != nil }
        try await view.pressWidget("View Sources/A.swift · line 1")
        try await view.wait(for: "inline review opens patch") { view.displayedText("+new") != nil }
        #expect(view.displayedText("Partial preview. Open on GitHub for the full patch.") != nil)
        #expect(view.widgetElements().contains { $0.id == "pr-viewer-patch" })
        if width < 760 { try await view.pressWidget("Show all files") }
        try await view.pressWidget("View changes to logo.png")
        try await view.wait(for: "missing patch") {
            view.displayedText("No patch available. Open on GitHub for the full change.") != nil
        }
        #expect(view.displayedText("+new") == nil)
        #expect(view.displayedText("From old.png") != nil)
        source.details = nil
        try await view.wait(for: "refresh pending") { view.displayedText("From old.png") == nil }
        source.details = details
        try await view.wait(for: "same-head refresh preserves the selected image") {
            view.displayedText("No patch available. Open on GitHub for the full change.") != nil
        }
        try await view.pressWidget("Summary")
        try await view.wait(for: "back to summary") { view.displayedText("Local file") != nil }
    }
}

@MainActor @Observable private final class ReadingSource {
    var details: GitHubPullDetails?
    var rows: [GitPullRequestRow] = []
}

private struct ReadingList: View {
    let source: ReadingSource

    var body: some View {
        GitPullRequestList(rows: source.rows, partial: false, size: CGSize(width: 198, height: 152),
                           canRefresh: true, showGit: {}, settings: {}, refresh: {}, open: { _ in })
    }
}

extension HostedView {
    /// Home and Chat must expose the inset reader, separate from its full-window backdrop.
    func checkPullInspectorBounds() throws {
        let elements = widgetElements()
        let panel = try #require(elements.first { $0.id == "widget-inspector-gitPullRequests" }?.frame)
        let content = window.convertToScreen(host.convert(host.bounds, to: nil))
        #expect(abs(panel.width - (content.width - 44)) < 2)
        #expect(abs(panel.height - (content.height - 44)) < 2)
        #expect(abs(panel.midX - content.midX) < 1)
        #expect(abs(panel.midY - content.midY) < 1)

        let external = try #require(elements.first { $0.id == "pr-viewer-external" && $0.role == .button })
        let close = try #require(elements.first { $0.id == "pr-viewer-close" && $0.role == .button })
        let left = try #require(external.frame)
        let right = try #require(close.frame)
        #expect(panel.contains(left) && panel.contains(right))
        #expect(left.maxX < right.minX)
        #expect(external.isEnabled && close.isEnabled)
    }
}
