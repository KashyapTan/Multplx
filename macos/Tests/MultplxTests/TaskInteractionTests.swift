import AppKit
import SwiftUI
import Testing
@testable import Multplx

@MainActor
extension NativeSessionTests {
    @Test func taskSearchKeepsMontserratAtTheOriginalTextSize() async throws {
        let field = TaskSearchField(prompt: "Search tasks", text: .constant("Review"), id: "task-search")
        let view = HostedView(field, width: 240, height: 34)
        defer { view.close() }
        try await view.wait(for: "editable task search") {
            view.views(NSTextField.self).contains { $0.isEditable && $0.stringValue == "Review" }
        }
        let input = try #require(view.views(NSTextField.self).first { $0.isEditable })
        #expect(input.font?.familyName == "Montserrat")
        #expect(input.font?.pointSize == 13)
        #expect(input.fittingSize.height <= view.host.bounds.height)
    }

    @Test func closedOrReroutedQuestionsCannotReuseAnAnswer() async throws {
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let question = try #require(snapshot.attention.first { $0.kind == .question })
        let review = try #require(snapshot.attention.first { $0.kind == .pullRequest })
        let changed = PortfolioAttention(id: question.id, taskKey: review.taskKey, title: question.title,
                                         text: question.text, kind: .question, decision: question.decision, url: nil)
        for item in [changed, review] {
            await #expect(throws: WorkspaceFailure.self) { try await workspace.answer(item, "Approve") }
        }
        await #expect(throws: WorkspaceFailure.self) { try await workspace.answer(question, "Approve") }
        await #expect(throws: WorkspaceFailure.self) { try await workspace.send("Approve", to: .orchestrator, attachments: []) }
    }

    // Tasks sheet widths when the workspace is 860 and 1024 points wide.
    @Test(arguments: [CGFloat(791), CGFloat(942)])
    func archivedTaskOpensInViewOnCompactBoards(width: CGFloat) async throws {
        @Bindable var workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let key = "/sample/Multplx#task:docs"
        workspace.showTask(key)
        let view = HostedView(TaskBrowser(
            snapshot: snapshot, store: workspace.store, selected: $workspace.selected,
            filter: $workspace.filter, showAgent: { workspace.openTaskChat($0, in: snapshot) }
        ).environment(\.accessibilityEnabled, true), width: width, height: 527)
        defer { view.close() }

        func visibleFrame(_ id: String) -> CGRect? {
            guard let button = view.inboxButton(id), let frame = button.accessibilityFrame?() else { return nil }
            let local = view.host.convert(view.window.convertFromScreen(frame), from: nil)
            return !local.isEmpty && view.host.bounds.contains(local) ? local : nil
        }
        try await view.wait(for: "selected completion and chat action fully inside the board") {
            visibleFrame("task-row-" + key) != nil && visibleFrame("task-view-agent") != nil
        }
        let arrow = try #require(visibleFrame("task-view-agent"))
        try view.click(CGPoint(x: arrow.midX, y: arrow.midY))
        try await view.wait(for: "exact completed task's chat") {
            workspace.sheet?.agent?.node.id == key
        }
    }

    @Test func repeatedMenuNavigationRevealsTheSelectedTaskAfterScrollingAway() async throws {
        let workspace = Workspace(demo: true)
        let docs = "/sample/Multplx#task:docs"
        workspace.showTasks()
        workspace.filter = TaskFilter(project: "ops", search: "rollback")
        let sheet = OrbitSheet(workspace: workspace, viewport: CGSize(width: 860, height: 646),
                               hasDraft: false, restoreStatusItem: { "" })
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
        let view = HostedView(sheet, width: 791, height: 594)
        defer { view.close() }
        try await view.pressInboxButton("task-row-/sample/Multplx#task:deploy")
        try await view.wait(for: "filtered deployment selected") {
            workspace.selected == "/sample/Multplx#task:deploy"
        }

        func requestCompletion() async throws {
            let menu = HostedView(StatusPanel(workspace: workspace, notices: workspace.notices,
                                              openWorkspace: {}).environment(\.accessibilityEnabled, true),
                                  width: 410, height: 388)
            defer { menu.close() }
            try await menu.pressInboxButton("status-tab-completed")
            try await menu.pressInboxButton("status-task-" + docs)
            try await view.wait(for: "completed lane including its trailing margin") {
                guard workspace.selected == docs, workspace.filter == TaskFilter(),
                      let scroll = view.views(NSScrollView.self).first(where: { $0.hasHorizontalScroller }),
                      let document = scroll.documentView else { return false }
                return document.bounds.width > scroll.contentView.bounds.width &&
                    abs(document.bounds.maxX - scroll.contentView.bounds.maxX) < 1 &&
                    skillTestButton("task-view-agent", in: view.host) != nil
            }
        }
        try await requestCompletion()
        let scroll = try #require(view.views(NSScrollView.self).first { $0.hasHorizontalScroller })
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY))
        scroll.reflectScrolledClipView(clip)
        try await view.wait(for: "first lane visible without changing selection") {
            clip.bounds.minX < 1 && workspace.selected == docs && skillTestButton("task-view-agent", in: view.host) == nil
        }
        try await requestCompletion()
    }

    @Test func taskCardsTrackArchiveFilteringAndNewSearches() async throws {
        @Bindable var workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let view = HostedView(TaskBrowser(
            snapshot: snapshot, store: workspace.store, selected: $workspace.selected,
            filter: $workspace.filter, showAgent: { _ in Issue.record("Unexpected navigation") }
        ).environment(\.accessibilityEnabled, true), width: 1220, height: 600)
        defer { view.close() }
        func visible(_ text: String) -> Bool {
            guard let task = snapshot.tasks.first(where: { $0.title == text }) else { return false }
            guard let row = view.inboxButton("task-row-" + task.id) else { return false }
            return (row.accessibilityLabel?() ?? row.accessibilityTitle?()) == text
        }
        try await view.wait(for: "open question") { visible("Add invoice payment to checkout") }
        workspace.showTask("/sample/Multplx#task:docs")
        try await view.wait(for: "requested completion expands without hiding other lanes") {
            visible("Document local setup") && view.inboxButton("task-view-agent") != nil
        }
        #expect(visible("Add invoice payment to checkout"))
        #expect(workspace.selected == "/sample/Multplx#task:docs")

        // A superseded query must never restore a hidden project's task.
        workspace.filter = TaskFilter(project: "studio")
        workspace.filter = TaskFilter(project: "ops", search: "rollback")
        try await view.wait(for: "matching project") { visible("Review deployment rollback checks") }
        #expect(!visible("Document local setup"))
        workspace.filter = TaskFilter(search: "Accepted brief")
        try await view.wait(for: "artifact match") { visible("Add invoice payment to checkout") }
        #expect(!visible("Review deployment rollback checks"))
    }

    @Test func markdownSourcePreservesTheVerifiedArtifactBytes() async throws {
        let file = try #require(PortfolioSnapshot.preview.artifacts.first { $0.kind == "brief" })
        let source = try #require(PortfolioSnapshot.previewArtifactText[file.id])
        let view = HostedView(FilePreviewViewer(request: .init(artifact: file), store: PortfolioStore(preview: true), close: {})
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func contains(_ text: String) -> Bool { view.displayedText(text) != nil }
        try await view.wait(for: "rendered heading") { contains("Checkout task") }
        // The toggle becomes available in the same transaction as the heading.
        view.window.displayIfNeeded()
        await Task.yield()
        try await view.clickButton("View source")
        try await view.wait(for: "verbatim source") { contains(source) }
        #expect(!contains("Checkout task"))
        try await view.clickButton("Preview")
        try await view.wait(for: "restored preview") { contains("Checkout task") }
        #expect(!contains(source))
    }

    @Test func uncataloguedArtifactShowsAnErrorWithoutReadingTheSourceFile() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        try "Private data".write(to: local, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: local) }
        let file = PortfolioArtifact(title: "Unlisted", kind: "brief", sourcePath: local.path,
                                     route: "/artifact/data/uncatalogued.md")
        let view = HostedView(FilePreviewViewer(request: .init(artifact: file), store: PortfolioStore(preview: true), close: {})
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "failed preview") {
            view.displayedText(PortfolioError.artifactUnavailable.localizedDescription) != nil
        }
        #expect(view.displayedText { $0.contains("Private data") } == nil)
    }
}
