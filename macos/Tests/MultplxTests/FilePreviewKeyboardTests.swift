import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

/// Synthetic keystrokes stay in this window without activating the test app.
private final class FilePreviewKeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }

    func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    func tab(reverse: Bool = false) async throws {
        // Invoke the window's Tab action directly. Never dispatch into
        // the active app or a key window owned by another test.
        if reverse { selectPreviousKeyView(nil) }
        else { selectNextKeyView(nil) }
        try await Task.sleep(for: .milliseconds(55))
    }

    func focus(_ id: String) async throws {
        var visited: [String] = []
        for _ in 0..<12 {
            if focusedID == id { return }
            visited.append(focusedID ?? "-")
            try await tab()
        }
        try #require(focusedID == id, "Expected \(id), visited \(visited)")
    }

    private var elements: [AnyObject] {
        var seen = Set<ObjectIdentifier>()
        var result: [AnyObject] = []
        func visit(_ nodes: [Any]) {
            for case let node as AnyObject in nodes where seen.insert(ObjectIdentifier(node)).inserted {
                result.append(node)
                visit(node.accessibilityChildren?() ?? [])
            }
        }
        visit(contentView?.accessibilityChildrenInNavigationOrder() ?? [])
        return result
    }

    var focusedID: String? {
        for node in elements where node.isAccessibilityFocused?() == true {
            if let id = node.accessibilityIdentifier?(), !id.isEmpty { return id }
        }
        return nil
    }

    var markedLinks: [String] {
        elements.compactMap { node in
            let value = node.accessibilityValue?() as Any?
            let text = (value as? NSAttributedString)?.string ?? value as? String
            return text == "Keyboard focus" ? node.accessibilityIdentifier?() : nil
        }
    }
}

@MainActor @Suite(.serialized)
struct FilePreviewKeyboardTests {
    private let reply = ChatMessage(id: "linked", role: .assistant,
        text: "Read [Plan](file:///tmp/Private%20Folder/Plan.md) and [Dashboard](sandbox:/tmp/Private%20Folder/Board.html).")

    @Test func actionsFollowTheRenderedOrderWithoutOfferingFencedExamples() {
        let source = """
        # [Plan](/tmp/Private%20Folder/Plan.md)

        A | B
        --- | ---
        [Plan](/tmp/Private%20Folder/Plan.md) | [Review](./Report.md#findings)

        - [Chart](images/plot.png)
        - [Site](https://example.invalid/a)

        ~~~
        [Example](/tmp/example.txt)
        ~~~
        """
        let actions = ChatFileLinks.actions(in: source)
        #expect(actions.map(\.label) == ["Plan.md", "Review · Report.md", "Chart · plot.png", "Site"])
        #expect(actions.map { $0.url.absoluteString } == [
            "/tmp/Private%20Folder/Plan.md", "./Report.md#findings", "images/plot.png", "https://example.invalid/a"
        ])
        let receipt = "Checks: passed\nReport: [Plan](/tmp/Private%20Folder/Plan.md)\nLimitations: /tmp/log.txt"
        #expect(ChatFileLinks.actions(in: receipt, receipt: true).map(\.label) == ["Plan.md", "log.txt"])
    }

    @Test(arguments: [true, false])
    func eachLocalLinkHasItsOwnActionAndOnlyTheSafeNameIsSpoken(compact: Bool) async throws {
        let previews = FilePreviewNavigation()
        let view = HostedView(message(compact: compact)
            .environment(previews)
            .environment(\.accessibilityEnabled, true), width: 620, height: 100)
        defer { view.close() }
        try await view.wait(for: "separate link buttons") {
            view.widgetElements().contains { $0.id == "chat-file-link-1" }
        }
        let elements = view.widgetElements()
        let links = elements.filter { $0.id.hasPrefix("chat-file-link-") }.sorted { $0.id < $1.id }
        #expect(links.map(\.label) == ["Open Plan.md", "Open Dashboard · Board.html"])
        #expect(!elements.contains { $0.role == .link })
        #expect(!elements.contains { ($0.label + $0.value + $0.help).contains("/tmp/Private") })
        #expect(ChatMessageGroup(first: reply).copyText == reply.text)
        try #require(links.last).press()
        #expect(previews.current?.request.path == "/tmp/Private Folder/Board.html")
    }

    @Test(arguments: [true, false])
    func compactEllipsisStaysOutsideTheFileLink(home: Bool) async throws {
        let path = "/Users/alice/Documents/Notes.txt"
        let source = "See file://\(path)\nDone."
        let reply = ChatMessage(id: "first-line", role: .assistant, text: source)
        let preview = (home ? reply.homeAnswerPreview : reply.answerPreview).chatInlineText
        let reading = ChatFileLinks.Reading(displayed: preview)
        #expect(reading.label == "See Notes.txt…")
        #expect(reading.actions.map(\.url.absoluteString) == ["file://\(path)"])
        let previews = FilePreviewNavigation()
        let group = ChatMessageGroup(first: reply)
        let view = HostedView(ChatMessageView(group: group, assistant: "Writer",
                                               openConversation: {}, homeStrip: home) { EmptyView() }
            .filePreviewLinks(for: AgentFixture.target("leaf"))
            .environment(previews)
            .environment(\.accessibilityEnabled, true), width: 400, height: 52)
        defer { view.close() }
        try await view.pressWidget("Open Notes.txt")
        #expect(previews.current?.request.path == path)
        #expect(!view.widgetElements().contains { ($0.label + $0.value + $0.help).contains(path) })
        #expect(group.copyText == source)
    }

    @Test func wrappedFilesRetainTheirTargetsInMarkdownAndLiteralReceipts() {
        let url = "file:///Users/alice/Documents/Release%20Notes.txt"
        let path = "/Users/alice/Documents/Notes.txt"
        let source = "See <\(url)> and `\(path)`. Run `./bin/mx show /tmp/output.md`."
        let literal = ChatFileLinks.display(AttributedString(source))
        #expect(String(literal.characters) == "See <Release Notes.txt> and `Notes.txt`. Run `./bin/mx show /tmp/output.md`.")
        for receipt in [true, false] {
            let actions = ChatFileLinks.actions(in: source, receipt: receipt)
            #expect(actions.map(\.url.absoluteString) == [url, path])
            #expect(actions.map(\.label) == ["Release Notes.txt", "Notes.txt"])
        }
    }

    @Test func homeDoesNotAnnounceLocalPathsOnFoldedLines() async throws {
        let path = "/Users/alice/Documents/Notes.txt"
        for link in ["file://\(path)", "<file://\(path)>", path, "\u{60}\(path)\u{60}",
                     "[Notes][report]\n\n[report]: \(path)"] {
            let source = "Done.\nSee the results below.\n" + link
            let reply = ChatMessage(id: "folded", role: .assistant, text: source)
            let group = ChatMessageGroup(first: reply)
            let view = HostedView(ChatMessageView(group: group, assistant: "Writer",
                                                   openConversation: {}, homeStrip: true) { EmptyView() }
                .environment(\.accessibilityEnabled, true), width: 400, height: 52)
            defer { view.close() }
            try await view.wait(for: "Home reply") { view.widgetElements().contains { $0.id == "chat-message-details" } }
            let elements = view.widgetElements()
            let label = try #require(elements.first { $0.id == "chat-message-details" }?.label)
            #expect(label == String(reply.homeAnswerPreview.chatInlineText.characters))
            #expect(label.hasPrefix("Done."))
            #expect(!elements.contains { ($0.label + $0.value + $0.id + $0.help).contains(path) })
            #expect(group.copyText == source)
        }
    }

    @Test func expandedActivityExposesOnlyItsRenderedLinks() async throws {
        let previews = FilePreviewNavigation()
        let entries = [
            ChatActivityEntry(id: "step", kind: .commentary, title: "Progress",
                              detail: "Opened [Plan](file:///tmp/Plan.md)", status: .completed),
            ChatActivityEntry(id: "output", kind: .command, title: "Command",
                              detail: "cat /tmp/raw.txt", status: .completed)
        ]
        let turn = ChatTurnActivity(id: "activity", entries: entries, status: .completed)
        let view = HostedView(ChatWorkView(turn: turn, expanded: true)
            .filePreviewLinks(for: AgentFixture.target("leaf"))
            .environment(previews)
            .environment(\.accessibilityEnabled, true), width: 600, height: 400)
        defer { view.close() }
        try await view.pressWidget("Open Plan.md")
        #expect(previews.current?.request.path == "/tmp/Plan.md")
        #expect(!view.widgetElements().contains { $0.label == "Open raw.txt" })
    }

    private func message(compact: Bool) -> some View {
        let open: (() -> Void)? = compact ? { Issue.record("Unexpected handoff") } : nil
        return ChatMessageView(group: ChatMessageGroup(first: reply), assistant: "Writer",
                               openConversation: open, homeStrip: compact) { EmptyView() }
            .chatMessageSurface(compact: compact)
            .filePreviewLinks(for: AgentFixture.target("leaf"))
    }

    @Test(arguments: [true, false])
    func tabAndReturnOpenAMessageLink(compact: Bool) async throws {
        let previews = FilePreviewNavigation()
        let window = makeWindow(message(compact: compact).environment(previews))
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(100))
        try #require(window.makeFirstResponder(window.contentView))
        // AppKit may enter this cyclic key loop on either button. Require
        // both, in order, even if the second link had focus at entry.
        try await window.tab()
        try await window.focus("chat-file-link-0")
        #expect(window.markedLinks == ["chat-file-link-0"])
        try await window.focus("chat-file-link-1")
        #expect(window.markedLinks == ["chat-file-link-1"])
        window.sendEvent(try window.key("\r", code: 36))
        let deadline = ContinuousClock.now + .seconds(3)
        while previews.current == nil {
            try #require(ContinuousClock.now < deadline, "Return did not open the focused link")
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(previews.current?.request.path == "/tmp/Private Folder/Board.html")
    }

    @Test func keyboardFollowsRelativeLinksAndRestoresTheOriginatingChatAction() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = root.appending(path: "Release plan.md")
        let notes = root.appending(path: "Notes.txt")
        try "Read the [Notes](Notes.txt) before shipping.".write(to: plan, atomically: true, encoding: .utf8)
        try "Keep the old build.".write(to: notes, atomically: true, encoding: .utf8)
        let previews = FilePreviewNavigation()
        let reply = ChatMessage(id: "report", role: .assistant, text: "[Release plan](\(plan.absoluteString))")
        let chat = ChatMessageView(group: ChatMessageGroup(first: reply), assistant: "Writer") { EmptyView() }
            .chatMessageSurface()
            .filePreviewLinks(for: AgentFixture.target("leaf"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .filePreviewLayer(previews, store: PortfolioStore(preview: true), host: nil, scale: 1)
        let window = makeWindow(chat)
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(100))
        try #require(window.makeFirstResponder(window.contentView))
        try await window.focus("chat-file-link-0")
        window.sendEvent(try window.key(" ", code: 49))
        try await Task.sleep(for: .milliseconds(180))
        try #require(previews.current?.request.displayName == "Release plan.md")
        try await window.focus("file-preview-link-0")
        #expect(window.markedLinks == ["file-preview-link-0"])
        window.sendEvent(try window.key("\r", code: 36))
        try await Task.sleep(for: .milliseconds(150))
        #expect(previews.current?.request.displayName == "Notes.txt")
        #expect(previews.canGoBack)
        try await window.focus("file-preview-back")
        window.sendEvent(try window.key("\r", code: 36))
        try await Task.sleep(for: .milliseconds(160))
        #expect(previews.current?.request.displayName == "Release plan.md")
        try await window.focus("file-preview-close")
        #expect(window.markedLinks.isEmpty)
        window.sendEvent(try window.key(" ", code: 49))
        try await Task.sleep(for: .milliseconds(150))
        #expect(!previews.isPresented)
        #expect(window.focusedID == "chat-file-link-0")
        #expect(window.markedLinks == ["chat-file-link-0"])
    }

    @Test func tabReachesReceiptActionsAlongsideTheSelectableText() async throws {
        let file = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: UUID().uuidString + ".txt")
        try "Completed".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let peer = NativePortfolioPeer(source: "See [Report](\(file.absoluteString))", path: nil)
        let store = PortfolioStore(host: NativeHostStore(transport: peer))
        await store.refresh()
        let previews = FilePreviewNavigation()
        let receipt = try #require(store.snapshot?.artifacts.first)
        previews.open(.init(artifact: receipt))
        let window = makeWindow(Color.clear.filePreviewLayer(previews, store: store, host: nil, scale: 1))
        defer { window.contentView = nil; window.close() }
        try #require(window.makeFirstResponder(window.contentView))
        try await window.focus("file-preview-link-0")
        #expect(window.markedLinks == ["file-preview-link-0"])
        try await window.focus("file-preview-close")
        #expect(window.markedLinks.isEmpty)
        try await window.focus("file-preview-link-0")
        #expect(window.markedLinks == ["file-preview-link-0"])
        window.sendEvent(try window.key("\r", code: 36))
        let deadline = ContinuousClock.now + .seconds(3)
        while !previews.canGoBack {
            try #require(ContinuousClock.now < deadline, "Return did not follow the selected receipt action")
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(previews.current?.request.path == file.path)
    }

    @Test func tabStaysOutOfTheCoveredEditorAndEscapeRestoresTheDraft() async throws {
        let previews = FilePreviewNavigation()
        let draft = MessageDraft()
        draft.text = "Keep this comment"
        let content = VStack {
            message(compact: false)
            Spacer()
            MessageComposer(placeholder: "Message Writer", editorID: "worker-composer", retainedDraft: draft) { _, _ in
                Issue.record("A viewer action submitted the draft")
            }
        }
        .background(AstraPresentationFocus(onMount: { previews.focus.anchor = $0 }).allowsHitTesting(false))
        .filePreviewLayer(previews, store: PortfolioStore(preview: true), host: nil, scale: 1)
        let window = makeWindow(content)
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func editor(in view: NSView?) -> NSTextView? {
            if let field = view as? NSTextView, field.accessibilityIdentifier() == "worker-composer" { return field }
            for subview in view?.subviews ?? [] {
                if let field = editor(in: subview) { return field }
            }
            return nil
        }
        let field = try #require(editor(in: window.contentView))
        try #require(window.makeFirstResponder(field))
        let selection = NSRange(location: 5, length: 4)
        field.setSelectedRange(selection)
        field.keyDown(with: try window.key("\u{19}", code: 48, modifiers: .shift))
        try await Task.sleep(for: .milliseconds(90))
        #expect(window.firstResponder !== field)
        #expect(draft.text == "Keep this comment")
        try #require(window.makeFirstResponder(field))
        field.setSelectedRange(selection)
        previews.open(href: "/artifact/data/checkout/brief.md")
        try await Task.sleep(for: .milliseconds(160))
        #expect(!field.isEditable && !field.acceptsFirstResponder && !field.canBecomeKeyView)
        var visited: [String] = []
        for reverse in [false, true] {
            for _ in 0..<8 {
                try await window.tab(reverse: reverse)
                #expect(window.firstResponder !== field)
                visited.append(window.focusedID ?? "-")
            }
        }
        #expect(!visited.contains(where: { $0.hasPrefix("chat-") || $0 == "worker-composer" }), "\(visited)")
        #expect(visited.contains("file-preview-close"), "\(visited)")
        let escape = try window.key("\u{1b}", code: 53)
        #expect(AstraModalMonitor.route(escape))
        try await Task.sleep(for: .milliseconds(150))
        #expect(!previews.isPresented && field.isEditable)
        #expect(window.firstResponder === field)
        #expect(field.selectedRange() == selection)
        #expect(draft.text == "Keep this comment")
    }

    private func makeWindow<Content: View>(_ content: Content) -> FilePreviewKeyWindow {
        _ = NSApplication.shared
        let window = FilePreviewKeyWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
        window.orderBack(nil)
        return window
    }
}
