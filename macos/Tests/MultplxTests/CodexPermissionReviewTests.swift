import SwiftUI
import Testing
@testable import Multplx

struct CodexPermissionReviewTests {
    private func prompt(_ text: String, kind: String = "permission") -> NativeQuestion {
        NativeQuestion(id: "q", target: AgentFixture.target("main"), kind: kind, text: text, status: "pending")
    }

    @Test func exactHeadingPreservesSpacesDelimitersAndAction() throws {
        let directory = "/tmp/a (item earlier)?/Cafe\u{301} #2/日本語  "
        let action = "  printf '/raw/command (item 2)?'\nnext\n"
        let original = "Allow once in \(directory) (item abc:2)?\n\(action)"
        let review = try #require(CodexPermissionReview(prompt(original), provider: "codex"))
        #expect(review.directory.utf8.elementsEqual(directory.utf8))
        #expect(review.action.utf8.elementsEqual(action.utf8))
        #expect(review.original.utf8.elementsEqual(original.utf8))
        #expect(!review.preview.contains("/tmp/"))
        #expect(review.preview.hasSuffix(action))
        #expect(review.preview.utf8.elementsEqual(action.utf8))
        #expect(review.directoryLabel.utf8.elementsEqual("Working directory · 日本語  ".utf8))
        let row = NativeEvent(id: "a", origin: AgentFixture.target("main"), category: "permission", kind: "permission",
                              status: "pending", text: original, actor: "provider")
        #expect(CodexPermissionReview(row, provider: "codex")?.directory == directory)
        #expect(CodexPermissionReview(row, provider: "cursor") == nil)
        #expect(CodexPermissionReview(prompt(original, kind: "question"), provider: "codex") == nil)
        #expect(CodexPermissionReview(prompt(original), provider: "claude") == nil)
    }

    @Test(arguments: [String(repeating: "0adF", count: 16), "00112233-4455-6677-8899-AABBCCDDEEFF"])
    func opaqueWorkingDirectoryNeverReplacesTheOperation(_ leaf: String) throws {
        let directory = "/private/work areas/" + leaf
        let action = "  inspect \"delivery logs\"\n  next line"
        let original = "Allow once in \(directory) (item xi:7)?\n" + action
        let event = NativeEvent(id: "permission", origin: AgentFixture.target("main"), category: "permission",
                                kind: "permission", status: "pending", text: original, actor: "provider")
        let review = try #require(CodexPermissionReview(event, provider: "codex"))
        #expect(review.preview.utf8.elementsEqual(action.utf8))
        #expect(review.action.utf8.elementsEqual(action.utf8))
        #expect(review.directoryLabel == "Working directory")
        #expect(review.directory.utf8.elementsEqual(directory.utf8))
        #expect(review.original.utf8.elementsEqual(original.utf8))
        #expect(CodexPermissionReview(event, provider: "cursor") == nil)
    }

    @Test func otherFormatsDoNotSupplyClipboardValues() {
        for text in [
            "Allow once in ./folder (item 1)?\npwd",
            "Allow once in /wrong/../folder (item 1)?\npwd",
            "Allow once in //folder (item 1)?\npwd",
            "Allow once in /folder (item )?\npwd",
            "Allow once in /folder (item not valid)?\npwd",
            "Allow once in /folder\n (item 1)?\npwd",
            "Allow once in /folder (item 1)?\n",
            "Allow once in /folder (item 1)?\nrun\rnew",
            "Allow once in /folder (item 1)?\nrun\u{0}new",
            "Allow once in /folder (item 1)?\n" + String(repeating: "a", count: 4097),
            "Approval details\nAllow once in /folder (item 1)?\npwd"
        ] {
            #expect(CodexPermissionReview(prompt(text), provider: "codex") == nil)
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func approvalActionStaysVisibleWithVerbatimReviewAvailable(opaque: Bool) async throws {
        let action = "Update Sources/Test.swift\n  │ +example"
        let leaf = opaque ? String(repeating: "f0", count: 32) : "repo"
        let original = "Allow once in /private/example/\(leaf) (item 4)?\n" + action
        let view = HostedView(PermissionRequestText(text: original,
            review: CodexPermissionReview(prompt(original), provider: "codex"))
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "working directory review") {
            view.widgetElements().contains { $0.label == "Copy working directory path" }
        }
        #expect(view.widgetElements().contains { $0.id == "show-path" })
        // The explanation is ordinary SwiftUI static text. Only the
        // selectable command and original request have native text views.
        let reason = "Codex requires one-time confirmation for this operation."
        try await view.wait(for: "Codex one-time approval reason") {
            view.widgetElements().contains { $0.role == .staticText && ($0.label == reason || $0.value == reason) }
        }
        let label = opaque ? "Working directory" : "Working directory · repo"
        try await view.wait(for: "readable working directory label") {
            view.widgetElements().contains { $0.role == .staticText && ($0.label == label || $0.value == label) }
        }
        if opaque {
            #expect(!view.widgetElements().contains { $0.label.contains(leaf) || $0.value.contains(leaf) })
        }
        #expect(view.displayedText(action) != nil)
        #expect(view.displayedText { $0.contains("/private/example") } == nil)
        try await view.pressWidget("Original request")
        try await view.wait(for: "original permission request") { view.displayedText(original) != nil }
    }
}
