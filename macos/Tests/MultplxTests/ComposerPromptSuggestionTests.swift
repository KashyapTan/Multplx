import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct ComposerPromptSuggestionTests {
    private let suggestion = NativePromptSuggestion(id: "after-1", text: "Review 'café' and test --dry-run 🧭")

    private func recipient(_ role: String, working: Bool = false) -> NativeAgent {
        let name = role == "orchestrator" ? "main" : "worker"
        let state = working ? "busy" : "idle"
        var target = ChatFixture.agent(name, state: state, turn: working ? "turn" : nil).target
        if role == "worker" {
            target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "thread-fixture",
                                  taskID: "thread-fixture", attemptID: "a", generation: 3, revision: 2,
                                  executionID: "exec", sessionID: "individual", turnID: working ? "turn" : nil)
        }
        var agent = NativeAgent(target: target, name: name, role: role, provider: "codex", state: state)
        agent.promptSuggestion = suggestion
        agent.hasPendingEffects = working
        if working { agent.messages = [.init(id: "sent", role: "user", text: "Review this", status: "sent")] }
        return agent
    }

    private func projection(_ agent: NativeAgent) -> NativeHostSnapshot {
        let main = ChatFixture.agent(state: "idle", turn: nil)
        var snapshot = ChatFixture.projection(agent.target.taskID == "main" ? [agent] : [main, agent])
        snapshot.promptSuggestionsEnabled = true
        return snapshot
    }

    @Test func onDemandEligibilityUsesLastAnswerAndExpiresAfterTwoDays() throws {
        let now = Date(timeIntervalSince1970: 200000)
        for role in ["orchestrator", "worker", "researcher"] {
            var agent = recipient(role)
            agent.promptSuggestion = nil
            agent.messages = [.init(id: "done", role: "assistant", text: "Done", status: "completed", timestampMs: 27200000)]
            let key = ThreadSuggestions.Key(agent, snapshot: projection(agent), now: now)
            #expect(key != nil)
            let older = ThreadSuggestions.Key(agent, snapshot: projection(agent), now: now.addingTimeInterval(1))
            // Stream start can precede the completed reply by minutes.
            agent.promptReplyAtMs = 27_202_000
            let completed = ThreadSuggestions.Key(agent, snapshot: projection(agent), now: now.addingTimeInterval(1))
            #expect(completed?.timestamp == 27_202_000)
            agent.promptReplyAtMs = nil
            #expect((older != nil) == (role == "orchestrator"))
            agent.messages.append(.init(id: "next", role: "user", text: "Again", status: "sent"))
            #expect(ThreadSuggestions.Key(agent, snapshot: projection(agent), now: now) == nil)
        }
    }

    @Test func individualAndDelegatedRepliesHaveIndependentSuggestions() async throws {
        let store = ThreadSuggestions()
        let now = Date(timeIntervalSince1970: 200000)
        var keys: [ThreadSuggestions.Key] = []
        for role in ["worker", "researcher"] {
            var agent = recipient(role)
            agent.promptSuggestion = nil
            // Even the same provider message ID and timestamp can occur in separate sessions.
            agent.messages = [.init(id: "reply", role: "assistant", text: role, status: "completed", timestampMs: 200000000)]
            let key = try #require(ThreadSuggestions.Key(agent, snapshot: projection(agent), now: now))
            keys.append(key)
            await store.load(key) { "Follow up on \(role)?" }
        }
        #expect(keys[0].target.conversationID != keys[1].target.conversationID)
        #expect(store.values[keys[0]]?.text == "Follow up on worker?")
        #expect(store.values[keys[1]]?.text == "Follow up on researcher?")
    }

    @Test func completedMainReplyWithoutProviderHintIsSharedByBothComposers() async throws {
        var agent = recipient("orchestrator")
        agent.promptSuggestion = nil
        agent.messages = [.init(id: "reply", role: "assistant", text: "Review finished", status: "completed", timestampMs: 1)]
        let snapshot = projection(agent)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let controller = ChatController()
        let old = try #require(ThreadSuggestions.Key(agent, snapshot: snapshot))
        await peer.predict("Which cases should we add before shipping the new invoice calculation? Please include the partial payment case.")
        controller.bind(host: host)
        await host.refresh()
        let view = HostedView(VStack {
            PromptHome(controller: controller)
            NativeChatConversation(controller: controller, agent: agent, writable: true, inChatModal: true)
        }.environment(host), width: 740, height: 620)
        defer { view.close() }
        try await view.wait(for: "shared provider follow-up") {
            let fields = view.views(NSTextView.self).filter(\.isEditable)
            guard fields.count == 2, let hint = controller.threadSuggestions.values.values.first else { return false }
            return fields.allSatisfy { $0.accessibilityHelp()?.contains(hint.text) == true }
        }
        #expect(await peer.predictionReads == ["reply"])
        #expect(controller.threadSuggestions.values.count == 1)
        agent.messages.append(.init(id: "next", role: "assistant", text: "Tests passed", status: "completed", timestampMs: 2))
        let next = try #require(ThreadSuggestions.Key(agent, snapshot: projection(agent)))
        #expect(next != old)
        agent.promptSuggestion = suggestion
        #expect(ThreadSuggestions.Key(agent, snapshot: projection(agent)) == nil)
        #expect(await peer.writes.isEmpty)
    }

    @Test func cursorPreparesOnlyMainAndTheOpenChatWithoutPredictingEarly() async throws {
        let main = ChatFixture.agent(provider: "cursor")
        let worker = ChatFixture.agent("worker", provider: "cursor")
        let other = ChatFixture.agent("hidden", provider: "cursor")
        var snapshot = ChatFixture.projection([main, worker, other])
        let cursor = NativeProviderInfo(id: "cursor", state: "connected", models: ["test-model"],
                                        account: "fixture", version: "2026.12.29-c9d2c23", authSource: "cli",
                                        supportsCLILogin: true, requiresPlanConsent: true, planApproved: true)
        snapshot.providers = [cursor]
        snapshot.promptSuggestionsEnabled = true
        let (controller, peer) = try await ChatFixture.open(snapshot)
        let host = try #require(controller.host)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let view = HostedView(VStack {
            PromptHome(controller: controller)
            ChatQueueComposer(controller: controller, agent: worker, canSend: true,
                              onDraftStateChanged: { _ in }, inChatModal: true)
        }.environment(host), width: 620, height: 360)
        defer { view.close() }
        for _ in 0..<60 where await peer.preparations.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let processed = await peer.preparations.sorted()
        #expect(ThreadSuggestions.preparationTarget(main, snapshot: snapshot) == main.target)
        #expect(ThreadSuggestions.preparationTarget(worker, snapshot: snapshot) == worker.target)
        #expect(processed == ["main", "worker"])
        #expect(await peer.predictionReads.isEmpty)
        #expect(await peer.writes.isEmpty)
    }

    @Test func mainPredictsEvenWhenNoComposerIsMounted() async throws {
        var main = recipient("orchestrator")
        main.promptSuggestion = nil
        main.messages = [.init(id: "settled", role: "assistant", text: "Tests passed", status: "completed", timestampMs: 1)]
        var worker = recipient("worker")
        worker.promptSuggestion = nil
        worker.messages = [.init(id: "background", role: "assistant", text: "Also done", status: "completed",
                                timestampMs: UInt64(Date.now.timeIntervalSince1970 * 1000))]
        var snapshot = projection(main)
        snapshot.agents.append(worker)
        let (controller, peer) = try await ChatFixture.open(snapshot)
        let host = try #require(controller.host)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        for _ in 0..<25 where await peer.predictionReads.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await peer.predictionReads == ["settled"])
        #expect(await peer.writes.isEmpty)
    }

    @Test func dismissalBelongsToTheReplyAcrossGraphAndChat() async throws {
        let main = recipient("orchestrator")
        let (controller, peer) = try await ChatFixture.open(projection(main))
        let host = try #require(controller.host)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let view = HostedView(VStack {
            PromptHome(controller: controller)
            ChatQueueComposer(controller: controller, agent: main, canSend: true,
                              onDraftStateChanged: { _ in }, inChatModal: true)
        }.environment(host), width: 620, height: 360)
        defer { view.close() }
        let editors = view.views(NSTextView.self).filter(\.isEditable)
        try #require(editors.count == 2)
        try await view.wait(for: "shared hint") { editors.allSatisfy { $0.accessibilityHelp()?.contains(suggestion.text) == true } }
        #expect(view.window.makeFirstResponder(editors[0]))
        editors[0].doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await view.wait(for: "both composers dismissed") {
            editors.allSatisfy { $0.accessibilityHelp()?.contains(suggestion.text) != true }
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test func rightArrowInSideChatAcceptsOnlyItsOwnReplyAndUndoRestoresIt() async throws {
        let main = recipient("orchestrator")
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "side",
                                  taskID: "side_chat", attemptID: "a", generation: 1, revision: 1,
                                  executionID: "exec-side", sessionID: "session-side", turnID: nil)
        var side = NativeAgent(target: target, name: "Question", role: "side_chat",
                               provider: "codex", state: "idle", parentID: main.id)
        side.messages = [.init(id: "answer", role: "assistant", text: "Expired links", status: "completed",
                               timestampMs: UInt64(Date.now.timeIntervalSince1970 * 1000))]
        var snapshot = projection(main)
        snapshot.sideChats = [side]
        let (controller, peer) = try await ChatFixture.open(snapshot)
        let host = try #require(controller.host)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let prompt = "Can you add a test for expired links?"
        await peer.predict(prompt)
        let view = HostedView(ChatQueueComposer(controller: controller, agent: side, canSend: true,
                                               onDraftStateChanged: { _ in }).environment(host), width: 424, height: 150)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        try await view.wait(for: "side suggestion") { field.accessibilityHelp()?.contains(prompt) == true }
        #expect(view.window.makeFirstResponder(field))
        field.doCommand(by: #selector(NSResponder.moveRight(_:)))
        try #require(field.string == prompt)
        try await view.wait(for: "accepted draft rendered") { field.accessibilityHelp()?.contains(prompt) != true }
        try performEdit("undo:", in: field)
        let draft = controller.drafts.drafts(for: target).draft
        try #require(field.string.isEmpty && draft.text.isEmpty)
        try await view.wait(for: "undo restores hint") { field.accessibilityHelp()?.contains(prompt) == true }
        try performEdit("redo:", in: field)
        #expect(field.string == prompt && draft.text == prompt)
        #expect(controller.drafts.drafts(for: main.target).draft.text.isEmpty)
        #expect(await peer.predictionReads == ["answer"])
        #expect(await peer.writes.isEmpty)
    }

    @Test func silenceIsCachedAndLongDraftsUseSentenceBoundaries() async throws {
        var agent = recipient("orchestrator")
        agent.promptSuggestion = nil
        agent.messages = [.init(id: "done", role: "assistant", text: "Done", status: "completed", timestampMs: 1)]
        let key = try #require(ThreadSuggestions.Key(agent, snapshot: projection(agent)))
        let store = ThreadSuggestions()
        await store.load(key) { nil }
        await store.load(key) { Issue.record("Must not resample a silent result"); return nil }
        #expect(store.values.isEmpty)
        let prompt = "Compare all the cases we just discussed against the release branch. Include missing tax fields. Which cases still fail?"
        #expect(ComposerPromptSuggestion.isDisplayable(prompt))
        #expect(!ComposerPromptSuggestion.isDisplayable(prompt + " Add a test."))
    }

    @Test func optionalWireValueRequiresOptInAndTheExactConversation() throws {
        let agent = recipient("researcher")
        let snapshot = projection(agent)
        let data = try JSONEncoder().encode(snapshot)
        let wire = String(decoding: data, as: UTF8.self)
        #expect(wire.contains("\"prompt_suggestions_enabled\":true"))
        #expect(wire.contains("\"prompt_suggestion\":"))
        let decoded = try JSONDecoder().decode(NativeHostSnapshot.self, from: data)
        let hint = try #require(ComposerPromptSuggestion(agent: agent, snapshot: decoded))
        #expect(hint.target == agent.target)
        #expect(hint.text == suggestion.text)
        let legacy = ChatFixture.projection([ChatFixture.agent()])
        let older = try JSONDecoder().decode(NativeHostSnapshot.self, from: JSONEncoder().encode(legacy))
        #expect(older.promptSuggestionsEnabled == nil && older.main?.promptSuggestion == nil)
        var changed = snapshot
        changed.promptSuggestionsEnabled = false
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: changed) == nil)
        changed = snapshot
        changed.providers[0].account = "other"
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: changed) != hint)
        changed = snapshot
        changed.agents[1].paused = true
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: changed) == nil)
        changed = snapshot
        changed.agents[1].promptSuggestion = .init(id: "after-2", text: suggestion.text)
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: changed) == nil)
        let switched = recipient("coordinator")
        #expect(ComposerPromptSuggestion(agent: switched, snapshot: snapshot) == nil)
        var active = ChatFixture.agent("worker")
        active.promptSuggestion = suggestion
        active.hasPendingEffects = true
        #expect(ComposerPromptSuggestion(agent: active, snapshot: projection(active)) == nil)
        changed = snapshot
        changed.agents[1].hasPendingEffects = true
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: changed) == nil)
        changed = snapshot
        changed.agents[1].actualModel = "another-model"
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: changed) == nil)
        changed = snapshot
        for status in ["pending", "saved", "sent", "uncertain", "unavailable", "unknown", "answered", "superseded"] {
            changed.questions = [.init(id: "question", target: agent.target, kind: "question", text: "Continue?",
                                       status: status)]
            let resolved = status == "answered" || status == "superseded"
            #expect((ComposerPromptSuggestion(agent: agent, snapshot: changed) != nil) == resolved)
        }
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: projection(active)) == nil)
        #expect(ComposerPromptSuggestion(agent: active, snapshot: snapshot) == nil)
        var unbound = ChatFixture.agent("worker", state: "busy", turn: nil)
        unbound.promptSuggestion = suggestion
        #expect(ComposerPromptSuggestion(agent: unbound, snapshot: projection(unbound)) == nil)
        let blank = ["", "  ", "line\nbreak", "a\tb", "hidden\u{202E}direction", "a\u{2069}b",
                     "x\u{2028}y", String(repeating: "é", count: 513)]
        for value in blank { #expect(!ComposerPromptSuggestion.isDisplayable(value)) }
        #expect(ComposerPromptSuggestion.isDisplayable(String(repeating: "é", count: 512)))
    }

    @Test func providerSuggestionNeverEntersTheOfflineArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = NativeHostCache(home: root.appending(path: "Workspace"))
        await cache.save(projection(recipient("orchestrator")))
        let data = try Data(contentsOf: root.appending(path: "History/last-workspace.json"))
        #expect(!String(decoding: data, as: UTF8.self).contains("prompt_suggestion"))
        let saved = await cache.load()
        #expect(saved?.main != nil && saved?.main?.promptSuggestion == nil)
    }

    @Test(arguments: ["home", "orchestrator", "worker", "coordinator", "researcher"], [false, true])
    func tabInsertsExactlyOneEditableDraftWithoutSending(_ surface: String, _ working: Bool) async throws {
        let home = surface == "home"
        let agent = recipient(home ? "orchestrator" : surface, working: working)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ChatPeer(projection(agent))
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let drafts = controller.drafts.drafts(for: agent.target)
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                               onDraftStateChanged: { _ in }, compact: home,
                                               stopTarget: home ? agent.target : nil, inChatModal: !home)
            .environment(host).environment(\.accessibilityEnabled, true), width: 424, height: 150)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        if working {
            #expect(field.accessibilityHelp()?.contains(suggestion.text) != true)
            return
        }
        try await view.wait(for: "optional suggestion") { field.accessibilityHelp()?.contains(suggestion.text) == true }
        #expect(field.string.isEmpty && !drafts.draft.hasContent)
        #expect(view.window.makeFirstResponder(field))
        let tab = #selector(NSResponder.insertTab(_:))
        if surface == "worker" { #expect(agent.isIndividual) }
        view.window.simulatesKeyWindow = true
        let key = try tabKey(in: view.window)
        view.window.sendEvent(key)
        field.keyDown(with: try tabKey(in: view.window, repeated: true))
        #expect(field.string == suggestion.text)
        #expect(field.selectedRange() == NSRange(location: suggestion.text.utf16.count, length: 0))
        #expect(drafts.draft.text == suggestion.text && !drafts.draft.sending)
        #expect(view.window.firstResponder === field)
        try await view.wait(for: "accepted draft rendered") { field.accessibilityHelp()?.contains(suggestion.text) != true }
        try performEdit("undo:", in: field)
        try #require(field.string.isEmpty && drafts.draft.text.isEmpty)
        try await view.wait(for: "undo restores prediction") { field.accessibilityHelp()?.contains(suggestion.text) == true }
        try performEdit("redo:", in: field)
        #expect(field.string == suggestion.text && drafts.draft.text == suggestion.text)
        field.insertText("!", replacementRange: field.selectedRange())
        #expect(drafts.draft.text == suggestion.text + "!")
        field.insertText("", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
        try await view.wait(for: "clear restores the same suggestion") {
            field.string.isEmpty && field.accessibilityHelp()?.contains(suggestion.text) == true
        }
        field.doCommand(by: tab)
        #expect(drafts.deliveries.isEmpty && drafts.draft.text == suggestion.text)
        #expect(await peer.writes.isEmpty)
    }

    // Start at the first responder, as the Edit menu does. Calling the
    // private undo manager directly would bypass command routing.
    private func performEdit(_ name: String, in field: NSTextView) throws {
        try #require(field.window?.firstResponder === field)
        let action = NSSelectorFromString(name)
        let item = NSMenuItem(title: name, action: action, keyEquivalent: "")
        try #require(field.validateUserInterfaceItem(item))
        try #require(field.tryToPerform(action, with: item))
    }

    private func tabKey(in window: NSWindow, repeated: Bool = false,
                        modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: repeated, keyCode: 48))
    }

    @Test(arguments: ["home", "orchestrator", "worker", "researcher"], [false, true])
    func visibleTabKeyInsertsLongSuggestionInItsOwnConversation(_ surface: String, _ dark: Bool) async throws {
        let home = surface == "home"
        var agent = recipient(home ? "orchestrator" : surface)
        let text = "Check the documentation covering configuration and implementation requirements before release. Compare it with the existing tests. Which edge cases still need coverage?"
        agent.promptSuggestion = .init(id: "offer", text: text)
        var snapshot = projection(agent)
        if !home && surface != "orchestrator" {
            snapshot.agents[0].promptSuggestion = .init(id: "separate", text: "Different conversation")
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "Suggestion.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        let portfolio = try #require(workspace.store.snapshot)
        let view = HostedView(Group {
            if home {
                OrbitHomeChat(workspace: workspace, snapshot: portfolio, hasDraft: .constant(false))
            } else {
                NativeChatConversation(controller: workspace.chat, agent: agent, writable: true, inChatModal: true)
            }
        }.environment(host).defaultAppStorage(defaults).environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.accessibilityEnabled, true),
            width: home ? ComposerMetrics.homeWidth : 740, height: 320)
        defer { view.close() }
        view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.window.simulatesKeyWindow = true
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        try await view.wait(for: "live hint") { field.accessibilityHelp()?.contains(text) == true }
        let scroll = try #require(field.enclosingScrollView)
        let button = try #require(view.widgetElements().first { $0.id == "composer-insert-suggestion" })
        #expect(button.role == .button && button.label == "Insert suggested prompt" && button.isEnabled)
        let frame = view.host.convert(view.window.convertFromScreen(try #require(button.frame)), from: nil)
        let rect = scroll.convert(scroll.bounds, to: view.host)
        #expect(rect.insetBy(dx: -1, dy: -1).contains(frame))
        #expect(frame.width >= 40 && frame.height >= ComposerMetrics.minimumEditorHeight)
        try view.click(CGPoint(x: frame.midX, y: frame.midY))
        let drafts = workspace.chat.drafts.drafts(for: agent.target)
        try await view.wait(for: "Tab click to insert without sending") {
            field.string == text && drafts.draft.text == text && view.window.firstResponder === field
        }
        #expect(drafts.deliveries.isEmpty)
        if agent.target.taskID != "main" {
            let main = workspace.chat.drafts.drafts(for: snapshot.main?.target)
            #expect(main.draft.text.isEmpty)
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [true, false])
    func approvedWidgetDraftIsOneUndoableEditWithoutSending(home: Bool) async throws {
        let agent = recipient("orchestrator")
        let (controller, peer) = try await ChatFixture.open(projection(agent))
        let host = try #require(controller.host)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let drafts = controller.drafts.drafts(for: agent.target)
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                                onDraftStateChanged: { _ in }, compact: home,
                                                stopTarget: home ? agent.target : nil, inChatModal: !home)
            .environment(host), width: 540, height: 150)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        let text = "Review the chart\n📈"
        try #require(view.window.makeFirstResponder(nil))
        let review = NSWindow(contentRect: .init(x: 0, y: 0, width: 280, height: 126),
                              styleMask: [.titled], backing: .buffered, defer: false)
        review.alphaValue = 0
        review.ignoresMouseEvents = true
        view.window.beginSheet(review, completionHandler: nil)
        defer { if review.sheetParent != nil { view.window.endSheet(review) } }
        try #require(WidgetReviewAction.draft(text).insert(into: drafts))
        try await view.wait(for: "approved text") { field.string == text }
        #expect(view.window.firstResponder !== field)
        view.window.endSheet(review)
        try await view.wait(for: "ready to undo without clicking the editor") {
            view.window.attachedSheet == nil && view.window.firstResponder === field
        }
        try performEdit("undo:", in: field)
        #expect(field.string.isEmpty && drafts.draft.text.isEmpty)
        try performEdit("redo:", in: field)
        #expect(field.string == text && drafts.draft.text == text)
        field.insertText(" now", replacementRange: field.selectedRange())
        #expect(drafts.draft.text == text + " now" && !drafts.draft.isWidgetDraft)
        try performEdit("undo:", in: field)
        #expect(field.string == text && drafts.draft.text == text)
        try performEdit("undo:", in: field)
        #expect(field.string.isEmpty && drafts.draft.text.isEmpty)
        try performEdit("redo:", in: field)
        #expect(field.string == text && drafts.draft.text == text)
        try performEdit("redo:", in: field)
        #expect(field.string == text + " now" && drafts.draft.text == text + " now")
        #expect(await peer.writes.isEmpty)
    }

    @Test func backgroundHomeCannotTakeFocusFromAnotherConversation() async throws {
        let main = recipient("orchestrator")
        let (controller, _) = try await ChatFixture.open(projection(main))
        let host = try #require(controller.host)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let drafts = controller.drafts.drafts(for: main.target)
        let active = MessageDraft()
        let view = HostedView(VStack {
            ChatQueueComposer(controller: controller, agent: main, canSend: true,
                              onDraftStateChanged: { _ in }, compact: true)
                .disabled(true)
            MessageComposer(placeholder: "Another chat", editorID: "other", retainedDraft: active) { _, _ in }
        }.environment(host), width: 540, height: 230)
        defer { view.close() }
        let field = try #require(view.views(ComposerPasteEditor.self).first { $0.accessibilityIdentifier() == "other" })
        try #require(view.window.makeFirstResponder(field))
        try #require(WidgetReviewAction.draft("Main draft").insert(into: drafts))
        try await view.wait(for: "covered draft populated") {
            view.views(ComposerPasteEditor.self).contains { !$0.isEditable && $0.string == "Main draft" }
        }
        await Task.yield()
        #expect(view.window.firstResponder === field)
        #expect(active.text.isEmpty)
    }

    @Test(arguments: [true, false])
    func rejectedImportWarningClearsWhenCorrectingTheDraft(remove: Bool) async throws {
        let agent = recipient("orchestrator")
        let (controller, peer) = try await ChatFixture.open(projection(agent))
        let host = try #require(controller.host)
        let root = host.home.deletingLastPathComponent()
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let draft = controller.drafts.drafts(for: agent.target).draft
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                                onDraftStateChanged: { _ in }, compact: remove)
            .environment(host), width: 550, height: 205)
        defer { view.close() }
        let field = try #require(view.views(ComposerPasteEditor.self).first { $0.isEditable })
        let note = root.appending(path: "small.txt"), large = root.appending(path: "large.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("notes".utf8).write(to: note)
        try Data(repeating: 97, count: 512 * 1024 + 1).write(to: large)
        try await view.wait(for: "mounted editor") { field.window != nil && field.onAttachments != nil }
        field.onAttachments?([.file(note), .file(large)])
        try await view.wait(for: "one valid file retained") {
            !draft.importing && draft.attachments.count == 1 && draft.error == ChatAttachmentError.limit.localizedDescription
        }
        if remove {
            draft.attachments.removeAll()
        } else {
            draft.text = "Check the small file"
        }
        #expect(draft.error == nil)
        draft.showSendError(ChatFailure.uncertain("Check delivery"))
        draft.text += "!"
        draft.attachments.removeAll()
        #expect(draft.error == "Check delivery")
        #expect(await peer.writes.isEmpty)
    }

    @Test func undoBelongsOnlyToTheFocusedCurrentDraft() async throws {
        let agent = recipient("orchestrator")
        let (controller, peer) = try await ChatFixture.open(projection(agent))
        let host = try #require(controller.host)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let draft = controller.drafts.drafts(for: agent.target).draft
        let view = HostedView(ChatQueueComposer(controller: controller, agent: agent, canSend: true,
                                                onDraftStateChanged: { _ in }).environment(host),
                              width: 540, height: 150)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        let undo = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "")
        try #require(view.window.makeFirstResponder(field))
        field.insertText("A previous draft", replacementRange: field.selectedRange())
        try await view.wait(for: "typed edit") { field.validateUserInterfaceItem(undo) }
        try #require(view.window.makeFirstResponder(nil))
        #expect(!field.validateUserInterfaceItem(undo))
        try #require(view.window.makeFirstResponder(field))
        #expect(field.validateUserInterfaceItem(undo))
        draft.text = "New"
        try await view.wait(for: "external draft replacement") { field.string == "New" }
        #expect(!field.validateUserInterfaceItem(undo))
        #expect(field.undoManager?.canUndo == false)
        #expect(await peer.writes.isEmpty)
    }

    @Test func focusAndMarkedTextRetainTabAndEscape() async throws {
        let agent = recipient("orchestrator")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ChatPeer(projection(agent))
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        await host.refresh()
        let draft = MessageDraft()
        let view = HostedView(MessageComposer(placeholder: "Message", editorID: "composer",
                                               retainedDraft: draft, recipient: agent, canSuggest: { true }) { _, _ in
            Issue.record("Input method interaction sent a message")
        }.environment(host), width: 424, height: 140)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        try await view.wait(for: "ghost") { field.accessibilityHelp()?.contains(suggestion.text) == true }
        #expect(view.window.makeFirstResponder(nil))
        let tab = #selector(NSResponder.insertTab(_:))
        #expect(field.delegate?.textView?(field, doCommandBy: tab) == false)
        #expect(!field.performKeyEquivalent(with: try tabKey(in: view.window)))
        #expect(view.window.makeFirstResponder(field))
        #expect(!field.performKeyEquivalent(with: try tabKey(in: view.window, modifiers: .shift)))
        #expect(!field.performKeyEquivalent(with: try tabKey(in: view.window, repeated: true)))
        field.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                            replacementRange: NSRange(location: 0, length: 0))
        #expect(field.hasMarkedText())
        let undo = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "")
        #expect(!field.validateUserInterfaceItem(undo))
        #expect(!field.performKeyEquivalent(with: try tabKey(in: view.window)))
        #expect(field.delegate?.textView?(field, doCommandBy: tab) == false)
        let escape = #selector(NSResponder.cancelOperation(_:))
        #expect(field.delegate?.textView?(field, doCommandBy: escape) == false)
        #expect(field.string == "仮")
        field.unmarkText()
        #expect(await peer.writes.isEmpty)
    }

    @Test func realDraftAndPopoverWinThenEscapeDismissesOnlyTheHint() async throws {
        let agent = recipient("orchestrator")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ChatPeer(projection(agent))
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        await host.refresh()
        let draft = MessageDraft()
        draft.text = "Literal draft"
        let view = HostedView(MessageComposer(placeholder: "Message", editorID: "composer",
                                               retainedDraft: draft, recipient: agent, canSuggest: { true }) { _, _ in
            Issue.record("A suggestion should never send")
        }.environment(host), width: 424, height: 180)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        #expect(view.window.makeFirstResponder(field))
        let tab = #selector(NSResponder.insertTab(_:))
        #expect(field.delegate?.textView?(field, doCommandBy: tab) == false)
        #expect(field.string == draft.text && field.accessibilityHelp()?.contains(suggestion.text) != true)
        draft.text = ""
        try await view.wait(for: "empty field") { field.accessibilityHelp()?.contains(suggestion.text) == true }
        // Revalidate at the key event, even before SwiftUI repaints the field.
        draft.attachments = [ChatAttachment(reference: "attached")]
        #expect(field.delegate?.textView?(field, doCommandBy: tab) == false)
        #expect(!field.performKeyEquivalent(with: try tabKey(in: view.window)))
        draft.attachments.removeAll()
        let modal = AstraModalMonitor(.overlay)
        var closes = 0
        modal.close = { closes += 1 }
        modal.attach(to: view.window)
        defer { modal.attach(to: nil) }
        let menu = AstraModalMonitor(.popover)
        menu.attach(to: view.window)
        defer { menu.attach(to: nil) }
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        #expect(field.delegate?.textView?(field, doCommandBy: tab) == false)
        #expect(!field.performKeyEquivalent(with: try tabKey(in: view.window)))
        #expect(AstraModalMonitor.route(escape))
        #expect(field.accessibilityHelp()?.contains(suggestion.text) == true)
        menu.attach(to: nil)
        #expect(AstraModalMonitor.route(escape))
        #expect(closes == 0)
        #expect(AstraModalMonitor.route(escape))
        #expect(closes == 1)
        #expect(field.string.isEmpty && !draft.hasContent)
        #expect(await peer.writes.isEmpty)
    }
}

/// Project a real Send ID back into the live user row while it is still
/// accepted locally. The offer can arrive independently of the Send receipt.
private actor PromptTurnPeer: NativeHostTransport {
    var working: NativeAgent
    private var current: NativeAgent
    private var cursor: UInt64 = 1
    private(set) var sends: [ChatPeer.Write] = []

    init(working: NativeAgent) {
        self.working = working
        let initial = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "main",
                                   taskID: "main", attemptID: "a", generation: 3, revision: 2,
                                   executionID: "before", sessionID: nil, turnID: nil)
        current = NativeAgent(target: initial, name: "main", role: "orchestrator", provider: "codex", state: "idle")
    }

    func reveal(settled: NativeAgent? = nil) {
        if let settled, let send = sends.last {
            current = settled
            current.messages = [
                .init(id: send.id, role: "user", text: send.text ?? "", status: "completed"),
                .init(id: "exec:reply", role: "assistant", text: "OK", status: "completed")
            ]
        }
        current.promptSuggestion = working.promptSuggestion
        cursor += 1
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Header: Decodable { let op: String }
        struct Frame: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        switch try JSONDecoder().decode(Header.self, from: request).op {
        case "hello", "snapshot":
            var projection = ChatFixture.projection([current], cursor: cursor)
            projection.promptSuggestionsEnabled = true
            return try JSONEncoder().encode(Frame(id: id, snapshot: projection))
        case "send":
            let send = try JSONDecoder().decode(ChatPeer.Write.self, from: request)
            sends.append(send)
            current = working
            current.promptSuggestion = nil
            current.messages = [.init(id: send.id, role: "user", text: send.text ?? "", status: "sent")]
            cursor += 1
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "receipt", "id": id, "cursor": cursor, "status": "sent", "message": "Sent"
            ])
        default: throw NativeHostError.invalidFrame
        }
    }
}

private struct PromptHome: View {
    @ObservedObject var controller: ChatController
    var body: some View {
        if let agent = controller.main {
            ChatQueueComposer(controller: controller, agent: agent, canSend: controller.canDisplaySend(agent),
                              onDraftStateChanged: { _ in }, compact: true, stopTarget: agent.target)
        }
    }
}

extension ComposerPromptSuggestionTests {
    @Test(arguments: ["type", "paste", "late", "accept", "settled"])
    func emptyHomeThenDirectSendAndLiveOffer(_ action: String) async throws {
        let agent = recipient("orchestrator", working: true)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = PromptTurnPeer(working: agent)
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        let view = HostedView(PromptHome(controller: controller).environment(host)
            .environment(\.accessibilityEnabled, true), width: 424, height: 150)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        func offered() -> Bool { field.accessibilityHelp()?.contains(suggestion.text) == true }
        #expect(field.accessibilityLabel() == "Message the orchestrator")
        #expect(field.string.isEmpty && !offered())
        try #require(view.window.makeFirstResponder(field))
        field.insertText("Review this", replacementRange: field.selectedRange())
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        let drafts = controller.drafts.drafts(for: agent.target)
        try await view.wait(for: "real sent row and active turn") {
            controller.main?.state == "busy" && drafts.deliveries.first?.state == .accepted && field.string.isEmpty
        }
        #expect(!offered())
        if action == "late" { field.insertText("NEW", replacementRange: field.selectedRange()) }
        await peer.reveal()
        await host.refresh()
        try await view.wait(for: "provider hint received") { controller.main?.promptSuggestion == suggestion }
        #expect(!offered())
        await peer.reveal(settled: recipient("orchestrator"))
        await host.refresh()
        try await view.wait(for: "verified completion") { controller.main?.target.turnID == nil }
        let tab = #selector(NSResponder.insertTab(_:))
        if action != "late" {
            try await view.wait(for: "suggestion after exit") { offered() }
            #expect(field.string.isEmpty && !drafts.draft.hasContent)
        }
        switch action {
        case "type": field.insertText("NEW", replacementRange: field.selectedRange())
        case "paste":
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try #require(board.setString("NEW", forType: .string))
            try #require(field.readSelection(from: board, type: .string))
        case "accept": field.doCommand(by: tab)
        case "settled":
            #expect(drafts.deliveries.isEmpty && controller.main?.target.turnID == nil)
            view.window.simulatesKeyWindow = true
            view.window.sendEvent(try tabKey(in: view.window))
        default: break
        }
        let expected = action == "accept" || action == "settled" ? suggestion.text : "NEW"
        try await view.wait(for: "editable draft only") {
            !offered() && field.string == expected && drafts.draft.text == expected
        }
        field.insertText("", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
        try await view.wait(for: "restored hint") { offered() && field.string.isEmpty }
        field.doCommand(by: tab)
        #expect(field.string == suggestion.text)
        #expect(await peer.sends.map(\.text) == ["Review this"])
    }

    @Test func optionalPostTurnReadAllowsNormalSendButNeverRestoresAsLiveOffline() async throws {
        var agent = ChatFixture.agent(state: "idle", turn: "turn")
        agent.hasPendingEffects = true
        agent.turnVerification = "awaiting_exit"
        agent.promptSuggestion = suggestion
        let snapshot = projection(agent)
        #expect(ComposerPromptSuggestion(agent: agent, snapshot: snapshot) == nil)
        #expect(!agent.isSettling && !agent.canInterrupt && !agent.hasActiveTurn)
        #expect(BusyFollowUp.effectiveMode(for: agent, preference: "steer") == "queue")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        try #require(controller.canSend(agent))
        try await controller.send("Follow up", attachments: [], target: agent.target, mode: "queue")
        #expect(await peer.writes.map(\.mode) == ["queue"])
        let cache = NativeHostCache(home: host.home)
        await cache.save(snapshot)
        let cached = await cache.load()
        #expect(cached?.main?.turnVerification == "unverified")
        #expect(cached?.main?.state == "uncertain")
        #expect(host.snapshot?.main?.state == "idle")
    }
}
