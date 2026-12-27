import AppKit
import SwiftUI
import Testing
import HostBridge
@testable import Multplx

/// Only the transport is synthetic. Real projection, paging, session selection,
/// draft storage, transcript grouping and search views must agree on the source.
private actor SearchPeer: NativeHostTransport {
    private struct Request: Decodable {
        struct Pin: Decodable { let id, conversation_id, source_id: String }
        let op: String
        let limit: Int?
        let query, before, expected_workspace_session_id, workspace_session_id: String?
        let target: NativeTarget?
        let selected: Pin?
    }
    private struct Response<Value: Encodable>: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var value: Value?
        var cursor: UInt64?
        var status, message: String?
    }

    static let recent = NativeWorkspaceSession(id: "recent", title: "Dashboard refresh", updatedAtMs: 7,
                                               activeCount: 0, pendingCount: 0)
    static let old = NativeWorkspaceSession(id: "main", title: "Prepare the autumn release", updatedAtMs: 6,
                                            activeCount: 0, pendingCount: 0)
    static let hits: [WorkspaceSearchHit] = [
        .init(id: "first", sessionID: "main", conversationID: "Writer", sourceID: "answer",
              kind: "message", speaker: "Writer", agentName: "Writer", sessionTitle: old.title,
              projectName: "Field notes", timestampMs: 1_797_278_460_000,
              prefix: "I updated the ", matched: "release", suffix: " notes and checked all the links."),
        .init(id: "second", sessionID: "main", conversationID: "Writer", sourceID: "decided",
              kind: "decision", speaker: "You", agentName: "Writer", sessionTitle: old.title,
              projectName: "Field notes", timestampMs: 1_797_276_460_000,
              prefix: "Keep the first ", matched: "release", suffix: " private until Monday."),
        .init(id: "third", sessionID: "main", conversationID: "main", sourceID: "original",
              kind: "message", speaker: "You", agentName: "Orchestrator", sessionTitle: old.title,
              projectName: nil, timestampMs: 1_797_274_460_000,
              prefix: "Prepare the autumn ", matched: "release", suffix: ""),
        .init(id: "fourth", sessionID: "main", conversationID: "Writer", sourceID: "task",
              kind: "task", speaker: "Writer", agentName: "Writer", sessionTitle: old.title,
              projectName: "Field notes", timestampMs: 1_797_271_460_000,
              prefix: "Check the ", matched: "release", suffix: " checklist.")
    ]
    enum Condition {
        case current, delayed, delayedHistory, held, clipped, wrongOwner, stale, duplicate, paged, repeating
        case sentBetweenPages, conflictingSource, repeatedRow
    }

    private static func historyRow(_ index: Int, conflicting: Bool = false) -> WorkspaceSearchHit {
        let source = hits[2]
        return WorkspaceSearchHit(id: index == 0 ? source.id : "history-\(index)", sessionID: source.sessionID,
                                  conversationID: source.conversationID,
                                  sourceID: index == 0 && !conflicting ? source.sourceID : "source-\(index)",
                                  kind: source.kind, speaker: source.speaker, agentName: source.agentName,
                                  sessionTitle: source.sessionTitle, projectName: nil, timestampMs: nil,
                                  prefix: source.prefix, matched: source.matched, suffix: source.suffix)
    }
    private let condition: Condition
    private(set) var operations = [String]()
    private var state: NativeHostSnapshot

    init(_ condition: Condition) {
        self.condition = condition
        let target = NativeTarget(homeID: "main", ownerID: "owner", epoch: 1, conversationID: "recent",
                                  taskID: "main", attemptID: "new", generation: 1, revision: 1,
                                  executionID: "exec", sessionID: nil, turnID: nil)
        let main = NativeAgent(target: target, name: "Orchestrator", role: "orchestrator",
                               provider: "codex", state: "idle")
        var snapshot = ChatFixture.projection([main])
        snapshot.workspaceSessionID = Self.recent.id
        snapshot.workspaceSessions = [Self.recent]
        snapshot.workspaceSessionsBefore = "older"
        snapshot.workspaceBackgroundActiveCount = 0
        snapshot.workspaceBackgroundPendingCount = 0
        state = snapshot
    }

    private func original() -> NativeHostSnapshot {
        var root = ChatFixture.agent(state: "idle", turn: nil)
        if condition == .held {
            root.queue = [.init(id: "token", text: Self.old.title, held: true, routed: false, clientMessageID: "original")]
        } else {
            root.messages = [.init(id: "original", role: "user", text: Self.old.title, status: "completed")]
        }
        var agent = ChatFixture.agent("Writer", state: "completed", turn: nil)
        agent.parentID = root.id
        agent.archived = true
        agent.graphHidden = true
        agent.historyTruncated = condition == .clipped
        let answer = NativeMessage(id: "answer", role: "assistant", text: Self.hits[0].snippet, status: "completed")
        if !agent.historyTruncated {
            agent.messages = [.init(id: "work", role: "system", text: "Activity", status: "completed"), answer]
        }
        if condition == .duplicate { agent.messages.append(answer) }
        agent.messages.append(.init(id: "latest", role: "assistant", text: "Later message", status: "completed"))
        var snapshot = ChatFixture.projection([root, agent], cursor: 3)
        snapshot.workspaceSessionID = Self.old.id
        snapshot.workspaceSessions = [Self.old, Self.recent]
        return snapshot
    }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let input = try JSONDecoder().decode(Request.self, from: data)
        let encoder = JSONEncoder()
        operations.append(input.op)
        if ["hello", "snapshot"].contains(input.op) {
            return try encoder.encode(Response<Int>(id: id, type: "snapshot", snapshot: state))
        }
        if condition == .delayed && input.op == "read_events" {
            throw NativeHostError.disconnected
        }
        guard input.target == state.main?.target else { throw NativeHostError.stale }
        switch input.op {
        case "search_workspace":
            guard input.query == "release" else { throw NativeHostError.invalidFrame }
            var detail: WorkspaceSearchDetail?
            var hits = Self.hits
            var next: String?
            if let pin = input.selected {
                if condition == .delayed { try await Task.sleep(for: .milliseconds(240)) }
                let hit = try #require(hits.first { $0.id == pin.id && $0.sourceID == pin.source_id })
                let agent = try #require(state.agents.first { $0.id == pin.conversation_id })
                detail = WorkspaceSearchDetail(hit: condition == .stale ? Self.hits[1] : hit,
                                               target: agent.target, text: hit.snippet, truncated: false)
                hits = []
            } else if condition == .repeatedRow {
                hits = [Self.hits[2], Self.hits[2]]
            } else if condition == .sentBetweenPages || condition == .conflictingSource {
                switch input.before {
                case nil:
                    hits = (0..<24).map { Self.historyRow($0) }
                    next = "updates"
                case "updates":
                    let moved = condition == .conflictingSource ? Self.historyRow(0, conflicting: true) : Self.hits[2]
                    hits = [moved] + (24..<47).map { Self.historyRow($0) }
                    next = "remaining"
                case "remaining":
                    try #require(input.limit == 1)
                    hits = [Self.historyRow(47)]
                default: throw NativeHostError.invalidFrame
                }
            } else if condition == .paged || condition == .repeating {
                if input.before == nil || condition == .repeating { hits = []; next = "scan" }
            }
            let page = WorkspaceSearchPage(ownerID: condition == .wrongOwner ? "other" : state.ownerID,
                                           homeID: state.homeID, workspaceSessionID: state.workspaceSessionID ?? "",
                                           cursor: state.cursor, rows: hits, nextBefore: next,
                                           partial: condition == .paged, selected: detail)
            return try encoder.encode(Response(id: id, type: "settings", value: page))
        case "read_workspace_sessions":
            if condition == .delayedHistory { try await Task.sleep(for: .milliseconds(240)) }
            try #require(input.before == "older")
            let page = WorkspaceSessionPages.Page(ownerID: state.ownerID, workspaceSessionID: Self.recent.id,
                                                  cursor: state.cursor, workspaceSessions: [Self.old], workspaceSessionsBefore: nil)
            return try encoder.encode(Response(id: id, type: "settings", value: page))
        case "select_workspace_session":
            try #require(input.workspace_session_id == Self.old.id)
            try #require(input.expected_workspace_session_id == Self.recent.id)
            state = original()
            return try encoder.encode(Response<Int>(id: id, type: "receipt", cursor: state.cursor,
                                                     status: "saved", message: Self.old.id))
        default:
            Issue.record("Unexpected operation \(input.op)")
            throw NativeHostError.invalidFrame
        }
    }
}

@MainActor @Suite(.serialized) struct WorkspaceSearchTests {
    private func withWorkspace(_ condition: SearchPeer.Condition = .current,
                               run: (Workspace, SearchPeer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = SearchPeer(condition)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let suite = "Search." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await workspace.store.refresh()
        try #require(workspace.displayedSessionID == "recent")
        workspace.findingAgent = true
        try await run(workspace, peer)
    }

    @Test func lookupIsLocalReadOnlyAndNeverSearchesAnEmptyString() async throws {
        let operation = HostOperation("search_workspace", ordinary: 12)
        #expect(operation.readOnly)
        #expect(HostDiagnostic.operationName(operation) == operation.name)
        try await withWorkspace(.paged) { workspace, peer in
            let search = WorkspaceSearch()
            await search.find(" \n", host: workspace.host)
            #expect(search.rows.isEmpty && search.problem == nil)
            await search.find(String(repeating: "é", count: 129), host: workspace.host)
            #expect(search.problem != nil)
            let cancelled = Task { await search.find("discard", host: workspace.host) }
            for _ in 0..<100 where search.query != "discard" { await Task.yield() }
            try #require(search.query == "discard")
            await search.find(" release ", host: workspace.host, debounce: false)
            await cancelled.value
            #expect(search.query == "release")
            #expect(!search.loading && search.partial && search.more == nil)
            #expect(search.rows == SearchPeer.hits)
            #expect(await peer.operations == ["hello", "search_workspace", "search_workspace"])
            #expect(OrbitFinder.result(in: search.rows, selected: nil) == SearchPeer.hits.first)
            #expect(OrbitFinder.result(in: search.rows, selected: "removed") == nil)
            #expect(OrbitFinder.result(in: search.rows, selected: "second") == SearchPeer.hits[1])
        }
    }

    @Test func switchesThroughPagedHistoryWithoutReplayingOrLosingDrafts() async throws {
        try await withWorkspace { workspace, peer in
            let source = try #require(workspace.chat.main?.target)
            workspace.chat.drafts.drafts(for: source).draft.text = "Still editing"
            let search = WorkspaceSearch()
            await search.find("release", host: workspace.host, debounce: false)
            await search.open(SearchPeer.hits[0], in: workspace)
            let selection = try #require(workspace.sheet?.agent)
            let writer = try #require(selection.node.hostAgent)
            #expect(writer.id == "Writer" && writer.archived && writer.graphHidden)
            #expect(!workspace.findingAgent && workspace.displayedSessionID == "main")
            #expect(selection.workspaceTab == .transcript && selection.searchDetail == nil)
            let visit = try #require(selection.visit(in: workspace, agent: writer))
            #expect(visit.message == "answer")
            let rows = workspace.chat.transcript(for: writer)
            let target = try #require(rows.first { $0.id == "answer" })
            #expect(visit.scrollID(for: rows) == ChatMessageGroup(first: target).id)
            #expect(visit.scrollID(for: rows) == nil)
            #expect(await peer.operations == ["hello", "search_workspace", "read_workspace_sessions",
                                             "select_workspace_session", "snapshot", "search_workspace"])
            #expect(workspace.chat.drafts.drafts(for: source).draft.text == "Still editing")
        }
    }

    @Test func failedDraftSaveBlocksSelectionBeforeAnySessionWrite() async throws {
        try await withWorkspace { workspace, peer in
            let source = try #require(workspace.chat.main?.target)
            let draft = workspace.chat.drafts.drafts(for: source).draft
            draft.text = "Unsent note"
            ChatDrafts.flushPendingWrites()
            let root = workspace.host.home.deletingLastPathComponent()
            let file = try ChatDraftKey(source).file(in: root.appending(path: "Drafts"))
            try FileManager.default.moveItem(at: file, to: root.appending(path: "previous"))
            let search = WorkspaceSearch()
            await search.find("release", host: workspace.host, debounce: false)
            await search.open(SearchPeer.hits[0], in: workspace)
            #expect(search.problem?.contains("unsaved draft") == true)
            #expect(draft.text == "Unsent note" && workspace.displayedSessionID == "recent")
            #expect(workspace.sheet == nil && workspace.findingAgent)
            #expect(await peer.operations == ["hello", "search_workspace", "read_workspace_sessions"])
        }
    }

    @Test func resolvesMainMessagesDecisionsTasksAndClippedHistoryToDistinctDestinations() async throws {
        try await withWorkspace(.clipped) { workspace, peer in
            for (index, tab) in [(0, AgentWorkspaceTab.transcript), (1, .timeline), (2, .transcript), (3, .task)] {
                workspace.sheet = nil
                workspace.findingAgent = true
                let search = WorkspaceSearch()
                await search.find("release", host: workspace.host, debounce: false)
                let hit = SearchPeer.hits[index]
                await search.open(hit, in: workspace)
                let selection = try #require(workspace.sheet?.agent)
                #expect(selection.node.hostAgent?.id == hit.conversationID)
                #expect(selection.workspaceTab == tab)
                if index == 2 {
                    #expect(selection.resumeVisit?.message == "original")
                } else {
                    let detail = try #require(selection.searchDetail)
                    #expect(detail.hit == hit && detail.text == hit.snippet)
                    var closed = false
                    let view = HostedView(WorkspaceSearchSource(detail: detail, close: { closed = true })
                        .environment(\.accessibilityEnabled, true))
                    defer { view.close() }
                    try await view.pressWidget("Show " + tab.rawValue.lowercased())
                    #expect(closed)
                }
            }
            #expect(await peer.operations.filter { $0 == "select_workspace_session" }.count == 1)
        }
    }

    @Test func mismatchedOwnerRepeatPageReplacedSourceAndCollidingRowsNeverFallBack() async throws {
        for condition in [SearchPeer.Condition.wrongOwner, .repeating, .repeatedRow, .stale, .duplicate] {
            try await withWorkspace(condition) { workspace, _ in
                let search = WorkspaceSearch()
                await search.find("release", host: workspace.host, debounce: false)
                await search.open(SearchPeer.hits[0], in: workspace)
                #expect(workspace.sheet == nil && workspace.findingAgent)
                #expect(!search.opening && !search.loading)
                if condition == .stale || condition == .duplicate {
                    #expect(search.selectionNotice?.contains("Switched sessions") == true)
                    #expect(workspace.displayedSessionID == "main")
                    await search.open(SearchPeer.hits[1], in: workspace)
                    #expect(workspace.sheet?.agent?.searchDetail?.hit == SearchPeer.hits[1])
                } else {
                    #expect(search.problem != nil)
                }
            }
        }
    }

    @Test func submittedQueueOverlapRefreshesTimestampAndFillsThePageWithUniqueSources() async throws {
        for condition in [SearchPeer.Condition.sentBetweenPages, .conflictingSource] {
            try await withWorkspace(condition) { workspace, peer in
                let search = WorkspaceSearch()
                await search.find("release", host: workspace.host, debounce: false)
                let prior = search.rows
                try #require(prior.count == 24 && prior.first?.timestampMs == nil)
                await search.next(workspace.host)
                if condition == .conflictingSource {
                    #expect(search.problem != nil && search.rows == prior)
                    return
                }
                #expect(search.problem == nil && search.more == nil)
                #expect(search.rows.count == 48 && Set(search.rows.map(\.id)).count == 48)
                let submitted = try #require(search.rows.first)
                #expect(submitted == SearchPeer.hits[2] && submitted.timestampMs != nil)
                #expect(await peer.operations.filter { $0 == "search_workspace" }.count == 3)
                await search.open(submitted, in: workspace)
                #expect(workspace.sheet?.agent?.resumeVisit?.message == "original")
            }
        }
    }

    @Test func heldComposerSendOpensAtItsExactTranscriptRowWithoutResuming() async throws {
        try await withWorkspace(.held) { workspace, peer in
            let search = WorkspaceSearch()
            await search.find("release", host: workspace.host, debounce: false)
            await search.open(SearchPeer.hits[2], in: workspace)
            let selection = try #require(workspace.sheet?.agent)
            let main = try #require(selection.node.hostAgent)
            let visit = try #require(selection.visit(in: workspace, agent: main))
            let rows = workspace.chat.transcript(for: main)
            let held = try #require(rows.first { $0.id == "original" })
            #expect(held.role == .user && held.status == "held")
            #expect(visit.scrollID(for: rows) == ChatMessageGroup(first: held).id)
            #expect(await peer.operations == ["hello", "search_workspace", "read_workspace_sessions",
                                             "select_workspace_session", "snapshot", "search_workspace"])
        }
    }

    @Test func reopeningSearchInvalidatesEarlierDirectoryAndSourceReads() async throws {
        for condition in [SearchPeer.Condition.delayedHistory, .delayed] {
            try await withWorkspace(condition) { workspace, peer in
                let first = WorkspaceSearch()
                await first.find("release", host: workspace.host, debounce: false)
                let prior = Task { await first.open(SearchPeer.hits[0], in: workspace) }
                let deadline = ContinuousClock.now + .seconds(3)
                while true {
                    let calls = await peer.operations
                    if condition == .delayedHistory ? calls.last == "read_workspace_sessions"
                        : calls.filter({ $0 == "search_workspace" }).count == 2 { break }
                    try #require(ContinuousClock.now < deadline)
                    try await Task.sleep(for: .milliseconds(5))
                }
                workspace.findingAgent = false
                workspace.findingAgent = true
                await prior.value
                #expect(workspace.sheet == nil && workspace.findingAgent)
                #expect(workspace.displayedSessionID == (condition == .delayedHistory ? "recent" : "main"))
                #expect(first.problem == nil && first.selectionNotice == nil)
                let next = WorkspaceSearch()
                await next.find("release", host: workspace.host, debounce: false)
                await next.open(SearchPeer.hits[1], in: workspace)
                #expect(workspace.sheet?.agent?.searchDetail?.hit == SearchPeer.hits[1])
            }
        }
    }

    @Test func mountedShellKeepsFinderUntilDelayedOriginalIsResolved() async throws {
        try await withWorkspace(.delayed) { workspace, peer in
            let root = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
                .defaultAppStorage(workspace.widgetDefaults).environment(\.accessibilityEnabled, true)
            let view = HostedView(root, width: 1512, height: 949)
            defer { view.close() }
            try await view.wait(for: "finder on Home") {
                view.widgetElements().contains { $0.id == "orbit-search-everything" }
            }
            try await view.pressWidget("Everything")
            try await view.wait(for: "active search field") {
                view.views(NSTextField.self).contains { $0.currentEditor() != nil }
            }
            let field = try #require(view.views(NSTextField.self).first { $0.currentEditor() != nil })
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText("release", replacementRange: NSRange(location: 0, length: 0))
            try await view.wait(for: "archived response") {
                view.widgetElements().contains { $0.id == "orbit-search-hit-first" }
            }
            editor.insertNewline(nil)
            try await view.wait(for: "new session behind the finder") { workspace.displayedSessionID == "main" }
            #expect(workspace.findingAgent || workspace.sheet?.agent?.node.hostAgent?.id == "Writer")
            try await view.wait(for: "original chat over Home") {
                !workspace.findingAgent && workspace.sheet?.agent?.node.hostAgent?.id == "Writer"
            }
            #expect(workspace.sheet?.agent?.resumeVisit?.message == "answer")
            #expect(await peer.operations.filter { $0 == "select_workspace_session" }.count == 1)
        }
    }

    @Test func identicalSearchMetadataAppearsOnlyOnceWithoutHidingRelatedTitles() {
        let firstPrompt = SearchPeer.hits[2]
        #expect(firstPrompt.metadata.context == nil)
        #expect(firstPrompt.metadata.label == "You · Orchestrator")
        #expect(!firstPrompt.metadata.accessibilityValue.contains(firstPrompt.snippet))
        #expect(SearchPeer.hits[0].metadata.context == "Field notes · Prepare the autumn release")

        func metadata(_ project: String?, _ title: String, _ snippet: String) -> WorkspaceSearchHit.Metadata {
            WorkspaceSearchHit(id: "hit", sessionID: "main", conversationID: "Writer", sourceID: "message",
                               kind: "message", speaker: "Writer", agentName: "Writer", sessionTitle: title,
                               projectName: project, timestampMs: nil, prefix: "", matched: snippet, suffix: "").metadata
        }
        #expect(metadata("Paper", "  ReLease  notes ", "Release\nnotes").accessibilityValue == "Writer, Paper")
        #expect(metadata("Paper", "Paper", "Release").accessibilityValue == "Writer, Paper")
        #expect(metadata("Paper", "Release notes", "Release").context == "Paper · Release notes")
        #expect(metadata("Writer", "Paper", "Writer").accessibilityValue == "Paper")
        #expect(metadata(nil, "Writer", "Writer").accessibilityValue.isEmpty)
    }

    @Test func savedSearchPhraseSurvivesScopeSwitchAndReturnOpensTheOriginal() async throws {
        try await withWorkspace { workspace, _ in
            let snapshot = try #require(workspace.store.snapshot)
            let finder = OrbitFinder(model: GraphModel(snapshot),
                                     presented: Binding(get: { workspace.findingAgent }, set: { workspace.findingAgent = $0 }),
                                     open: { _ in Issue.record("Selected an agent instead of a search result.") })
            let view = HostedView(finder.environment(workspace).environment(\.accessibilityEnabled, true)
                .font(.astra(.body)).background(AstraStyle.base), width: 530, height: 486)
            defer { view.close() }
            try await view.wait(for: "agent directory") {
                view.widgetElements().contains { $0.id.hasPrefix("orbit-open-") }
            }
            let field = try #require(view.views(NSTextField.self).first { $0.isEditable })
            try #require(view.window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText("release", replacementRange: NSRange(location: 0, length: 0))
            try await view.pressWidget("Everything")
            try await view.wait(for: "matched text") {
                view.widgetElements().contains { $0.id == "orbit-search-hit-first" }
            }
            let result = try #require(view.widgetElements().first { $0.id == "orbit-search-hit-first" })
            #expect(result.label == SearchPeer.hits[0].snippet)
            #expect(result.value.contains("Field notes") && result.value.contains("Writer"))
            let prompt = try #require(view.widgetElements().first { $0.id == "orbit-search-hit-third" })
            #expect(prompt.label == SearchPeer.old.title)
            #expect(prompt.value.contains("Orchestrator") && !prompt.value.contains(prompt.label))
            let currentField = try #require(view.views(NSTextField.self).first { $0.isEditable })
            let currentEditor = try #require(currentField.currentEditor() as? NSTextView)
            #expect(currentEditor.string == "release")
            if let file = ProcessInfo.processInfo.environment["MX_SEARCH_PREVIEW_PATH"] {
                view.host.layoutSubtreeIfNeeded()
                let image = try #require(view.host.bitmapImageRepForCachingDisplay(in: view.host.bounds))
                view.host.cacheDisplay(in: view.host.bounds, to: image)
                let png = try #require(image.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: file))
            }
            currentEditor.insertNewline(nil)
            try await view.wait(for: "original reply") { workspace.sheet?.agent?.resumeVisit?.message == "answer" }
        }
    }
}
