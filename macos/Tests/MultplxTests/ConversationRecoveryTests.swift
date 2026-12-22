import SwiftUI
import Testing
@testable import Multplx

private actor RecipientPeer: NativeHostTransport {
    let chat: ChatPeer
    private(set) var reads: [NativeTarget] = []

    init(_ initial: NativeHostSnapshot) { chat = ChatPeer(initial) }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Header: Decodable { let op: String }
        if try JSONDecoder().decode(Header.self, from: request).op == "read_events" {
            let target = try JSONDecoder().decode(NativeTargetPayload.self, from: request).target
            reads.append(target)
            let state = await chat.snapshot
            let page = NativeEventPage(ownerID: state.ownerID, homeID: state.homeID,
                                       cursor: state.cursor, counts: NativeEventCounts(), events: [])
            let body = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
            return Data(#"{"v":1,"id":"\#(id)","type":"events","page":\#(body)}"#.utf8)
        }
        return try await chat.exchange(request, id: id, observe: observe)
    }
}

@MainActor @Suite(.serialized)
struct ConversationRecoveryTests {
    private func projection(_ epoch: UInt64, change: String = "") -> NativeHostSnapshot {
        let owner = "owner-\(epoch)"
        func agent(_ id: String, parent: String?) -> NativeAgent {
            let child = id == "worker"
            let target = NativeTarget(homeID: id, ownerID: owner, epoch: change == "epoch" ? 1 : epoch,
                                      conversationID: id, taskID: id, attemptID: child && change == "attempt" ? "new" : "a",
                                      generation: child && change == "generation" ? 2 : 1,
                                      revision: change == (child ? "revision" : "parentRevision") ? 2 : 1,
                                      executionID: "turn-\(epoch)", sessionID: nil, turnID: nil)
            return NativeAgent(target: target, name: id, role: child ? "worker" : "orchestrator",
                               provider: child && change == "provider" ? "cursor" : "codex",
                               state: "idle", parentID: child && change == "parent" ? "unrelated" : parent)
        }
        return NativeHostSnapshot(ownerID: owner, homeID: "main", cursor: epoch, service: "foreground",
                                  readOnly: change == "readOnly", observedAtMs: 100,
                                  agents: [agent("main", parent: nil), agent("worker", parent: "main")],
                                  providers: ChatFixture.projection([]).providers)
    }

    @Test(arguments: ["epoch", "provider", "revision", "generation", "attempt", "parent", "parentRevision", "readOnly"])
    func unverifiedReplacementBreaksTheChain(_ change: String) throws {
        var recovery = ConversationRecovery()
        let first = projection(1)
        let original = try #require(first.agents.last?.target)
        let second = projection(2)
        let third = projection(3, change: change)
        let fourth = projection(4)
        recovery.observe(second, replacing: first)
        #expect(recovery.target(for: original, in: second) == second.agents.last?.target)
        recovery.observe(third, replacing: second)
        #expect(recovery.target(for: original, in: third) == nil)
        recovery.observe(fourth, replacing: third)
        #expect(recovery.target(for: original, in: fourth) == nil)
    }

    @Test(arguments: ["main", "worker", "compose"])
    func mountedComposerRecoversItsDraftWithoutReplayingCommands(_ form: String) async throws {
        let first = projection(1)
        let next = projection(2)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let peer = RecipientPeer(first)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await host.refresh()
        let old = try #require(form == "main" ? first.main?.target : first.agents.last?.target)
        let new = try #require(form == "main" ? next.main?.target : next.agents.last?.target)
        let task = try #require(workspace.store.snapshot?.tasks.first)
        try #require(workspace.showAgent(old))
        let selection = try #require(workspace.sheet?.agent)
        let draft = workspace.chat.drafts.drafts(for: old).draft
        draft.text = "Unsent message"
        let content: AnyView
        if form == "compose" {
            let request = GraphComposeRequest(mode: .message, recipient: .managedTask(task), title: task.title, symbol: "")
            content = AnyView(GraphComposeSheet(request: request, workspaceHome: host.home.path, onSend: workspace.send))
        } else {
            content = AnyView(OrbitSheet(workspace: workspace, viewport: CGSize(width: 1200, height: 800),
                                         hasDraft: true, restoreStatusItem: { "" }))
        }
        let view = HostedView(content.environment(workspace).environment(host)
            .environment(workspace.store).environmentObject(workspace.chat))
        defer { view.close() }
        func editable() -> Bool {
            view.views(NSTextView.self).contains { $0.isEditable && $0.string == draft.text }
        }
        try await view.wait(for: "mounted composer", until: editable)
        await peer.chat.restart(with: next)
        await host.refresh()
        #expect(!host.isReady)
        try await view.wait(for: "restored composer") { host.isReady && editable() }
        #expect(host.recoveredTarget(for: old) == new)
        #expect(workspace.sheet?.agent === selection)
        #expect(workspace.chat.drafts.drafts(for: new).draft === draft)
        #expect(draft.text == "Unsent message")
        await #expect(throws: NativeHostError.stale) {
            let _: NativeReceipt = try await host.request("stop", NativeTargetPayload(target: old))
        }
        if form != "compose" {
            for _ in 0..<100 where !(await peer.reads.contains(new)) { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await peer.reads.contains(new))
        }
        #expect(await peer.chat.writes.isEmpty)
    }
}
