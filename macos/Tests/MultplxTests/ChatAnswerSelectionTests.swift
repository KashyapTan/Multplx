import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct ChatAnswerSelectionTests {
    private let reply = ChatMessage(id: "reply", role: .assistant,
        text: "Before. **Café 🎨** reads [Plan](/tmp/Private/Plan.md). After.")

    @Test func onlyExplicitlyEnabledFullAssistantTextOffersSideQuestions() async throws {
        let user = ChatMessage(id: "prompt", role: .user, text: "My question")
        let view = HostedView(VStack {
            ChatMessageRows(messages: [reply])
            ChatMessageView(group: ChatMessageGroup(first: reply), assistant: "Worker",
                            openConversation: {}, homeStrip: true) { EmptyView() }
                .environment(\.askInSideChat, { _ in Issue.record("Home cannot ask") })
            ChatMessageRows(messages: [user])
                .environment(\.askInSideChat, { _ in Issue.record("Prompts cannot ask") })
        }, width: 620, height: 320)
        defer { view.close() }
        try await view.wait(for: "all messages") { view.views(ChatMessageHitArea.Area.self).count == 3 }
        #expect(view.views(ChatSelectableText.TextView.self).isEmpty)
    }

    @Test(arguments: [true, false])
    func actionUsesExactlyTheSelectedVisibleSentenceAndKeepsItsSource(pointer: Bool) async throws {
        try await PromptTrackingLoop().run { try await askAboutSentence(pointer: pointer) }
    }

    private func askAboutSentence(pointer: Bool) async throws {
        var quotes = [String]()
        let content = ChatMessageRows(messages: [reply])
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .chatMessageSurface()
            .environment(\.askInSideChat, { quotes.append($0) })
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: 620, height: 200)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try await view.wait(for: "native answer") { !view.views(ChatSelectableText.TextView.self).isEmpty }
        let text = try #require(view.views(ChatSelectableText.TextView.self).first)
        let sentence = "Café 🎨 reads Plan.md."
        let original = "Before. \(sentence) After."
        #expect(!text.isEditable && text.isSelectable)
        #expect(text.string == original)
        #expect(text.textStorage?.attribute(.link, at: (original as NSString).range(of: "Plan.md").location,
                                            effectiveRange: nil) == nil)
        #expect(!view.widgetElements().contains { ($0.label + $0.value + $0.help).contains("Private") })
        try #require(view.window.makeFirstResponder(text))
        func ask() -> HostedWidgetElement? { view.widgetElements().first { $0.id == "chat-selection-ask" } }
        #expect(ask() == nil)
        text.setSelectedRange((original as NSString).range(of: sentence))
        try await view.wait(for: "selection action") { ask() != nil }
        #expect(quotes.isEmpty)
        let button = try #require(ask())
        #expect(button.label == "Ask in Side Chat" && button.isEnabled)
        if pointer {
            let frame = try #require(button.frame)
            let rect = view.host.convert(view.window.convertFromScreen(frame), from: nil)
            let point = CGPoint(x: rect.midX, y: rect.midY)
            let target = try #require(view.host.hitTest(view.host.convert(point, to: view.host.superview)) as? NSButton)
            #expect(target.refusesFirstResponder)
            try view.clickMessage(point)
            #expect(view.window.firstResponder === text)
        } else {
            try button.press()
        }
        try await view.wait(for: "quoted sentence") { quotes == [sentence] }
        #expect(text.string == original)
        #expect(ChatMessageGroup(first: reply).copyText == reply.text)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        try await view.wait(for: "cleared selection") { ask() == nil }
    }

    @Test func keyboardAsksAboutTheCurrentSelectionAfterSelectAll() async throws {
        var quotes = [String]()
        let view = HostedView(ChatMessageRows(messages: [reply]).chatMessageSurface()
            .environment(\.askInSideChat, { quotes.append($0) })
            .environment(\.accessibilityEnabled, true), width: 620, height: 200)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try await view.wait(for: "selectable answer") { !view.views(ChatSelectableText.TextView.self).isEmpty }
        let text = try #require(view.views(ChatSelectableText.TextView.self).first)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: 1, windowNumber: view.window.windowNumber, context: nil, characters: "S",
            charactersIgnoringModifiers: "S", isARepeat: false, keyCode: 1))
        try #require(view.window.makeFirstResponder(text))
        text.setSelectedRange(NSRange(location: 0, length: 6))
        try await view.wait(for: "selection shortcut") { view.widgetElements().contains { $0.id == "chat-selection-ask" } }
        #expect(view.window.performKeyEquivalent(with: key))
        #expect(quotes == ["Before"])
        text.selectAll(nil)
        #expect(view.window.performKeyEquivalent(with: key))
        #expect(quotes == ["Before", text.string])
        try #require(view.window.makeFirstResponder(nil))
        _ = view.window.performKeyEquivalent(with: key)
        #expect(quotes.count == 2)
    }

    @Test(arguments: [CGFloat(1), 1.3], [false, true])
    func clickingTheNativeLinkStillUsesThePreviewRoute(zoom: CGFloat, details: Bool) async throws {
        try await PromptTrackingLoop().run {
            let navigation = FilePreviewNavigation()
            let message = ChatMessage(id: "file", role: .assistant, text: "[Plan](/tmp/Private/Plan.md)")
            let view = HostedView(ChatMessageRows(messages: [message])
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .filePreviewLinks(for: AgentFixture.target("leaf"))
                .chatMessageSurface()
                .environment(navigation)
                .environment(\.askInSideChat, { _ in Issue.record("A link click must not ask") })
                .environment(\.accessibilityEnabled, true)
                .workspaceScale(zoom), width: 480, height: 240)
            defer { view.close() }
            try await view.wait(for: "selectable link") { !view.views(ChatSelectableText.TextView.self).isEmpty }
            let text = try #require(view.views(ChatSelectableText.TextView.self).first)
            let link = try FilePreviewViewerTests.FileLinkFixture(view: view, text: text)
            @MainActor func hasTray() -> Bool { view.views(ChatMessageHitArea.Area.self).contains { $0.action == nil } }
            if details {
                @MainActor func action() -> HostedWidgetElement? {
                    view.widgetElements().first { $0.id == "chat-message-details" }
                }
                try await view.wait(for: "message details action") { action() != nil }
                let detailsButton = try #require(action())
                try detailsButton.press()
                try await view.wait(for: "open message details") { hasTray() }
            }
            try await link.focus()
            try #require(hasTray() == details && !navigation.isPresented)
            try await link.clickLink("Plan.md")
            try await view.wait(for: "normal file action") { navigation.current?.request.path == "/tmp/Private/Plan.md" }
            #expect(!navigation.canGoBack, "One click must open exactly one preview")
            #expect(!hasTray())
        }
    }

    @Test func expiredOrEmptySelectionDoesNotQuoteAnotherPassage() async throws {
        let view = HostedView(ChatMessageRows(messages: [reply]).chatMessageSurface()
            .environment(\.askInSideChat, { _ in Issue.record("Must not ask automatically") }))
        defer { view.close() }
        try await view.wait(for: "selectable text") { !view.views(ChatSelectableText.TextView.self).isEmpty }
        let text = try #require(view.views(ChatSelectableText.TextView.self).first)
        try #require(view.window.makeFirstResponder(text))
        text.setSelectedRange(NSRange(location: 7, length: 1))
        #expect(AnswerSelection(in: text) == nil)
        text.setSelectedRange(NSRange(location: 0, length: 6))
        let old = try #require(AnswerSelection(in: text))
        text.setSelectedRange(NSRange(location: 8, length: 4))
        old.ask { _ in Issue.record("Stale selection") }
        try #require(view.window.makeFirstResponder(nil))
        #expect(AnswerSelection(in: text) == nil)
    }

    @Test func selectionUsesNearbyBlankSpaceWithoutCoveringTheScrollbarOrAdjacentCells() {
        let viewport = CGSize(width: 240, height: 120)
        let line = CGRect(x: 96, y: 40, width: 8, height: 20)
        let content = CGRect(x: 10, y: 0, width: 210, height: 60)
        func point(_ end: CGFloat, _ bounds: CGRect) -> CGPoint? {
            AnswerSelectionAnchor.position(for: line, in: viewport, rowEnd: end, transcript: bounds)
        }
        #expect(point(210, content) == CGPoint(x: 100, y: 79))
        let wrapped = CGRect(x: 10, y: 0, width: 210, height: 84)
        #expect(point(210, wrapped) == CGPoint(x: 100, y: 103))
        let longer = CGRect(x: 10, y: 0, width: 210, height: 140)
        #expect(point(120, longer) == CGPoint(x: 139, y: 50))
        #expect(point(190, longer) == CGPoint(x: 100, y: 21))
        #expect(point(120, longer.insetBy(dx: 70, dy: 0)) == CGPoint(x: 100, y: 21))
    }

    @Test func selectionActionLeavesAndReturnsWithTheHighlightedLine() async throws {
        let message = ChatMessage(id: "m", role: .assistant, text: String(repeating: "Read the field notes.\n\n", count: 12))
        let view = HostedView(ScrollView { ChatMessageRows(messages: [message]).padding(.vertical, 30) }
            .chatMessageSurface().environment(\.askInSideChat, { _ in Issue.record("Scrolling cannot ask") }),
            width: 400, height: 160)
        defer { view.close() }
        let text = try #require(view.views(ChatSelectableText.TextView.self).first { !$0.visibleRect.isEmpty })
        let scroll = try #require(text.enclosingScrollView)
        let clip = scroll.contentView
        let initial = clip.bounds.origin
        try #require(view.window.makeFirstResponder(text))
        text.selectAll(nil)
        func button() -> NSButton? {
            view.views(NSButton.self).first { $0.accessibilityIdentifier() == "chat-selection-ask" }
        }
        try await view.wait(for: "action beside the first line") { button() != nil }
        let action = try #require(button())
        let rect = action.convert(action.bounds, to: view.host)
        #expect(rect.minX > text.convert(text.bounds, to: view.host).maxX)
        clip.scroll(to: CGPoint(x: initial.x, y: initial.y + clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        try await view.wait(for: "selection scrolled away") { button() == nil }
        clip.scroll(to: initial)
        scroll.reflectScrolledClipView(clip)
        try await view.wait(for: "selection visible again") { button() != nil }
        #expect(text.selectedRange().length == text.string.utf16.count)
    }

    @Test func buttonFitsNearTheTopAndRightWithoutFollowingAnOffscreenSelection() {
        let viewport = CGSize(width: 180, height: 90)
        let line = CGRect(x: 176, y: 1, width: 4, height: 18)
        #expect(AnswerSelectionAnchor.position(for: line, in: viewport) == CGPoint(x: 165, y: 38))
        #expect(AnswerSelectionAnchor.position(for: line.offsetBy(dx: -176, dy: 50), in: viewport)
            == CGPoint(x: 15, y: 32))
        #expect(AnswerSelectionAnchor.position(for: line.offsetBy(dx: 0, dy: 95), in: viewport) == nil)
    }
}

extension ChatAnswerSelectionTests {
    @Test func wrappedRepliesKeepTheirSpaceAcrossPanelResizesAndNewContent() async throws {
        let paragraph = """
        Start with the east rows at 8 am, while the fruit is still cool. Split into three pairs and give each pair two empty crates.
        """
        let body = """

        **Saturday morning**

        1. Pick and sort the ripe apples.
        2. Weigh each crate and mark its row.
        3. Set aside the bruised apples for cider.

        Reserve a second pickup slot in case the first six crates fill before noon.
        """
        let texts = [
            "Can you help me plan our weekend apple harvest?",
            "The east orchard is ready for picking. The west rows need a few more days, so we can leave them for next weekend.",
            "We have six volunteers and one van. What should we do first?",
            paragraph + "\n" + body
        ]
        var agent = ChatFixture.agent(state: "idle", turn: nil)
        agent.messages = texts.enumerated().map { index, text in
            NativeMessage(id: "m\(index)", role: index.isMultiple(of: 2) ? "user" : "assistant", text: text,
                          status: "completed")
        }
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
        let draft = chat.drafts.drafts(for: agent.target)
        let original = "Keep the Saturday pickup on the schedule."
        draft.draft.text = original
        func reader() -> some View {
            NativeChatConversation(controller: chat, agent: agent, writable: true, inChatModal: true)
                .environment(\.chatReadingWidth, .comfortable)
                .environment(\.chatTextSize, 16)
                .environment(\.askInSideChat, { _ in Issue.record("Resize must not start a chat") })
                .environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(reader(), width: 920, height: 790)
        defer { view.close() }
        typealias Block = ChatSelectableText.TextView
        func frame(_ text: String) throws -> CGRect {
            let block = try #require(view.views(Block.self).first { $0.string == text })
            let layout = try #require(block.layoutManager)
            let container = try #require(block.textContainer)
            layout.ensureLayout(for: container)
            #expect(block.bounds.height >= layout.usedRect(for: container).height)
            return block.convert(block.bounds, to: view.host)
        }
        func check(_ expected: String) throws -> CGFloat {
            let first = try frame(texts[1])
            let areas = view.views(ChatMessageHitArea.Area.self)
            let row = try #require(areas.first { $0.messageID == "m1" })
            let prompt = try #require(areas.first { $0.messageID == "m2" })
            #expect(row.bounds.height >= first.height)
            #expect(first.maxY < prompt.convert(prompt.bounds, to: view.host).minY)
            let passage = try frame(expected)
            let heading = try frame("Saturday morning")
            #expect(passage.maxY < heading.minY)
            #expect(passage.height > heading.height)
            #expect(draft.draft.text == original)
            return passage.height
        }
        try await view.wait(for: "wrapped transcript") { view.views(Block.self).count == 7 }
        let initial = try check(paragraph)
        // The composer schedules its initial focus after mounting.
        try await view.wait(for: "initial draft focus") {
            (view.window.firstResponder as? NSTextView)?.isEditable == true
        }
        let phrase = "a second pickup slot"
        let last = try #require(view.views(Block.self).first { $0.string.contains(phrase) })
        try #require(view.window.makeFirstResponder(last))
        last.setSelectedRange((last.string as NSString).range(of: phrase))
        try await view.wait(for: "action below the final line") {
            guard let button = view.views(NSButton.self).first(where: { $0.accessibilityIdentifier() == "chat-selection-ask" })
            else { return false }
            return button.convert(button.bounds, to: view.host).minY > last.convert(last.bounds, to: view.host).maxY
        }
        last.setSelectedRange(NSRange(location: 0, length: 0))
        for width: CGFloat in [600, 360, 920] {
            view.window.setContentSize(CGSize(width: width, height: 790))
            try await view.wait(for: "resized transcript") { view.host.bounds.width == width }
            let height = try check(paragraph)
            if width == 360 { #expect(height > initial) }
            if width == 920 { #expect(height == initial) }
        }
        let longer = paragraph + " " + paragraph
        agent.messages[3] = NativeMessage(id: "m3", role: "assistant", text: longer + "\n" + body, status: "completed")
        view.host.rootView = reader()
        try await view.wait(for: "updated answer") { view.views(Block.self).contains { $0.string == longer } }
        let expanded = try check(longer)
        #expect(expanded > initial)
        #expect(await peer.writes.isEmpty)
    }
}

extension ChatAnswerSelectionTests {
    @Test(arguments: [false, true], [false, true])
    func readerReturnsToTheSelectedAnswer(escape: Bool, followLink: Bool) async throws {
        try await PromptTrackingLoop().run {
            try await returnFromPreview(escape: escape, followLink: followLink)
        }
    }

    private func returnFromPreview(escape: Bool, followLink: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let plan = folder.appending(path: "Plan.md")
        let notes = folder.appending(path: "Notes.txt")
        try "Check [Notes](Notes.txt) before release.".write(to: plan, atomically: true, encoding: .utf8)
        try "Review complete.".write(to: notes, atomically: true, encoding: .utf8)
        let message = ChatMessage(id: "answer", role: .assistant, text: "Read the [Plan](\(plan.absoluteString)) before release.")
        let navigation = FilePreviewNavigation()
        let draft = MessageDraft()
        draft.text = "Reader draft"
        var quotes = [String]()
        let content = VStack {
            ChatMessageRows(messages: [message])
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .filePreviewLinks(for: AgentFixture.target("planner"))
                .chatMessageSurface()
                .environment(\.askInSideChat, { quotes.append($0) })
            MessageComposer(placeholder: "Message", editorID: "worker-composer", retainedDraft: draft) { _, _ in
                Issue.record("Preview must not submit a draft")
            }
        }
        .workspaceScale(1.1)
        .background(AstraPresentationFocus(onMount: { navigation.focus.anchor = $0 }).allowsHitTesting(false))
        .filePreviewLayer(navigation, store: PortfolioStore(preview: true), host: nil, scale: 1.1)
        .environment(\.accessibilityEnabled, true)
        .environment(\.colorScheme, .dark)
        let view = HostedView(content, width: 840, height: 540)
        defer { view.close() }
        let window = view.window
        let answer = try #require(view.views(ChatSelectableText.TextView.self).first)
        let editor = try #require(view.views(NSTextView.self).first { $0.isEditable })
        let link = try FilePreviewViewerTests.FileLinkFixture(view: view, text: answer)
        try await link.focus()
        let selected = (answer.string as NSString).range(of: "Read the")
        answer.setSelectedRange(selected)
        func askVisible() -> Bool { view.widgetElements().contains { $0.id == "chat-selection-ask" } }
        try await view.wait(for: "Ask in Side Chat", until: askVisible)
        try await link.clickLink("Plan.md")
        func childLink() -> HostedWidgetElement? { view.widgetElements().first { $0.id == "file-preview-link-0" } }
        try await view.wait(for: "Plan reader") { navigation.current?.request.path == plan.path && childLink() != nil }
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "S", charactersIgnoringModifiers: "S", isARepeat: false, keyCode: 1))
        _ = window.performKeyEquivalent(with: key)
        #expect(quotes.isEmpty)
        if followLink {
            try #require(childLink()).press()
            try await view.wait(for: "Notes reader") { navigation.current?.request.path == notes.path }
            try await view.clickButton("Go back")
            try await view.wait(for: "return to Plan") { navigation.current?.request.path == plan.path && childLink() != nil }
        }
        if escape {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            try #require(AstraModalMonitor.route(event))
        } else {
            // AppKit can park focus on the root when a reader takes a click.
            try #require(window.makeFirstResponder(view.host))
            try #require(window.firstResponder === window.contentView)
            try await view.clickButton("Close preview")
        }
        try await view.wait(for: "restored selection and Ask action") {
            !navigation.isPresented && editor.isEditable && window.firstResponder === answer && askVisible()
        }
        #expect(answer.selectedRange() == selected)
        #expect(window.performKeyEquivalent(with: key))
        #expect(quotes == ["Read the"])
        try #require(window.makeFirstResponder(editor))
        _ = window.performKeyEquivalent(with: key)
        #expect(window.firstResponder === editor && quotes == ["Read the"])
        #expect(draft.text == "Reader draft")
    }
}

extension ChatAnswerSelectionTests {
    enum Interruption: CaseIterable { case changedSelection, anotherThread, editing }

    @Test(arguments: Interruption.allCases)
    func returningFromPreviewRespectsNewInput(_ interruption: Interruption) async throws {
        func reader(thread: String, covered: Bool = false) -> some View {
            ChatMessageRows(messages: [reply])
                .chatMessageSurface()
                .environment(\.askInSideChat, { _ in Issue.record("Stale selection delivered") })
                .id(thread)
                .disabled(covered)
        }
        let view = HostedView(reader(thread: "planner"), width: 560, height: 180)
        defer { view.close() }
        let window = view.window
        let focus = WorkspaceOverlayFocus()
        focus.anchor = view.host
        let answer = try #require(view.views(ChatSelectableText.TextView.self).first)
        try #require(window.makeFirstResponder(answer))
        answer.setSelectedRange(NSRange(location: 0, length: 6))
        func hasAction() -> Bool {
            view.views(NSButton.self).contains { $0.accessibilityIdentifier() == "chat-selection-ask" }
        }
        try await view.wait(for: "original selection", until: hasAction)
        let previous = try #require(AnswerSelection(in: answer))
        focus.remember(resumeSelectedAnswer: true)
        view.host.rootView = reader(thread: "planner", covered: true)
        try await view.wait(for: "covered source") { answer.ask == nil && !hasAction() }
        try #require(window.makeFirstResponder(view.host))
        switch interruption {
        case .changedSelection:
            answer.setSelectedRange(NSRange(location: 8, length: 4))
        case .anotherThread:
            // Same text and message ID, different conversation.
            view.host.rootView = reader(thread: "reviewer")
            try await view.wait(for: "replacement answer") {
                view.views(ChatSelectableText.TextView.self).contains { $0 !== answer } && answer.window == nil
            }
        case .editing:
            break
        }
        if interruption != .anotherThread {
            view.host.rootView = reader(thread: "planner")
            try await view.wait(for: "uncovered source") { answer.ask != nil }
        }
        focus.restore()
        let editor = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 36))
        if interruption == .editing {
            view.host.addSubview(editor)
            try #require(window.makeFirstResponder(editor))
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(window.firstResponder !== answer)
        #expect(!hasAction())
        if interruption == .editing { #expect(window.firstResponder === editor) }
        previous.ask { _ in Issue.record("Detached selection was still actionable") }
    }
}
