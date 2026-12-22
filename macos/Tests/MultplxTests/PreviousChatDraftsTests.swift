import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct PreviousChatDraftsTests {
    @Test(arguments: [false, true])
    func revisedWorkerReviewsOnlyThePriorSubmission(saved: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let home = root.appending(path: "Workspace")
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let original = ChatFixture.agent("worker", state: "idle", revision: 2, turn: nil)
        let revised = ChatFixture.agent("worker", state: "idle", revision: 3, turn: nil)
        let files = ChatAttachmentStore(home: home)
        func attachment(_ name: String) throws -> ChatAttachment {
            let source = root.appending(path: name)
            try Data(name.utf8).write(to: source)
            return try files.importAttachment(.file(source))
        }

        // Simulate closing the app with both an unsent draft and a lost receipt.
        // The next revision has no follow-up proof authorizing either to move.
        let seed = ChatDraftShelf()
        seed.bind(home: home)
        let earlier = seed.drafts(for: original.target)
        let note = try attachment("notes.txt")
        let file = try attachment("report.txt")
        let item = ChatDelivery(id: UUID().uuidString, text: "Review this report", attachments: [file],
                                timestamp: .now, state: .uncertain)
        earlier.draft.text = "Keep this outline"
        earlier.draft.attachments = [note]
        try earlier.stage(item, from: nil, replacing: nil)
        ChatDrafts.flushPendingWrites()

        let peer = DeliveryPeer([ChatFixture.agent(), revised])
        let host = NativeHostStore(home: home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await chat.refresh()
        try #require(chat.canSend(revised))
        let current = chat.drafts.drafts(for: revised.target)
        try #require(!current.draft.hasContent && current.deliveries.isEmpty)
        let prior = try #require(chat.drafts.previousDrafts(for: revised.target))
        try #require(prior.deliveries == [item])
        try #require(prior.draft.attachments == [note])
        try #require(files.validated(note) && files.validated(file))
        current.draft.text = "New assignment only"

        let view = HostedView(ChatQueueComposer(controller: chat, agent: revised, canSend: chat.canSend(revised),
                                                onDraftStateChanged: { _ in })
            .environment(host).environment(\.accessibilityEnabled, true), width: 650, height: 380)
        defer { view.close() }
        let editor = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "worker-composer" })
        #expect(editor.string == "New assignment only")
        try await view.pressWidget("Review previous drafts")
        try await view.wait(for: "previous assignment sheet") { view.window.attachedSheet != nil }
        let sheet = try #require(view.window.attachedSheet)
        sheet.ignoresMouseEvents = true
        sheet.alphaValue = 0
        let review = PreviousDraftSheet(window: sheet)
        for text in [earlier.draft.text, note.name, item.text, file.name] {
            try await view.wait(for: "previous input “\(text)”") { review.shows(text) }
        }
        #expect(!review.shows(current.draft.text))
        #expect(review.button("Remove failed message") == nil)
        #expect(await peer.inspections.isEmpty)

        func press(_ label: String) async throws {
            if label != "Done" { review.revealActions() }
            try await view.wait(for: label) { review.button(label) != nil }
            let button = try #require(review.button(label))
            try #require(button.accessibilityPerformPress?() == true)
        }

        if saved {
            // A saved receipt alone can still mean the provider is working.
            await peer.inspect("saved", state: "active")
            try await press("Check delivery")
            try await view.wait(for: "retained active submission") { prior.deliveries.first?.state == .accepted }
            #expect(review.shows(item.text) && files.validated(file))
            #expect(review.button("Remove failed message") == nil)
            await peer.inspect("saved", state: "settled")
            try await press("Check delivery")
        } else {
            await peer.inspect("not_saved")
            try await press("Check delivery")
            try await view.wait(for: "only the inspected message failed") { prior.deliveries.first?.state == .failed }
            #expect(prior.deliveries.map(\.id) == [item.id])
            #expect(review.shows(item.text) && files.validated(file))
            try await press("Remove failed message")
        }
        try await view.wait(for: "resolved message removed from the sheet") {
            prior.deliveries.isEmpty && !review.shows(item.text) && !review.shows(file.name)
        }
        #expect(review.shows(earlier.draft.text) && review.shows(note.name))
        try await press("Done")
        try await view.wait(for: "returned to current composer") { view.window.attachedSheet == nil }
        #expect(editor.string == "New assignment only")
        #expect(current.draft.text == editor.string && current.draft.attachments.isEmpty)
        #expect(current.deliveries.isEmpty && chat.transcript(for: revised).isEmpty)
        #expect(await peer.inspections == Array(repeating: item.id, count: saved ? 2 : 1))
        #expect(await peer.sends.isEmpty)
        #expect(await peer.registrations.isEmpty)

        ChatDrafts.flushPendingWrites()
        let restored = ChatDraftShelf()
        restored.bind(home: home)
        let previous = restored.drafts(for: original.target)
        #expect(previous.draft.text == "Keep this outline" && previous.draft.attachments == [note])
        #expect(previous.deliveries.isEmpty && files.validated(note) && !files.validated(file))
        #expect(restored.drafts(for: revised.target).draft.text == "New assignment only")
    }
}

/// SwiftUI puts a presented sheet in a separate accessibility tree. Search
/// only this fixture's attached window, including its scrollable content.
@MainActor private struct PreviousDraftSheet {
    let window: NSWindow

    func shows(_ text: String) -> Bool { find(text, button: false) != nil }
    func button(_ title: String) -> AnyObject? { find(title, button: true) }

    private var scrolls: [NSScrollView] {
        func collect(_ view: NSView) -> [NSScrollView] {
            guard !view.isHidden else { return [] }
            if let scroll = view as? NSScrollView { return [scroll] }
            return view.subviews.flatMap(collect)
        }
        return window.contentView.map(collect) ?? []
    }

    func revealActions() {
        for scroll in scrolls {
            guard let document = scroll.documentView else { continue }
            document.scrollToVisible(CGRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1))
        }
    }

    private func find(_ text: String, button: Bool) -> AnyObject? {
        guard let root = window.contentView else { return nil }
        root.layoutSubtreeIfNeeded()
        var seen = Set<ObjectIdentifier>()
        func search(_ nodes: [Any]) -> AnyObject? {
            for case let node as AnyObject in nodes where seen.insert(ObjectIdentifier(node)).inserted {
                if let view = node as? NSView, view.isHiddenOrHasHiddenAncestor { continue }
                let label = node.accessibilityLabel?() ?? node.accessibilityTitle?()
                let title = node.accessibilityTitle?()
                let value = (node.accessibilityValue?() as Any?) as? String
                if button {
                    if node.accessibilityRole?() == NSAccessibility.Role.button, label == text || title == text,
                       node.isAccessibilityEnabled?() == true { return node }
                } else if label == text || title == text || value == text ||
                            (node as? NSTextField)?.stringValue == text { return node }
                if let match = search(node.accessibilityChildren?() ?? []) { return match }
                if let view = node as? NSView, let match = search(view.subviews) { return match }
            }
            return nil
        }
        if let match = search(root.accessibilityChildrenInNavigationOrder() ?? []) ?? search([root]) { return match }
        // SwiftUI omits some scroll document descendants from navigation
        // order. Inspect only the visible bounds in this synthetic window.
        for scroll in scrolls {
            guard let document = scroll.documentView else { continue }
            let bounds = document.visibleRect
            for y in stride(from: bounds.minY + 6, to: bounds.maxY, by: 12) {
                for x in stride(from: bounds.minX + 6, to: bounds.maxX, by: 12) {
                    let point = document.convert(CGPoint(x: x, y: y), to: nil)
                    let hit = root.accessibilityHitTest(window.convertPoint(toScreen: point)) as AnyObject
                    if let match = search([hit]) { return match }
                }
            }
        }
        return nil
    }
}
