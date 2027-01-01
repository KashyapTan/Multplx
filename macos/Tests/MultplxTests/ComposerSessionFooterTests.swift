import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct ComposerSessionFooterTests {
    @Test func activeTurnRequiresALiveReservationOrProviderExecution() {
        #expect(ChatFixture.agent(state: "starting", turn: nil).hasActiveTurn)
        #expect(ChatFixture.agent().hasActiveTurn)
        #expect(ChatFixture.agent(state: "blocked").hasActiveTurn)
        #expect(!ChatFixture.agent(state: "busy", turn: nil).hasActiveTurn) // runtime timer
        #expect(!ChatFixture.agent(state: "blocked", turn: nil).hasActiveTurn)
        for state in ["stopping", "uncertain", "interrupted", "failed", "completed", "idle"] {
            #expect(!ChatFixture.agent(state: state).hasActiveTurn)
        }
        var agent = ChatFixture.agent()
        agent.paused = true
        #expect(!agent.hasActiveTurn)
        agent.paused = false
        agent.archived = true
        #expect(!agent.hasActiveTurn)
    }

    @Test func onlyCompatibleModelOptionsAndEffortSurviveSelection() {
        var provider = NativeProviderInfo(id: "codex", state: "connected")
        provider.efforts = ["next": ["high"], "different": ["medium"]]
        provider.controls = ["next": [ModelControl(id: "style", name: "Style", values: ["brief", "detailed"])]]
        let original = ModelChoice(harness: .codex, model: "original", effort: "high",
                                   options: ["style": "brief", "old": "unsupported"])
        let next = original.selecting("next", in: provider)
        #expect(next.model == "next")
        #expect(next.effort == "high")
        #expect(next.options == ["style": "brief"])
        let different = next.selecting("different", in: provider)
        #expect(different.effort == "default" && different.options == nil)
        #expect(original.model == "original" && original.options?.count == 2)
    }

    @Test func currentChoiceIsSharedWithSettingsAndStaleReviewCannotWriteTwice() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var main = ChatFixture.agent(state: "idle", turn: nil)
        main.preferences = NativePreferences(model: "before", permission: "read_only", permissions: ["read_only"],
                                             editable: true, revision: 1, providers: ["codex"])
        var snapshot = ChatFixture.projection([main])
        snapshot.providers[0].models = ["before", "after"]
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        let draft = chat.drafts.drafts(for: main.target).draft
        draft.text = "Keep my question"
        let review = AgentSettings(agent: main, snapshot: snapshot)
        let choice = ModelChoice(harness: .codex, model: "after")
        main.preferences = NativePreferences(model: "after", permission: "read_only", permissions: ["read_only"],
                                             editable: true, revision: 2, providers: ["codex"])
        var updated = ChatFixture.projection([main], cursor: 3)
        updated.providers = snapshot.providers
        await peer.afterWrite(updated)
        try await review.saveComposerChoice(choice, host: host)
        let fresh = try #require(host.snapshot)
        let current = try #require(fresh.settingsAgent(review.id))
        #expect(AgentSettings(agent: current, snapshot: fresh).choice == choice)
        #expect(chat.drafts.drafts(for: current.target).draft === draft)
        #expect(draft.text == "Keep my question")
        await #expect(throws: NativeHostError.self) {
            try await review.saveComposerChoice(choice, host: host)
        }
        #expect(await peer.writes.map(\.op) == ["set_preferences"])
    }

    @Test(arguments: ["main", "worker"])
    func effortUsesReviewedConversationAndOnlyAdvertisedLevels(_ name: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let main = ChatFixture.agent(state: "idle", turn: nil)
        var agent = ChatFixture.agent(name, state: "idle", turn: nil)
        func preferences(_ effort: String, revision: UInt64) -> NativePreferences {
            NativePreferences(model: "test-model", effort: effort, permission: "read_only",
                              permissions: ["read_only", "full_access"], editable: true, revision: revision,
                              providers: ["codex"], workerPermission: "read_only", workerPermissionLimit: "full_access")
        }
        agent.preferences = preferences("ultra", revision: 1)
        var snapshot = ChatFixture.projection(name == "main" ? [agent] : [main, agent])
        snapshot.providers[0].efforts = ["test-model": ["persistent", "ultra"], "another": ["high"]]
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        await host.refresh()
        let review = AgentSettings(agent: agent, snapshot: snapshot)
        var choice = try #require(review.choice)
        let provider = try #require(review.provider)
        #expect(choice.efforts(in: provider).map(ModelChoice.effortName) == ["Ultra", "Persistent"])
        choice.effort = "high"
        await #expect(throws: NativeHostError.self) {
            try await review.saveComposerChoice(choice, host: host)
        }
        #expect(await peer.writes.isEmpty)
        choice.effort = "persistent"
        agent.preferences = preferences(choice.effort, revision: 2)
        var updated = ChatFixture.projection(name == "main" ? [agent] : [main, agent], cursor: 3)
        updated.providers = snapshot.providers
        await peer.afterWrite(updated)
        try await review.saveComposerChoice(choice, host: host)
        #expect(await peer.writes.map(\.target) == [agent.target])
        #expect(host.snapshot?.settingsAgent(agent.target)?.preferences == agent.preferences)
    }

    private func modelSnapshot(_ cursor: UInt64, locked: Bool = false, revision: UInt64 = 1,
                               targetRevision: UInt64 = 1, provider: String = "codex",
                               model: String = "before") -> NativeHostSnapshot {
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "main",
                                  taskID: "main", attemptID: "a", generation: 3, revision: targetRevision,
                                  executionID: "exec", sessionID: nil, turnID: nil)
        var main = NativeAgent(target: target, name: "Main", role: "orchestrator", provider: provider, state: "idle")
        main.preferences = NativePreferences(model: model, effort: "medium", permission: "read_only",
                                             permissions: ["read_only"], editable: !locked, revision: revision,
                                             reason: locked ? "Outstanding activity" : nil,
                                             providers: locked ? [] : ["codex", "claude"])
        var snapshot = ChatFixture.projection([main], cursor: cursor)
        snapshot.providers = ["codex", "claude"].map { id in
            var info = NativeProviderInfo(id: id, state: "connected")
            info.models = ["before", "after"]
            info.efforts = ["before": ["medium"], "after": ["low", "medium"]]
            info.account = "cli:" + id
            info.version = "1"
            info.authSource = "cli"
            info.supportsCLILogin = true
            info.roles = ["orchestrator"]
            return info
        }
        return snapshot
    }

    @Test func openModelPickerKeepsDraftThroughTemporaryPreferenceLock() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = modelSnapshot(2)
        let peer = ChatPeer(initial)
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        await host.refresh()
        let review = AgentSettings(agent: try #require(initial.main), snapshot: initial)
        var saved = false
        let editor = ModelEditor(role: .current, host: host, target: review.id, defaults: .init(),
                                 review: review, presentation: .popover) { _ in saved = true }
        let view = HostedView(editor.environment(\.accessibilityEnabled, true))
        defer { view.close() }
        let next = "models-choice-codex-after"
        try await view.wait(for: "editable model") { view.widgetElements().contains { $0.id == next && $0.isEnabled } }
        try #require(view.widgetElements().first { $0.id == next }).press()
        try await view.wait(for: "new draft") { view.widgetElements().contains { $0.id == next && $0.isSelected } }
        for locked in [true, false] {
            await peer.updateComposerTurn(modelSnapshot(locked ? 3 : 4, locked: locked))
            await host.refresh()
            let draft = ModelChoice(harness: .codex, model: "after", effort: "medium")
            #expect(review.permits(draft, permission: .readOnly, host: host) != locked)
            try await view.wait(for: locked ? "editing paused" : "editing resumed") {
                let items = view.widgetElements()
                let rows = items.filter { $0.id.hasPrefix("models-choice-") }
                return rows.count == 4 && rows.allSatisfy { $0.isEnabled != locked }
                    && rows.contains { $0.id == next && $0.isSelected }
                    && items.contains { $0.id == "models-paused" } == locked
                    && items.contains { $0.id == "models-effort" && $0.value == "Medium" && $0.isEnabled != locked }
                    && items.contains { $0.id == "models-save" && $0.isEnabled != locked }
            }
            #expect(view.displayedText { $0.contains("No models available") } == nil)
            #expect(editor.providerOptions.isEmpty == locked)
            #expect(await peer.writes.isEmpty)
        }
        await peer.afterWrite(modelSnapshot(5, revision: 2, model: "after"))
        try await view.clickButton("Save")
        try await view.wait(for: "confirmed draft") { saved }
        #expect(await peer.writes.map(\.op) == ["set_preferences"])
    }

    @Test func lockedPickerNeverBorrowsAnOldCatalogOrAnOverlappingModelID() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = modelSnapshot(2)
        var failed = modelSnapshot(1, locked: true)
        failed.providers = [NativeProviderInfo(id: "codex", state: "failed")]
        let peer = ChatPeer(failed)
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        let review = AgentSettings(agent: try #require(initial.main), snapshot: initial)
        let editor = ModelEditor(role: .current, host: host, target: review.id, defaults: .init(), review: review) { _ in
            Issue.record("Unexpected save")
        }
        #expect(editor.providerOptions.isEmpty && editor.pausedOptions.isEmpty)
        await host.refresh()
        #expect(host.snapshot?.cursor == 1)
        #expect(editor.providerOptions.isEmpty && editor.pausedOptions.isEmpty)
        await peer.updateComposerTurn(initial)
        await host.refresh()
        #expect(editor.providerOptions.count == 2)
        var empty = modelSnapshot(3, locked: true)
        empty.providers = []
        var disconnected = modelSnapshot(4, locked: true)
        disconnected.providers[0] = NativeProviderInfo(id: "codex", state: "signed_out")
        var removed = modelSnapshot(5, locked: true)
        removed.providers[0].models = ["before"]
        var replaced = modelSnapshot(6, locked: true)
        replaced.providers[1].account = "cli:replacement"
        var unsupported = modelSnapshot(7, locked: true)
        unsupported.providers[0].roles = []
        var revoked = modelSnapshot(8, locked: true)
        revoked.providers[0].executionBlocked = true
        for snapshot in [empty, disconnected, removed, replaced, unsupported, revoked,
                         modelSnapshot(9, locked: true, revision: 2), modelSnapshot(10, locked: true, targetRevision: 2),
                         modelSnapshot(11, locked: true, provider: "claude"), modelSnapshot(12, provider: "claude")] {
            await peer.updateComposerTurn(snapshot)
            await host.refresh()
            #expect(host.snapshot?.cursor == snapshot.cursor)
            #expect(editor.providerOptions.isEmpty && editor.pausedOptions.isEmpty)
            let choice = ModelChoice(harness: .codex, model: "after", effort: "medium")
            #expect(!review.permits(choice, permission: .readOnly, host: host))
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test func contextPercentagesAlwaysComplementAndNeverUseBilling() throws {
        let partial = try #require(NativeContextWindow(usedTokens: 8, capacityTokens: 32))
        #expect(partial.percentageSummary == "25% used · 75% available")
        let fraction = try #require(NativeContextWindow(usedTokens: 1, capacityTokens: 3))
        #expect(fraction.percentageSummary == "33% used · 67% available")
        let full = try #require(NativeContextWindow(usedTokens: .max, capacityTokens: .max))
        #expect(full.percentageSummary == "100% used · 0% available")
        var agent = ChatFixture.agent()
        agent.usage = NativeUsage(inputTokens: 17, outputTokens: 31)
        #expect(agent.contextWindow == nil)
        agent.actualModel = "test-model"
        agent.requestedModel = agent.actualModel
        agent.reportedContext = partial
        #expect(agent.contextWindow == partial)
        agent.requestedModel = "replacement"
        #expect(agent.contextWindow == nil)
    }

    @Test func sharedComposerUsesRecipientContextAndOnlyMainModalShowsWorking() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var main = ChatFixture.agent()
        main.actualModel = "test-model"
        main.requestedModel = main.actualModel
        main.reportedContext = NativeContextWindow(usedTokens: 8, capacityTokens: 32)
        let worker = ChatFixture.agent("worker")
        let peer = ChatPeer(ChatFixture.projection([main, worker]))
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        for (agent, compact, modal) in [(main, true, false), (worker, false, true), (main, false, false), (main, false, true)] {
            let draft = chat.drafts.drafts(for: agent.target).draft
            draft.text = "Keep this draft"
            let view = HostedView(ChatQueueComposer(controller: chat, agent: agent, canSend: true,
                                                   onDraftStateChanged: { _ in }, compact: compact,
                                                   stopTarget: compact ? agent.target : nil, inChatModal: modal)
                .environment(host).environment(\.accessibilityEnabled, true),
                width: ComposerMetrics.homeWidth, height: 150)
            defer { view.close() }
            let prefix = agent == main ? "chat-composer" : "worker-composer"
            let expected = agent == main ? "25% used · 75% available" : "Unavailable"
            try await view.wait(for: "recipient context and turn") {
                let parts = view.widgetElements()
                return parts.contains { $0.id == prefix + "-context" && $0.value == expected }
                    && parts.contains { $0.id == "chat-stop" && $0.isEnabled }
                    && parts.contains { $0.id == prefix + "-send" && $0.isEnabled }
            }
            let controls = view.widgetElements()
            let ids = Set(controls.map(\.id))
            #expect(!ids.contains(prefix + "-permissions"))
            #expect(!controls.contains { $0.label == "Permissions" })
            for suffix in ["-model", "-effort"] {
                let button = try #require(controls.first { $0.id == prefix + suffix })
                #expect(button.role == .button && !button.isEnabled)
            }
            let working = ids.contains("chat-activity") || ids.contains("chat-working-static")
            #expect(working == (agent == main && modal))
            #expect(draft.text == "Keep this draft")
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [true, false])
    func composerButtonsKeepVisibleLabelsAndFullHitTargetsInBothThemes(compact: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var main = ChatFixture.agent(state: "idle", turn: nil)
        main.preferences = NativePreferences(model: "fixture", permission: "read_only", permissions: ["read_only"],
                                             editable: true, revision: 1, providers: ["codex"])
        var snapshot = ChatFixture.projection([main])
        snapshot.providers[0].models = ["fixture"]
        snapshot.providers[0].efforts = ["fixture": ["low"]]
        snapshot.workspaceSessionID = main.id
        snapshot.workspaceSessions = [.init(id: main.id, title: "Today", updatedAtMs: 1,
                                            activeCount: 1, pendingCount: 0)]
        let store = NativeHostStore(home: root.appending(path: "home"), transport: ChatPeer(snapshot))
        await store.refresh()
        let draft = MessageDraft()
        draft.text = "Draft"
        #expect(AstraResources.icon("composer-send", size: ComposerMetrics.sendSize)?.isTemplate == true)
        for dark in [false, true] {
            // AppKit can put keyboard focus on Attach before the first draw.
            // Measure artwork in pointer mode. AstraInputFeedbackTests measures
            // the keyboard cue separately, including the transition to a click.
            let input = AstraInputMode()
            input.observe(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            let content = MessageComposer(placeholder: "Message", editorID: "test", retainedDraft: draft,
                                          recipient: main, compact: compact) { _, _ in Issue.record("Unexpected send") }
                .frame(width: 396, height: 90)
                .background(dark ? Color.black : Color.white)
                .environment(input)
                .environment(store)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.accessibilityEnabled, true)
            let view = HostedView(content, width: 396, height: 90)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let parts = view.widgetElements()
            let host = view.host
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / host.bounds.width
            var heights: [CGFloat] = []
            var trailingEdges: [ClosedRange<Int>] = []
            for (id, title, value) in [("test-attach", "Attach files", ""),
                                       ("test-reference", "Reference a chat", ""),
                                       ("test-tools", "Skills and tools", ""),
                                       ("test-model", "Model", "fixture"),
                                       ("test-effort", "Reasoning effort", "Default"),
                                       ("test-context", "Context window", ""),
                                       ("test-send", "Send", "")] {
                let item = try #require(parts.first { $0.id == id })
                #expect(item.role == .button && item.label == title && item.isEnabled)
                if !value.isEmpty { #expect(item.value == value) }
                let screen = try #require(item.frame)
                let frame = host.convert(view.window.convertFromScreen(screen), from: nil)
                if value.isEmpty { #expect(abs(frame.width - 24) < 1) }
                else { #expect(frame.width >= floor(ComposerMetrics.controlSize)) }
                #expect(abs(frame.height - ComposerMetrics.controlSize) < 1)
                // Measure visible artwork inside each target, excluding the
                // provider, chevrons and the composer border.
                let gap = ComposerMetrics.selectorSpacing
                let end = frame.maxX - (value.isEmpty ? 0 : ComposerMetrics.chevronSize + gap)
                let start = frame.minX + (id == "test-model" ? ComposerMetrics.providerSize + gap : 0)
                let columns = Int(ceil(start * scale))..<Int(floor(end * scale))
                let rows = Int(ceil(frame.minY * scale))..<Int(floor(frame.maxY * scale))
                func ink(_ x: Int, _ y: Int) -> Bool {
                    guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return dark ? color.redComponent > 0.25 : color.redComponent < 0.75
                }
                // Include the chevrons when comparing the visible space
                // between adjacent controls, independent of their hit areas.
                let fullColumns = Int(ceil(frame.minX * scale))..<Int(floor(frame.maxX * scale))
                let visible = fullColumns.filter { x in rows.contains { ink(x, $0) } }
                if ["test-model", "test-effort", "test-context", "test-send"].contains(id) {
                    let first = try #require(visible.first)
                    let last = try #require(visible.last)
                    trailingEdges.append(first...last)
                }
                let width = CGFloat(visible.filter(columns.contains).count) / scale
                if value.isEmpty {
                    let height = CGFloat(rows.filter { y in columns.contains { ink($0, y) } }.count) / scale
                    #expect(width >= 10 && width <= 15, "\(id) width \(width)")
                    #expect(height >= 10 && height <= 14, "\(id) height \(height)")
                    heights.append(height)
                } else {
                    #expect(width > 12)
                }
            }
            #expect((heights.max() ?? 0) - (heights.min() ?? 0) <= 2)
            let gaps = zip(trailingEdges, trailingEdges.dropFirst()).map { left, right in
                CGFloat(right.lowerBound - left.upperBound - 1) / scale
            }
            #expect(gaps.count == 3)
            #expect(gaps.allSatisfy { (10...13).contains($0) })
            #expect((gaps.max() ?? 0) - (gaps.min() ?? 0) <= 2)
        }
    }

    @Test(arguments: [CGFloat(0.8), 1, 1.3])
    func narrowFootersKeepSeparateTargetsForReferencesAndAnActiveTurn(zoom: CGFloat) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var main = ChatFixture.agent()
        let model = "a-long-model-name-that-needs-truncation"
        main.preferences = NativePreferences(model: model, permission: "read_only", permissions: ["read_only"],
                                             editable: true, revision: 1, providers: ["codex"])
        var snapshot = ChatFixture.projection([main])
        snapshot.workspaceSessionID = main.id
        snapshot.workspaceSessions = [.init(id: main.id, title: "Today", updatedAtMs: 1,
                                            activeCount: 1, pendingCount: 0)]
        snapshot.providers[0].models = [model]
        snapshot.providers[0].efforts = [model: ["high"]]
        let peer = ChatPeer(snapshot)
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        let draft = chat.drafts.drafts(for: main.target).draft
        draft.text = "Keep this draft"

        for compact in [true, false] {
            let content = ChatQueueComposer(controller: chat, agent: main, canSend: true,
                                            onDraftStateChanged: { _ in }, compact: compact, stopTarget: main.target)
                .workspaceScale(zoom)
                .environment(host).environment(\.accessibilityEnabled, true)
            let view = HostedView(content, width: 332 * zoom, height: 180)
            defer { view.close() }
            let leading = ["attach", "reference", "tools", "paste-secret"]
            let controls = leading + ["model", "effort", "context", "send"]
            let ids = controls.map { "chat-composer-" + $0 } + ["chat-stop"]
            let parts = view.widgetElements(scanVisibleContent: true)
            var previous: CGRect?
            for (index, id) in ids.enumerated() {
                let frame = try #require(parts.first { $0.id == id }?.frame)
                #expect(abs(frame.height - ComposerMetrics.controlSize * zoom) < 1)
                if index < leading.count {
                    #expect(abs(frame.width - 24 * zoom) < 1)
                    if let previous { #expect(abs(frame.midX - previous.midX - 25.5 * zoom) < 1) }
                } else if id == "chat-composer-context" || id == "chat-stop" {
                    #expect(abs(frame.width - 24 * zoom) < 1)
                } else {
                    #expect(frame.width >= floor(ComposerMetrics.controlSize * zoom))
                }
                if let previous { #expect(previous.maxX < frame.minX) }
                let local = view.host.convert(view.window.convertFromScreen(frame), from: nil)
                #expect(view.host.bounds.contains(local))
                previous = frame
            }
            draft.sending = true
            try await view.wait(for: "sending indicator at the footer size") {
                view.views(NSProgressIndicator.self).contains { progress in
                    let frame = progress.convert(progress.bounds, to: view.host)
                    return progress.accessibilityLabel() == "Sending"
                        && abs(frame.height - ComposerMetrics.progressDiameter * zoom) < 1
                        && view.host.bounds.contains(frame)
                }
            }
            draft.sending = false
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [true, false], [CGFloat(0.8), 1, 1.3])
    func sendAndStopShareOneTarget(compact: Bool, zoom: CGFloat) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let idle = ChatFixture.agent(state: "idle", turn: nil)
        let active = ChatFixture.agent()
        func projection(_ agent: NativeAgent, _ cursor: UInt64) -> NativeHostSnapshot {
            var state = ChatFixture.projection([agent], cursor: cursor)
            state.workspaceSessionID = agent.id
            state.workspaceSessions = [.init(id: agent.id, title: "Today", updatedAtMs: 1,
                                              activeCount: 1, pendingCount: 0)]
            return state
        }
        let peer = ChatPeer(projection(idle, 2))
        let host = NativeHostStore(home: root.appending(path: "home"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await host.refresh()
        func composer(_ agent: NativeAgent) -> some View {
            ChatQueueComposer(controller: chat, agent: agent, canSend: true, onDraftStateChanged: { _ in },
                              compact: compact, stopTarget: agent.target, inChatModal: !compact)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .workspaceScale(zoom)
                .environment(host).environment(\.accessibilityEnabled, true)
        }
        let view = HostedView(composer(idle), width: (zoom == 1 ? 424 : 332) * zoom, height: 280 * zoom)
        defer { view.close() }
        func action(_ id: String, enabled: Bool) async throws -> CGRect {
            try await view.wait(for: id) {
                view.widgetElements().contains { $0.id == id && $0.isEnabled == enabled }
            }
            let controls = view.widgetElements()
            let frame = try #require(controls.first { $0.id == id }?.frame)
            let context = try #require(controls.first { $0.id == "chat-composer-context" }?.frame)
            #expect(context.maxX < frame.minX)
            #expect(abs(frame.height - 27.6 * zoom) < 1)
            let bounds = view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil))
            #expect(bounds.contains(frame))
            if id == "chat-stop" || !controls.contains(where: { $0.id == "chat-stop" }) {
                let attach = try #require(controls.first { $0.id == "chat-composer-attach" }?.frame)
                #expect(abs(frame.width - 24 * zoom) < 1)
                #expect(abs((attach.minX - bounds.minX) - (bounds.maxX - frame.maxX)) < 1)
            }
            return frame
        }
        let send = try await action("chat-composer-send", enabled: false)
        let context = try #require(view.widgetElements().first { $0.id == "chat-composer-context" }?.frame)
        let draft = chat.drafts.drafts(for: idle.target).draft
        draft.text = "Go"
        #expect(try await action("chat-composer-send", enabled: true) == send)
        draft.text = ""
        await peer.updateComposerTurn(projection(active, 3))
        await host.refresh()
        view.host.rootView = composer(active)
        let activeStop = try await action("chat-stop", enabled: true)
        #expect(activeStop == send)
        #expect(view.widgetElements().first { $0.id == "chat-composer-context" }?.frame == context)
        draft.text = "Keep this draft"
        let queue = try await action("chat-composer-send", enabled: true)
        let stop = try await action("chat-stop", enabled: true)
        #expect(queue.maxX < stop.minX && stop == send)
        await peer.updateComposerTurn(projection(idle, 4))
        await host.refresh()
        view.host.rootView = composer(idle)
        try await view.wait(for: "idle composer") { !view.widgetElements().contains { $0.id == "chat-stop" } }
        let restored = try await action("chat-composer-send", enabled: true)
        #expect(restored == send)
        #expect(draft.text == "Keep this draft")
        #expect(await peer.writes.isEmpty)
    }

    @Test func homeRemainsInsideReservedRailsAtEveryFittedSize() throws {
        #expect(ComposerMetrics.homeWidth > 396)
        #expect(ComposerMetrics.stopDiameter < ComposerMetrics.controlSize)
        let dimensions: [(CGFloat, CGFloat)] = [
            (ComposerMetrics.controlSize, 24), (ComposerMetrics.footerHeight, 18),
            (ComposerMetrics.stopDiameter, 14.25), (ComposerMetrics.providerSize, 9.75),
            (ComposerMetrics.controlFontSize, 8.25), (ComposerMetrics.controlSpacing, 4),
            (ComposerMetrics.selectorSpacing, 3), (ComposerMetrics.chevronSize, 7.5),
            (ComposerMetrics.footerGap, 2), (ComposerMetrics.footerInset, 8),
            (ComposerMetrics.bottomInset, 6), (ComposerMetrics.progressDiameter, 16)
        ]
        for (current, previous) in dimensions {
            #expect(abs(current / previous - 1.15) < 0.0001)
        }
        #expect(ComposerMetrics.fillOpacity(reduceTransparency: false, increasedContrast: false) == 0.42)
        #expect(ComposerMetrics.fillOpacity(reduceTransparency: true, increasedContrast: false) == 1)
        #expect(ComposerMetrics.fillOpacity(reduceTransparency: false, increasedContrast: true) == 1)
        #expect(ComposerMetrics.fillOpacity(reduceTransparency: true, increasedContrast: true) == 1)
        #expect(ComposerMetrics.minimumEditorHeight == 32)
        for width: CGFloat in [656, 850, 1100, 1440, 2400] {
            let area = try #require(TaskTileArea(CGSize(width: width, height: 800)))
            let left = (width - ComposerMetrics.homeWidth) / 2
            #expect(left - area.rail(right: false).maxX >= 8)
            #expect(area.rail(right: true).minX - (width - left) >= 8)
        }
    }
}

private extension ChatPeer {
    func updateComposerTurn(_ next: NativeHostSnapshot) { snapshot = next }
}
