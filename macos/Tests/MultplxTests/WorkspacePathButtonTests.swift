import SwiftUI
import Testing
@testable import Multplx

@Test func workspacePathLabelsKeepRelativeFileNamesAndOrdinaryTitlesSeparate() {
    #expect(WorkspaceLocation.label("./private/tool") == "tool")
    #expect(WorkspaceLocation.label("../other/tool/") == "tool")
    #expect(WorkspaceLocation.label("owner/repository") == "owner/repository")
    #expect(WorkspaceLocation.pathLabel("sources/CLI/#1.swift") == "#1.swift")
    #expect(WorkspaceLocation.pathLabel("/") == "Workspace")
    #expect(WorkspaceLocation.aliases(["visible", "./private", "../other"]) == "visible")
}

extension NativeSessionTests {
    @Test @MainActor func workspacePathButtonKeepsDetailsAndCopySeparate() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        try #require(board.setString("before", forType: .string))
        let original = "../Cafe\u{301}/日本語/  #4 /a%2Fb/ "
        let button = WorkspacePathButton(path: original, actionLabel: "Copy project path", pasteboard: board)
        #expect(button.help(hovered: false) == "Copy project path")
        #expect(button.help(hovered: true) == "Copy project path\n" + original)
        let view = HostedView(button.environment(\.accessibilityEnabled, true), width: 48, height: 48)
        defer { view.close() }
        func copyButton() -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "copy-path" }
        }
        try await view.wait(for: "copy action") { copyButton()?.label == "Copy project path" }
        #expect(!view.widgetElements().contains {
            $0.id == "show-path" || $0.id == "path-details" ||
                [$0.label, $0.help, $0.value].contains { $0.contains("日本語") }
        })
        #expect(board.string(forType: .string) == "before")
        try await view.pressWidget("Copy project path")
        try await view.wait(for: "copy confirmation") { copyButton()?.label == "Path copied" }
        let result = try #require(board.string(forType: .string))
        #expect(result.utf8.elementsEqual(original.utf8))

        // A recycled row must never copy its previous path or retain its confirmation.
        view.host.rootView = WorkspacePathButton(path: "", actionLabel: "Copy project path", pasteboard: board)
            .environment(\.accessibilityEnabled, true)
        try await view.wait(for: "disabled empty path") {
            copyButton()?.label == "Copy project path" && copyButton()?.isEnabled == false
        }
        try view.click(CGPoint(x: 24, y: 24))
        #expect(board.string(forType: .string) == original)
    }

    @Test @MainActor func workspacePathButtonOffersExplicitReviewWithoutWriting() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = "/private/" + String(repeating: "nested folder/", count: 60) + "[input].env"
        let button = WorkspacePathButton(path: original, actionLabel: "Copy " + original, pasteboard: board,
                                         showsReviewButton: true)
        let count = board.changeCount
        let view = HostedView(button.environment(\.accessibilityEnabled, true), width: 56, height: 32)
        defer { view.close() }
        try await view.wait(for: "explicit path review") {
            view.widgetElements().contains { $0.id == "show-path" && $0.isEnabled }
        }
        let review = try #require(view.widgetElements().first { $0.id == "show-path" })
        let copy = try #require(view.widgetElements().first { $0.id == "copy-path" })
        #expect(review.role == .button)
        #expect(review.label == "Show path")
        #expect(review.help == "Show path")
        #expect(copy.label == "Copy path")
        let reviewFrame = try #require(review.frame)
        let copyFrame = try #require(copy.frame)
        #expect(reviewFrame.width >= 24 && copyFrame.width >= 24)
        #expect(reviewFrame.union(copyFrame).width <= 56)
        #expect(reviewFrame.union(copyFrame).height <= 32)
        #expect(!view.widgetElements().contains { $0.id == "path-details" })

        // Inspect the actual popover content without opening a panel on the desktop.
        let details = HostedView(button.details.environment(\.accessibilityEnabled, true), width: 312, height: 380)
        defer { details.close() }
        try await details.wait(for: "scrollable full path") { !details.views(NSScrollView.self).isEmpty }
        try await details.wait(for: "reviewed path") {
            details.widgetElements().contains { $0.value == original || $0.label == original }
        }
        #expect(board.changeCount == count)
    }
}
