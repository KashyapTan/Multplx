import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor struct ChatMediaTests {
    private func image(_ digit: String) -> ChatImage {
        ChatImage(id: "img_" + String(repeating: digit, count: 32), mime: "image/png",
                  size: 720, sha256: String(repeating: digit, count: 64), saved: false)
    }

    private func message(_ id: String, _ role: String = "assistant", _ text: String = "",
                         _ images: [String] = [], status: String = "completed") -> NativeMessage {
        var row = NativeMessage(id: id, role: role, text: text, status: status)
        row.images = images.map(image)
        return row
    }

    @Test func singleImageRestoresInHomeAndRetainsTheFinalReplyAnchor() throws {
        var agent = ChatFixture.agent()
        agent.messages = [
            message("request", "user", "Show me the result"),
            message("run:image:1", "assistant", "", ["a", "a"])
        ]
        let restored = try JSONDecoder().decode(NativeAgent.self, from: JSONEncoder().encode(agent))
        let rows = ChatTranscript.rows(for: restored)
        let answer = try #require(ChatTranscript.recent(rows).last)
        #expect(rows.count == 2)
        #expect(rows.hasUniqueAnchor("run:image:1", role: .assistant))
        #expect(answer.images.map(\.image) == [image("a")])
        #expect(answer.images.first?.target == agent.target)
        #expect(String(answer.homeAnswerPreview.characters) == "1 image")
        #expect(ChatMessageGroup(first: answer).copyText.isEmpty)
    }

    @Test func separateDeliveriesFormOneOrderedGalleryWithoutMovingProseOrTools() throws {
        var agent = ChatFixture.agent()
        let source = "First pass.\n\n```mermaid\nflowchart LR\nA --> B\n```"
        agent.messages = [
            message("prompt", "user", "Show all three."),
            message("run:one", "assistant", source, ["b", "a"]),
            message("run:tool:first", "system", "Integration tool", ["a", "d", "d"]),
            message("guidance", "user", "Include the third.", status: "steer_accepted"),
            message("run:two", "assistant", "", ["a", "c"]),
            message("run:three", "assistant", "", ["c"]),
            message("run:three", "assistant", "", ["f"])
        ]
        let rows = ChatTranscript.rows(for: agent)
        #expect(rows.map(\.id) == ["prompt", "run:one", "activity:run:tool:first", "guidance", "run:three"])
        #expect(ChatMessageGroup(first: rows[1]).copyText == source)
        let gallery = try #require(rows.last)
        #expect(gallery.images.map(\.image) == ["b", "a", "c"].map(image))
        #expect(rows.dropLast().allSatisfy { $0.images.isEmpty })
        #expect(String(gallery.homeAnswerPreview.characters) == "3 images")
        #expect(rows.hasUniqueAnchor("run:three", role: .assistant))
        let tool = try #require(rows[2].activity?.entries.first)
        #expect(tool.images.map(\.image) == ["a", "d"].map(image))
        #expect(tool.output?.contains("No output was saved") == false)
        #expect(!ChatTranscript.recent(rows).contains { $0.activity != nil })
    }

    @Test func explicitAssistantImagesStayInTheirExecutionAndConversation() throws {
        var agent = ChatFixture.agent()
        let source = "![local](report.png) [link](https://example.invalid) ![remote](https://example.invalid/secret.png)"
        agent.messages = [
            message("one:user", "user", "Compare", ["1"]),
            message("one:x", "assistant", "Left", ["2"]),
            message("one:private", "internal", "", ["3"]),
            message("two:x", "assistant", "Right", ["2", "4"]),
            message("two:y", "assistant", source),
            message("unknown-id", "assistant", "", ["5"]),
            message("another-id", "assistant", "", ["6"])
        ]
        let rows = ChatTranscript.rows(for: agent)
        #expect(rows.map { $0.images.map(\.image) } == [[], [image("2")], [image("2"), image("4")], [],
                                                        [image("5")], [image("6")]])
        #expect(rows[3].text == source)
        var other = ChatFixture.agent("other")
        other.messages = [message("one:x", "assistant", "", ["2"])]
        let item = try #require(ChatTranscript.rows(for: other).first?.images.first)
        #expect(item.target == other.target)
        #expect(item != rows[1].images.first)
    }

    @Test func longHistoryKeepsARowPerTurnAndOnlyMeasuresTheTail() {
        var agent = ChatFixture.agent()
        for index in 0..<1000 {
            agent.messages.append(message("\(index):first", "assistant", "", ["1", "2"]))
            agent.messages.append(message("\(index):last", "assistant", "", ["2", "3"]))
        }
        let rows = ChatTranscript.rows(for: agent)
        #expect(rows.count == 1000)
        #expect(rows.allSatisfy { $0.images.count == 3 })
        let sections = ChatRowSections(groups: ChatMessageGroup.rows(rows), retained: [])
        #expect(sections.history.count == 994)
        #expect(sections.recent.count == 6)
        #expect(ChatTranscript.recent(rows).map(\.id) == ["996:last", "997:last", "998:last", "999:last"])
    }

    @Test func previewsStayInsideTheClosedToolStepUntilRequested() async throws {
        var agent = ChatFixture.agent()
        agent.messages = [message("run:tool:1", "system", "Integration tool", ["a"])]
        let rows = ChatTranscript.rows(for: agent)
        #expect(ChatTranscript.recent(rows).isEmpty)
        let turn = try #require(rows.first?.activity)
        let view = HostedView(ChatWorkView(turn: turn).environment(\.accessibilityEnabled, true),
                              width: 380, height: 380)
        defer { view.close() }
        func element(_ id: String) -> HostedWidgetElement? { view.widgetElements().first { $0.id == id } }
        try await view.wait(for: "closed activity") { element("chat-work") != nil }
        #expect(element("chat-tool-image-1") == nil)
        try #require(element("chat-work")).press()
        try await view.wait(for: "closed step") { element("chat-work-tool") != nil }
        #expect(element("chat-tool-image-1") == nil)
        try #require(element("chat-work-tool")).press()
        try await view.wait(for: "tool preview") { element("chat-tool-image-1") != nil }
        #expect(element("chat-image-1") == nil)
        try #require(element("chat-work-tool")).press()
        try await view.wait(for: "removed preview") { element("chat-tool-image-1") == nil }
    }

    @Test(arguments: [false, true])
    func carouselMovesHorizontallyAndOpensTheSelectedReference(compact: Bool) async throws {
        let target = ChatFixture.agent().target
        let items = ["1", "2", "3"].map { ChatImageItem(target: target, image: image($0)) }
        let context = try #require(CGContext(data: nil, width: 60, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let preview = try #require(context.makeImage())
        var opened = [String]()
        let width: CGFloat = compact ? 208 : 400
        let height: CGFloat = compact ? 110 : 260
        let content = ChatMediaStrip(items: items, style: compact ? .compact : .answer, available: true,
                                     thumbnail: { _ in preview }, open: { opened.append($0) })
            .frame(width: width, height: height)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: width, height: height)
        defer { view.close() }
        func element(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "chat-image-" + id }
        }
        try await view.wait(for: "first preview") { element("1")?.value == "Loaded" }
        #expect(element("position")?.value == "1 / 3")
        #expect(element("previous")?.isEnabled == false)
        #expect(element("next")?.isEnabled == true)
        let scroll = try #require(view.views(NSScrollView.self).first)
        #expect((scroll.documentView?.bounds.width ?? 0) > scroll.contentView.bounds.width)
        let first = try #require(element("1")?.frame)
        try #require(element("next")).press()
        try await view.wait(for: "second preview") {
            guard let second = element("2"), let frame = second.frame else { return false }
            return second.value == "Loaded" && abs(frame.midX - view.window.frame.midX) < 2
        }
        #expect(element("position")?.value == "2 / 3")
        let second = try #require(element("2")?.frame)
        #expect(abs(first.midY - second.midY) < 1)
        #expect(scroll.contentView.bounds.minX > 0)
        try #require(element("2")).press()
        try await view.wait(for: "selected reference") { opened == [items[1].id] }
        try #require(element("next")).press()
        try await view.wait(for: "last preview") {
            element("next")?.isEnabled == false && element("3")?.value == "Loaded"
        }
        try #require(element("previous")).press()
        try await view.wait(for: "move back") {
            element("next")?.isEnabled == true && element("previous")?.isEnabled == true
        }
    }
}

extension ChatMediaTests {
    @Test func homeFitsThreeNeighborsAndScrollsWhenAFourthArrives() async throws {
        let target = ChatFixture.agent().target
        let all = ["1", "2", "3", "4"].map { ChatImageItem(target: target, image: image($0)) }
        func content(_ count: Int) -> some View {
            ChatMediaStrip(items: Array(all.prefix(count)), style: .compact, available: true,
                           thumbnail: { _ in nil }, open: { _ in })
                .frame(width: 398, height: 145)
                .environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(content(3), width: 398, height: 145)
        defer { view.close() }
        func element(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "chat-image-" + id }
        }
        try await view.wait(for: "three visible images") { element("3")?.value == "Preview unavailable" }
        #expect(element("next") == nil)
        #expect(element("position") == nil)
        let first = try #require(element("1")?.frame)
        let last = try #require(element("3")?.frame)
        #expect(abs(first.midY - last.midY) < 1 && last.minX > first.maxX)
        #expect(view.views(NSScrollView.self).isEmpty)
        view.host.rootView = content(4)
        try await view.wait(for: "scrollable set") { element("position")?.value == "1–3 / 4" }
        let scroll = try #require(view.views(NSScrollView.self).first)
        try #require(element("next")).press()
        try await view.wait(for: "last three") {
            element("position")?.value == "2–4 / 4" && element("next")?.isEnabled == false
                && scroll.contentView.bounds.minX > first.width
        }
        try #require(element("previous")).press()
        try await view.wait(for: "first three again") {
            element("position")?.value == "1–3 / 4" && scroll.contentView.bounds.minX < 1
        }
    }

    @Test func offlinePreviewsReloadAndNeverReusePixelsAcrossTargets() async throws {
        let first = ChatImageItem(target: ChatFixture.agent().target, image: image("a"))
        let other = ChatImageItem(target: ChatFixture.agent("other").target, image: image("a"))
        let pixels = try #require(CGContext(data: nil, width: 10, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        var reads = [ChatImageItem]()
        func content(_ item: ChatImageItem, live: Bool) -> some View {
            ChatMediaStrip(items: [item], style: .answer, available: live, thumbnail: { request in
                reads.append(request)
                return request == first ? pixels : nil
            }, open: { _ in })
            .frame(width: 320, height: 220)
            .environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(content(first, live: false), width: 320, height: 220)
        defer { view.close() }
        func preview() -> HostedWidgetElement? { view.widgetElements().first { $0.id == "chat-image-1" } }
        try await view.wait(for: "offline placeholder") { preview()?.value == "Offline" }
        #expect(reads.isEmpty && preview()?.isEnabled == false)
        view.host.rootView = content(first, live: true)
        try await view.wait(for: "reconnected image") { preview()?.value == "Loaded" }
        let frame = try #require(preview()?.frame)
        view.host.rootView = content(other, live: true)
        try await view.wait(for: "different workspace") { preview()?.value == "Preview unavailable" }
        #expect(reads == [first, other])
        #expect(preview()?.frame == frame)
        #expect(view.views(NSScrollView.self).isEmpty)
    }
}

extension ChatMediaTests {
    private func showsLastImage(_ scroll: NSScrollView?) -> Bool {
        guard let scroll, let document = scroll.documentView else { return false }
        let visible = scroll.contentView.bounds
        return visible.minX > 0 && abs(visible.maxX - document.frame.maxX) < 1
    }

    @Test func horizontalWheelAndResizeKeepSeparateGallerySelections() async throws {
        let target = ChatFixture.agent().target
        // The same capture can occur in activity and the final answer.
        let items = ["1", "2", "3"].map { ChatImageItem(target: target, image: image($0)) }
        func content(_ wide: Bool) -> some View {
            VStack {
                ChatMediaStrip(items: items, style: .answer, available: true,
                               thumbnail: { _ in nil }, open: { _ in })
                    .frame(width: wide ? 850 : 538)
                ChatMediaStrip(items: items, style: .tool, available: true,
                               thumbnail: { _ in nil }, open: { _ in })
                    .frame(width: wide ? 780 : 360)
            }
            .frame(width: 900, height: 480)
            .environment(\.accessibilityEnabled, true)
            // Keep the tool strip's Next animation out of the resize and wheel gesture.
            .transaction {
                $0.disablesAnimations = true
                $0.animation = nil
            }
        }
        let view = HostedView(content(false), width: 900, height: 480)
        defer { view.close() }
        func element(_ id: String) -> HostedWidgetElement? { view.widgetElements().first { $0.id == id } }
        func scroll(_ width: CGFloat) -> NSScrollView? {
            view.views(NSScrollView.self).first { abs($0.contentView.bounds.width - width) < 1 }
        }
        func wheel(_ delta: Int32) throws {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                             wheel1: 0, wheel2: delta, wheel3: 0))
            let answer = try #require(scroll(538))
            answer.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
        }
        func middleToolImage() -> Bool {
            guard let tool = scroll(360), let document = tool.documentView else { return false }
            return element("chat-tool-image-position")?.value == "2 / 3"
                && abs(tool.contentView.bounds.midX - document.frame.midX) < 1
        }
        try await view.wait(for: "independent galleries") {
            element("chat-image-position")?.value == "1 / 3" && element("chat-tool-image-position")?.value == "1 / 3"
        }
        try wheel(-1200)
        try await view.wait(for: "answer scrolled to last image") {
            element("chat-image-position")?.value == "3 / 3" && showsLastImage(scroll(538))
        }
        #expect(element("chat-tool-image-position")?.value == "1 / 3")
        try #require(element("chat-tool-image-next")).press()
        try await view.wait(for: "middle tool image", until: middleToolImage)
        view.host.rootView = content(true)
        try await view.wait(for: "two answer images and a fitted tool strip") {
            element("chat-image-position")?.value == "2–3 / 3" && showsLastImage(scroll(850))
                && element("chat-tool-image-position") == nil
        }
        view.host.rootView = content(false)
        try await view.wait(for: "last answer and centered tool image") {
            element("chat-image-position")?.value == "3 / 3" && showsLastImage(scroll(538)) && middleToolImage()
        }
        try wheel(1200)
        try await view.wait(for: "return to first image by wheel") {
            element("chat-image-position")?.value == "1 / 3" && abs(scroll(538)?.contentView.bounds.minX ?? 1) < 1
        }
        #expect(middleToolImage())
    }

    @Test func selectedImageRemainsVisibleAfterSideChatDrawerCloses() async throws {
        let target = ChatFixture.agent().target
        let items = ["1", "2"].map { ChatImageItem(target: target, image: image($0)) }
        func preview(_ width: Int, _ height: Int) throws -> CGImage {
            try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        }
        let landscape = try preview(160, 100)
        let portrait = try preview(75, 100)
        var opened: String?
        func content(_ side: Bool) -> some View {
            let layout = AgentThreadLayout(width: 850, showThreads: true, showRail: true,
                                           sideChat: side, preferredWidth: 395)
            return AgentThreadSplit(layout: layout, dismiss: {}, preferredWidth: .constant(395)) {
                HStack(spacing: 0) {
                    if layout.threads { Color.clear.frame(width: layout.threadsWidth + 1) }
                    ChatMediaStrip(items: items, style: .answer, available: true,
                                   thumbnail: { $0 == items[0] ? landscape : portrait }, open: { opened = $0 })
                        .chatConversationColumn()
                        .agentPanelCovered(layout.coversConversation, identifier: "agent-conversation")
                }
            } panel: { Color.clear }
                .frame(width: 850, height: 540)
                .scaleEffect(1.3)
                .frame(width: 1105, height: 730)
                .environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(content(false), width: 1105, height: 730)
        defer { view.close() }
        func element(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "chat-image-" + id }
        }
        func scroll() -> NSScrollView? { view.views(NSScrollView.self).first }
        // AppKit can move the clip after SwiftUI reports the new width.
        // Require the visible rect to settle across layout passes.
        func settled(_ stage: String, when ready: (CGRect) -> Bool) async throws {
            var previous: CGRect?
            try await view.wait(for: stage) {
                guard let bounds = scroll()?.contentView.bounds else { return false }
                defer { previous = bounds }
                return previous == bounds && ready(bounds)
            }
        }
        try await settled("initial preview") { _ in element("1")?.value == "Loaded" }
        try #require(element("next")).press()
        try await settled("last image aligned") { _ in showsLastImage(scroll()) && element("2")?.value == "Loaded" }
        let before = try #require(element("2")?.frame)
        let width = try #require(scroll()?.contentView.bounds.width)
        view.host.rootView = content(true)
        try await settled("Threads replaced by Side Chat") { bounds in
            bounds.width > width && element("position") == nil
        }
        view.host.rootView = content(false)
        try await settled("original width and controls") { bounds in
            abs(bounds.width - width) < 1 && element("position") != nil
        }
        #expect(element("position")?.value == "2 / 2")
        #expect(element("next")?.isEnabled == false)
        #expect(showsLastImage(scroll()))
        let restored = try #require(element("2"))
        #expect(restored.value == "Loaded")
        let after = try #require(restored.frame)
        #expect(abs(after.midX - before.midX) < 1)
        try restored.press()
        try await view.wait(for: "opening the portrait") { opened == items[1].id }
    }
}

// Route synthetic keystrokes solely to this invisible window without
// activating the test process or taking focus from any desktop app.
private final class ChatMediaKeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

extension ChatMediaTests {
    @Test(arguments: [false, true])
    func keyboardCanOpenImagesOutsideTheInitialViewport(compact: Bool) async throws {
        _ = NSApplication.shared
        let target = ChatFixture.agent().target
        let items = (1...9).map { ChatImageItem(target: target, image: image(String($0))) }
        var opened = [String]()
        let content = ChatMediaStrip(items: items, style: compact ? .compact : .answer, available: true,
                                     thumbnail: { _ in nil }, open: { opened.append($0) })
            .frame(width: 398, height: 250)
        let window = ChatMediaKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 398, height: 250),
                                        styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: content)
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(80))
        try #require(window.makeFirstResponder(host))
        window.selectNextKeyView(nil)
        let right = String(try #require(UnicodeScalar(NSRightArrowFunctionKey)))
        let left = String(try #require(UnicodeScalar(NSLeftArrowFunctionKey)))
        let end = String(try #require(UnicodeScalar(NSEndFunctionKey)))
        let home = String(try #require(UnicodeScalar(NSHomeFunctionKey)))
        let strokes: [(String, UInt16)] = [(right, 124), ("\r", 36), (left, 123), (" ", 49),
                                           (end, 119), ("\r", 36), (home, 115), ("\r", 36)]
        for (key, code) in strokes {
            try await Task.sleep(for: .milliseconds(80))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: code > 100 ? [.function, .numericPad] : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        #expect(opened == [1, 0, 8, 0].map { items[$0].id })
    }
}

extension ChatMediaTests {
    @Test func imageFailureIsOnePublicNoticeWithoutAnExtraToolCall() throws {
        for (marker, hint) in [("image-format", "encoding"), ("image-dimensions", "16,384")] {
            var agent = ChatFixture.agent()
            let failure = message("run:\(marker)", "system", "/private/hidden.png", status: "failed")
            agent.messages = [
                message("run:tool:1", "system", "Workspace tool", status: "failed"),
                failure, failure,
                message("run:answer", "assistant", "Finished")
            ]
            let rows = ChatTranscript.rows(for: agent)
            let notices = rows.filter { $0.role == .imageFailure }
            try #require(notices.count == 1)
            #expect(notices[0].text.contains(hint))
            #expect(notices[0].activity == nil)
            #expect(rows.allSatisfy { !$0.text.contains("hidden.png") })
            let steps = rows.flatMap { $0.activity?.entries ?? [] }
            try #require(steps.count == 1)
            #expect(steps[0].status == .failed)
            #expect(ChatWorkRun.group(steps).first?.summary == "1 tool call")
            #expect(ChatTranscript.recent(rows).map(\.text) == ["Finished"])
        }
    }

    @Test func omittedContentRetainsTheHostOutcomeAndNeverEchoesUnrecognizedText() throws {
        var agent = ChatFixture.agent()
        let partial = "Integration tool · Some result content could not be displayed"
        agent.messages = [
            message("a:tool:1", "system", "Integration tool · Image unavailable"),
            message("a:tool:2", "system", "Command · exit 0 · Image unavailable"),
            message("a:tool:3", "system", partial, ["2"]),
            message("a:tool:4", "system", partial, status: "failed"),
            message("a:tool:5", "system", "Private arguments · Image unavailable"),
            message("a:tool:6", "system", partial + " at https://private.invalid")
        ]
        let entries = try #require(ChatTranscript.rows(for: agent).first?.activity?.entries)
        try #require(entries.count == 6)
        #expect(entries[0].title == "1. Integration tool · Completed")
        #expect(entries[1].title == "2. Command · Completed")
        #expect(entries[1].output?.contains("Exit code 0") == true)
        #expect(entries.prefix(2).allSatisfy { $0.output?.contains("Image unavailable") == true })
        #expect(entries[2].images.map(\.image) == [image("2")])
        #expect(entries[2].status == .completed && entries[3].status == .failed)
        #expect(entries[2...3].allSatisfy { $0.output?.contains("Some result content") == true })
        #expect(entries.prefix(4).allSatisfy { $0.output?.contains("No output was saved") == false })
        #expect(entries.suffix(2).allSatisfy {
            $0.title.contains("Tool call") && $0.output == "The provider reported completion. No output was saved."
        })
    }
}

extension ChatMediaTests {
    @Test func omittedImagesKeepValidSiblingsAndRecognizedToolLabels() throws {
        var agent = ChatFixture.agent()
        let suffix = " · Some images unavailable"
        agent.messages = [
            message("a:tool:1", "system", "Workspace tool" + suffix, ["1", "2"]),
            message("a:tool:2", "system", "Integration tool" + suffix, ["3"]),
            message("a:tool:3", "system", "Command · exit 0" + suffix, ["4"]),
            message("a:tool:4", "system", "Unknown private label" + suffix, ["5"]),
            message("a:tool:5", "system", "Integration tool" + suffix + " at https://private.invalid")
        ]
        let rows = ChatTranscript.rows(for: agent)
        let entries = try #require(rows.first?.activity?.entries)
        try #require(entries.count == 5)
        #expect(ChatTranscript.recent(rows).isEmpty)
        #expect(entries.map { $0.images.map(\.image) } == [
            [image("1"), image("2")], [image("3")], [image("4")], [image("5")], []
        ])
        #expect(entries.prefix(3).map(\.title) == [
            "1. Workspace tool · Completed", "2. Integration tool · Completed", "3. Command · Completed"
        ])
        #expect(entries[2].output?.contains("Exit code 0") == true)
        #expect(entries.prefix(3).allSatisfy {
            $0.status == .completed && $0.output?.contains("Some images unavailable") == true
        })
        #expect(entries.suffix(2).allSatisfy {
            $0.title.contains("Tool call") && $0.output?.contains("private") == false
                && $0.output?.contains("Some images unavailable") == false
        })
    }
}
