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

// Drive the real detail lifecycle offscreen, without presenting a panel over the user's apps.
private struct HostedPathReview: View {
    let button: WorkspacePathButton
    let showing: Bool
    @State private var presented: String?

    var body: some View {
        VStack {
            button.inspectionButton(presented: presented)
            if showing { button.inspectionDetails($presented) }
        }
        .environment(\.accessibilityEnabled, true)
    }
}

extension NativeSessionTests {
    @Test @MainActor func workspacePathInspectionAnnouncesOnlyTheRenderedFile() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let count = board.changeCount
        let path = "references/Cafe\u{301} #1.sql"
        let first = WorkspacePathButton(path: path, actionLabel: "Copy supporting file 1 path",
                                        pasteboard: board, showsReviewButton: true)
        let second = WorkspacePathButton(path: "scripts/run.sh", actionLabel: "Copy supporting file 2 path",
                                         pasteboard: board, showsReviewButton: true)
        func review(_ visible: Int?) -> some View {
            HStack {
                HostedPathReview(button: first, showing: visible == 1)
                HostedPathReview(button: second, showing: visible == 2)
            }
        }
        let view = HostedView(review(nil), width: 720, height: 400)
        defer { view.close() }
        func matches(_ active: Int?) -> Bool {
            let nodes = view.widgetElements()
            for index in 1...2 {
                let label = "Show supporting file \(index) path"
                let buttons = nodes.filter { $0.id == "show-path" && $0.label == label && $0.role == .button }
                let expected = active == index ? (index == 1 ? path : second.path) : ""
                guard buttons.count == 1, buttons[0].value.utf8.elementsEqual(expected.utf8) else { return false }
            }
            let details = nodes.filter { $0.role == .staticText }
            guard let active else { return details.isEmpty }
            let expected = active == 1 ? path : second.path
            return details.contains { $0.value.utf8.elementsEqual(expected.utf8) || $0.label.utf8.elementsEqual(expected.utf8) }
        }
        try await view.wait(for: "both paths hidden") { matches(nil) }
        for index in 1...2 {
            view.host.rootView = review(index)
            try await view.wait(for: "only the displayed file announced") { matches(index) }
            view.host.rootView = review(nil)
            try await view.wait(for: "both announcements cleared") { matches(nil) }
        }
        #expect(board.changeCount == count)
    }
}
