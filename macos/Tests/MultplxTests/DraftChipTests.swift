import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct DraftChipTests {
    private let earlier = ChatReference(id: "earlier", name: "Orchestrator", role: "orchestrator",
                                        sessionTitle: "Writer", state: "completed",
                                        updatedAtMs: 1_770_000_000_000, currentSession: false)

    @Test func uniformChipsKeepSeparateFullSizeActionsAboveEveryEditor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "Workspace")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let store = ChatAttachmentStore(home: home)
        let note = root.appending(path: "Project notes.txt")
        try Data("Fixture".utf8).write(to: note)
        let file = try store.importAttachment(.file(note))
        let image = try store.importAttachment(.image(ChatImageFixture.raster()))
        let digest = String(repeating: "a", count: 64)
        let skill = ChatAttachment(reference: "skill_\(digest)_\(digest)_oncall")
        let main = ChatFixture.agent(state: "idle", turn: nil)
        let worker = ChatFixture.agent("Worker")
        let host = NativeHostStore(home: home, transport: ChatPeer(ChatFixture.projection([main, worker])))
        await host.refresh()
        for (compact, agent) in [(true, main), (false, main), (false, worker)] {
            let id = agent.id == main.id ? "chat-composer" : "worker-composer"
            let previews = FilePreviewNavigation()
            let draft = MessageDraft()
            draft.text = "Keep the prompt"
            draft.chatReferences = [earlier]
            draft.attachments = [skill, file, image]
            let composer = MessageComposer(placeholder: "Message", editorID: id,
                                           retainedDraft: draft, recipient: agent, compact: compact) { _, _ in
                Issue.record("A draft attachment action must not submit")
            }
            let view = HostedView(composer.environment(host).environment(previews)
                .environment(\.accessibilityEnabled, true), width: 424, height: 152)
            defer { view.close() }
            func node(_ id: String) -> HostedWidgetElement? {
                view.widgetElements().first { $0.id == id }
            }
            try await view.wait(for: "mounted attachment actions") { node("chat-skill-remove") != nil }
            let tray = try #require(node("draft-attachments")?.frame)
            let editor = try #require(node(id + "-container")?.frame)
            // Each chip is 92pt wide with 3pt between adjacent bezels.
            // The 18pt bezel is centered in the 24pt row directly above the editor.
            #expect(tray.height == 24 && tray.width == 377)
            #expect(tray.minY == editor.maxY)
            let labels = view.widgetElements().filter { $0.role == .button &&
                ($0.label.hasPrefix("Remove ") || $0.label.hasPrefix("Preview ")) }
            let targets = labels.compactMap(\.frame).sorted { $0.minX < $1.minX }
            #expect(targets.count == 6)
            #expect(targets.allSatisfy { $0.width >= 24 && $0.height == 24 && $0.minY >= editor.maxY })
            let closeButtons = targets.filter { $0.width == 24 }
            #expect(closeButtons.map { $0.minX - tray.minX } == [68, 163, 258, 353])
            #expect(targets.filter { $0.width == 68 }.count == 2)
            #expect(node("chat-reference")?.frame?.width == 68)
            #expect(node("chat-skill")?.frame?.width == 68)
            for (left, right) in zip(targets, targets.dropFirst()) { #expect(left.maxX <= right.minX) }
            let reference = try #require(node("chat-reference"))
            #expect(reference.label.contains("Writer") && reference.label.contains("Earlier"))
            try await view.pressWidget("Preview Project notes.txt")
            #expect(previews.current?.request.attachment == file)
            previews.close()
            try await view.pressWidget("Preview Pasted Image.png")
            #expect(previews.current?.request.attachment == image)
            previews.close()
            for close in closeButtons.dropLast() {
                let gap = view.window.convertPoint(fromScreen: CGPoint(x: close.maxX + 1.5, y: close.midY))
                try view.click(view.host.convert(gap, from: nil))
            }
            #expect(!previews.isPresented && draft.attachments == [skill, file, image])
            #expect(draft.chatReferences == [earlier])
            // The glyph stays 7pt inside the trailing edge of every chip.
            let close = try #require(node("chat-reference-remove")?.frame)
            let point = view.window.convertPoint(fromScreen: CGPoint(x: close.minX + 17, y: close.midY))
            try view.click(view.host.convert(point, from: nil))
            try await view.wait(for: "removed reference") { draft.chatReferences.isEmpty }
            try await view.clickButton("Remove skill oncall")
            try await view.wait(for: "removed skill") { draft.attachments == [file, image] }
            #expect(draft.text == "Keep the prompt" && !draft.busy)
        }
    }

    @Test func shortAndLongNamesKeepTheSamePreviewAndRemovalColumns() throws {
        let files = ["a", "x.md", String(repeating: "Long ", count: 24) + "尾.txt"].map { name in
            ChatAttachment(id: UUID(), name: name, url: URL(fileURLWithPath: "/tmp/fixture"),
                           isImage: false, byteCount: 1)
        } + [ChatAttachment(reference: "saved-fixture")]
        let previews = FilePreviewNavigation()
        let view = HostedView(AttachmentRow(attachments: files, onRemove: { _ in })
            .environment(previews).environment(\.accessibilityEnabled, true), width: 424, height: 60)
        defer { view.close() }
        #expect(view.views(NSScrollView.self).isEmpty)
        let elements = view.widgetElements()
        let tray = try #require(elements.first { $0.id == "draft-attachments" }?.frame)
        for (index, file) in files.enumerated() {
            let action = file.url == nil ? "File 4 · Preview unavailable" : "Preview " + file.name
            let removal = file.url == nil ? "Remove File 4" : "Remove " + file.name
            let preview = try #require(elements.first { $0.label == action }?.frame)
            let remove = try #require(elements.first { $0.label == removal }?.frame)
            #expect(preview.minX == tray.minX + CGFloat(index * 95))
            #expect(preview.width == 68 && preview.height == 24)
            #expect(remove.minX == preview.maxX && remove.midY == preview.midY)
            #expect(remove.width == 24 && remove.height == 24)
        }
    }

    @Test func savedFilesHaveOrderedAccessibleLabelsWithoutExposingHandles() throws {
        let digest = String(repeating: "a", count: 64)
        let skill = ChatAttachment(reference: "skill_\(digest)_\(digest)_oncall")
        let first = ChatAttachment(reference: "/private/never-show-this.png")
        let second = ChatAttachment(reference: "att_opaque")
        let files = [skill, first, second]
        let view = HostedView(AttachmentRow(attachments: files)
            .environment(\.accessibilityEnabled, true), width: 560, height: 60)
        defer { view.close() }
        let elements = view.widgetElements()
        // AppKit can expose a SwiftUI Text's spoken label as its static text value.
        let skillText = try #require(elements.first { $0.id == "chat-skill" })
        #expect(skillText.role == .staticText)
        let spoken = skillText.label.isEmpty ? skillText.value : skillText.label
        #expect(spoken == "Skill oncall")
        let filesInOrder = elements.map(\.label).filter { $0.hasPrefix("File ") }
        #expect(filesInOrder == ["File 1 · Preview unavailable", "File 2 · Preview unavailable"])
        let exposed = elements.flatMap { [$0.id, $0.label, $0.value, $0.help] }
        #expect(!exposed.contains { $0.contains("never-show-this") || $0.contains("att_opaque") || $0.contains(digest) })
        #expect(AttachmentChipLabel([skill, second], at: 1).name == "File")
        #expect(AttachmentChipLabel(files, at: 1).name == "File 1")
        #expect(AttachmentChipLabel(files, at: 2).name == "File 2")
    }

    @Test func draftRevisionsFavorTheDistinctEndAndKeepTheFullPreviewName() {
        func staged(_ name: String) -> ChatAttachment {
            ChatAttachment(id: UUID(), name: name, url: URL(fileURLWithPath: "/tmp/fixture"),
                           isImage: false, byteCount: 1)
        }
        let first = staged("stock-1.md")
        let second = staged("stock-2-new.md")
        let revision = AttachmentChipLabel([first, second], at: 1)
        #expect(revision.preferSuffix)
        #expect(revision.name == "stock-2-new.md")
        #expect(revision.action == "Preview stock-2-new.md")
        #expect(!AttachmentChipLabel([second], at: 0).preferSuffix)
        #expect(!AttachmentChipLabel([staged("other-2-new.md"), second], at: 1).preferSuffix)
    }

    @Test func overflowReachesLastAttachmentWithoutTruncatingItsActions() async throws {
        let files = (1...8).map { index in
            ChatAttachment(id: UUID(), name: "Long reference document \(index).txt",
                           url: URL(fileURLWithPath: "/tmp/fixture-\(index)"), isImage: false, byteCount: 1)
        }
        let previews = FilePreviewNavigation()
        var removed: ChatAttachment?
        let view = HostedView(AttachmentRow(attachments: files, onRemove: { removed = $0 })
            .environment(previews).environment(\.accessibilityEnabled, true), width: 246, height: 60)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let document = try #require(scroll.documentView)
        try #require(document.bounds.size == CGSize(width: 757, height: 24))
        let last = try #require(files.last)
        scroll.scrollerStyle = .legacy
        #expect(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller)
        #expect(view.views(NSScroller.self).isEmpty)
        #expect(scroll.bounds.height == 24 && scroll.contentView.bounds.width == 246)
        let firstResponder = view.window.firstResponder
        final class Parent: NSResponder {
            var received = 0
            override func scrollWheel(with event: NSEvent) { received += 1 }
        }
        let original = scroll.nextResponder
        let parent = Parent()
        scroll.nextResponder = parent
        defer { scroll.nextResponder = original }
        func wheel(x: Int32 = 0, y: Int32 = 0, units: CGScrollEventUnit = .pixel,
                   momentum: Bool = false) throws {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: units,
                                   wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0) else {
                Issue.record("Failed to construct wheel event")
                return
            }
            if momentum { cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2) }
            document.scrollWheel(with: try #require(NSEvent(cgEvent: cg)))
        }
        var offset: CGFloat { scroll.contentView.bounds.minX }
        try wheel(y: 1, units: .line)
        #expect(offset == 0 && parent.received == 1)
        try wheel(y: -1, units: .line)
        let afterLine = offset
        #expect(afterLine > 0 && parent.received == 1)
        try wheel(x: -19, y: 1)
        #expect(offset == afterLine + 19)
        try wheel(x: 9, momentum: true)
        #expect(offset == afterLine + 10)
        try wheel(y: -33)
        #expect(offset == afterLine + 43)
        try wheel(x: -1000)
        #expect(offset == document.bounds.width - scroll.contentView.bounds.width)
        try wheel(y: -1, units: .line)
        #expect(parent.received == 2)
        #expect(view.window.firstResponder === firstResponder)
        #expect(removed == nil && !previews.isPresented)
        scroll.nextResponder = original
        func action(_ label: String) -> HostedWidgetElement? {
            view.widgetElements(scanVisibleContent: true).first {
                $0.label == label && $0.frame.map { scroll.accessibilityFrame().contains($0) } == true
            }
        }
        try await view.wait(for: "last removal in full") { action("Remove " + last.name) != nil }
        try #require(action("Preview " + last.name)).press()
        #expect(previews.current?.request.attachment == last)
        previews.close()
        try #require(action("Remove " + last.name)).press()
        #expect(removed == last && !previews.isPresented)

        // Native key traversal must reveal offscreen controls in both directions.
        try #require(view.window.makeFirstResponder(view.host))
        for forward in [true, false] {
            for _ in 0..<(2 * files.count) {
                if forward { view.window.selectNextKeyView(nil) }
                else { view.window.selectPreviousKeyView(nil) }
                if forward ? offset == 0 : offset == document.bounds.width - scroll.contentView.bounds.width {
                    break
                }
            }
            #expect(offset == (forward ? 0 : document.bounds.width - scroll.contentView.bounds.width))
        }
    }

    @Test(arguments: [1.0, 1.3])
    func mixedDraftRevealsWriterWhenTheFocusedSlotMoves(_ zoom: CGFloat) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let main = ChatFixture.agent(state: "idle", turn: nil)
        let host = NativeHostStore(home: home, transport: ChatPeer(ChatFixture.projection([main])))
        await host.refresh()
        let files = ["note.txt", "Horizon.png", "Final update.txt", "Plan.md", "Zebra.txt"].map { name in
            ChatAttachment(id: UUID(), name: name, url: home.appending(path: name),
                           isImage: name.hasSuffix(".png"), byteCount: 1)
        }
        let digest = String(repeating: "a", count: 64)
        let skill = ChatAttachment(reference: "skill_\(digest)_\(digest)_oncall")
        let draft = MessageDraft()
        draft.text = "Keep this draft"
        draft.chatReferences = [
            ChatReference(id: "current", name: "Current", role: "implementer", sessionTitle: "Current",
                          state: "idle", updatedAtMs: 0, currentSession: true),
            earlier
        ]
        draft.attachments = files + [skill]
        let previews = FilePreviewNavigation()
        let composer = MessageComposer(placeholder: "Message", editorID: "chat-composer",
                                       retainedDraft: draft, recipient: main, compact: true) { _, _ in
            Issue.record("No submission during keyboard traversal")
        }
        let width: CGFloat = zoom == 1 ? 424 : 310
        let content = composer.frame(width: width).environment(host).environment(previews)
            .environment(\.accessibilityEnabled, true).workspaceScale(zoom)
        let view = HostedView(content, width: 560, height: 240)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        let editor = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "chat-composer" })
        let scroll = try #require(view.views(NSScrollView.self).first { $0.documentView?.bounds.width == 757 })
        let document = try #require(scroll.documentView)
        var left: CGFloat { scroll.contentView.bounds.minX }
        var end: CGFloat { document.bounds.width - scroll.contentView.bounds.width }
        try #require(view.window.makeFirstResponder(editor))

        // Shift-Tab from the editor. Include any OS-dependent preview stops.
        func move(to slot: Int, forward: Bool) throws {
            for _ in 0..<20 {
                if forward { view.window.selectNextKeyView(nil) }
                else { view.window.selectPreviousKeyView(nil) }
                guard let responder = view.window.firstResponder as? NSView,
                      responder.isDescendant(of: document) else { continue }
                let frame = responder.convert(responder.bounds, to: document)
                if abs(frame.minX - CGFloat(95 * slot + 68)) < 1 { return }
            }
            Issue.record("Did not reach remove action \(slot)")
        }
        try move(to: 7, forward: false)
        try await view.wait(for: "trailing skill") { abs(left - end) < 1 }
        try move(to: 1, forward: false)
        // Reflow while Writer has focus. AppKit's key view can keep the old
        // frame even though the focused SwiftUI control now occupies slot 0.
        draft.chatReferences.removeFirst()
        try await view.wait(for: "Writer visible after reflow") {
            document.bounds.width == 662 && abs(left) < 1
        }
        try move(to: 6, forward: true)
        try await view.wait(for: "skill after rapid Tab") { abs(left - end) < 1 }
        try move(to: 0, forward: false)
        try await view.wait(for: "Writer after rapid Shift-Tab") { abs(left) < 1 }
        let responder = view.window.firstResponder
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                        wheel1: 0, wheel2: -110, wheel3: 0))
        document.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(abs(left - 110) < 1 && view.window.firstResponder === responder)
        #expect(draft.text == "Keep this draft" && draft.attachments == files + [skill])
        #expect(draft.chatReferences == [earlier] && !previews.isPresented)
    }
}
