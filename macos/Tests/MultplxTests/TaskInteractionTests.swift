import AppKit
import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct TaskInteractionTests {
    @Test func failedAnswerKeepsDraftAndBlocksDuplicateSubmission() async throws {
        let question = try #require(PortfolioSnapshot.preview.attention.first { $0.kind == .question })
        var calls = [String]()
        var release: CheckedContinuation<Void, Never>?
        let view = HostedView(ReplySheet(item: question) { item, text in
            #expect(item.id == question.id)
            calls.append(text)
            if calls.count == 1 {
                await withCheckedContinuation { release = $0 }
                throw WorkspaceFailure("Question closed")
            }
        })
        defer { release?.resume(); view.close() }
        try await view.wait(for: "answer field") { view.views(NSTextField.self).contains(where: \.isEditable) }
        let field = try #require(view.views(NSTextField.self).first { $0.isEditable })
        func send() throws {
            // The primary action sits at the trailing edge of the sheet footer.
            let bounds = view.host.bounds
            try view.click(CGPoint(x: bounds.maxX - 90, y: bounds.maxY - 40))
        }
        try send()
        await Task.yield()
        #expect(calls.isEmpty)
        field.stringValue = "Retain invoicing"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        await Task.yield()
        try send()
        try await view.wait(for: "sending disables edits") { release != nil && !field.isEnabled }
        try send()
        release?.resume()
        release = nil
        try await view.wait(for: "failed send re-enables draft") { field.isEnabled }
        #expect(calls == ["Retain invoicing"])
        #expect(field.stringValue == "Retain invoicing")
        try send()
        try await view.wait(for: "retry") { calls.count == 2 }
        #expect(calls == ["Retain invoicing", "Retain invoicing"])
    }

    @Test func closedOrReroutedQuestionsCannotReuseAnAnswer() async throws {
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let question = try #require(snapshot.attention.first { $0.kind == .question })
        let review = try #require(snapshot.attention.first { $0.kind == .pullRequest })
        let changed = PortfolioAttention(id: question.id, taskKey: review.taskKey, title: question.title,
                                         text: question.text, kind: .question, decision: question.decision, url: nil)
        for item in [changed, review] {
            #expect(throws: WorkspaceFailure.self) { try snapshot.answerMessage(for: item, text: "Approve") }
        }
        let answer = try snapshot.answerMessage(for: question, text: "  Check the limit first.  ")
        #expect(answer.contains("owning home /sample/Commerce, decision invoice-limit, brief 3, workflow revision checkout-flow-2"))
        #expect(answer.hasSuffix("My answer: Check the limit first."))
        await #expect(throws: WorkspaceFailure.self) { try await workspace.answer(question, "Approve") }
        await #expect(throws: WorkspaceFailure.self) { try await workspace.send("Approve", to: .orchestrator, attachments: []) }
    }

    @Test func taskDetailsTrackArchiveFilteringAndNewSearches() async throws {
        @Bindable var workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let view = HostedView(TaskBrowser(
            snapshot: snapshot, store: workspace.store, readOnly: true, selected: $workspace.selected,
            filter: $workspace.filter, history: $workspace.history, sidebarVisible: .constant(true),
            extendsTitlebar: false, answer: workspace.answer, send: workspace.send,
            showAgent: { _ in Issue.record("Unexpected navigation") }, showTask: workspace.showTask
        ))
        defer { view.close() }
        func visible(_ text: String) -> Bool {
            view.views(NSTextField.self).contains { !$0.isEditable && $0.stringValue == text }
        }
        try await view.wait(for: "open question") { visible("Add invoice payment to checkout") }
        workspace.showTask("/sample/Multplx#task:docs")
        try await view.wait(for: "requested archived task") { visible("Document local setup") }
        #expect(!visible("Add invoice payment to checkout"))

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
        let view = HostedView(ArtifactReader(artifact: file, store: PortfolioStore(preview: true)))
        defer { view.close() }
        func contains(_ text: String) -> Bool { view.views(NSTextField.self).contains { $0.stringValue == text } }
        try await view.wait(for: "rendered heading") { contains("Checkout task") }
        // The toggle becomes available in the same transaction as the heading.
        view.window.displayIfNeeded()
        await Task.yield()
        let toggle = CGPoint(x: view.host.bounds.maxX - 115, y: 38)
        try view.click(toggle)
        try await view.wait(for: "verbatim source") { contains(source) }
        #expect(!contains("Checkout task"))
        try view.click(toggle)
        try await view.wait(for: "restored preview") { contains("Checkout task") }
        #expect(!contains(source))
    }

    @Test func uncataloguedArtifactShowsAnErrorWithoutReadingTheSourceFile() async throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        try "Private data".write(to: local, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: local) }
        let file = PortfolioArtifact(title: "Unlisted", kind: "brief", sourcePath: local.path,
                                     route: "/artifact/data/uncatalogued.md")
        let view = HostedView(ArtifactReader(artifact: file, store: PortfolioStore(preview: true)))
        defer { view.close() }
        try await view.wait(for: "failed preview") {
            view.views(NSTextField.self).contains { $0.stringValue == PortfolioError.artifactUnavailable.localizedDescription }
        }
        #expect(!view.views(NSTextField.self).contains { $0.stringValue.contains("Private data") })
    }
}
