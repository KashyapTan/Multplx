import SwiftUI
import Testing
@testable import Multplx

/// Deliberately separate a change notification from delivery of its snapshot.
/// This transport is read-only and never starts a process.
private actor RefreshPeer: NativeHostTransport {
    private var cursor: UInt64 = 1
    private var blocked = false
    private var delayEvents = false
    private(set) var readingEvents = false
    func holdEvents(_ value: Bool) { delayEvents = value }
    private var callback: (@Sendable (NativeHostChange) -> Void)?
    private let target = NativeTarget(homeID: "home", ownerID: "owner", epoch: 1, conversationID: "main",
                                      taskID: "main", attemptID: "a", generation: 1, revision: 1,
                                      executionID: "initial", sessionID: nil, turnID: nil)
    private let counts = NativeEventCounts(questions: 1)

    func announce() {
        cursor += 1
        blocked = true
        callback?(.changed(owner: "owner", cursor: cursor))
    }

    func release() { blocked = false }
    func disconnect() { callback?(.disconnected(.disconnected)) }

    func exchange(_ data: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Operation: Decodable { let op: String }
        struct Projection: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        struct Events: Encodable {
            let v = 1
            let type = "events"
            let id: String
            let page: NativeEventPage
        }
        callback = observe
        let operation = try JSONDecoder().decode(Operation.self, from: data).op
        if operation == "read_events" {
            let row = NativeEvent(id: "event", origin: target, target: target, category: "question", kind: "question",
                                  status: "pending", text: "Which project?", actor: "agent", questionID: "question")
            let page = NativeEventPage(ownerID: "owner", homeID: "home", cursor: cursor, counts: counts,
                                       events: [row], nextBefore: "earlier")
            readingEvents = true
            defer { readingEvents = false }
            let deadline = ContinuousClock.now + .seconds(3)
            while delayEvents && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            return try JSONEncoder().encode(Events(id: id, page: page))
        }
        guard ["hello", "snapshot"].contains(operation) else {
            Issue.record("Unexpected operation \(operation)")
            throw NativeHostError.invalidFrame
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while blocked && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        var main = NativeAgent(target: target, name: "Main", role: "orchestrator", provider: "codex", state: "idle")
        main.messages = [NativeMessage(id: "reply", role: "assistant", text: "Progress \(cursor)", status: "completed")]
        var snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "home", cursor: cursor, service: "foreground",
                                          readOnly: false, observedAtMs: cursor, agents: [main])
        snapshot.providers = [NativeProviderInfo(id: "codex", state: "connected", models: ["test"],
                                                 account: "synthetic", version: "1")]
        snapshot.questions = [NativeQuestion(id: "question", target: target, kind: "question",
                                             text: "Which project?", status: "pending")]
        snapshot.inboxCounts = counts
        return try JSONEncoder().encode(Projection(id: id, snapshot: snapshot))
    }
}

extension NativeSessionTests {
    @Test(arguments: WorkspaceZoom.levels)
    @MainActor func orbitRefreshPreservesEditorDuringStreamAndStillBlocksWrites(zoom: Int) async throws {
        try #require(Bundle.main.bundleURL.pathExtension != "app")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = RefreshPeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let domain = "OrbitRefresh.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(zoom, forKey: MacPreference.workspaceZoom.rawValue)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await workspace.reconcile()
        try #require(workspace.zoom.percent == zoom)
        let agent = try #require(host.snapshot?.main)
        let draft = workspace.chat.drafts.drafts(for: agent.target).draft
        draft.text = "An unsent thought"
        workspace.showPrimaryChat()
        let sheet = OrbitSheet(workspace: workspace, viewport: CGSize(width: 1200, height: 800),
                               hasDraft: true, restoreStatusItem: { "" })
            .environment(workspace).environment(host).environment(workspace.store)
            .environmentObject(workspace.chat)
            .defaultAppStorage(defaults)
        let view = HostedView(sheet, width: 1104, height: 736)
        defer { view.close() }
        func editor() -> NSTextView? {
            view.views(NSTextView.self).first { $0.isEditable && $0.string == "An unsent thought" }
        }
        try await view.wait(for: "draft and initial agent event page") {
            editor() != nil && host.events(for: agent.target).isCurrent
        }
        let original = try #require(editor())
        // Compare displayed AppKit geometry at both ends. A newly mounted
        // NSTextView can exist before its first backing-pixel alignment pass.
        view.window.displayIfNeeded()
        let position = original.convert(original.bounds, to: nil)
        for cursor in 2...5 {
            await peer.announce()
            try await view.wait(for: "cursor announced") { !host.isReady }
            view.window.displayIfNeeded()
            #expect(host.hasLiveSnapshot)
            #expect(workspace.store.hasLiveProjection)
            #expect(workspace.chat.canDisplayQueue(agent.target))
            #expect(!workspace.chat.canManageQueue(agent.target))
            #expect(!workspace.chat.canSend(agent))
            #expect(editor() === original)
            #expect(original.convert(original.bounds, to: nil) == position)
            do {
                try await workspace.chat.send("Must not send", attachments: [])
                Issue.record("Unexpected write while the cursor was pending")
            } catch let error as NativeHostError { #expect(error == .stale) }
            await peer.release()
            try await view.wait(for: "new streaming reply") {
                host.isReady && workspace.chat.main?.messages.last?.text == "Progress \(cursor)"
            }
            view.window.displayIfNeeded()
            #expect(editor() === original)
            #expect(original.convert(original.bounds, to: nil) == position)
            #expect(workspace.chat.canSend(agent))
        }
        await peer.disconnect()
        try await view.wait(for: "offline conversation") { !host.hasLiveSnapshot && editor() == nil }
        #expect(workspace.store.showsStaleWarning)
        #expect(draft.text == "An unsent thought")
    }

    @Test @MainActor func orbitRefreshShowsPinnedQuestionUntilVerifiedReplacement() async throws {
        let peer = RefreshPeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let feed = host.events
        await feed.refresh()
        let row = try #require(feed.rows.first)
        feed.pin(row)
        let question = try #require(feed.question(for: row))
        await peer.announce()
        for _ in 0..<100 where host.isReady { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!host.isReady)
        #expect(feed.hasPage && feed.hasEarlierPage)
        #expect(feed.displayedDetail == row)
        #expect(feed.displayedQuestion(for: row) == question)
        #expect(feed.counts.questions == 1)
        #expect(feed.detail == nil && !feed.hasMore)
        #expect(feed.question(for: row) == nil)
        await peer.release()
        await host.refresh()
        #expect(host.isReady && !feed.isCurrent)
        #expect(feed.displayedDetail == row && feed.detail == nil)
        await feed.refresh()
        #expect(feed.isCurrent && feed.detail == row)
        #expect(feed.question(for: row) == question)
    }

    @Test @MainActor func orbitRefreshSupersededPageDoesNotReportLostConnection() async throws {
        let peer = RefreshPeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let feed = host.events
        await peer.announce()
        for _ in 0..<100 where host.isReady { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!host.isReady)
        let visible = Task { await feed.follow() }
        defer { visible.cancel() }
        for _ in 0..<100 where !feed.following { try await Task.sleep(for: .milliseconds(5)) }
        try #require(feed.following)
        await feed.refresh()
        #expect(!feed.isCurrent && feed.problem == nil)
        await peer.holdEvents(true)
        await peer.release()
        for _ in 0..<100 where !(await peer.readingEvents) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await peer.readingEvents)
        await peer.announce()
        await peer.release()
        for _ in 0..<100 where host.snapshot?.cursor != 3 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(host.snapshot?.cursor == 3)
        await peer.holdEvents(false)
        for _ in 0..<100 where !feed.isCurrent {
            #expect(feed.problem == nil)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(feed.isCurrent && feed.problem == nil)
        #expect(feed.rows.first?.id == "event")
        await peer.disconnect()
        for _ in 0..<100 where feed.problem == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(feed.problem == .disconnected && !feed.isCurrent)
    }
}
