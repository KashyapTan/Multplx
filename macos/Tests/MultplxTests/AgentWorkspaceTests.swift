import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

private enum AgentSample {
    static let brief = "Verify the storefront receipt. Compare https://store.example.org/receipt before delivery."
    static let result = "The receipt matches the invoice."
    static let update = "Checked the discount calculation."
    static let target = AgentFixture.target("leaf")

    static func task(_ target: NativeTarget = AgentSample.target, text: String = brief,
                     delivered: Bool = false) -> NativeEventTask {
        NativeEventTask(target: target, parentID: "scope", role: "reviewer", name: "Details",
                        text: text, projectID: "shop", acceptedAtMs: 30_000, state: "blocked",
                        evidenceID: "e1", verified: true, delivered: delivered,
                        dependencies: [AgentFixture.target("other")])
    }

    static func resultEvent(_ target: NativeTarget = AgentSample.target, text: String = result,
                            status: String = "verified") -> NativeEvent {
        NativeEvent(id: "result", origin: target, target: target, category: "result", kind: "result",
                    status: status, text: text, timestampMs: 95_000, actor: "agent", actorID: target.conversationID,
                    evidenceID: "e1", verified: true)
    }

    static func page(_ target: NativeTarget) -> NativeEventPage {
        if target.taskID == "main" {
            return NativeEventPage(ownerID: "owner", homeID: "home-main", cursor: 1,
                                   counts: NativeEventCounts(), events: [])
        }
        let rows = [
            resultEvent(target),
            NativeEvent(id: "progress", origin: target, target: target, category: "update", kind: "progress",
                        status: "reported", text: update, timestampMs: 70_000, actor: "agent"),
            NativeEvent(id: "decision", origin: target, target: target, category: "question", kind: "question",
                        status: "pending", text: "Include tax?", actor: "agent", questionID: "q1")
        ]
        return NativeEventPage(ownerID: "owner", homeID: "home-main", cursor: 1,
            counts: NativeEventCounts(questions: 1, approvals: 0, results: 1), events: rows, task: task(target))
    }

    static func scope(_ native: NativeHostSnapshot, id: String = "leaf", changed: Bool = false) throws -> AgentWorkspaceScope {
        let snapshot = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let graph = GraphModel(snapshot)
        let node = try #require(graph.nodes.first { $0.hostAgent?.id == id })
        return AgentWorkspaceScope(agent: try #require(node.hostAgent), node: node, model: graph, snapshot: snapshot,
                                   changed: changed, readOnly: native.readOnly || changed)
    }
}

private actor AgentEventPeer: NativeHostTransport {
    struct Operation: Decodable {
        let op: String
        var scoped: Bool?
        var target, origin: NativeTarget?
        var marker: String?
    }

    private(set) var reads = [Operation]()
    private(set) var writes = [Operation]()
    private var state: NativeHostSnapshot

    private var projectedPage: NativeEventPage?

    func publish(_ next: NativeHostSnapshot, page: NativeEventPage? = nil) {
        state = next
        projectedPage = page
    }

    private var interruptedReads = 0
    private var firstReadGate: AsyncStream<Void>?

    func interruptReads(_ count: Int, after gate: AsyncStream<Void>? = nil) {
        interruptedReads = count
        firstReadGate = gate
    }

    init(_ state: NativeHostSnapshot) { self.state = state }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let op = try JSONDecoder().decode(Operation.self, from: request)
        switch op.op {
        case "hello", "snapshot":
            let snapshot = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(snapshot)}"#.utf8)
        case "read_events":
            reads.append(op)
            guard op.scoped == true, let target = op.target, state.agents.contains(where: { $0.target == target }) else {
                throw NativeHostError.invalidFrame
            }
            if interruptedReads > 0 {
                interruptedReads -= 1
                if let gate = firstReadGate {
                    firstReadGate = nil
                    for await _ in gate { break }
                }
                throw CancellationError()
            }
            let response = projectedPage ?? AgentSample.page(target)
            let page = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
            return Data(#"{"v":1,"type":"events","id":"\#(id)","page":\#(page)}"#.utf8)
        default:
            writes.append(op)
            guard op.op == "mark_event" else { throw NativeHostError.invalidFrame }
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","status":"saved","cursor":1,"message":"Saved"}"#.utf8)
        }
    }
}

@MainActor
private struct AgentWorkspaceFixture {
    let peer: AgentEventPeer
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    let model: GraphModel
    let selection: GraphAgentSelection
    let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    init(id: String = "leaf", state: NativeHostSnapshot = AgentFixture.snapshot(),
         defaults: UserDefaults = .standard) async throws {
        peer = AgentEventPeer(state)
        let host = NativeHostStore(home: scratch.appending(path: "Workspace"), transport: peer)
        workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        snapshot = try #require(workspace.store.snapshot)
        model = GraphModel(snapshot)
        selection = GraphAgentSelection(node: try #require(model.nodes.first { $0.hostAgent?.id == id }))
    }

    func close() { try? FileManager.default.removeItem(at: scratch) }

    func open(replacement: GraphNode? = nil) -> HostedView<some View> {
        let modal = AgentModal(selection: selection, current: replacement ?? selection.node, model: model,
            snapshot: snapshot, readOnly: false, stale: false, submissions: GraphAnswerSubmissions(),
            send: workspace.send, answer: workspace.answer, focus: {}, openTask: workspace.showTask)
        return HostedView(modal.environment(workspace).environment(workspace.host)
            .environment(workspace.store).environmentObject(workspace.chat).textSelection(.enabled)
            .environment(\.accessibilityEnabled, true))
    }
}

@MainActor @Suite(.serialized)
struct AgentWorkspaceTests {
    @Test func recordedParentsAndDirectChildrenDoNotFollowLayoutFallbacks() throws {
        var state = AgentFixture.snapshot()
        state.agents[3].parentID = nil
        let root = try AgentSample.scope(state, id: "main")
        let scope = try AgentSample.scope(state, id: "scope")
        let leaf = try AgentSample.scope(state)
        #expect(root.parent == nil)
        #expect(root.children.map(\.title) == ["Launch"])
        #expect(scope.children.map(\.title) == ["Details"])
        #expect(scope.parent?.isRoot == true)
        #expect(leaf.parent?.title == "Launch")
        #expect(leaf.children.isEmpty)
        #expect(leaf.dependency(AgentFixture.target("other"))?.title == "Dates")
        let earlierPin = AgentFixture.target("other", execution: "earlier", turn: "prior-turn")
        #expect(leaf.dependency(earlierPin)?.hostAgent?.target == AgentFixture.target("other"))
        #expect(leaf.dependency(AgentFixture.target("other", revision: 1)) == nil)
        #expect(leaf.matches(state))
        #expect(!leaf.matches(AgentFixture.snapshot(generation: 2)))
        #expect(try AgentSample.scope(state, changed: true).parent == nil)
    }

    @Test func duplicateLabelsAndEvidenceAreScopedToTheSelectedAttempt() throws {
        var state = AgentFixture.snapshot()
        state.agents[3] = NativeAgent(target: AgentFixture.target("other"), name: "Details", role: "reviewer",
                                      provider: "claude", state: "idle", parentID: "main")
        let scope = try AgentSample.scope(state)
        #expect(scope.recipient(scope.node) == "Details · leaf")
        #expect(scope.files.map(\.evidenceID) == ["e1", "e2"])
        #expect(scope.files.allSatisfy { $0.nativeTarget == AgentSample.target })
        #expect(scope.files.filter { !$0.isHistorical }.map(\.displayTitle) == ["Report"])
        #expect(scope.files.filter(\.isHistorical).compactMap { $0.evidenceTarget?.revision } == [1])
        var unverified = AgentSample.resultEvent()
        unverified.verified = false
        #expect(scope.records([unverified, AgentSample.resultEvent(AgentFixture.target("other"))]) == [unverified])
    }

    @Test func onlyTheCurrentOwnerCanRecoverAnUnconfirmedTurn() throws {
        var state = AgentFixture.snapshot()
        state.agents[2] = NativeAgent(target: AgentSample.target, name: "Details", role: "reviewer",
                                     provider: "claude", state: "uncertain", parentID: "scope", paused: true)
        let scope = try AgentSample.scope(state)
        #expect(scope.canControlConversation(in: state))
        #expect(!scope.agent.allowsConversation)
        #expect(!scope.canControlConversation(in: AgentFixture.snapshot(generation: 2)))
        #expect(!scope.canControlConversation(in: nil))
        #expect(try !AgentSample.scope(state, changed: true).canControlConversation(in: state))
        state.agents[2].archived = true
        #expect(try !AgentSample.scope(state).canControlConversation(in: state))
    }

    @Test func timelineNeverInventsAClockForUntimedEvents() {
        var result = AgentSample.resultEvent()
        #expect(result.agentDate == Date(timeIntervalSince1970: 95))
        result.timestampMs = nil
        #expect(AgentTimelineEntry.events([result], in: nil, subject: "Reviewer").isEmpty)
        #expect(result.agentDate == nil)
        #expect(AgentEventTime.date(0) == nil)
        #expect(AgentEventTime.date(.max) == nil)
        #expect(AgentSample.page(AgentSample.target).events.map(\.agentLabel) == ["Result", "Progress update", "Question"])
    }

    @Test func timelineUsesRecordedTimesAndNeverPrintsPermissionPayloads() {
        let target = AgentSample.target
        let state = AgentFixture.snapshot()
        let rows = AgentSample.page(target).events
        let request = NativeEvent(id: "permission", origin: target, target: target, category: "permission",
                                  kind: "permission", status: "pending", text: "Sensitive command",
                                  timestampMs: 95_000, actor: "provider")
        let actor = String(repeating: "Long recipient ", count: 24)
        let entries = AgentTimelineEntry.events([rows[1], request, rows[0], rows[2]], in: state, subject: actor)
        #expect(entries.map(\.id) == ["permission", "result", "progress"])
        #expect(entries.map(\.description) == ["Permission requested", "Result verified", AgentSample.update])
        #expect(entries.map(\.subject) == ["Claude", "Details", actor])
        #expect(entries.map(\.date) == [95, 95, 70].map { Date(timeIntervalSince1970: $0) })
    }

    @Test func allEntryPointsReopenChatWithTheSameWorkerAndDraft() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let workspace = fixture.workspace
        let worker = AgentSample.target
        let node = fixture.selection.node
        let task = try #require(node.task)
        workspace.showAgent(node)
        let buffer = workspace.chat.drafts.drafts(for: worker)
        buffer.draft.text = "Keep the reviewer’s notes"
        buffer.draft.attachments = [ChatAttachment(reference: "att_document")]
        workspace.sheet?.agent?.workspaceTab = .timeline
        workspace.sheet = nil
        let taskRoute = WorkerChatTarget(task: task, statePath: fixture.snapshot.statePath)
        let openedTask = workspace.showConversation(taskRoute)
        #expect(openedTask)
        #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
        #expect(workspace.sheet?.agent?.node.hostAgent?.target == worker)
        workspace.sheet = nil
        let openedInbox = workspace.showAgent(worker)
        #expect(openedInbox)
        #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
        #expect(workspace.chat.drafts.drafts(for: worker) === buffer)
        #expect(buffer.draft.text == "Keep the reviewer’s notes")
        #expect(buffer.draft.attachments.first?.reference == "att_document")
        let mainDraft = workspace.chat.drafts.drafts(for: workspace.chat.main?.target).draft
        #expect(mainDraft.text.isEmpty)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func retiredWorkerRecoversOnlyItsSavedTextWithoutSendingOrChangingTheArchive() async throws {
        var state = AgentFixture.snapshot()
        let worker = NativeAgent(target: AgentSample.target, name: "Details", role: "reviewer", provider: "claude",
                                 state: "retired", parentID: "scope", projectID: "shop", archived: true)
        state.agents[2] = worker
        state.questions = []
        state.workspaceSessionID = "main"
        state.workspaceSessions = ["main", "other-session"].map {
            NativeWorkspaceSession(id: $0, title: "Session", updatedAtMs: 1, activeCount: 0, pendingCount: 0)
        }
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        let workspace = fixture.workspace
        let chat = workspace.chat
        let directory = fixture.scratch.appending(path: "Drafts")
        let original = ChatDraftShelf(directory: directory)
        let text = "  Retain the full draft\nincluding whitespace. 日本語\n"
        original.drafts(for: worker.target).draft.text = text
        original.drafts(for: state.agents[3].target).draft.text = "Another agent"
        original.drafts(for: AgentFixture.target("leaf", revision: 1)).draft.text = "Earlier assignment"
        ChatDrafts.flushPendingWrites()
        let file = try ChatDraftKey(worker.target).file(in: directory)
        let before = try Data(contentsOf: file)
        #expect(ChatDrafts.counts(for: ChatDraftKey(worker.target), in: directory).count == 1)
        let opened = workspace.showAgent(worker.target)
        try #require(opened)
        #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
        let modal = fixture.open()
        defer { modal.close() }
        try await modal.wait(for: "read-only draft") { modal.displayedText("Unsent draft") != nil }
        #expect(modal.views(NSTextView.self).allSatisfy { !$0.isEditable })
        #expect(modal.displayedText("Another agent") == nil)
        #expect(modal.displayedText("Earlier assignment") == nil)
        let saved = ReadOnlyChatDraft.saved(for: worker, in: chat)
        #expect(saved.map(\.text) == [text])
        let draft = try #require(saved.first)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.setString("Keep clipboard", forType: .string))
        let view = HostedView(NativeChatConversation(controller: chat, agent: worker, writable: false,
                                                     draftPasteboard: board).environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "accessible copy action") {
            view.widgetElements().contains { $0.id == "chat-copy-draft" && $0.label == "Copy draft" && $0.isEnabled }
        }
        let rejected = draft.copy(for: state.agents[3], in: chat, to: board)
        #expect(!rejected)
        #expect(board.string(forType: .string) == "Keep clipboard")
        try await view.pressWidget("Copy draft")
        try await view.wait(for: "exact text") { board.string(forType: .string) == text }
        let after = try Data(contentsOf: file)
        #expect(before == after)
        #expect(chat.drafts.drafts(for: worker.target).draft.text == text)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func exactResultLinkScrollsToAnEarlierGroupedAnswerWithoutSavingOrReplaying() async throws {
        var state = AgentFixture.snapshot()
        let id = "original-execution:answer"
        var worker = state.agents[2]
        for number in 1...16 {
            worker.messages.append(NativeMessage(id: "request-\(number)", role: "user", text: "Continue", status: "sent"))
            if number == 4 {
                worker.messages.append(NativeMessage(id: "tool-step", role: "system", text: "Finished", status: "completed"))
            }
            worker.messages.append(NativeMessage(id: number == 4 ? id : "answer-\(number)", role: "assistant",
                                                 text: "Same result", status: "completed"))
        }
        state.agents[2] = worker
        state.questions = []
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.resumePointsEnabled = false
        workspace.showInbox()
        let buffer = workspace.chat.drafts.drafts(for: worker.target)
        buffer.draft.text = "Keep this follow-up"
        let opened = workspace.showAgent(worker.target, finalMessageID: id)
        try #require(opened)
        let selection = try #require(workspace.sheet?.agent)
        #expect(selection.workspaceTab == .transcript)
        let visit = try #require(selection.visit(in: workspace, agent: worker))
        #expect(visit.destination == id)
        #expect(selection.visit(in: workspace, agent: state.agents[3]) == nil)
        let view = HostedView(NativeChatConversation(controller: workspace.chat, agent: worker, writable: false,
                                                    resumeVisit: visit), width: 720, height: 382)
        defer { view.close() }
        try await view.wait(for: "original reply above later follow-ups") {
            guard let row = view.views(ChatMessageHitArea.Area.self).first(where: { $0.messageID == id }),
                  let scroll = row.enclosingScrollView, let document = scroll.documentView else { return false }
            let visible = scroll.contentView.bounds
            return visit.destination == nil && visible.minY > 0 && visible.maxY < document.frame.height
                && visible.contains(row.convert(row.bounds, to: document))
        }
        #expect(visit.scrollID(for: workspace.chat.transcript(for: worker)) == nil)
        #expect(buffer.draft.text == "Keep this follow-up")
        #expect(!workspace.resumePointsEnabled)
        workspace.sheet = nil
        let regular = workspace.showAgent(worker.target)
        #expect(regular)
        let ordinaryVisit = workspace.sheet?.agent?.visit(in: workspace, agent: worker)
        #expect(ordinaryVisit == nil)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func resultRouteRejectsMissingUnfinishedAndAmbiguousDestinationsBeforeLeavingInbox() async throws {
        var state = AgentFixture.snapshot()
        state.agents[2].historyTruncated = true
        state.agents[2].messages = [
            NativeMessage(id: "user", role: "user", text: "Same", status: "completed"),
            NativeMessage(id: "partial", role: "assistant", text: "Same", status: "sent"),
            NativeMessage(id: "empty", role: "assistant", text: "", status: "completed"),
            NativeMessage(id: "duplicate", role: "assistant", text: "Same", status: "completed"),
            NativeMessage(id: "duplicate", role: "assistant", text: "Same", status: "completed"),
            NativeMessage(id: "step", role: "system", text: "Work", status: "completed"),
            NativeMessage(id: "answer", role: "assistant", text: "Same", status: "completed"),
            NativeMessage(id: "activity:step", role: "user", text: "Next", status: "completed"),
            NativeMessage(id: "last", role: "assistant", text: "Same", status: "completed")
        ]
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.showInbox()
        for id in ["", "missing", "user", "partial", "empty", "duplicate", "answer", "activity:step"] {
            #expect(!workspace.showAgent(AgentSample.target, finalMessageID: id))
            #expect(workspace.sheet?.id == WorkspaceSheet.activity.id)
        }
        let old = AgentFixture.target("leaf", revision: 1)
        #expect(!workspace.showAgent(old, finalMessageID: "last"))
        #expect(workspace.sheet?.id == WorkspaceSheet.activity.id)
        let legacy = workspace.showAgent(AgentSample.target, finalMessageID: nil)
        #expect(legacy)
        #expect(workspace.sheet?.agent?.workspaceTab == .transcript)
        #expect(workspace.sheet?.agent?.resumeVisit == nil)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func threadSwitchKeepsEachDraftAndRefusesStaleSourcesOrDestinations() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { ChatDrafts.flushPendingWrites(); fixture.close() }
        let workspace = fixture.workspace
        let snapshot = fixture.snapshot
        let main = AgentFixture.target("main")
        let leaf = AgentFixture.target("leaf")
        let scope = AgentFixture.target("scope")
        let mainEditor = workspace.chat.drafts.drafts(for: main)
        let leafEditor = workspace.chat.drafts.drafts(for: leaf)
        mainEditor.draft.text = "Orchestrator only"
        leafEditor.draft.text = "Reviewer only"
        workspace.showPrimaryChat()
        let first = try #require(workspace.sheet?.agent)
        #expect(!workspace.openThread(AgentFixture.target("leaf", turn: "old"), from: first, in: snapshot))
        #expect(workspace.sheet?.agent === first)
        #expect(workspace.openThread(leaf, from: first, in: snapshot))
        let second = try #require(workspace.sheet?.agent)
        #expect(second.node.hostAgent?.target == leaf)
        #expect(!workspace.openThread(scope, from: first, in: snapshot))
        #expect(workspace.openThread(scope, from: second, in: snapshot))
        let third = try #require(workspace.sheet?.agent)
        #expect(workspace.openThread(main, from: third, in: snapshot))
        #expect(workspace.sheet?.agent?.node.isRoot == true)
        #expect(workspace.chat.drafts.drafts(for: main) === mainEditor)
        #expect(workspace.chat.drafts.drafts(for: leaf) === leafEditor)
        #expect(mainEditor.draft.text == "Orchestrator only")
        #expect(leafEditor.draft.text == "Reviewer only")
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func individualThreadProjectKeepsItsFullNameBesideTheTabsAtMaximumZoom() async throws {
        let name = "North Coast production observatory and community archives · 123456"
        let header = AgentConversationHeader(title: "Thread 1", tab: .constant(.transcript),
            optionsOpen: .constant(false), destinations: AgentWorkspaceTab.destinations, editing: false,
            close: {}, threadProject: name) { EmptyView() }
            .astraPanel().workspaceScale(1.3)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(header, width: 546, height: 140)
        defer { view.close() }
        func item(_ id: String) -> HostedWidgetElement? { view.widgetElements().first { $0.id == id } }
        try await view.wait(for: "project label") { item("agent-thread-project") != nil }
        let project = try #require(item("agent-thread-project"))
        #expect(project.label == "Project, \(name)" && project.help == name)
        let timeline = try #require(item("agent-tab-timeline")?.frame)
        let frame = try #require(project.frame)
        #expect(timeline.maxX < frame.minX && frame.width > 0)
    }

    @Test func individualProjectLabelUsesTheBindingEvenAfterTheSessionDefaultChanges() throws {
        var state = AgentFixture.snapshot()
        let direct = AgentFixture.sidebarThread(1)
        var scratch = AgentFixture.sidebarThread(2)
        scratch.projectID = nil
        state.agents += [direct, scratch]
        state.agents[0].projectID = "other"
        state.projects = [
            NativeProject(id: "shop", name: "/fixture/private/Shop", path: "/fixture/first"),
            NativeProject(id: "other", name: "Shop", path: "/fixture/second")
        ]
        let expected = WorkspaceLocation.distinguish("Shop", id: "shop")
        #expect(try AgentSample.scope(state, id: direct.id).threadProjectLabel == expected)
        #expect(try AgentSample.scope(state, id: scratch.id).threadProjectLabel == nil)
        #expect(try AgentSample.scope(state, id: "main").threadProjectLabel == nil)
        #expect(try AgentSample.scope(state, id: "leaf").threadProjectLabel == nil)
    }

    @Test(arguments: [760, 1240])
    func individualThreadCanSwitchAndReferenceSessionPeers(width: Int) async throws {
        let domain = "IndividualSidebar.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var state = AgentFixture.snapshot()
        state.workspaceSessionID = "main"
        state.workspaceSessions = [.init(id: "main", title: "Today", updatedAtMs: 3, activeCount: 0, pendingCount: 1)]
        var direct = AgentFixture.sidebarThread(1)
        direct.chatReference = ChatReference(id: "one", name: direct.name, role: direct.role, sessionTitle: "Today",
                                             state: direct.state, updatedAtMs: 0, currentSession: true)
        state.agents.append(direct)
        state.agents[2].chatReference = ChatReference(id: "two", name: "Details", role: "reviewer", sessionTitle: "Today",
                                                       state: "blocked", updatedAtMs: 0, currentSession: true)
        let peer = state.agents[2]
        let fixture = try await AgentWorkspaceFixture(state: state, defaults: defaults)
        defer { ChatDrafts.flushPendingWrites(); fixture.close() }
        let workspace = fixture.workspace
        let main = try #require(state.main)
        workspace.showPrimaryChat()
        let size = CGSize(width: CGFloat(width), height: 680)
        let sheet = OrbitSheet(workspace: workspace, viewport: size, hasDraft: false,
                               restoreStatusItem: { "" }, inWindow: true)
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults)
        let view = HostedView(sheet, width: size.width, height: size.height)
        defer { view.close() }
        func button(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id && $0.isEnabled && $0.role == .button }
        }
        func press(_ id: String) async throws {
            try await view.wait(for: id) { button(id) != nil }
            try #require(button(id)).press()
        }
        let draft = workspace.chat.drafts.drafts(for: main.target)
        draft.draft.text = "Keep this in main"
        if width == 760 { try await press("agent-threads-open") }
        let create = "agent-threads-new-thread"
        try await view.wait(for: "New Thread") { button(create)?.label == "New Thread" }
        let row = "agent-thread-" + PortfolioTask.key(for: direct.target)
        try await press(row)
        try await view.wait(for: "direct recipient") {
            workspace.sheet?.agent?.node.hostAgent?.target == direct.target &&
                (width == 760 ? button("agent-threads-open") != nil : button(row)?.isSelected == true)
        }
        try await view.wait(for: "bound project before the first prompt") {
            view.widgetElements().contains { $0.id == "agent-thread-project" && $0.label == "Project, Shop" }
        }
        let editor = workspace.chat.drafts.drafts(for: direct.target)
        #expect(editor !== draft && editor.draft.text.isEmpty)
        let reference = try #require(ChatReferenceDrop(id: "two").resolve(host: workspace.host, recipient: direct))
        editor.draft.text = "@Det"
        let token = try #require(ComposerToken(editor.draft.text, selection: NSRange(location: 4, length: 0)))
        let search = try #require(ChatReferencePage.Search(host: workspace.host, agent: direct, token: token, anchors: []))
        #expect(search.target == direct.target && search.session == "main")
        try ComposerInvocation.chat(reference).apply(to: editor.draft, replacing: token)
        #expect(ChatReferenceDrop(id: "one").resolve(host: workspace.host, recipient: peer) == direct.chatReference)
        #expect(ChatReferenceDrop(id: "one").resolve(host: workspace.host, recipient: direct) == nil)
        let selection = try #require(workspace.sheet?.agent)
        #expect(workspace.openThread(main.target, from: selection, in: fixture.snapshot))
        try await view.wait(for: "main without individual thread project") {
            !view.widgetElements().contains { $0.id == "agent-thread-project" }
        }
        #expect(workspace.chat.drafts.drafts(for: main.target) === draft)
        #expect(draft.draft.text == "Keep this in main" && draft.draft.chatReferences.isEmpty)
        #expect(editor.draft.chatReferences == [reference])
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func openingTheCurrentThreadReturnsToItsTranscriptWithoutReplacingTheEditor() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { ChatDrafts.flushPendingWrites(); fixture.close() }
        let workspace = fixture.workspace
        let target = AgentSample.target
        try #require(workspace.showAgent(target))
        let selection = try #require(workspace.sheet?.agent)
        let editor = workspace.chat.drafts.drafts(for: target)
        editor.draft.text = "Reviewer only"
        let hit = WorkspaceSearchHit(id: "match", sessionID: "main", conversationID: "leaf", sourceID: "message",
                                     kind: "message", speaker: "assistant", agentName: "Details", sessionTitle: "Launch",
                                     projectName: nil, timestampMs: nil, prefix: "", matched: "Receipt", suffix: "")
        for tab in AgentWorkspaceTab.allCases {
            selection.workspaceTab = tab
            selection.searchDetail = WorkspaceSearchDetail(hit: hit, target: target, text: "Receipt", truncated: true)
            #expect(!workspace.openThread(AgentFixture.target("leaf", turn: "old"), from: selection, in: fixture.snapshot))
            #expect(selection.workspaceTab == tab && selection.searchDetail != nil)
            #expect(workspace.openThread(target, from: selection, in: fixture.snapshot))
            #expect(selection.workspaceTab == .transcript && selection.searchDetail == nil)
            #expect(workspace.sheet?.agent === selection)
            #expect(workspace.chat.drafts.drafts(for: target) === editor)
            #expect(editor.draft.text == "Reviewer only")
        }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func threadNavigationRefusesToHideANonDurableComposerDraft() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.showPrimaryChat()
        let selection = try #require(workspace.sheet?.agent)
        let main = AgentFixture.target("main")
        let editor = workspace.chat.drafts.drafts(for: main)
        editor.draft.text = "Unsaved main draft"
        ChatDrafts.flushPendingWrites()
        let file = try ChatDraftKey(main).file(in: fixture.scratch.appending(path: "Drafts"))
        try FileManager.default.moveItem(at: file, to: fixture.scratch.appending(path: "moved"))
        #expect(!workspace.openThread(AgentSample.target, from: selection, in: fixture.snapshot))
        #expect(workspace.sheet?.agent === selection)
        #expect(editor.draft.text == "Unsaved main draft")
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func threadSearchTakesTypingOnPresentationAndExplicitShortcutOnly() async throws {
        let panel = try await PanelFixture()
        defer { panel.close() }
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        var state = AgentFixture.snapshot()
        let writer = AgentFixture.target("writer")
        state.agents = [
            state.agents[0],
            NativeAgent(target: writer, name: "Writer", role: "implementer", provider: "codex", state: "idle", parentID: "main")
        ]
        state.questions = []
        state.evidence = []
        let peer = AgentEventPeer(state)
        let host = NativeHostStore(home: home.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, github: panel.reader, welcomeDefaults: panel.defaults,
                                  noticeDelivery: .init(available: false, authorize: { false }, add: { _ in }, remove: { _ in }))
        await host.refresh()
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .defaultAppStorage(panel.defaults)
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(shell, width: 1105, height: 730)
        defer { view.close() }
        try await view.wait(for: "Home composer focus") {
            (view.window.firstResponder as? NSTextView)?.accessibilityIdentifier() == "chat-composer"
        }
        try #require(workspace.showAgent(writer))
        func composer() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "worker-composer" }
        }
        func query() -> NSTextField? {
            view.views(NSTextField.self).first { $0.placeholderString == "Search threads" }
        }
        func focusedQuery() async throws -> NSTextView {
            try await view.wait(for: "thread search receives typing") {
                query()?.currentEditor() != nil && query()?.currentEditor() === view.window.firstResponder
            }
            return try #require(query()?.currentEditor() as? NSTextView)
        }
        try await view.wait(for: "Writer composer focus") { composer() != nil && view.window.firstResponder === composer() }
        let editor = try #require(composer())
        editor.insertText("Retain this", replacementRange: editor.selectedRange())
        defer { ChatDrafts.flushPendingWrites() }
        let draft = workspace.chat.drafts.drafts(for: writer).draft
        try await view.wait(for: "Writer draft") { draft.text == "Retain this" }
        try await view.clickButton("Search threads")
        let search = try await focusedQuery()
        search.insertText("Writer", replacementRange: search.selectedRange())
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        view.window.sendEvent(escape)
        try await view.wait(for: "Escape dismissed search") { query() == nil }
        #expect(workspace.sheet?.agent?.node.title == "Writer")
        try #require(view.window.makeFirstResponder(editor))
        try await view.clickButton("Search threads")
        let reopened = try await focusedQuery()
        #expect(reopened.string.isEmpty)

        // Cmd-F must refocus a mounted field. Ordinary composer edits must not.
        try #require(view.window.makeFirstResponder(editor))
        editor.insertText(" draft", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        try await view.wait(for: "updated Writer draft") { draft.text == "Retain this draft" }
        #expect(view.window.firstResponder === editor)
        workspace.threadSearchRequest &+= 1
        let refocused = try await focusedQuery()
        refocused.insertText("Orchestrator", replacementRange: refocused.selectedRange())
        try await view.wait(for: "filtered Orchestrator") {
            !view.widgetElements().contains { $0.id == "agent-thread-" + PortfolioTask.key(for: writer) }
        }
        refocused.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "Return opened Orchestrator") {
            query() == nil && workspace.sheet?.agent?.node.title == "Orchestrator"
        }
        try await view.clickButton("Hide threads")
        try await view.wait(for: "sidebar collapsed") {
            !view.widgetElements().contains { $0.id == "agent-threads" }
        }
        workspace.threadSearchRequest &+= 1
        let revealed = try await focusedQuery()
        #expect(revealed.string.isEmpty)
        #expect(draft.text == "Retain this draft")
        #expect(await peer.writes.isEmpty)
    }

    @Test func duplicateThreadTitlesHaveDistinctAccessibleNamesAndOpenTheExactRecipient() async throws {
        let domain = "ThreadLabels.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let title = String(repeating: "Same line ", count: 7) + "Same line."
        let first = AgentFixture.sidebarThread(712345, title: title)
        let second = AgentFixture.sidebarThread(722345, title: title)
        let unique = AgentFixture.sidebarThread(732345)
        let firstWorker = NativeAgent(target: AgentFixture.target("chat-52a1"), name: "Beacon", role: "researcher",
                                      provider: "codex", state: "idle", parentID: "main")
        let secondWorker = NativeAgent(target: AgentFixture.target("chat-75b2"), name: "Beacon", role: "researcher",
                                       provider: "codex", state: "idle", parentID: "main")
        var state = AgentFixture.snapshot()
        state.agents = [state.agents[0], first, second, unique, firstWorker, secondWorker]
        state.questions = []
        state.evidence = []
        let fixture = try await AgentWorkspaceFixture(id: "main", state: state, defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.showPrimaryChat()
        let size = CGSize(width: 964, height: 656)
        let sheet = OrbitSheet(workspace: workspace, viewport: size, hasDraft: false,
                               restoreStatusItem: { "" }, inWindow: true)
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults)
        let view = HostedView(sheet, width: size.width, height: size.height)
        defer { view.close() }
        for (agent, label) in [(first, title + " · 12345"), (second, title + " · 22345"), (unique, unique.name)] {
            let id = "agent-thread-" + PortfolioTask.key(for: agent.target)
            try await view.wait(for: id) { view.widgetElements().contains { $0.id == id } }
            let button = try #require(view.widgetElements().first { $0.id == id })
            #expect(!button.isSelected && button.label == label)
            #expect(button.help.hasPrefix(label + " · Individual thread"))
        }
        for (worker, label) in [(firstWorker, "Beacon · 52a1"), (secondWorker, "Beacon · 75b2")] {
            let key = PortfolioTask.key(for: worker.target)
            let button = try #require(view.widgetElements().first { $0.id == "agent-thread-" + key })
            #expect(button.label == label)
            #expect(button.help.hasPrefix(label + " · Researcher"))
            try button.press()
            try await view.wait(for: "exact recipient " + label) {
                workspace.sheet?.agent?.node.hostAgent?.target == worker.target
                    && view.widgetElements().contains { $0.id == "graph-message-recipient" && $0.value == "To " + label }
            }
        }
    }

    @Test func statusRowsFollowTheLiveRecipientWithoutSwitchingModes() async throws {
        let domain = "ThreadSelection.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var state = AgentFixture.snapshot()
        let writer = AgentFixture.target("writer")
        let designer = AgentFixture.target("designer")
        state.agents = [
            state.agents[0],
            NativeAgent(target: writer, name: "Writer", role: "implementer", provider: "codex", state: "idle", parentID: "main"),
            NativeAgent(target: designer, name: "Designer", role: "reviewer", provider: "cursor", state: "idle", parentID: "main")
        ]
        state.questions = []
        state.evidence = []
        let fixture = try await AgentWorkspaceFixture(id: "main", state: state, defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.showPrimaryChat()
        let size = CGSize(width: 964, height: 656)
        let sheet = OrbitSheet(workspace: workspace, viewport: size, hasDraft: false,
                               restoreStatusItem: { "" }, inWindow: true)
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults)
        let view = HostedView(sheet, width: size.width, height: size.height)
        defer { view.close() }
        let head = "agent-thread-" + GraphModel.rootID
        let child = "agent-thread-" + PortfolioTask.key(for: writer)
        let sibling = "agent-thread-" + PortfolioTask.key(for: designer)
        func element(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        func press(_ id: String) async throws {
            try await view.wait(for: id) { element(id)?.isEnabled == true }
            try #require(element(id)).press()
        }
        func check(_ selected: String, _ name: String) async throws {
            try await view.wait(for: "recipient " + name) { element("graph-message-recipient")?.value == "To " + name }
            let rows = view.widgetElements().filter { [head, child, sibling].contains($0.id) }
            #expect(Set(rows.map(\.id)) == [head, child, sibling])
            #expect(rows.filter(\.isSelected).map(\.id) == [selected])
            #expect(workspace.sheet?.agent?.node.title == name)
        }

        try await press("agent-threads-status")
        try await view.wait(for: "Waiting section") { element("agent-threads-group-waiting") != nil }
        try await check(head, "Orchestrator")
        try await press(child)
        try await check(child, "Writer")
        try await press(sibling)
        try await check(sibling, "Designer")
        try await press(head)
        try await check(head, "Orchestrator")
        let draft = workspace.chat.drafts.drafts(for: designer)
        draft.draft.text = "Retain these notes"
        defer { ChatDrafts.flushPendingWrites() }

        // Route the same target that the Tasks panel passes to the
        // workspace, with no direct button interaction inside the sidebar.
        let current = try #require(workspace.sheet?.agent)
        try #require(workspace.openThread(designer, from: current, in: fixture.snapshot))
        try await check(sibling, "Designer")
        // Search immediately, while the new composer's automatic focus may still be pending.
        try await press("agent-threads-search")
        try await view.wait(for: "focused thread search") {
            view.views(NSTextField.self).contains {
                $0.placeholderString == "Search threads" && $0.currentEditor() != nil
                    && $0.currentEditor() === view.window.firstResponder
            }
        }
        let editor = try #require(view.window.firstResponder as? NSTextView)
        editor.insertText("Writer", replacementRange: NSRange(location: 0, length: 0))
        try await view.wait(for: "filtered Writer") { element(child) != nil && element(sibling) == nil }
        editor.insertNewline(nil)
        try await view.wait(for: "unfiltered Status") { element("agent-threads-group-waiting") != nil }
        try await check(child, "Writer")
        #expect(element(sibling)?.value.contains("Draft") == true)
        try await press("agent-threads-tree")
        try await press(sibling)
        try await check(sibling, "Designer")
        #expect(workspace.chat.drafts.drafts(for: designer) === draft)
        #expect(draft.draft.text == "Retain these notes")
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test(arguments: [100, 130])
    func escapeAfterSelectingSideHistoryKeepsBothFollowUpDrafts(zoom: Int) async throws {
        let domain = "SideHistory.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(408, forKey: MacPreference.agentSideChatWidth.rawValue)
        var state = AgentFixture.snapshot()
        let parent = try #require(state.agents.first { $0.id == "leaf" })
        func topic(_ id: String, _ name: String) -> NativeAgent {
            let target = NativeTarget(homeID: state.homeID, ownerID: state.ownerID, epoch: 1, conversationID: id,
                taskID: "side_chat", attemptID: "a", generation: 1, revision: 1,
                executionID: "exec-" + id, sessionID: "session-" + id, turnID: nil)
            var agent = NativeAgent(target: target, name: name, role: "side_chat",
                                    provider: parent.provider, state: "idle", parentID: parent.id)
            agent.messages = [NativeMessage(id: id + "-reply", role: "assistant", text: "Done.", status: "completed")]
            return agent
        }
        let first = topic("side-a", "Earlier topic")
        state.sideChats = [first]
        let fixture = try await AgentWorkspaceFixture(state: state, defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.zoom.set(zoom)
        let draft = workspace.chat.drafts.drafts(for: parent.target).draft
        draft.text = "Parent draft"
        let a = workspace.chat.drafts.drafts(for: first.target).draft
        a.text = "Earlier follow-up"
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults)
        let view = HostedView(shell, width: 1105, height: 730)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try #require(workspace.showAgent(parent.target))
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "side-chat-composer" }
        }
        func focused(_ text: String) -> Bool {
            editor()?.string == text && view.window.firstResponder === editor()
        }
        try await view.clickButton("Open Side Chat")
        try await view.wait(for: "original follow-up focused") { focused(a.text) }
        try await view.clickButton("New side chat")
        try await view.wait(for: "new question focused") { focused("") }
        let source = SideChats.Source(parent.target, in: state)
        let id = try #require(workspace.chat.sideChats.selected[source])
        let second = topic(id, "Latest topic")
        let b = workspace.chat.drafts.drafts(for: second.target).draft
        b.text = "Latest follow-up"
        var next = NativeHostSnapshot(ownerID: state.ownerID, homeID: state.homeID, cursor: state.cursor + 1,
                                      service: state.service, readOnly: false, observedAtMs: state.observedAtMs)
        next.agents = state.agents
        next.sideChats = [first, second]
        await fixture.peer.publish(next)
        await workspace.host.refresh()
        try await view.wait(for: "latest follow-up focused") { focused(b.text) }
        try await view.selectAstraMenu("side-chat-history", option: first.name)
        try await view.wait(for: "prior follow-up focused") { focused(a.text) }
        #expect(!AstraModalMonitor.hasPopover(in: view.window))
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        try #require(AstraModalMonitor.route(escape))
        try await view.wait(for: "first Escape closed Side Chat") { editor() == nil }
        try await view.clickButton("Open Side Chat")
        try await view.wait(for: "same follow-up focused") { focused(a.text) }
        try await view.clickButton("Close side chat")
        try await view.wait(for: "close button retained original chat") { editor() == nil }
        #expect(a.text == "Earlier follow-up" && b.text == "Latest follow-up")
        #expect(draft.text == "Parent draft" && workspace.sheet?.agent?.node.hostAgent?.id == parent.id)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func threadSearchOwnsEscapeWhileADockedSideQuestionIsOpen() async throws {
        let domain = "SideSearch.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = try await AgentWorkspaceFixture(defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        // The titlebar fits the window to the screen. Keep all three
        // panels docked even on a 1024-point display (1125 logical minimum).
        workspace.zoom.set(80)
        let scale = workspace.zoom.scale
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults)
        let view = HostedView(shell, width: 1240 * scale, height: 800 * scale)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try #require(workspace.showAgent(AgentFixture.target("leaf")))
        func editor(_ id: String) -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == id }
        }
        func query() -> NSTextField? {
            view.views(NSTextField.self).first { $0.placeholderString == "Search threads" }
        }
        try await view.clickButton("Open Side Chat")
        try await view.wait(for: "docked composer focused") {
            editor("side-chat-composer") != nil && view.window.firstResponder === editor("side-chat-composer")
        }
        let side = try #require(editor("side-chat-composer"))
        side.insertText("Keep this question", replacementRange: side.selectedRange())
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        try await view.clickButton("Search threads")
        try await view.wait(for: "thread query focused") {
            query()?.currentEditor() != nil && query()?.currentEditor() === view.window.firstResponder
        }
        let search = try #require(query()?.currentEditor() as? NSTextView)
        search.insertText("Details", replacementRange: search.selectedRange())
        try await view.wait(for: "active query") { query()?.stringValue == "Details" }
        try #require(!AstraModalMonitor.route(escape))
        view.window.sendEvent(escape)
        try await view.wait(for: "Escape dismissed only thread search") { query() == nil }
        #expect(editor("side-chat-composer") === side && side.string == "Keep this question")
        let parent = try #require(editor("worker-composer"))
        try #require(view.window.makeFirstResponder(parent))
        #expect(!AstraModalMonitor.route(escape))
        try #require(view.window.makeFirstResponder(side))
        try #require(AstraModalMonitor.route(escape))
        try await view.wait(for: "refocused side question closed") { editor("side-chat-composer") == nil }
        #expect(editor("worker-composer") === parent)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test(arguments: WorkspaceZoom.levels)
    func zoomedReaderAndChatReceiveHitsBeforeCoveredViews(zoom: Int) async throws {
        let domain = "ReaderHitTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = try await AgentWorkspaceFixture(id: "main", defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.zoom.set(zoom)
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults)
            .transaction { $0.disablesAnimations = true }
        let view = HostedView(shell, width: 1024, height: 642)
        defer { view.close() }
        view.window.simulatesKeyWindow = true

        func checkHit(_ id: String) async throws {
            func button() -> HostedWidgetElement? {
                view.widgetElements().first { $0.id == id && $0.isEnabled && $0.role == .button }
            }
            try await view.wait(for: id) { button()?.frame != nil }
            let frame = try #require(button()?.frame)
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let windowHit = view.window.accessibilityHitTest(point) as AnyObject?
            let hostHit = view.host.accessibilityHitTest(point) as AnyObject?
            #expect(windowHit?.accessibilityIdentifier?() == id, "\(zoom)% \(id) at \(frame)")
            #expect(hostHit?.accessibilityIdentifier?() == id, "\(zoom)% \(id) at \(frame)")
        }

        // At 130% on a 1024-point display there is no room for docked
        // Threads. Exercise the same search control in its drawer.
        func checkThreads() async throws {
            func visible(_ id: String) -> Bool {
                view.widgetElements().contains { $0.id == id && $0.isEnabled }
            }
            try await view.wait(for: "Threads in chat") {
                visible("agent-threads-open") || visible("agent-threads-search")
            }
            let collapsed = visible("agent-threads-open")
            if collapsed {
                try await checkHit("agent-threads-open")
                try await view.clickButton("Show threads")
            }
            try await checkHit("agent-threads-search")
            if collapsed {
                try await view.clickButton("Hide threads")
                try await checkHit("agent-threads-open")
            }
        }

        try await checkHit("workspace-find-agent")
        try #require(workspace.showAgent(AgentFixture.target("main")))
        try await checkThreads()
        try FileManager.default.createDirectory(at: fixture.scratch, withIntermediateDirectories: true)
        let file = fixture.scratch.appending(path: "Plan.md")
        try "# Plan".write(to: file, atomically: true, encoding: .utf8)
        workspace.filePreviews.open(FilePreviewRequest(target: file.path))
        try await checkHit("file-preview-source")
        try await checkHit("file-preview-close")
        #expect(!view.widgetElements().contains { $0.id == "agent-window" })
        try await view.clickButton("Close preview")
        try await checkThreads()
        try await view.clickButton("Close conversation")
        try await checkHit("workspace-find-agent")
    }

    @Test func escapeAfterQuotingASelectedAnswerClosesOnlySideChat() async throws {
        let domain = "QuotedAnswer.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(287, forKey: MacPreference.agentTaskRailWidth.rawValue)
        defaults.set(408, forKey: MacPreference.agentSideChatWidth.rawValue)
        var state = AgentFixture.snapshot()
        let text = "Coordinate field inspections. Collect the harvest."
        let index = try #require(state.agents.firstIndex { $0.id == "scope" })
        state.agents[index].messages = [NativeMessage(id: "1", role: "assistant", text: text, status: "completed")]
        let fixture = try await AgentWorkspaceFixture(id: "scope", state: state, defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        let target = state.agents[index].target
        let draft = workspace.chat.drafts.drafts(for: target).draft
        let original = "Lead draft stays here"
        draft.text = original
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults)
        let view = HostedView(shell, width: 1105, height: 730)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try #require(workspace.showAgent(target))
        func editor(_ id: String) -> NSTextView? {
            view.views(NSTextView.self).first { $0.accessibilityIdentifier() == id }
        }
        func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        try await view.wait(for: "original draft focused") {
            editor("worker-composer")?.string == original && view.window.firstResponder === editor("worker-composer")
        }
        let parent = try #require(editor("worker-composer"))
        for (zoom, phrase) in [(100, "Coordinate field"), (100, "inspections"), (130, text)] {
            workspace.zoom.set(zoom)
            try await view.wait(for: "selectable answer") { editor("chat-answer-text") != nil }
            let answer = try #require(editor("chat-answer-text"))
            try #require(view.window.makeFirstResponder(answer))
            answer.setSelectedRange((text as NSString).range(of: phrase))
            let shortcut = try key(1, "S", [.command, .shift])
            try #require(view.window.performKeyEquivalent(with: shortcut))
            try await view.wait(for: "quote with keyboard focus") {
                editor("side-chat-composer")?.string == SideChats.quote(phrase) &&
                    view.window.firstResponder === editor("side-chat-composer")
            }
            let side = try #require(editor("side-chat-composer"))
            #expect(parent.isEditable == (zoom == 100))
            #expect(side.undoManager !== parent.undoManager)
            let escape = try key(53, "\u{1b}")
            let modified = try key(53, "\u{1b}", .option)
            #expect(!AstraModalMonitor.route(modified))
            if phrase == "inspections" {
                side.setMarkedText("中", selectedRange: NSRange(location: 1, length: 0), replacementRange: side.selectedRange())
                try #require(side.hasMarkedText())
                #expect(!AstraModalMonitor.route(escape))
                side.unmarkText()
            }
            // Exercise the local event route before SwiftUI tries any window shortcut.
            try #require(AstraModalMonitor.route(escape))
            try await view.wait(for: "returned to the unchanged conversation") {
                editor("side-chat-composer") == nil && editor("worker-composer") === parent && parent.isEditable
            }
            #expect(parent.string == original && draft.text == original)
            #expect(await fixture.peer.writes.isEmpty)
        }
    }

    @Test func compactDrawersExposeTheirControlsAtTheDisplayedCenters() async throws {
        let domain = "AgentDrawer.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = try await AgentWorkspaceFixture(id: "main", defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .environment(\.accessibilityEnabled, true).transaction { $0.disablesAnimations = true }
            .defaultAppStorage(defaults)
        let view = HostedView(shell, width: 850, height: 642)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try #require(workspace.showAgent(AgentFixture.target("main")))
        func node(_ id: String) -> HostedWidgetElement? { view.widgetElements().first { $0.id == id } }
        func press(_ id: String) async throws {
            try await view.wait(for: id) { node(id)?.isEnabled == true }
            try #require(node(id)).press()
        }
        func checkHit(_ id: String, inScroll: Bool = false) throws {
            let target = try #require(node(id))
            let frame = try #require(target.frame)
            let point = CGPoint(x: frame.midX, y: frame.midY)
            #expect(target.isEnabled)
            let hit = view.host.accessibilityHitTest(point) as AnyObject?
            #expect(hit?.accessibilityIdentifier?() == id)
            // AppKit returns the enclosing scroll area at window level.
            if !inScroll {
                let windowHit = view.window.accessibilityHitTest(point) as AnyObject?
                #expect(windowHit?.accessibilityIdentifier?() == id)
            }
        }
        try await press("agent-rail-open")
        let task = "agent-rail-task-" + PortfolioTask.key(for: AgentFixture.target("leaf"))
        try await view.wait(for: "task drawer") { node("agent-rail-close") != nil && node(task) != nil }
        try checkHit("agent-rail-close")
        try checkHit("agent-rail-divider")
        #expect(node("agent-threads-search") == nil)
        #expect(node("chat-composer") == nil)
        try await press("agent-rail-close")
        try await press("agent-side-chat-open")
        try await view.wait(for: "focused side editor") {
            (view.window.firstResponder as? NSTextView)?.accessibilityIdentifier() == "side-chat-composer"
        }
        try checkHit("side-chat-close")
        try checkHit("agent-rail-divider")
        try checkHit("side-chat-composer")
        let editor = try #require(view.window.firstResponder as? NSTextView)
        #expect(editor.isEditable && node("chat-composer") == nil)
        // At 90% Side Chat docks. Opening Threads must now isolate the
        // opposite drawer without discarding the right editor.
        workspace.zoom.set(90)
        try await press("agent-threads-open")
        try await view.wait(for: "Threads covers the docked editor") {
            !editor.isEditable && node("agent-threads-close")?.isEnabled == true
        }
        #expect(!view.widgetElements().contains { $0.id.hasPrefix("side-chat-") || $0.id == "agent-rail-divider" })
        try await press("agent-threads-close")
        try await view.wait(for: "restored docked editor") { editor.isEditable && node("side-chat-close") != nil }
        workspace.zoom.reset()
        try await press("side-chat-close")
        try await press("agent-rail-open")
        try await view.wait(for: "visible task in reopened drawer") { node(task) != nil }
        try checkHit(task, inScroll: true)
        try await press(task)
        try await view.wait(for: "selected task replaces drawer") {
            workspace.sheet?.agent?.node.hostAgent?.id == "leaf" && node("agent-rail-close") == nil
        }
        #expect(node("agent-threads-search")?.isEnabled == true)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func sideChatReplacesTheAccessibleRailAcrossDockAndDrawerTransitions() async throws {
        let domain = "AgentPanels.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = try await AgentWorkspaceFixture(defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        try #require(workspace.showAgent(AgentFixture.target("leaf")))
        let size = CGSize(width: 1105, height: 730)
        let sheet = OrbitSheet(workspace: workspace, viewport: size, hasDraft: false,
                               restoreStatusItem: { "" }, inWindow: true)
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults)
        let view = HostedView(sheet, width: size.width, height: size.height)
        defer { view.close() }

        func hit(_ id: String) -> Bool {
            guard let frame = view.widgetElements().first(where: { $0.id == id })?.frame else { return false }
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let target = view.window.accessibilityHitTest(point) as AnyObject?
            return target?.accessibilityIdentifier?() == id && target?.isAccessibilityEnabled?() == true
        }
        func visible(_ id: String) -> Bool { view.widgetElements().contains { $0.id == id && $0.isEnabled } }
        func hiddenRail() -> Bool {
            !view.widgetElements().contains {
                $0.id == "agent-thread-rail" || ($0.id.hasPrefix("agent-rail-") && $0.id != "agent-rail-divider")
                    || $0.value == "No past tasks." || $0.label == "No past tasks."
            }
        }
        let thread = "agent-thread-" + PortfolioTask.key(for: AgentFixture.target("leaf"))
        try await view.wait(for: "active Tasks and Git beside the selected thread") {
            visible("agent-rail-close") && visible(thread)
        }
        #expect(hit("agent-rail-close"))
        let parent = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "worker-composer" })
        try await view.selectAstraMenu("agent-rail-tasks-filter", option: "History · 0")
        try await view.clickButton("Open Side Chat")
        try await view.wait(for: "docked Side Chat") { visible("side-chat-close") }
        #expect(hiddenRail())
        #expect(visible("agent-tab-timeline") && parent.isEditable)
        let side = try #require(view.views(NSTextView.self).first { $0.accessibilityIdentifier() == "side-chat-composer" })
        #expect(hit("side-chat-close") && hit("side-chat-composer"))
        // The same windows and editors cross both size thresholds.
        workspace.zoom.set(130)
        try await view.wait(for: "drawer isolates parent") { !parent.isEditable && visible("side-chat-close") }
        #expect(hiddenRail())
        #expect(!view.widgetElements().contains { $0.id == "agent-tab-timeline" || $0.id == "worker-composer" })
        #expect(side.isEditable && view.window.firstResponder !== parent)
        try await view.wait(for: "zoomed drawer close and editor targets") {
            hit("side-chat-close") && hit("side-chat-composer")
        }
        workspace.zoom.reset()
        try await view.wait(for: "parent available beside Side Chat") { parent.isEditable && visible("agent-tab-timeline") }
        #expect(hiddenRail())
        try await view.wait(for: "restored docked close and editor targets") {
            hit("side-chat-close") && hit("side-chat-composer")
        }
        try await view.clickButton("Close side chat")
        try await view.wait(for: "original filter restored") {
            view.widgetElements().contains { $0.id == "agent-rail-tasks-filter" && $0.isEnabled && $0.value == "History, 0" }
        }
        #expect(visible("agent-rail-close") && visible(thread))
        #expect(hit("agent-rail-close"))
        #expect(!view.widgetElements().contains { $0.id.hasPrefix("side-chat-") })
        #expect(view.views(NSTextView.self).contains { $0 === parent })
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func sidebarModeSurvivesConversationSwitchAndSessionCancellation() async throws {
        let domain = "AgentThreads.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = try await AgentWorkspaceFixture(defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        workspace.showPrimaryChat()
        let main = try #require(workspace.chat.main?.target)
        let editor = workspace.chat.drafts.drafts(for: main)
        editor.draft.text = "Draft for the orchestrator"
        defer { ChatDrafts.flushPendingWrites() }
        let size = CGSize(width: 1250, height: 760)
        let sheet = OrbitSheet(workspace: workspace, viewport: size, hasDraft: false,
                               restoreStatusItem: { "" }, inWindow: true)
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults)
        let view = HostedView(sheet, width: size.width, height: size.height)
        defer { view.close() }
        func element(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        func press(_ id: String) async throws {
            try await view.wait(for: id) { element(id)?.isEnabled == true }
            try #require(element(id)).press()
        }
        let leaf = "agent-thread-" + PortfolioTask.key(for: AgentSample.target)
        try await press("agent-threads-status")
        let group = "agent-threads-group-needsMe"
        try await view.wait(for: "question group") { element(group) != nil }
        try await press(leaf)
        try await view.wait(for: "switch to reviewer") {
            workspace.sheet?.agent?.node.hostAgent?.target == AgentSample.target && element(group) != nil
        }
        #expect(element(leaf)?.value.contains("Claude · observed") == true)
        let head = "agent-thread-" + GraphModel.rootID
        try await view.wait(for: "inactive orchestrator draft") { element(head)?.value.contains("Draft") == true }
        #expect(element(leaf)?.value.contains("Draft") == false)
        try await press("agent-tab-timeline")
        let selection = try #require(workspace.sheet?.agent)
        try await view.wait(for: "Timeline") { selection.workspaceTab == .timeline }
        try await press("agent-threads-new")
        try await view.wait(for: "New session attached") { workspace.sessionOrigin === selection }
        workspace.cancelSessionPanel()
        try await view.wait(for: "return to reviewer") {
            element(group)?.isEnabled == true && workspace.sheet?.agent === selection
        }
        #expect(selection.workspaceTab == .timeline)
        try await press("agent-threads-close")
        try await press("agent-threads-open")
        try await view.wait(for: "retain grouping") {
            let row = element(group)
            return row?.role == .button && row?.isEnabled == true
        }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func sessionPanelCancellationRetainsTheMountedSelectionOnlyWithinItsSession() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { ChatDrafts.flushPendingWrites(); fixture.close() }
        let workspace = fixture.workspace
        let leaf = AgentFixture.target("leaf")
        try #require(workspace.showAgent(leaf))
        let editor = workspace.chat.drafts.drafts(for: leaf)
        editor.draft.text = "Stay here"
        let selection = try #require(workspace.sheet?.agent)
        selection.workspaceTab = .timeline
        workspace.showNewSession()
        #expect(workspace.sessionOrigin === selection)
        workspace.cancelSessionPanel()
        #expect(workspace.sheet?.agent === selection)
        #expect(selection.workspaceTab == .timeline)
        #expect(editor.draft.text == "Stay here")
        workspace.showNewSession()
        workspace.displayedSessionID = "another"
        workspace.cancelSessionPanel()
        #expect(workspace.sheet == nil)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func agentNavigationExposesOnlyConversationTimelineTaskAndFiles() {
        #expect(AgentWorkspaceTab.tabs.map(\.rawValue) == ["Chat", "Timeline"])
        #expect(AgentWorkspaceTab.destinations == [.task, .files])
        #expect(AgentWorkspaceTab.allCases == AgentWorkspaceTab.tabs + AgentWorkspaceTab.destinations)
        for removed in ["Results", "Browser", "Details", "Activity"] {
            #expect(AgentWorkspaceTab(rawValue: removed) == nil)
        }
    }

    @Test(arguments: ["main", "scope", "leaf"])
    func agentConversationFillsWindowAcrossTabsAndResize(id: String) async throws {
        let domain = "AgentWindow.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fixture = try await AgentWorkspaceFixture(id: id, defaults: defaults)
        defer { fixture.close() }
        let workspace = fixture.workspace
        let target = AgentFixture.target(id)
        workspace.showAgent(fixture.selection.node, in: fixture.snapshot)
        let selection = try #require(workspace.sheet?.agent)
        #expect(selection.node.hostAgent?.target == target)
        let buffer = workspace.chat.drafts.drafts(for: target)
        buffer.draft.text = "Draft for " + id
        let sheet = OrbitSheet(workspace: workspace, viewport: CGSize(width: 850, height: 540),
                               hasDraft: true, restoreStatusItem: { "" })
            .environment(workspace).environment(workspace.host).environment(workspace.store)
            .environmentObject(workspace.chat).environment(\.accessibilityEnabled, true)
            .defaultAppStorage(defaults)
        let view = HostedView(sheet, width: 850, height: 540)
        defer { view.close() }
        func element(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id }
        }
        for (zoom, size) in [(80, CGSize(width: 850, height: 540)), (130, CGSize(width: 1240, height: 800))] {
            workspace.zoom.set(zoom)
            view.window.setContentSize(size)
            for tab in AgentWorkspaceTab.tabs {
                let tabID = "agent-tab-" + tab.id
                try await view.wait(for: tabID) { element(tabID)?.isEnabled == true }
                try #require(element(tabID)).press()
                try await view.wait(for: "full-window \(id) \(tab.rawValue) at \(zoom)%") {
                    guard selection.workspaceTab == tab, let frame = element("agent-window")?.frame else { return false }
                    let bounds = view.window.convertToScreen(view.window.contentLayoutRect)
                    return abs(frame.width - bounds.width) < 2 && abs(frame.height - bounds.height) < 2
                        && abs(frame.midX - bounds.midX) < 2 && abs(frame.midY - bounds.midY) < 2
                }
                #expect(view.window.attachedSheet == nil && workspace.sheet?.agent === selection)
            }
        }
        try await view.pressWidget("Close conversation")
        try await view.wait(for: "return from Timeline") { workspace.sheet == nil && element("agent-window") == nil }
        #expect(workspace.chat.drafts.drafts(for: target) === buffer)
        #expect(buffer.draft.text == "Draft for " + id)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func transcriptAndAllDataTabsStayOnOneAssignmentWithoutImplicitEffects() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let worker = fixture.workspace.chat.drafts.drafts(for: AgentSample.target)
        let main = fixture.workspace.chat.drafts.drafts(for: AgentFixture.target("main"))
        worker.draft.text = "Only for the reviewer"
        main.draft.text = "Only for main"
        let view = fixture.open()
        defer { view.close() }
        #expect(fixture.selection.workspaceTab == .transcript)
        try await view.wait(for: "question in direct conversation") { view.displayedText("Include tax?") != nil }

        func visit(_ tab: AgentWorkspaceTab, _ text: String) async throws {
            fixture.selection.workspaceTab = tab
            try await view.wait(for: tab.rawValue) { view.displayedText(text) != nil }
        }
        try await visit(.task, AgentSample.brief)
        #expect(view.displayedText("observed") != nil)
        #expect(view.displayedText("requested") != nil)
        #expect(view.displayedText("Identity and ownership") == nil)
        try await visit(.timeline, AgentSample.update)
        #expect(view.displayedText("Result verified") != nil)
        #expect(view.displayedText("Mark read") == nil)
        let feed = fixture.workspace.host.events(for: AgentSample.target)
        let recorded = try #require(feed.rows.first { $0.category == "result" })
        #expect(recorded.text == AgentSample.result)
        #expect(!recorded.read)
        try await visit(.files, "Files and evidence")
        try await visit(.transcript, "Include tax?")
        let reads = await fixture.peer.reads
        #expect(reads.count == 1)
        #expect(reads.allSatisfy { $0.target == AgentSample.target && $0.scoped == true })
        #expect(await fixture.peer.writes.isEmpty)
        #expect(worker.draft.text == "Only for the reviewer")
        #expect(main.draft.text == "Only for main")
    }

    @Test func enteringTimelineRecoversAnInterruptedFirstPageOnlyForTheSelectedWorker() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        await fixture.peer.interruptReads(1)
        let view = fixture.open()
        defer { view.close() }
        let feed = fixture.workspace.host.events(for: AgentSample.target)
        let deadline = ContinuousClock.now + .seconds(3)
        while await fixture.peer.reads.isEmpty {
            try #require(ContinuousClock.now < deadline, "No initial worker read")
            await Task.yield()
        }
        try await view.wait(for: "interrupted first page in Chat") {
            feed.following && !feed.isLoading && view.displayedText("Include tax?") != nil
        }
        try #require(!feed.hasPage && feed.problem == nil)
        for _ in 0..<2 {
            fixture.selection.workspaceTab = .timeline
            try await view.wait(for: "worker Timeline after interruption") {
                feed.isCurrent && view.displayedText(AgentSample.update) != nil
            }
            #expect(view.displayedText("Result verified") != nil)
            #expect(view.displayedText("Event history unavailable.") == nil)
            fixture.selection.workspaceTab = .transcript
            try await view.wait(for: "same worker Chat") { view.displayedText("Include tax?") != nil }
        }
        let reads = await fixture.peer.reads
        #expect(reads.count == 2)
        #expect(reads.allSatisfy { $0.scoped == true && $0.target == AgentSample.target })
        #expect(await fixture.peer.writes.isEmpty)
        #expect(feed.rows.allSatisfy { !$0.read && !$0.acknowledged })
    }

    @Test(arguments: [false, true])
    func interruptedReadSettlesWhileTimelineIsVisible(restored: Bool) async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await fixture.peer.interruptReads(1, after: gate)
        if restored { fixture.selection.workspaceTab = .timeline }
        let view = fixture.open()
        defer { view.close() }
        let feed = fixture.workspace.host.events(for: AgentSample.target)
        let deadline = ContinuousClock.now + .seconds(3)
        while await fixture.peer.reads.isEmpty {
            try #require(ContinuousClock.now < deadline, "No pending read")
            await Task.yield()
        }
        if !restored {
            try await view.wait(for: "active worker Chat") { view.displayedText("Include tax?") != nil }
            fixture.selection.workspaceTab = .timeline
        }
        try await view.wait(for: "Timeline awaiting worker events") {
            feed.isLoading && view.displayedText("Include tax?") == nil && !view.views(NSScrollView.self).isEmpty
        }
        #expect(await fixture.peer.reads.count == 1)
        release.finish()
        try await view.wait(for: "same worker Timeline") {
            feed.isCurrent && view.displayedText(AgentSample.update) != nil
        }
        let reads = await fixture.peer.reads
        #expect(reads.count == 2)
        #expect(reads.allSatisfy { $0.scoped == true && $0.target == AgentSample.target })
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func repeatedlyInterruptedTimelineHasOneRecoveryPerVisit() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        await fixture.peer.interruptReads(2)
        fixture.selection.workspaceTab = .timeline
        let view = fixture.open()
        defer { view.close() }
        let feed = fixture.workspace.host.events(for: AgentSample.target)
        let deadline = ContinuousClock.now + .seconds(3)
        while await fixture.peer.reads.count < 2 {
            try #require(ContinuousClock.now < deadline, "Missing single recovery")
            await Task.yield()
        }
        try await view.wait(for: "quiet unavailable Timeline") {
            !feed.isLoading && view.displayedText("Event history unavailable.") != nil
        }
        #expect(!feed.hasPage && feed.following)
        fixture.selection.workspaceTab = .transcript
        try await view.wait(for: "same worker Chat") { view.displayedText("Include tax?") != nil }
        #expect(await fixture.peer.reads.count == 2)
        fixture.selection.workspaceTab = .timeline
        try await view.wait(for: "new visit can load again") {
            feed.isCurrent && view.displayedText(AgentSample.update) != nil
        }
        let reads = await fixture.peer.reads
        #expect(reads.count == 3)
        #expect(reads.allSatisfy { $0.scoped == true && $0.target == AgentSample.target })
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func resultDispositionStaysWithinTheSelectedAssignmentAndSession() throws {
        var state = AgentFixture.snapshot()
        let scope = try AgentSample.scope(state)
        let verified = AgentSample.task()
        let delivered = AgentSample.task(delivered: true)
        #expect(scope.resultStatus(for: verified, in: state) == "Verified")
        #expect(scope.resultStatus(for: delivered, in: state) == "Delivered")
        state.agents[2].parentDelivered = false
        #expect(scope.resultStatus(for: delivered, in: state) == nil)
        state.agents[2].parentDelivered = true
        #expect(scope.resultStatus(for: verified, in: state) == "Delivered")
        #expect(!scope.matches(state))
        #expect(scope.resultStatus(for: AgentSample.task(AgentFixture.target("leaf", revision: 1)), in: state) == nil)
        #expect(scope.resultStatus(for: delivered, in: AgentFixture.snapshot(generation: 2)) == nil)
        state.workspaceSessionID = "another-session"
        #expect(scope.resultStatus(for: delivered, in: state) == nil)
    }

    @Test func restoredTaskShowsDeliveryWhileTheEventPageStillSaysVerified() async throws {
        var state = AgentFixture.snapshot()
        state.questions = []
        state.agents[2] = NativeAgent(target: AgentSample.target, name: "Details", role: "reviewer",
                                      provider: "claude", state: "completed", parentID: "scope", parentDelivered: false)
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        fixture.selection.workspaceTab = .task
        let view = fixture.open()
        defer { view.close() }
        let host = fixture.workspace.host
        let feed = host.events(for: AgentSample.target)
        try await view.wait(for: "verified report awaiting acceptance") {
            feed.isCurrent && view.displayedText("Verified") != nil
        }
        await fixture.peer.interruptReads(4)
        func project(_ worker: NativeAgent, cursor: UInt64) async throws {
            var next = NativeHostSnapshot(ownerID: state.ownerID, homeID: state.homeID, cursor: cursor,
                                          service: state.service, readOnly: false, observedAtMs: state.observedAtMs)
            next.agents = state.agents
            next.agents[2] = worker
            await fixture.peer.publish(next)
            await host.refresh()
            try #require(host.snapshot?.cursor == cursor)
        }
        var worker = state.agents[2]
        worker.parentDelivered = true
        for (index, archived) in [false, true, false].enumerated() {
            worker.archived = archived
            try await project(worker, cursor: UInt64(index + 2))
            try await view.wait(for: "accepted result during archive and restore") {
                view.displayedText("Delivered") != nil && view.displayedText("Verified") == nil
            }
            #expect(feed.task?.delivered == false)
        }
        let next = NativeAgent(target: AgentFixture.target("leaf", revision: 3), name: "Details",
                               role: "reviewer", provider: "claude", state: "idle", parentID: "scope")
        try await project(next, cursor: 5)
        try await view.wait(for: "no result carried into a new assignment") {
            view.displayedText("Delivered") == nil && view.displayedText("Verified") == nil
        }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func taskActionsStayCollapsedAndOpeningThemDoesNotActOnTheAssignment() async throws {
        var state = AgentFixture.snapshot()
        state.questions = []
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        fixture.selection.workspaceTab = .task
        let view = fixture.open()
        defer { view.close() }
        func hasAction(_ id: String) -> Bool { view.widgetElements().contains { $0.id == id } }
        try await view.wait(for: "task actions") {
            view.widgetElements().contains { $0.label == "Task actions" && $0.role == .button }
        }
        #expect(!hasAction("agent-check-delivery"))
        #expect(!hasAction("agent-tab-details"))
        #expect(!hasAction("agent-tab-activity"))
        try await view.pressWidget("Task actions")
        try await view.wait(for: "lifecycle controls") { hasAction("agent-check-delivery") }
        #expect(view.displayedText("Identity and ownership") == nil)
        #expect(fixture.selection.workspaceTab == .task)
        try await view.pressWidget("Task actions")
        try await view.wait(for: "lifecycle controls hidden") { !hasAction("agent-check-delivery") }
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func mainConversationHasItsOwnScopeAndNoImplicitAgentSelection() async throws {
        let fixture = try await AgentWorkspaceFixture(id: "main")
        defer { fixture.close() }
        let view = fixture.open()
        defer { view.close() }
        let host = fixture.workspace.host
        let target = AgentFixture.target("main")
        try await view.wait(for: "root subscription") { host.events(for: target).isCurrent }
        #expect(fixture.selection.workspaceTab == .transcript)
        #expect(view.displayedText("Include tax?") == nil)
        #expect(await fixture.peer.reads.allSatisfy { $0.target == target })
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func emptyRootShowsItsChildrenWithoutInventingMilestonesOrResults() async throws {
        let fixture = try await AgentWorkspaceFixture(id: "main")
        defer { fixture.close() }
        let view = fixture.open()
        defer { view.close() }
        let feed = fixture.workspace.host.events(for: AgentFixture.target("main"))
        try await view.wait(for: "root page") { feed.isCurrent }
        let panes: [(AgentWorkspaceTab, String)] = [
            (.task, "Delegated to"),
            (.timeline, "No timed events recorded."),
            (.files, "No verified artifacts for this agent.")
        ]
        for (tab, expected) in panes {
            fixture.selection.workspaceTab = tab
            try await view.wait(for: expected) { view.displayedText(expected) != nil }
        }
        #expect(feed.task == nil)
        #expect(feed.rows.isEmpty)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func inspectingAPermissionAndHeldQueueDoesNotApproveOrResume() async throws {
        var state = AgentFixture.snapshot()
        let target = AgentSample.target
        let prompt = "Allow the reviewer to read the pricing fixture?"
        state.questions = [NativeQuestion(id: "permission", target: target, kind: "permission",
                                          text: prompt, status: "pending")]
        state.agents[2].reason = "Waiting for access"
        state.agents[2].queue = [NativeQueueItem(id: "held", text: "Preserve my edit", held: true)]
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        fixture.selection.workspaceTab = .task
        let view = fixture.open()
        defer { view.close() }
        try await view.wait(for: "verbatim permission") { view.displayedText(prompt) != nil }
        #expect(view.displayedText("Waiting for access") != nil)
        fixture.workspace.chat.drafts.drafts(for: target).expanded = true
        fixture.selection.workspaceTab = .transcript
        try await view.wait(for: "held queue in Chat") { view.displayedText("Preserve my edit") != nil }
        #expect(fixture.workspace.host.snapshot?.agents[2].queue == state.agents[2].queue)
        #expect(fixture.workspace.host.snapshot?.questions == state.questions)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func replacedTargetIsFrozenEvenWhenNewConversationHasTheSameName() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let node = try AgentSample.scope(AgentFixture.snapshot(generation: 2)).node
        let view = fixture.open(replacement: node)
        defer { view.close() }
        try await view.wait(for: "replacement notice") {
            view.displayedText { $0.contains("assignment or owner changed") } != nil
        }
        #expect(view.displayedText("Include tax?") == nil)
        #expect(view.views(NSTextView.self).allSatisfy { !$0.isEditable })
        fixture.selection.workspaceTab = .task
        try await view.wait(for: "frozen model") { view.displayedText("observed") != nil }
        #expect(view.displayedText("Include tax?") == nil)
        #expect(await fixture.peer.reads.isEmpty)
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test(arguments: [0, 1, 2])
    func scopedRefreshPreservesTheLastPageAndRecoversOncePerVisit(interruptions: Int) async throws {
        let state = AgentFixture.snapshot()
        let fixture = try await AgentWorkspaceFixture(state: state)
        defer { fixture.close() }
        fixture.selection.workspaceTab = .timeline
        let view = fixture.open()
        defer { view.close() }
        let host = fixture.workspace.host
        let feed = host.events(for: AgentSample.target)
        try await view.wait(for: "first verified result") {
            feed.isCurrent && view.displayedText("Result verified") != nil
        }
        let old = try #require(feed.rows.first { $0.category == "result" })
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await fixture.peer.interruptReads(interruptions, after: gate)
        var next = NativeHostSnapshot(ownerID: state.ownerID, homeID: state.homeID, cursor: 2,
                                      service: state.service, readOnly: false, observedAtMs: state.observedAtMs)
        next.agents = state.agents
        next.questions = state.questions
        var result = AgentSample.resultEvent(status: "delivered")
        result.delivered = true
        let page = NativeEventPage(ownerID: next.ownerID, homeID: next.homeID, cursor: next.cursor,
            counts: NativeEventCounts(), events: [result], task: AgentSample.task(delivered: true))
        await fixture.peer.publish(next, page: page)
        await host.refresh()
        try #require(host.snapshot?.cursor == next.cursor)
        if interruptions > 0 {
            try await view.wait(for: "refresh pending with previous result") {
                feed.isLoading && feed.hasPage && view.displayedText("Result verified") != nil
            }
            #expect(feed.task?.delivered == false)
            await #expect(throws: NativeHostError.stale) { try await feed.markRead(old) }
            release.finish()
        }
        if interruptions == 2 {
            let deadline = ContinuousClock.now + .seconds(3)
            while await fixture.peer.reads.count < 3 {
                try #require(ContinuousClock.now < deadline, "Missing recovery for interrupted refresh")
                await Task.yield()
            }
            try await view.wait(for: "last good result after second interruption") {
                feed.following && !feed.isLoading && view.displayedText("Result verified") != nil
            }
            #expect(!feed.isCurrent && feed.task?.delivered == false)
            await #expect(throws: NativeHostError.stale) { try await feed.acknowledge(old) }
            fixture.selection.workspaceTab = .transcript
            try await view.wait(for: "return to the same Chat") { view.displayedText("Include tax?") != nil }
            #expect(await fixture.peer.reads.count == 3)
            fixture.selection.workspaceTab = .timeline
        }
        try await view.wait(for: "delivered result at the same host cursor") {
            feed.isCurrent && feed.task?.delivered == true && view.displayedText("Result delivered") != nil
        }
        #expect(view.displayedText("Result verified") == nil)
        let reads = await fixture.peer.reads
        #expect(reads.count == 2 + interruptions)
        #expect(reads.allSatisfy { $0.scoped == true && $0.target == AgentSample.target })
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func interruptedRefreshDefersToNewerCursorOrReplacement(replaced: Bool) async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        fixture.selection.workspaceTab = .timeline
        let view = fixture.open()
        defer { view.close() }
        let host = fixture.workspace.host
        let feed = host.events(for: AgentSample.target)
        try await view.wait(for: "opening Timeline") { feed.isCurrent }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await fixture.peer.interruptReads(1, after: gate)
        for cursor in 2...4 {
            let state = AgentFixture.snapshot(generation: replaced && cursor == 4 ? 2 : 1)
            var next = NativeHostSnapshot(ownerID: state.ownerID, homeID: state.homeID, cursor: UInt64(cursor),
                                          service: state.service, readOnly: false, observedAtMs: state.observedAtMs)
            next.agents = state.agents
            next.questions = state.questions
            let page = NativeEventPage(ownerID: next.ownerID, homeID: next.homeID, cursor: next.cursor,
                                       counts: NativeEventCounts(), events: [])
            await fixture.peer.publish(next, page: page)
            await host.refresh()
            try #require(host.snapshot?.cursor == next.cursor)
            if cursor == 2 {
                try await view.wait(for: "refresh awaiting the worker page") { feed.isLoading }
            }
        }
        release.finish()
        if replaced {
            try await view.wait(for: "old assignment unsubscribed") { !feed.following && !feed.isLoading }
            #expect(!feed.hasPage && feed.rows.isEmpty && feed.task == nil)
        } else {
            try await view.wait(for: "single catch-up to the latest projection") { feed.isCurrent }
            #expect(feed.rows.isEmpty)
        }
        let reads = await fixture.peer.reads
        #expect(reads.count == (replaced ? 2 : 3))
        #expect(reads.allSatisfy { $0.scoped == true && $0.target == AgentSample.target })
        #expect(await fixture.peer.writes.isEmpty)
    }

    @Test func explicitReadAndAcknowledgementNeverApproveOrDeliver() async throws {
        let fixture = try await AgentWorkspaceFixture()
        defer { fixture.close() }
        let feed = fixture.workspace.host.events(for: AgentSample.target)
        await feed.refresh()
        let events = feed.rows
        #expect(await fixture.peer.writes.isEmpty)
        let result = try #require(events.first { $0.category == "result" })
        let update = try #require(events.first { $0.category == "update" })
        try await feed.markRead(result)
        try await feed.acknowledge(update)
        let writes = await fixture.peer.writes
        #expect(writes.map(\.op) == ["mark_event", "mark_event"])
        #expect(writes.map(\.marker) == ["read", "acknowledged"])
        #expect(writes.allSatisfy { $0.target == AgentFixture.target("main") && $0.origin == AgentSample.target })
        #expect(fixture.workspace.host.snapshot?.questions.first?.status == "pending")
        #expect(feed.task?.delivered == false)
    }
}
