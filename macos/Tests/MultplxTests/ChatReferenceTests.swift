import HostBridge
import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

private actor ReferencePeer: NativeHostTransport {
    static let current = ChatReference(id: "alpha", name: "Writer", role: "implementer", sessionTitle: "Today",
                                       state: "busy", updatedAtMs: 0, currentSession: true)
    static let earlier = ChatReference(id: "beta", name: "Writer", role: "researcher", sessionTitle: "Release",
                                       state: "completed", updatedAtMs: 1_770_000_000_000, currentSession: false)
    static let other = ChatReference(id: "gamma", name: "Design", role: "orchestrator", sessionTitle: "Carry over",
                                     state: "completed", updatedAtMs: 1, currentSession: false)

    static let releases = ["Release Plan", "Release Notes"].map { title in
        ChatReference(id: "source-" + title, name: "Orchestrator", role: "orchestrator", sessionTitle: title,
                      state: "completed", updatedAtMs: 2, currentSession: false)
    }

    let peer: ChatPeer
    private let needsDiscovery: Bool
    private let initialRows: [ChatReference]?
    private(set) var queries = [String]()

    init(initialRows: [ChatReference]? = nil, messages: [NativeMessage] = [], needsDiscovery: Bool = false,
         shareable: Bool = true, background: UInt64? = nil, cursor: UInt64 = 2,
         workers: [NativeAgent]? = nil) {
        self.needsDiscovery = needsDiscovery
        self.initialRows = initialRows
        var main = ChatFixture.agent(state: "idle", turn: nil)
        main.messages = messages
        var worker = ChatFixture.agent("Writer")
        worker.chatReference = shareable ? Self.current : nil
        var snapshot = ChatFixture.projection([main] + (workers ?? [worker]), cursor: cursor)
        snapshot.workspaceSessionID = main.id
        snapshot.workspaceBackgroundActiveCount = background
        snapshot.workspaceSessions = [.init(id: main.id, title: "Today", updatedAtMs: 3,
                                            activeCount: 1, pendingCount: 0)]
        peer = ChatPeer(snapshot)
    }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Request: Decodable {
            let op: String
            let target: NativeTarget?
            let query, before: String?
            let limit: Int?
        }
        let request = try JSONDecoder().decode(Request.self, from: data)
        var value: [String: Any]
        switch request.op {
        case "read_events":
            let state = await peer.snapshot
            let page = NativeEventPage(ownerID: state.ownerID, homeID: state.homeID, cursor: state.cursor,
                                       counts: NativeEventCounts(), events: [])
            let events = try JSONSerialization.jsonObject(with: JSONEncoder().encode(page))
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "events", "page": events])
        case "settings":
            value = ["items": [], "skills": [], "warnings": [], "notice": ""]
            if !needsDiscovery { value["native_observed_at"] = ["codex": 111] }
        case "search_chat_references":
            let query = try #require(request.query)
            queries.append(query)
            #expect(request.limit == 5)
            let state = await peer.snapshot
            let destination = try #require(state.agents.first { $0.target == request.target })
            let rows: [ChatReference]
            switch query {
            case _ where query.lowercased().hasPrefix("release"):
                rows = Self.releases.filter { $0.matches(query) }
            case "duplicate": rows = [Self.current, Self.current]
            case "self": rows = [Self.current]
            case "empty": rows = []
            case "slow":
                try await Task.sleep(for: .milliseconds(200))
                rows = [Self.other]
            default:
                rows = request.before == nil ? (initialRows ?? [Self.current, Self.earlier]).filter {
                    $0.id != destination.chatReference?.id && (query.isEmpty || $0.matches(query))
                } : [Self.other]
            }
            value = ["owner_id": query == "wrong" ? "wrong" : state.ownerID, "workspace_session_id": "main",
                     "cursor": state.cursor, "chat_references": try JSONSerialization.jsonObject(with: JSONEncoder().encode(rows))]
            if initialRows == nil && query.isEmpty && request.before == nil { value["before"] = "older" }
        default:
            return try await peer.exchange(data, id: id, observe: observe)
        }
        return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "settings", "value": value])
    }
}

@MainActor @Suite(.serialized)
struct ChatReferenceTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var home: URL { root.appending(path: "Workspace") }
    private let first = ReferencePeer.current
    private let second = ReferencePeer.earlier

    private func token(_ text: String) -> ComposerToken? {
        ComposerToken(text, selection: NSRange(location: text.utf16.count, length: 0))
    }

    @Test func repeatedLabelsUseRoleWithoutLosingSessionOrDate() {
        let current = ChatReference(id: "key", name: "Keyboard shortcuts", role: "coordinator",
                                    sessionTitle: " KEYBOARD  \tshortcuts ", state: "idle",
                                    updatedAtMs: 0, currentSession: true)
        let earlier = ChatReference(id: "old", name: current.name, role: "reviewer",
                                    sessionTitle: current.name, state: "completed",
                                    updatedAtMs: second.updatedAtMs, currentSession: false)
        #expect(current.subtitle == "Sub-orchestrator")
        #expect(current.context == "Current · Sub-orchestrator · Idle")
        #expect(earlier.subtitle == "Reviewer" && earlier.day != nil)
        #expect(earlier.context.hasPrefix("Earlier · Reviewer · Completed · "))
        #expect(earlier.help.components(separatedBy: current.name).count == 2)
        #expect(current.choice.id != earlier.choice.id)
        #expect(first.subtitle == "Today" && second.subtitle == "Release")
        #expect(ReferencePeer.other.title == "Carry over" && ReferencePeer.other.subtitle == "Design")
        #expect(ReferencePeer.other.context.hasPrefix("Earlier · Design · "))
        let reviewer = ChatReference(id: "same", name: "Reviewer", role: "reviewer",
                                     sessionTitle: "reviewer", state: "idle", updatedAtMs: 0, currentSession: true)
        #expect(reviewer.subtitle == nil && reviewer.context == "Current · Idle")
    }

    @Test func compactReferenceTitlesKeepTheDistinguishingWordAndFullHelp() {
        func chat(_ name: String, _ id: String) -> ChatReference {
            ChatReference(id: id, name: name, role: "researcher", sessionTitle: "Private context",
                          state: "idle", updatedAtMs: 0, currentSession: true)
        }
        let pine = chat("Luna Pine 177 Compare these two synthetic quotes for the packing sheet", "pine")
        let quill = chat("Luna Quill 177 Return only the supplied lines verbatim in a plain text block", "quill")
        let longName = String(repeating: "Long", count: 12)
        for (width, size): (CGFloat, CGFloat) in [(50, 9), (150, 11)] {
            let font = NSFont.astra(ofSize: size, weight: .medium)
            func labels(_ entries: [ChatReference]) -> [String] {
                ChatReference.chipTitles(entries, width: width, font: font)
            }
            #expect(labels([pine, quill]) == ["Pine", "Quill"])
            #expect(labels([quill, pine]) == ["Quill", "Pine"])
            #expect(labels([first, second]) == ["1 · Writer", "2 · Writer"])
            #expect(labels([first, chat("Reader", "reader")]) == ["Writer", "Reader"])
            let long = labels([chat(longName + "a", "a"), chat(longName + "b", "b")])
            #expect(long[0].hasPrefix("1 · ") && long[1].hasPrefix("2 · "))
            #expect(labels([pine]) == [pine.title])
        }
        #expect(pine.help.contains(pine.title) && quill.help.contains(quill.title))
    }

    @Test func caretAndDraftGuards() throws {
        for text in ["mail@example.com", "[text](@name", "code \u{60}say @name", "\u{60}\u{60}\u{60}sql\n@user",
                     "    @example", "https://site/@path", "literal \\@name", "from @name/other"] {
            #expect(token(text) == nil)
        }
        let draft = MessageDraft()
        draft.text = "😀 @Wri later"
        let value = try #require(ComposerToken(draft.text, selection: .init(location: 7, length: 0)))
        try ComposerInvocation.chat(first).apply(to: draft, replacing: value)
        #expect(draft.text == "😀  later")
        #expect(throws: NativeHostError.self) { try ComposerInvocation.chat(second).apply(to: draft, replacing: value) }
        try ComposerInvocation.chat(first).apply(to: draft)
        try ComposerInvocation.chat(second).apply(to: draft)
        #expect(draft.chatReferences == [first, second])
        draft.sending = true
        #expect(throws: ChatFailure.self) { try ComposerInvocation.chat(first).apply(to: draft) }
        draft.sending = false
        for id in ["3", "4"] {
            let chat = ChatReference(id: id, name: "A", role: "reviewer", sessionTitle: "B", state: "idle",
                                     updatedAtMs: 0, currentSession: true)
            try ComposerInvocation.chat(chat).apply(to: draft)
        }
        draft.text = "@"
        #expect(throws: ChatFailure.self) {
            try ComposerInvocation.chat(ReferencePeer.other).apply(to: draft, replacing: token("@"))
        }
        #expect(draft.chatReferences.count == 4 && draft.text == "@" && draft.attachments.isEmpty)
    }

    @Test func preservesDraftAndPendingReferencesAcrossRecipientsAndRelaunch() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = ChatDraftShelf()
        shelf.bind(home: home)
        let main = ChatFixture.agent()
        let worker = ChatFixture.agent("worker")
        let source = shelf.drafts(for: main.target).draft
        source.chatReferences = [first, second]
        #expect(source.hasContent && source.text.isEmpty)
        let local = shelf.drafts(for: worker.target)
        local.draft.text = "Check it"
        local.draft.chatReferences = [second]
        try local.stage(ChatDelivery(id: "queued", text: "Check it", attachments: [], timestamp: .now,
                                     chatReferences: [second]), from: local.draft, replacing: nil)
        #expect(!local.draft.hasContent && source.chatReferences == [first, second])
        ChatDrafts.flushPendingWrites()
        let reopened = ChatDraftShelf()
        reopened.bind(home: home)
        #expect(reopened.drafts(for: main.target).draft.chatReferences == [first, second])
        let pending = reopened.drafts(for: worker.target)
        #expect(pending.deliveries.first?.chatReferences == [second])
        #expect(pending.transition("queued", from: [.uncertain], to: .failed))
        pending.restoreFailed("queued")
        #expect(pending.draft.chatReferences == [second] && pending.draft.text == "Check it")
        ChatDrafts.flushPendingWrites()
    }

    @Test func searchPaginatesAndRejectsWrongOwnerSelfDuplicatesAndOutdatedReplies() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ReferencePeer()
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let main = try #require(host.snapshot?.main)
        let worker = try #require(host.snapshot?.agents.last)
        let tools = ComposerTools()
        func search(_ text: String, agent: NativeAgent) async {
            tools.update(token(text))
            let request = ChatReferencePage.Search(host: host, agent: agent, token: tools.token, anchors: tools.chatAnchors)
            await tools.findChats(request, host: host, agent: agent, debounce: false)
        }
        #expect(HostOperation("search_chat_references", ordinary: 1).readOnly)
        await search("@", agent: main)
        #expect(tools.results.compactMap(\.chat) == [first, second])
        #expect(tools.nextChats == "older")
        tools.chatPage(older: true)
        await search("@", agent: main)
        #expect(tools.results.first?.chat == ReferencePeer.other)
        tools.chatPage(older: false)
        await search("@", agent: main)
        #expect(tools.results.compactMap(\.chat) == [first, second])
        for query in ["@duplicate", "@wrong", "@self"] {
            await search(query, agent: query == "@self" ? worker : main)
            #expect(tools.chatWarning != nil && tools.results.isEmpty)
        }
        await search("@empty", agent: main)
        #expect(tools.chatWarning == nil && tools.results.isEmpty)
        let pending = Task { await search("@slow", agent: main) }
        let deadline = ContinuousClock.now + .seconds(1)
        while await peer.queries.last != "slow", ContinuousClock.now < deadline { await Task.yield() }
        await search("@writer", agent: worker)
        await pending.value
        #expect(tools.results.compactMap(\.chat) == [second])
        #expect(tools.chatSearch?.target == worker.target)
        let drag = ChatReferenceDrop(id: first.id)
        #expect(drag.resolve(host: host, recipient: main) == first)
        #expect(drag.resolve(host: host, recipient: worker) == nil)
        #expect(ChatReferenceDrop(id: second.id).resolve(host: host, recipient: main) == nil)
        #expect(await peer.peer.writes.isEmpty)
    }

    @Test func theEditorAcceptsOnlyOneLocalChatRepresentation() throws {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        func write(_ data: [Data]) throws {
            let items = data.map { bytes in
                let item = NSPasteboardItem()
                item.setData(bytes, forType: ChatReferenceDrop.pasteboardType)
                return item
            }
            board.clearContents()
            try #require(board.writeObjects(items))
        }
        let valid = try JSONEncoder().encode(ChatReferenceDrop(id: first.id))
        try write([valid])
        #expect(ChatReferenceDrop.read(from: board, local: true)?.id == first.id)
        #expect(ChatReferenceDrop.read(from: board, local: false) == nil)
        try write([valid, valid])
        #expect(ChatReferenceDrop.read(from: board, local: true) == nil)
        try write([Data("broken".utf8)])
        #expect(ChatReferenceDrop.read(from: board, local: true) == nil)
        board.clearContents()
        try #require(board.setString(first.id, forType: .string))
        #expect(ChatReferenceDrop.read(from: board, local: true) == nil)
    }

    @Test func sameNameReferencesMatchThreadsWithoutConfusingTheirOpaqueAddresses() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        func worker(_ key: String, _ id: String?) -> NativeAgent {
            var agent = NativeAgent(target: ChatFixture.agent(key).target, name: "Dial", role: "researcher",
                                    provider: "codex", state: "completed", parentID: "main")
            if let id {
                agent.chatReference = ChatReference(id: id, name: "Dial", role: agent.role, sessionTitle: "Coffee timer",
                                                    state: agent.state, updatedAtMs: 3, currentSession: true)
            }
            return agent
        }
        let reset = worker("chat-ca3e", "opaque-one")
        let start = worker("chat-800e", "opaque-two")
        let workers = [reset, start, worker("chat-fa111", nil), worker("chat-ea111", "opaque-three")]
        let peer = ReferencePeer(initialRows: workers.compactMap(\.chatReference), workers: workers)
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let main = try #require(host.snapshot?.main)
        let tools = ComposerTools()
        func search(_ text: String, recipient: NativeAgent) async -> [ChatReference] {
            tools.update(token(text))
            let request = ChatReferencePage.Search(host: host, agent: recipient, token: tools.token, anchors: [])
            await tools.findChats(request, host: host, agent: recipient, debounce: false)
            return tools.results.compactMap(\.chat)
        }
        let rows = await search("@Dial", recipient: main)
        #expect(rows.map(\.title) == ["Dial · ca3e", "Dial · 800e", "Dial · ea111"])
        #expect(rows.map(\.id) == ["opaque-one", "opaque-two", "opaque-three"])
        #expect(rows.map(\.name) == ["Dial", "Dial", "Dial"])
        let dropped = ChatReferenceDrop(id: "opaque-one").resolve(host: host, recipient: main)
        #expect(dropped?.title == "Dial · ca3e")
        #expect(dropped?.id == rows.first?.id)
        #expect(await search("@ca3e", recipient: main).map(\.id) == ["opaque-one"])
        #expect(await search("@ca3e", recipient: reset).isEmpty)
        let full = "@Dial · ca3e"
        let mention = ComposerToken.edited(full, from: "", selection: NSRange(location: full.utf16.count, length: 0),
                                            continuing: nil)
        #expect(mention?.query == "Dial · ca3e")
        let draft = MessageDraft()
        draft.text = full
        try ComposerInvocation.chat(try #require(dropped)).apply(to: draft, replacing: mention)
        #expect(draft.text.isEmpty && draft.chatReferences.map(\.id) == ["opaque-one"])
        let stored = try JSONEncoder().encode(draft.chatReferences)
        let restored = try JSONDecoder().decode([ChatReference].self, from: stored)
        #expect(draft.chatReferences == restored)
        let snapshot = try PortfolioSnapshot(native: #require(host.snapshot), home: home)
        #expect(restored.first?.displayed(in: snapshot).title == "Dial · ca3e")
        #expect(second.labeled("ca3e").title == second.name)
        #expect(!String(decoding: stored, as: UTF8.self).contains("ca3e"))
        let filter = try #require(ChatReferencePage.Search(host: host, agent: main, token: nil,
                                                            anchors: [], filter: "Dial · 800e"))
        let exact = try await ChatReferencePage.read(filter, host: host, agent: main)
        #expect(exact.rows.map(\.id) == ["opaque-two"])
        #expect(await peer.peer.writes.isEmpty)
    }

    @Test func openPickerRefreshesAfterVerificationWithoutLosingSelectionOrWatchingEveryDelta() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = ComposerTools()
        tools.update(token("@"))
        func request(_ peer: ReferencePeer) async throws -> ChatReferencePage.Search {
            let host = NativeHostStore(home: home, transport: peer)
            await host.refresh()
            let main = try #require(host.snapshot?.main)
            let search = try #require(ChatReferencePage.Search(host: host, agent: main, token: tools.token, anchors: []))
            await tools.findChats(search, host: host, agent: main, debounce: false)
            #expect(await peer.peer.writes.isEmpty)
            return search
        }
        let unavailable = ReferencePeer(initialRows: [second, ReferencePeer.other], shareable: false, background: 1)
        let before = try await request(unavailable)
        tools.advance(1)
        #expect(tools.results[tools.highlight].chat == ReferencePeer.other)
        let delta = ReferencePeer(initialRows: [second, ReferencePeer.other], shareable: false, background: 1, cursor: 3)
        #expect(try await request(delta) == before)
        let verified = ReferencePeer(initialRows: [first, second, ReferencePeer.other], background: 1, cursor: 4)
        let after = try await request(verified)
        #expect(after != before)
        #expect(tools.results.first?.chat == first)
        #expect(tools.results[tools.highlight].chat == ReferencePeer.other)
        let hidden = ReferencePeer(initialRows: [first, second, ReferencePeer.other], background: 0, cursor: 5)
        #expect(try await request(hidden) != after)
    }

    @Test func mountedKeyboardClickEscapeAndRemovalNeverSend() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ReferencePeer()
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let main = try #require(host.snapshot?.main)
        for compact in [false, true] {
            let draft = MessageDraft()
            let content = MessageComposer(placeholder: "Message", editorID: "chat-composer",
                                          retainedDraft: draft, recipient: main, compact: compact) { _, _ in
                Issue.record("Choosing a chat must not send anything")
            }
            let mounted = Group {
                if compact {
                    VStack {
                        Spacer(minLength: 0)
                        ScrollView { content }.frame(height: 144).chatReferenceSurface()
                    }
                } else {
                    VStack { Spacer(minLength: 0); content }.chatReferenceSurface()
                }
            }
            let view = HostedView(mounted.environment(host).environment(\.accessibilityEnabled, true),
                                  width: compact ? 338 : 482, height: 436)
            defer { view.close() }
            func element(_ id: String) -> HostedWidgetElement? {
                view.widgetElements(scanVisibleContent: true).first { $0.id == id }
            }
            let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
            try #require(view.window.makeFirstResponder(field))
            let position = field.accessibilityFrame()
            field.insertText("Read @", replacementRange: field.selectedRange())
            try await view.wait(for: "two chats") { element("composer-chat-Writer") != nil }
            #expect(element("composer-chats-heading") != nil)
            #expect(abs(position.midY - field.accessibilityFrame().midY) < 1)
            let popup = try #require(element("composer-chat-Writer")?.frame)
            #expect(popup.minY >= field.accessibilityFrame().maxY)
            field.doCommand(by: #selector(NSResponder.moveDown(_:)))
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await view.wait(for: "older chat chip") { element("chat-reference-remove") != nil }
            #expect(draft.chatReferences == [second] && field.string == "Read ")
            field.insertText("@wr", replacementRange: field.selectedRange())
            try await view.wait(for: "chat options") { element("composer-chat-Writer") != nil }
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            #expect(AstraModalMonitor.route(escape))
            try await view.wait(for: "dismissed") { element("composer-chat-Writer") == nil }
            #expect(field.string == "Read @wr" && draft.chatReferences == [second])
            field.insertText("i", replacementRange: field.selectedRange())
            try await view.wait(for: "refined results") { element("composer-chat-Writer") != nil }
            let current = try #require(view.widgetElements().first {
                $0.id == "composer-chat-Writer" && $0.label.contains("Current")
            })
            try current.press()
            try await view.wait(for: "two selections") { draft.chatReferences.count == 2 }
            #expect(draft.chatReferences == [second, first])
            try #require(element("chat-reference-remove")).press()
            try await view.wait(for: "single selection") { draft.chatReferences.count == 1 }
            #expect(field.string == "Read ")
            #expect(view.window.firstResponder === field)
        }
        #expect(await peer.peer.writes.isEmpty)
    }

    @Test func referenceButtonKeepsSelectionFocusAndFooterGeometry() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ReferencePeer()
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let snapshot = try #require(host.snapshot)
        let primary = try #require(snapshot.main)
        let worker = try #require(snapshot.agents.last)
        #expect(AstraResources.icon("at-sign") != nil)
        for compact in [true, false] {
            let draft = MessageDraft()
            let original = "Before 📝 keep this sentence"
            draft.text = original
            let editorID = compact ? "chat-composer" : "worker-composer"
            let content = MessageComposer(placeholder: "Message", editorID: editorID,
                                          retainedDraft: draft, recipient: compact ? primary : worker,
                                          compact: compact) { _, _ in
                Issue.record("The chat button must never send")
            }
            let view = HostedView(VStack { Spacer(); content }.chatReferenceSurface()
                .environment(host).environment(\.accessibilityEnabled, true), width: 332, height: 470)
            defer { view.close() }
            func hits(_ id: String) -> [HostedWidgetElement] {
                view.widgetElements(scanVisibleContent: true).filter { $0.id == id }
            }
            let field = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == editorID })
            try #require(view.window.makeFirstResponder(field))
            let selection = (original as NSString).range(of: "keep this")
            field.setSelectedRange(selection)
            let anchor = field.accessibilityFrame()
            let button = try #require(hits(editorID + "-reference").first)
            let plus = try #require(hits(editorID + "-attach").first?.frame)
            let shape = try #require(button.frame)
            #expect(hits(editorID + "-reference").count == 1 && button.label == "Reference a chat")
            #expect(shape.minX >= plus.maxX && abs(shape.midY - plus.midY) < 1)
            try button.press()
            try await view.wait(for: "explicit chat results") { !hits("composer-chat-Writer").isEmpty }
            #expect(hits("composer-chats-heading").isEmpty)
            #expect(view.widgetElements(scanVisibleContent: true).contains { $0.label == "Older" })
            // The focused SwiftUI field temporarily exposes AppKit’s shared
            // field editor instead of its own accessibility identifier.
            try await view.wait(for: "focused chat search") {
                view.views(NSTextField.self).contains {
                    $0.placeholderString == "Search chats" && $0.currentEditor() === view.window.firstResponder
                }
            }
            #expect(draft.text == original && draft.chatReferences.isEmpty)
            #expect(abs(field.accessibilityFrame().midY - anchor.midY) < 1)
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            #expect(AstraModalMonitor.route(escape))
            try await view.wait(for: "Escape restored the original selection") {
                hits("composer-chat-Writer").isEmpty && view.window.firstResponder === field
                    && field.selectedRange() == selection
            }
            #expect(field.string == original && draft.text == original && !draft.busy)
            try #require(hits(editorID + "-reference").first).press()
            try await view.wait(for: "reopened chat results") { !hits("composer-chat-Writer").isEmpty }
            let expected: ChatReference
            if compact {
                expected = ReferencePeer.releases[1]
                try await view.wait(for: "search field takes typing") {
                    view.window.firstResponder is NSTextView && view.window.firstResponder !== field
                }
                let search = try #require(view.window.firstResponder as? NSTextView)
                search.insertText("Release No", replacementRange: search.selectedRange())
                try await view.wait(for: "multiword button search") {
                    !hits("composer-chat-Release Notes").isEmpty
                }
                #expect(hits("composer-chats-heading").isEmpty)
                search.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            } else {
                expected = second
                try #require(hits("composer-chat-Writer").first { $0.label.contains("Earlier") }).press()
            }
            try await view.wait(for: "focused draft with attached chat") {
                draft.chatReferences == [expected] && view.window.firstResponder === field
            }
            #expect(field.string == original && field.selectedRange() == selection && draft.text == original)
        }
        #expect(await peer.peer.writes.isEmpty)
    }

    @Test func homeDiscoveryLinkReceivesHitsAboveRecentReplies() async throws {
        let name = "HomeDiscovery." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let peer = ReferencePeer(initialRows: [], messages: [
            .init(id: "u1", role: "user", text: "First reply", status: "sent"),
            .init(id: "a1", role: "assistant", text: "Received: First reply", status: "sent"),
            .init(id: "u2", role: "user", text: "Resume here", status: "sent"),
            .init(id: "a2", role: "assistant", text: "Received: Resume here", status: "sent")
        ], needsDiscovery: true)
        let host = NativeHostStore(home: home, transport: peer)
        let delivery = Notices.Delivery(available: false, authorize: { false }, add: { _ in }, remove: { _ in })
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults, noticeDelivery: delivery,
                                  updates: HomebrewUpdateStore(tap: nil))
        await host.refresh()
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        let view = HostedView(shell, width: 860, height: 674)
        view.window.simulatesKeyWindow = true
        defer { view.close() }
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "chat-composer" }
        }
        try await view.wait(for: "Home composer") { editor()?.isEditable == true }
        let field = try #require(editor())
        field.insertText("Keep @oncall", replacementRange: field.selectedRange())
        let id = "composer-tool-discover"
        func link() -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id && $0.role == .link && $0.isEnabled }
        }
        // Require actual overlap without depending on font metrics to
        // put the link center on a particular side of the reply's edge.
        try await view.wait(for: "provider discovery above recent replies") {
            guard let frame = link()?.frame else { return false }
            // The lazy picker can omit its visible header from the navigation
            // tree when references arrive after tools. Hit-test the scroll content
            // for the same empty-result identifier, as in the other picker tests.
            guard view.widgetElements(scanVisibleContent: true).contains(where: { $0.id == "composer-chats-empty" })
            else { return false }
            let bounds = view.window.convertFromScreen(frame)
            return view.views(ChatMessageHitArea.Area.self).contains {
                $0.messageID == "a1" && $0.bounds.intersection($0.visibleRect).intersects($0.convert(bounds, from: nil))
            }
        }
        let frame = try #require(link()?.frame)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let hit = view.host.accessibilityHitTest(center) as AnyObject?
        #expect(hit?.accessibilityIdentifier?() == id)
        #expect(field.string == "Keep @oncall")
    }

    @Test func openingReferenceSearchTakesFocusFromTheWorkspaceAndThreadList() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await PanelFixture()
        defer { fixture.close() }
        let peer = ReferencePeer(initialRows: [first, second])
        let host = NativeHostStore(home: home, transport: peer)
        let workspace = Workspace(demo: false, host: host, github: fixture.reader,
                                  welcomeDefaults: fixture.defaults,
                                  noticeDelivery: .init(available: false, authorize: { false }, add: { _ in }, remove: { _ in }))
        await host.refresh()
        let main = try #require(host.snapshot?.main)
        let worker = try #require(host.snapshot?.agents.last)
        let draft = workspace.chat.drafts.drafts(for: main.target).draft
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .defaultAppStorage(fixture.defaults)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(shell, width: 964, height: 656)
        defer { view.close() }
        func button(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id && $0.isEnabled }
        }
        func openPicker() async throws -> NSTextView {
            try await view.wait(for: "reference action") { button("chat-composer-reference") != nil }
            try #require(button("chat-composer-reference")).press()
            // No click, Tab or makeFirstResponder on the newly mounted field.
            try await view.wait(for: "automatic search focus") {
                view.views(NSTextField.self).contains {
                    $0.placeholderString == "Search chats" && $0.currentEditor() === view.window.firstResponder
                }
            }
            return try #require(view.window.firstResponder as? NSTextView)
        }
        func editorFocused() -> Bool {
            (view.window.firstResponder as? NSTextView)?.accessibilityIdentifier() == "chat-composer"
        }
        try await view.wait(for: "initial Home editor") { editorFocused() }
        let homeSearch = try await openPicker()
        homeSearch.insertText("Writer", replacementRange: homeSearch.selectedRange())
        try await view.wait(for: "filtered Home results") {
            view.widgetElements(scanVisibleContent: true).contains { $0.id == "composer-chat-Writer" }
        }
        #expect(view.window.firstResponder === homeSearch && draft.text.isEmpty)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        try #require(AstraModalMonitor.route(escape))
        try await view.wait(for: "Home focus after Escape") { editorFocused() }
        workspace.showPrimaryChat()
        for (key, target) in [(PortfolioTask.key(for: worker.target), worker.target), (GraphModel.rootID, main.target)] {
            let id = "agent-thread-" + key
            try await view.wait(for: "thread selection") { button(id) != nil }
            try #require(button(id)).press()
            try await view.wait(for: "selected thread") { workspace.sheet?.agent?.node.hostAgent?.target == target }
        }
        try await view.wait(for: "main chat editor after switching") { editorFocused() }
        let search = try await openPicker()
        try await view.wait(for: "earlier session in menu") {
            view.widgetElements(scanVisibleContent: true).contains {
                $0.id == "composer-chat-Writer" && $0.label.contains("Earlier")
            }
        }
        #expect(view.window.firstResponder === search)
        let down = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window.windowNumber, context: nil, characters: "\u{f701}",
            charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
        view.window.sendEvent(down)
        search.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "attached chat and restored editor") {
            draft.chatReferences == [second] && editorFocused()
        }
        #expect(draft.text.isEmpty && !draft.busy)
        #expect(await peer.peer.writes.isEmpty)
    }

    @Test func compactPickerFitsWholeRowsAndScrollsToTheLastChoice() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let choices = [first, second] + ReferencePeer.releases
        for (height, visible) in [(440, 4), (260, 2)] {
            let rows = visible == 4 ? choices : choices + [ReferencePeer.other]
            let peer = ReferencePeer(initialRows: rows)
            let host = NativeHostStore(home: home, transport: peer)
            await host.refresh()
            let draft = MessageDraft()
            let main = try #require(host.snapshot?.main)
            // Mount only the dock as the popup surface, like Home.
            let dock = MessageComposer(placeholder: "Message", editorID: "chat-composer",
                                       retainedDraft: draft, recipient: main, compact: true) { _, _ in
                Issue.record("Choosing a chat must not send anything")
            }
            let view = HostedView(VStack { Spacer(); dock.chatReferenceSurface() }
                .environment(host).environment(\.accessibilityEnabled, true), width: 424, height: CGFloat(height))
            defer { view.close() }
            func result(_ id: String) -> HostedWidgetElement? {
                view.widgetElements(scanVisibleContent: true).first { $0.id == id }
            }
            try #require(result("chat-composer-reference")).press()
            let lastVisible = "composer-chat-" + choices[visible - 1].title
            try await view.wait(for: "visible results") { result(lastVisible) != nil }
            let popup = try #require(result("composer-suggestions")?.frame)
            let field = try #require(result("chat-composer")?.frame)
            let list = try #require(view.views(NSScrollView.self).first { $0.bounds.height >= 48 })
            let span = CGFloat(visible * 48 + (visible - 1) * 3)
            #expect(abs(list.bounds.height - span) < 1)
            let bounds = view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil))
            #expect(popup.minY >= field.maxY && popup.maxY <= bounds.maxY)
            let footer = try #require(view.widgetElements(scanVisibleContent: true).first {
                $0.value == "Read on demand, including new messages"
            }?.frame)
            #expect(footer.maxY <= list.accessibilityFrame().minY && footer.minY >= field.maxY)
            try await view.wait(for: "focused chat query") {
                view.views(NSTextField.self).contains {
                    $0.placeholderString == "Search chats" && $0.currentEditor() === view.window.firstResponder
                }
            }
            let search = try #require(view.window.firstResponder as? NSTextView)
            // Send actual arrows through the focused search field, including
            // upward wraparound and scrolling back down beyond the first page.
            func arrow(up: Bool) async throws {
                let text = up ? "\u{f700}" : "\u{f701}"
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: view.window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: up ? 126 : 125))
                view.window.sendEvent(event)
                await Task.yield()
            }
            if visible == rows.count {
                try await arrow(up: true)
            } else {
                for _ in rows.dropFirst() { try await arrow(up: false) }
            }
            let expected = try #require(rows.last)
            try await view.wait(for: "last visible choice") { result("composer-chat-" + expected.title) != nil }
            search.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await view.wait(for: "attached choice") { !draft.chatReferences.isEmpty }
            #expect(draft.chatReferences == [expected])
            #expect(await peer.peer.writes.isEmpty)
        }
    }

    @Test func multiwordQueryOwnsOnlyTheActiveRange() throws {
        let before = "🌍 例 — ", after = " ensuite 👩🏽‍💻"
        let other = ChatReference(id: "other", name: "Résumé déploiement", role: "reviewer", sessionTitle: "日本語",
                                  state: "idle", updatedAtMs: 0, currentSession: true)
        func edit(_ new: String, _ old: String, _ active: ComposerToken?, caret: String? = nil) -> ComposerToken? {
            let selection = NSRange(location: (before + (caret ?? new)).utf16.count, length: 0)
            return ComposerToken.edited(before + new + after, from: before + old + after,
                                        selection: selection, continuing: active)
        }
        let word = try #require(edit("@Résumé", "", nil))
        let phrase = try #require(edit("@Résumé dép", "@Résumé", word))
        let fixed = try #require(edit("@Résumé Dép", "@Résumé dép", phrase, caret: "@Résumé D"))
        #expect(fixed.chatPhrase && fixed.query == "Résumé Dép")
        #expect(edit("@Résumé Dép", "", nil) == fixed)
        let draft = MessageDraft()
        draft.text = before + "@Résumé Dép" + after
        #expect(throws: NativeHostError.self) { try ComposerInvocation.chat(first).apply(to: draft, replacing: fixed) }
        #expect(throws: NativeHostError.self) { try ComposerInvocation.request("@tool").apply(to: draft, replacing: fixed) }
        try ComposerInvocation.chat(other).apply(to: draft, replacing: fixed)
        #expect(draft.text == before + after && draft.chatReferences == [other])
        #expect(!fixed.contains(.init(location: 1, length: 0)))
        #expect(edit("@Résumé dép", "@Résumé", nil) == nil) // Escape
        for entry in ["@ ", "@Résumé  ", "@Résumé, now", "@Résumé\nnext", "mail@Résumé dép", "#tag @ word"] {
            #expect(edit(entry, "", nil) == nil)
        }
        #expect(edit("/use files", "/use", token("/use")) == nil)
        #expect(edit("$use files", "$use", token("$use")) == nil)
    }

    @Test func multiwordMenuNarrowsSamePrefixAndPreservesFollowingProse() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ReferencePeer()
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let main = try #require(host.snapshot?.main)
        let draft = MessageDraft()
        let prefix = "Check 👋 例 ", suffix = " before shipping."
        draft.text = prefix + suffix
        let content = MessageComposer(placeholder: "Message", editorID: "chat-composer",
                                      retainedDraft: draft, recipient: main) { _, _ in
            Issue.record("Search must not send")
        }
        let view = HostedView(VStack { Spacer(); content }.chatReferenceSurface()
            .environment(host).environment(\.accessibilityEnabled, true), width: 430, height: 440)
        defer { view.close() }
        func visible(_ id: String) -> Bool {
            view.widgetElements(scanVisibleContent: true).contains { $0.id == id }
        }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        try #require(view.window.makeFirstResponder(field))
        field.setSelectedRange(.init(location: prefix.utf16.count, length: 0))
        field.insertText("@Release", replacementRange: field.selectedRange())
        try await view.wait(for: "both release chats") {
            visible("composer-chat-Release Plan") && visible("composer-chat-Release Notes")
        }
        field.insertText(" ", replacementRange: field.selectedRange())
        field.insertText("No", replacementRange: field.selectedRange())
        try await view.wait(for: "narrowed to notes") {
            visible("composer-chat-Release Notes") && !visible("composer-chat-Release Plan")
        }
        field.setSelectedRange(.init(location: (prefix + "@Release ").utf16.count, length: 2))
        field.insertText("Pl", replacementRange: field.selectedRange())
        try await view.wait(for: "edited to plan") {
            visible("composer-chat-Release Plan") && !visible("composer-chat-Release Notes")
        }
        field.doCommand(by: #selector(NSResponder.insertTab(_:)))
        try await view.wait(for: "only the selected invocation was removed") {
            draft.chatReferences == [ReferencePeer.releases[0]] && field.string == prefix + suffix
        }
        #expect(field.selectedRange().location == prefix.utf16.count)
        field.insertText("@Release please", replacementRange: field.selectedRange())
        let deadline = ContinuousClock.now + .seconds(2)
        while await peer.queries.last != "Release please", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await peer.queries.last == "Release please")
        try await view.wait(for: "unmatched prose dismissed") { !visible("composer-suggestions") }
        #expect(field.string == prefix + "@Release please" + suffix)
        #expect(await peer.peer.writes.isEmpty)
    }

    @Test func explicitRetryPreservesTheReferenceAndTheNextDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ChatFixture.agent()
        let peer = DeliveryPeer([agent], failure: "invalid_state")
        let host = NativeHostStore(home: home, transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        let draft = chat.drafts.drafts(for: agent.target).draft
        draft.text = "Review"
        draft.chatReferences = [second]
        let attempt = try chat.enqueue("Review", attachments: [], target: agent.target, mode: "queue", from: draft)
        draft.text = "Next"
        draft.chatReferences = [first]
        await #expect(throws: NativeHostError.self) { try await attempt.value }
        let failure = try #require(chat.messages.first)
        #expect(failure.chatReferences == [second] && failure.localDelivery == .failed)
        chat.retry(failure, for: agent)
        let deadline = ContinuousClock.now + .seconds(2)
        while chat.messages.last?.localDelivery != .accepted, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(chat.messages.count == 1 && chat.messages.first?.id != failure.id)
        #expect(chat.messages.first?.chatReferences == [second])
        #expect(draft.text == "Next" && draft.chatReferences == [first])
        #expect(await peer.sends.count == 2)
        ChatDrafts.flushPendingWrites()
    }

    @Test func sendsOnlyOrderedIDsForQueueSteerReplayAndHeldEdit() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var main = ChatFixture.agent(canSteer: true)
        let held = NativeQueueItem(id: "held", text: "Draft", held: true, routed: false, clientMessageID: "original")
        main.queue = [held]
        main.messages = [.init(id: "old", role: "user", text: "Review", status: "completed")]
        main.chatReferences = ["original": [second], "old": [first]]
        let peer = ChatPeer(ChatFixture.projection([main]))
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let drafts = controller.drafts.drafts(for: main.target)
        let original = try #require(controller.messages.first { $0.id == "old" })
        #expect(original.chatReferences == [first])
        var changed = original
        changed.chatReferences = [second]
        #expect(!ChatReplay(original: original).matches(changed))
        drafts.beginEditing(held, chatReferences: main.references(for: held.clientMessageID))
        #expect(drafts.current.chatReferences == [second])
        try await controller.edit(held, target: main.target, text: "Changed", attachments: [], chatReferences: [first])
        try await controller.edit(held, target: main.target, text: "Clear", attachments: [], chatReferences: [])
        drafts.finishEditing(held.id)
        for mode in ["queue", "steer"] {
            drafts.draft.text = "Review"
            drafts.draft.chatReferences = [second, first]
            let send = try controller.enqueue("Review", attachments: [], target: main.target,
                                              mode: mode, from: drafts.draft)
            #expect(drafts.draft.chatReferences.isEmpty)
            #expect(controller.messages.last?.chatReferences == [second, first])
            try await send.value
        }
        try controller.replay(ChatReplay(original: original), to: main.target)
        let deadline = ContinuousClock.now + .seconds(2)
        while await peer.writes.count < 5, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["edit", "edit", "send", "send", "send"])
        #expect(writes.map(\.mode) == [nil, nil, "queue", "steer", "queue"])
        #expect(writes.map(\.chatReferenceIDs) == [["alpha"], nil, ["beta", "alpha"], ["beta", "alpha"], ["alpha"]])
        #expect(writes.map(\.text) == ["Changed", "Clear", "Review", "Review", "Review"])
        #expect(writes.allSatisfy { $0.attachments?.isEmpty == true })
        ChatDrafts.flushPendingWrites()
    }
}
