import SwiftUI
import Testing
@testable import Multplx

/// Stand in for the edit popover without opening a panel outside the hidden test window.
private struct DraftProbe: View {
    @State private var draft = ""
    var body: some View {
        TextEditor(text: $draft)
            .frame(width: 180, height: 40)
            .preference(key: ChatRowInteraction.self, value: !draft.isEmpty)
    }
}

/// Reproduce selectable text taking the release in mouseDown, before a
/// local monitor would normally receive mouseUp. Leave the rest of the
/// gesture and the underlying message bounds to the real hosted window.
private struct TrackingText: NSViewRepresentable {
    final class TrackingView: NSView {
        var releases = [NSEvent]()
        var drags = [NSEvent]()
        var selecting = false
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            // The delayed first drag is already queued by AppKit and precedes the synthetic up.
            if selecting, let drag = window?.nextEvent(matching: .leftMouseDragged, until: .distantPast,
                                                       inMode: .eventTracking, dequeue: true) {
                drags.append(drag)
            }
            while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                               until: .distantPast, inMode: .eventTracking, dequeue: true) {
                if next.type == .leftMouseUp { releases.append(next); break }
                drags.append(next)
            }
        }
    }
    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) {}
}

@Suite(.serialized) struct ChatRowInteractionTests {
    enum Reader: CaseIterable, Sendable { case home, transcript, otherCompact }

    // SwiftUI exposes AppKit selectors on its accessibility children,
    // including those that do not formally conform to NSAccessibility.
    @MainActor private func buttons(_ id: String, in host: NSView) -> [AnyObject] {
        func collect(_ nodes: [Any]) -> [AnyObject] {
            nodes.flatMap { node -> [AnyObject] in
                let element = node as AnyObject
                if element.accessibilityRole?() == .button {
                    return element.accessibilityIdentifier?() == id ? [element] : []
                }
                return collect(element.accessibilityChildren?() ?? [])
            }
        }
        host.layoutSubtreeIfNeeded()
        return collect(host.accessibilityChildrenInNavigationOrder() ?? [])
    }

    @MainActor private final class Turn { var finished = false }
    @MainActor private final class ReaderTarget { var proxy: ScrollViewProxy? }

    @MainActor private func settle<V>(_ view: HostedView<V>) async throws {
        let turn = Turn()
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { turn.finished = true }
        }
        try await view.wait(for: "end of native mouse tracking") { turn.finished }
    }

    @Test(arguments: [false, true]) @MainActor
    func homeTrayOnlyCoversItsOwnGraphBounds(paused: Bool) async throws {
        try await PromptTrackingLoop().run { try await checkHomeTray(paused: paused) }
    }

    @MainActor private func checkHomeTray(paused: Bool) async throws {
        var main = ChatFixture.agent(state: "idle")
        main.messages = [
            NativeMessage(id: "prompt", role: "user", text: "Previous request", status: "completed"),
            NativeMessage(id: "answer", role: "assistant", text: "Received: Previous request", status: "completed")
        ]
        let projection = ChatFixture.projection([main])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: ChatPeer(projection))
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let snapshot = try PortfolioSnapshot(native: projection, home: host.home)
        let content = VStack(spacing: 0) {
            OrbitGraph(snapshot: snapshot, paused: paused, findAgent: .constant(false)) { _ in
                Issue.record("Unexpected graph selection")
            }
            OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(false))
                .padding(.bottom, 24).layoutPriority(1)
        }
        .environment(workspace).environment(host).environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: 850, height: 582)
        defer { view.close() }
        func areas() -> [ChatMessageHitArea.Area] { view.views(ChatMessageHitArea.Area.self) }
        func target(_ point: CGPoint) -> String? {
            let screen = view.window.convertPoint(toScreen: view.host.convert(point, to: nil))
            return (view.host.accessibilityHitTest(screen) as AnyObject).accessibilityIdentifier?()
        }
        try await view.wait(for: "home prompt") { areas().contains { $0.messageID == "prompt" } }
        let prompt = try #require(areas().first { $0.messageID == "prompt" })
        let rect = prompt.convert(prompt.bounds, to: view.host)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        try view.clickMessage(center)
        try await view.wait(for: "copy") { !buttons("chat-message-copy", in: view.host).isEmpty }
        let panel = try #require(areas().first { $0.action == nil })
        let tray = panel.convert(panel.bounds, to: view.host)
        #expect(tray.maxY < rect.minY)
        for id in ["chat-message-copy", "chat-message-open"] {
            let frame = try #require(buttons(id, in: view.host).first?.accessibilityFrame?())
            let point = view.host.convert(view.window.convertFromScreen(frame), from: nil)
            #expect(target(CGPoint(x: point.midX, y: point.midY)) == id)
        }
        for x in [tray.minX - 2, tray.maxX + 2] {
            #expect(target(CGPoint(x: x, y: tray.midY)) == "orbit-graph")
        }
        #expect(prompt.convert(prompt.bounds, to: view.host) == rect)
        try view.clickMessage(center)
        try await view.wait(for: "dismissed tray") { buttons("chat-message-copy", in: view.host).isEmpty }
        #expect(target(CGPoint(x: tray.midX, y: tray.midY)) == "orbit-graph")
    }

    @Test @MainActor func scrolledPromptAcceptsRoundedReleasesAndCopiesOnlyItsText() async throws {
        try await PromptTrackingLoop().run { try await checkScrolledPrompt() }
    }

    @MainActor private func checkScrolledPrompt() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let messages = (1...5).flatMap { i in
            [ChatMessage(id: "u\(i)", role: .user, text: "Read part \(i)"),
             ChatMessage(id: "a\(i)", role: .assistant, text: "Received: Read part \(i)")]
        }
        let reader = ReaderTarget()
        let content = ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ChatMessageRows(messages: messages, lazyHistorySpacing: 20, pasteboard: board) { _ in EmptyView() }
                }
                .padding(.horizontal, 24).padding(.vertical, 30)
                .id("transcript")
            }
            .defaultScrollAnchor(.bottom)
            .onAppear { reader.proxy = proxy }
        }
        .chatMessageSurface().environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: 782, height: 382)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        func first() -> CGRect? {
            let area = view.views(ChatMessageHitArea.Area.self).first {
                $0.messageID == "u1" && $0.enclosingScrollView === scroll && !$0.visibleRect.isEmpty
            }
            return area.map { $0.convert($0.bounds, to: view.host) }
        }
        func copy() -> AnyObject? { buttons("chat-message-copy", in: view.host).first }
        try await view.wait(for: "scrollable history") {
            scroll.contentView.bounds.minY > 0 && reader.proxy != nil
        }
        // Move the SwiftUI reader itself. Moving only the native clip can
        // leave the lazy stack anchored to the end on the next update.
        let proxy = try #require(reader.proxy)
        proxy.scrollTo("transcript", anchor: .top)
        try await view.wait(for: "first prompt at top") {
            guard let rect = first() else { return false }
            return scroll.contentView.bounds.minY == 0 && rect.minY > 0 && view.host.bounds.contains(rect)
        }
        try await settle(view)
        let initial = try #require(first())
        try #require(scroll.contentView.bounds.minY == 0)
        func click(_ delta: CGFloat) throws {
            let box = try #require(first())
            // Press.finish compares native window points. Apply the fractional
            // offset after conversion so host geometry cannot shift the release.
            let center = view.host.convert(CGPoint(x: box.midX, y: box.midY), to: nil)
            func event(_ type: NSEvent.EventType, _ dx: CGFloat) throws -> NSEvent {
                let point = CGPoint(x: center.x.rounded() - dx, y: center.y.rounded())
                return try #require(NSEvent.mouseEvent(with: type, location: point,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: view.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            try view.window.sendClick(down: event(.leftMouseDown, delta), drag: nil, up: event(.leftMouseUp, 0),
                                      pointerOnly: true, dispatch: NSApplication.shared.sendEvent)
        }
        try click(0.75)
        try await settle(view)
        #expect(copy() == nil)
        try click(0.5)
        try await view.wait(for: "first prompt copy button") { copy() != nil }
        #expect(first() == initial)
        let frame = try #require(copy()?.accessibilityFrame?())
        let button = view.host.convert(view.window.convertFromScreen(frame), from: nil)
        try view.clickMessage(CGPoint(x: button.midX, y: button.midY))
        try await view.wait(for: "first prompt only") { board.string(forType: .string) == "Read part 1" }
        try click(-0.5)
        try await view.wait(for: "closed first prompt") { copy() == nil }
        #expect(scroll.contentView.bounds.minY == 0)
        #expect(first() == initial)
    }

    @Test(arguments: [true, false], [true, false]) @MainActor
    func messageClicksToggleOnceInScrollingReaders(compact: Bool, tracking: Bool) async throws {
        try await PromptTrackingLoop().run { try await clickBothMessages(compact: compact, tracking: tracking) }
    }

    @MainActor private func clickBothMessages(compact: Bool, tracking: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let messages = [ChatMessage(id: "u", role: .user, text: "Previous request"),
                        ChatMessage(id: "a", role: .assistant, text: "Received: Previous request")]
        let rows = ScrollView {
            VStack(alignment: .leading, spacing: compact ? 3 : 20) {
                ForEach(ChatMessageGroup.rows(messages)) { group in
                    ChatMessageView(group: group, assistant: "Orchestrator", pasteboard: board,
                                    openConversation: compact ? {} : nil, homeStrip: compact) {
                        ChatMessageActions(message: group.first, unavailable: nil) { _ in
                            Issue.record("Unexpected replay")
                        }
                    }
                }
            }
            .overlay { if tracking { TrackingText() } }
            .frame(width: compact ? 370 : 880)
        }
        .frame(height: compact ? 45 : 400)
        .chatMessageSurface(compact: compact)
        .frame(width: 940, height: 530)
        .environment(\.accessibilityEnabled, true)
        let view = HostedView(rows, width: 940, height: 530)
        defer { view.close() }
        func areas() -> [ChatMessageHitArea.Area] { view.views(ChatMessageHitArea.Area.self) }
        func hasTray() -> Bool { areas().contains { $0.action == nil } }
        try await view.wait(for: "both message targets") { areas().count == 2 }
        for message in messages {
            let area = try #require(areas().first { $0.messageID == message.id })
            let frame = area.convert(area.bounds, to: view.host)
            // The compact reply extends past the text. Check both regions.
            let text = CGPoint(x: min(frame.minX + 45, frame.midX), y: frame.midY)
            let close = CGPoint(x: frame.midX, y: frame.midY)
            let native = view.views(TrackingText.TrackingView.self).first
            let previous = native?.releases.count ?? 0
            try view.clickMessage(text)
            if tracking { #expect(native?.releases.count == previous + 1) }
            try await view.wait(for: "selected message tray", until: hasTray)
            let copy = try #require(buttons("chat-message-copy", in: view.host).first?.accessibilityFrame?())
            let rect = view.host.convert(view.window.convertFromScreen(copy), from: nil)
            #expect(buttons("chat-message-edit", in: view.host).count == (message.role == .user ? 1 : 0))
            try view.clickMessage(CGPoint(x: rect.midX, y: rect.midY))
            try await view.wait(for: "exact message copied") { board.string(forType: .string) == message.text }
            try view.clickMessage(close)
            try await view.wait(for: "tray dismissed") { !hasTray() }
        }
    }

    @Test @MainActor func consumedReleaseCannotActivateAfterCancellationOrDrag() async throws {
        try await PromptTrackingLoop().run { try await cancelTrackingPress() }
    }

    @MainActor private func cancelTrackingPress() async throws {
        var activations = 0
        let view = HostedView(TrackingText().background(ChatMessageHitArea(messageID: "a") {
            activations += 1
        }), width: 180, height: 50)
        defer { view.close() }
        let area = try #require(view.views(ChatMessageHitArea.Area.self).first)
        let native = try #require(view.views(TrackingText.TrackingView.self).first)
        let point = CGPoint(x: 42, y: 22)
        native.selecting = true
        try view.clickMessage(point, draggingTo: CGPoint(x: 42.25, y: 22))
        try await settle(view)
        try view.clickMessage(point, draggingTo: CGPoint(x: 100, y: 22))
        try await settle(view)
        #expect(native.drags.map(\.locationInWindow.x) == [42.25, 100])
        #expect(native.releases.count == 2)
        native.selecting = false
        try view.clickMessage(point)
        area.available = false
        try await settle(view)
        area.available = true
        try view.clickMessage(point)
        area.messageID = "b"
        try await settle(view)
        try view.clickMessage(point)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: view.window)
        try await settle(view)
        #expect(activations == 0)
        try view.clickMessage(point)
        // A late ordinary delivery of the same release must not double-toggle.
        let up = try #require(native.releases.last)
        try #require(up.type == .leftMouseUp && up.window === view.window)
        NSApplication.shared.sendEvent(up)
        try await settle(view)
        #expect(activations == 1)
    }

    @Test(arguments: [true, false]) @MainActor
    func eachReplyHasOneNamedActionWithSpeakerContext(compact: Bool) async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let messages = [
            ChatMessage(id: "u", role: .user, text: "Check the import.\nKeep the summary brief."),
            ChatMessage(id: "a", role: .assistant, text: "Received: permission"),
            ChatMessage(id: "b", role: .assistant, text: "**Updated**\n\nThe index is ready."),
            ChatMessage(id: "c", role: .assistant, text: "Checks passed.", activity: .begin("steps", at: nil))
        ]
        let rows = VStack(spacing: 12) {
            ForEach(ChatMessageGroup.rows(messages)) { row in
                ChatMessageView(group: row, assistant: "Reviewer", pasteboard: pasteboard,
                                openConversation: compact ? {} : nil, homeStrip: compact) { EmptyView() }
            }
        }
        .chatMessageSurface(compact: compact)
        .frame(width: 370, height: 480)
        .environment(\.accessibilityEnabled, true)
        let view = HostedView(rows, width: 370, height: 480)
        defer { view.close() }

        func buttons(_ id: String) -> [AnyObject] { self.buttons(id, in: view.host) }

        let details = "chat-message-details"
        let expand = "chat-message-expand"
        let copy = "chat-message-copy"
        try await view.wait(for: "each message to expose its own action") { buttons(details).count == messages.count }
        let controls = buttons(details)
        #expect(controls.compactMap { $0.accessibilityLabel?() } == messages.map(\.text))
        #expect(controls.dropFirst().allSatisfy { $0.accessibilityHelp?()?.contains("Reviewer") == true })
        #expect(buttons("chat-message-assistant").isEmpty)
        #expect(buttons(expand).count == 1)
        #expect(buttons(copy).isEmpty)
        try #require(controls[2].accessibilityPerformPress?() == true)
        try await view.wait(for: "one copy action") { buttons(copy).count == 1 }
        try #require(buttons(copy).first?.accessibilityPerformPress?() == true)
        try await view.wait(for: "the selected reply") { pasteboard.string(forType: .string) == messages[2].text }
        let selected = try #require(buttons(details).first { $0.accessibilityLabel?() == messages[2].text })
        try #require(selected.accessibilityPerformPress?() == true)
        try await view.wait(for: "details closed") { buttons(copy).isEmpty }
        try #require(buttons(expand).first?.accessibilityPerformPress?() == true)
        try await view.wait(for: "independent prompt disclosure") {
            buttons(expand).first?.accessibilityLabel?() == "Collapse prompt"
        }
        #expect(buttons(copy).isEmpty)
    }

    @MainActor private final class RowBounds {
        var frames: [String: CGRect] = [:]
    }

    @Test(arguments: Reader.allCases, [CGFloat(276), 370]) @MainActor
    func onlyHomeBoxesConsecutiveRepliesAndKeepsThemStableWhileStreaming(reader: Reader, width: CGFloat) async throws {
        let rows = RowBounds()
        let compact = reader != .transcript
        let home = reader == .home
        let work = ChatTurnActivity.begin("tool", at: nil)
        let prompt = ChatMessage(id: "p", role: .user, text: "Check the import.\nStart with timing.")
        let first = ChatMessage(id: "a", role: .assistant, text: "First result.\n\nMore detail.", turnID: "p")
        var next = ChatMessage(id: "b", role: .assistant, text: "Second result.", turnID: "p")

        func transcript(_ reply: ChatMessage) -> some View {
            let messages = [prompt, work.row, first, reply]
            let visible = compact ? ChatTranscript.recent(messages) : messages
            return VStack(alignment: .leading, spacing: compact ? 3 : 20) {
                ForEach(ChatMessageGroup.rows(visible)) { group in
                    ChatMessageView(group: group, assistant: "Orchestrator",
                                    openConversation: compact ? {} : nil, homeStrip: home) { EmptyView() }
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("replies")) }) {
                            rows.frames[group.id] = $0
                        }
                }
            }
            .frame(width: width, height: 420, alignment: .topLeading)
            .chatMessageSurface(compact: compact)
            .coordinateSpace(name: "replies")
        }

        let view = HostedView(transcript(next), width: width, height: 420)
        defer { view.close() }
        func frame(_ area: NSView) -> CGRect { area.convert(area.bounds, to: view.host) }
        func messages() -> [ChatMessageHitArea.Area] {
            view.views(ChatMessageHitArea.Area.self).filter { $0.action != nil }
                .sorted { frame($0).minY < frame($1).minY }
        }
        // The work disclosure has no reply panel. Paragraphs share one.
        try await view.wait(for: "three messages") {
            messages().count == 3 && rows.frames[first.id] != nil && rows.frames[next.id] != nil
        }
        let before = rows.frames
        func checkHomeReplies(_ areas: [ChatMessageHitArea.Area]) throws {
            // The background spans the full row. Only the four-point trailing
            // inset shared with the native scrollbar lies outside the hit area.
            for (id, area) in zip([first.id, next.id], areas.dropFirst()) {
                let strip = try #require(rows.frames[id])
                let hit = frame(area)
                #expect(strip.width == width)
                #expect(strip.minX == 0 && strip.maxX == width)
                #expect(strip == before[id])
                #expect(hit.minX == strip.minX && hit.maxX == strip.maxX - 4)
                #expect(hit.minY == strip.minY && hit.maxY == strip.maxY)
                #expect(view.host.bounds.contains(hit) && area.action != nil)
            }
            #expect(frame(areas[2]).minY - frame(areas[1]).maxY == 3)
            #expect(frame(areas[1]).width == frame(areas[2]).width)
        }
        let original = messages()
        let boxes = original.map(frame)
        #expect(boxes[0].minX > boxes[1].minX)
        if home {
            #expect(boxes[0].width < boxes[1].width)
            try checkHomeReplies(original)
        } else {
            // Standalone readers retain their natural text width.
            #expect(boxes[1].width < width)
            #expect(boxes[2].width < width)
        }
        #expect(boxes[1].maxY < boxes[2].minY)
        if compact {
            #expect(boxes[1].height == 20)
            #expect(boxes[1].height == boxes[2].height)
        } else {
            #expect(boxes[1].height > boxes[2].height)
        }

        next.text += " More text arrived in the same message.\n\nThe import completed successfully."
        view.host.rootView = transcript(next)
        view.host.layoutSubtreeIfNeeded()
        let updated = messages()
        try #require(updated.count == 3)
        #expect(original[1] === updated[1])
        #expect(original[2] === updated[2])
        #expect(frame(updated[1]) == boxes[1])
        #expect(frame(updated[2]).origin == boxes[2].origin)
        if home {
            try checkHomeReplies(updated)
            #expect(frame(updated[2]).width == boxes[2].width)
        }
        if compact {
            #expect(frame(updated[2]).height == boxes[2].height)
        } else {
            #expect(frame(updated[2]).height > boxes[2].height)
        }
    }

    @Test @MainActor func chatRowsKeepExpandedWorkAndDraftWhenAnotherTurnArrives() async throws {
        try await PromptTrackingLoop().run { try await checkExpandedWorkAndDraft() }
    }

    @MainActor private func checkExpandedWorkAndDraft() async throws {
        var work = ChatTurnActivity.begin("build", at: nil)
        work.add(.init(id: "tool", kind: .command, title: "Command", detail: "swift test",
                       output: "All tests passed.", status: .completed))
        work.finish(.completed, at: nil)
        var messages = [ChatMessage(id: "answer", role: .assistant, text: "Done", activity: work)]
        messages += (1...5).map { ChatMessage(id: "m\($0)", role: .user, text: "Request \($0)") }

        func transcript(_ rows: [ChatMessage]) -> some View {
            VStack(alignment: .leading, spacing: 24) {
                ChatMessageRows(messages: rows, lazyHistorySpacing: 24) { message in
                    if message.id == "m1" { DraftProbe() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .chatMessageSurface()
        }
        let view = HostedView(transcript(messages), width: 760, height: 1050)
        defer { view.close() }
        func editor() -> NSTextView? { view.views(NSTextView.self).first { $0.isEditable } }
        // Open the first prompt's details to mount the edit probe.
        try await view.wait(for: "message areas") { view.views(ChatMessageHitArea.Area.self).count == 6 }
        let areas = view.views(ChatMessageHitArea.Area.self)
        let frames = areas.map { $0.convert($0.bounds, to: view.host) }.sorted { $0.minY < $1.minY }
        let prompt = try #require(frames.dropFirst().first)
        try view.clickMessage(CGPoint(x: prompt.midX, y: prompt.midY))
        try await view.wait(for: "draft editor") { editor() != nil }
        let draft = try #require(editor())
        func editorY() -> CGFloat {
            view.host.layoutSubtreeIfNeeded()
            return draft.convert(draft.bounds, to: view.host).minY
        }
        let collapsed = editorY()
        try view.click(CGPoint(x: 32, y: 15))
        try await view.wait(for: "expanded turn") { editorY() > collapsed + 20 }
        let expanded = editorY()
        try view.click(CGPoint(x: 85, y: 46))
        try await view.wait(for: "command details") { editorY() > expanded + 20 }
        let detailed = editorY()
        try #require(view.window.makeFirstResponder(draft))
        #expect(view.window.firstResponder === draft)
        draft.insertText("Keep my edit", replacementRange: NSRange(location: 0, length: 0))
        try await view.wait(for: "draft entered") { draft.string == "Keep my edit" }
        await Task.yield()

        // Both interactive rows cross the measured tail. Inactive rows must still
        // become lazy, even when the user leaves a disclosure open for many turns.
        messages += (6...100).map { ChatMessage(id: "m\($0)", role: .user, text: "Request \($0)") }
        view.host.rootView = transcript(Array(messages.prefix(8)))
        view.host.layoutSubtreeIfNeeded()
        try #require(editor() === draft)
        #expect(draft.string == "Keep my edit")
        #expect(abs(editorY() - detailed) < 1)
        let groups = ChatMessageGroup.rows(messages)
        let sections = ChatRowSections(groups: groups, retained: [groups[0].id, "m1"])
        #expect(sections.recent.count == 8)
        let visible = sections.recent.flatMap { [$0.id] + $0.history.map(\.id) }
        #expect(visible == groups.map(\.id))
    }
}
