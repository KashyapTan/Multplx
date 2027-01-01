import Foundation
import Testing
@testable import Multplx

/// A scripted peer at the private transport boundary. The real store encodes
/// writes, validates identities and refreshes after each correlated receipt.
actor ChatPeer: NativeHostTransport {
    struct Write: Decodable, Sendable {
        let op, id: String
        let target: NativeTarget
        let text, mode, itemID, questionID: String?
        let allow: Bool?
        let attachments: [String]?
        let chatReferenceIDs: [String]?
        enum CodingKeys: String, CodingKey {
            case op, id, target, text, mode, allow, attachments
            case chatReferenceIDs = "chat_reference_ids"
            case itemID = "item_id", questionID = "question_id"
        }
    }

    var snapshot: NativeHostSnapshot
    var writes: [Write] = []
    var predictionReads: [String] = []
    var preparations: [String] = []
    private var prediction: String?
    func predict(_ text: String) { prediction = text }
    private var next: NativeHostSnapshot?
    private var drop = false
    private var nextStatus = "saved"
    private var disconnectOnce = false
    private var overtake: (NativeHostSnapshot, AsyncStream<Void>)?

    func overtakeNextProjection(with later: NativeHostSnapshot) -> AsyncStream<Void>.Continuation {
        let (stream, release) = AsyncStream<Void>.makeStream()
        overtake = (later, stream)
        return release
    }

    init(_ snapshot: NativeHostSnapshot) { self.snapshot = snapshot }
    func afterWrite(_ next: NativeHostSnapshot) { self.next = next }
    func loseReply() { drop = true }
    func restoreReply(status: String) {
        drop = false
        nextStatus = status
    }
    func restart(with replacement: NativeHostSnapshot) {
        disconnectOnce = true
        snapshot = replacement
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Header: Decodable { let op: String }
        let decoder = JSONDecoder()
        switch try decoder.decode(Header.self, from: request).op {
        case "prepare_prompt_suggestion":
            let query = try decoder.decode(NativeTargetPayload.self, from: request)
            preparations.append(query.target.conversationID)
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "settings", "id": id, "value": [:] as [String: String]
            ])
        case "read_prompt_suggestion":
            struct Query: Decodable { let answer_id: String; let target: NativeTarget }
            let query = try decoder.decode(Query.self, from: request)
            guard snapshot.chatAgents.contains(where: { $0.target == query.target }) else { throw NativeHostError.stale }
            predictionReads.append(query.answer_id)
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "settings", "id": id, "value": ["text": prediction as Any]
            ])
        case "hello", "snapshot":
            if disconnectOnce {
                disconnectOnce = false
                throw NativeHostError.disconnected
            }
            struct Response: Encodable {
                let v = 1
                let type = "snapshot"
                let id: String
                let snapshot: NativeHostSnapshot
            }
            var reply = try JSONEncoder().encode(Response(id: id, snapshot: snapshot))
            // The cache encoder intentionally drops masked labels and recovery
            // bindings. Model the live host response separately.
            if snapshot.providers.contains(where: { $0.accountDisplay != nil || $0.recoveryExpected != nil }) {
                guard var frame = try JSONSerialization.jsonObject(with: reply) as? [String: Any],
                      var body = frame["snapshot"] as? [String: Any],
                      var providers = body["providers"] as? [[String: Any]],
                      providers.count == snapshot.providers.count else { throw NativeHostError.invalidFrame }
                for index in providers.indices {
                    providers[index]["account_display"] = snapshot.providers[index].accountDisplay
                    providers[index]["recovery_expected"] = snapshot.providers[index].recoveryExpected
                }
                body["providers"] = providers
                frame["snapshot"] = body
                reply = try JSONSerialization.data(withJSONObject: frame)
            }
            if let (later, stream) = overtake {
                overtake = nil
                snapshot = later
                observe(.changed(owner: later.ownerID, cursor: later.cursor))
                for await _ in stream { break }
            }
            return reply
        default:
            let write = try decoder.decode(Write.self, from: request)
            writes.append(write)
            if let next {
                snapshot = next
                self.next = nil
            }
            if drop { throw NativeHostError.timedOut }
            defer { nextStatus = "saved" }
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "type": "receipt", "id": id, "cursor": snapshot.cursor, "status": nextStatus, "message": nextStatus.capitalized
            ])
        }
    }
}

enum ChatFixture {
    static func agent(_ name: String = "main", state: String = "busy", revision: UInt64 = 2,
                      turn: String? = "turn", provider: String = "codex", canSteer: Bool = false) -> NativeAgent {
        let target = NativeTarget(homeID: name, ownerID: "owner", epoch: 1, conversationID: name,
                                  taskID: name == "main" ? "main" : "task", attemptID: "a", generation: 3,
                                  revision: revision, executionID: "exec", sessionID: name + "-session", turnID: turn)
        return NativeAgent(target: target, name: name, role: "researcher", provider: provider, state: state,
                           canSteer: canSteer)
    }

    static func projection(_ agents: [NativeAgent], questions: [NativeQuestion] = [],
                           readOnly: Bool = false, cursor: UInt64 = 2) -> NativeHostSnapshot {
        var snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "main", cursor: cursor,
                                          service: "foreground", readOnly: readOnly, observedAtMs: 23)
        snapshot.agents = agents
        snapshot.questions = questions
        var provider = NativeProviderInfo(id: "codex", state: "connected")
        provider.models = ["test-model"]
        provider.account = "fixture"
        provider.version = "1"
        snapshot.providers = [provider]
        return snapshot
    }

    @MainActor static func open(_ snapshot: NativeHostSnapshot) async throws -> (ChatController, ChatPeer) {
        let peer = ChatPeer(snapshot)
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "home")
        let host = NativeHostStore(home: home, transport: peer)
        let controller = ChatController()
        controller.bind(host: host)
        await host.refresh()
        try #require(controller.snapshot == snapshot)
        return (controller, peer)
    }
}

@Suite @MainActor struct NativeChatTests {
    @Test func steerAndStopSendOneExactIntentWithoutASecondTurnOrCascade() async throws {
        let main = ChatFixture.agent(canSteer: true)
        let writer = ChatFixture.agent("writer", canSteer: true)
        let other = ChatFixture.agent("other")
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main, writer, other]))
        try await chat.send("stop", attachments: [], target: main.target, mode: "queue")
        try await chat.send("rewrite", attachments: [], target: main.target, mode: "steer")
        try await chat.send("rewrite", attachments: [], target: writer.target, mode: "steer")
        try await chat.stop(writer.target)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["send", "send", "send", "stop"])
        #expect(writes.map(\.target) == [main.target, main.target, writer.target, writer.target])
        #expect(writes.map(\.mode) == ["queue", "steer", "steer", nil])
        #expect(writes.last?.text == nil)
        #expect(Set(writes.map(\.id)).count == writes.count)
    }

    @Test func staleTurnAndRevisedAssignmentCannotSendOrInterrupt() async throws {
        let current = ChatFixture.agent()
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([current]))
        for old in [ChatFixture.agent(turn: "old"), ChatFixture.agent(revision: 1), ChatFixture.agent("other")] {
            await #expect(throws: NativeHostError.self) { try await chat.stop(old.target) }
            await #expect(throws: NativeHostError.self) {
                try await chat.send("Test", attachments: [], target: old.target, mode: "steer")
            }
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test func unconfirmedResultKeepsTheMessageAndNeverReplays() async throws {
        let main = ChatFixture.agent()
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main]))
        await peer.loseReply()
        do {
            try await chat.send("Keep this", attachments: [])
            Issue.record("Missing receipt must not be treated as success.")
        } catch let failure as ChatFailure {
            #expect(failure.isDeliveryUnconfirmed)
        }
        #expect(chat.isReady)
        #expect(chat.outcome(for: main)?.contains("unconfirmed") == true)
        #expect(chat.messages.last?.text == "Keep this")
        #expect(chat.messages.last?.localDelivery == .uncertain)
        await chat.refresh()
        #expect(await peer.writes.count == 1)
    }

    @Test func wholeQueueActionsRequireTheSavedSlotAndRefreshedVersion() async throws {
        var main = ChatFixture.agent()
        let one = NativeQueueItem(id: "first", text: "same", held: true)
        let two = NativeQueueItem(id: "next", text: "same", held: false)
        var held = NativeQueueItem(id: "opaque-revision", text: "same", held: true)
        held.attachments = ["opaque"]
        var original = two
        original.attachments = held.attachments
        main.queue = [one, original]
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main]))
        main.queue = [one, held]
        await peer.afterWrite(ChatFixture.projection([main]))
        let edit = try await chat.hold(original, target: main.target)
        #expect(edit == held)
        await #expect(throws: NativeHostError.self) { try await chat.delete(original, target: main.target) }
        try await chat.edit(edit, target: main.target, text: "updated", attachments: [.init(reference: "opaque")])
        try await chat.cancelEdit(one, target: main.target)
        try await chat.delete(held, target: main.target)
        #expect(chat.outcome(for: main, includeDelivery: false) == nil)
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["hold", "edit", "cancel_edit", "delete"])
        #expect(writes.map(\.itemID) == [original.id, held.id, one.id, held.id])
        #expect(writes[1].attachments == ["opaque"])
        #expect(writes[1].mode == nil)
    }

    @Test func questionsAndPermissionRequireSeparatePendingActions() async throws {
        let agent = ChatFixture.agent()
        let question = NativeQuestion(id: "q", target: agent.target, kind: "question", text: "Price?", status: "pending")
        let permission = NativeQuestion(id: "p", target: agent.target, kind: "permission", text: "Read?", status: "pending")
        let old = NativeQuestion(id: "x", target: ChatFixture.agent(revision: 1).target,
                                 kind: "permission", text: "Old?", status: "pending")
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent], questions: [permission, old, question]))
        #expect(chat.pendingPrompts == [permission])
        chat.saveReplyDraft("draft pricing", for: question)
        #expect(chat.replyDraft(for: permission).isEmpty)
        #expect(chat.replyDraft(for: question) == "draft pricing")
        await #expect(throws: NativeHostError.self) { try await chat.answer(permission, text: "yes") }
        await #expect(throws: NativeHostError.self) { try await chat.decide(question, allow: true) }
        await #expect(throws: NativeHostError.self) { try await chat.decide(old, allow: true) }
        try await chat.decide(permission, allow: false)
        try await chat.answer(question, text: "Omit pricing")
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["decide", "answer"])
        #expect(writes.map(\.questionID) == ["p", "q"])
        #expect(writes[0].allow == false && writes[0].text == nil)
        #expect(writes[1].allow == nil && writes[1].text == "Omit pricing")
    }
}

extension NativeChatTests {
    @Test func verifiedRestartRebindsDisplayAndDraftButNeverAnEarlierSend() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        func projection(owner: String, epoch: UInt64) -> NativeHostSnapshot {
            func agent(_ id: String, parent: String?) -> NativeAgent {
                let target = NativeTarget(homeID: id, ownerID: owner, epoch: epoch, conversationID: id,
                                          taskID: id, attemptID: "attempt", generation: 1, revision: 2,
                                          executionID: "idle", sessionID: nil, turnID: nil)
                return NativeAgent(target: target, name: id, role: parent == nil ? "orchestrator" : "researcher",
                                   provider: "codex", state: "idle", parentID: parent)
            }
            return NativeHostSnapshot(ownerID: owner, homeID: "main", cursor: epoch, service: "foreground",
                                      readOnly: false, observedAtMs: epoch,
                                      agents: [agent("main", parent: nil), agent("worker", parent: "main")],
                                      providers: ChatFixture.projection([]).providers)
        }

        let initial = projection(owner: "first", epoch: 1)
        let next = projection(owner: "second", epoch: 2)
        let peer = ChatPeer(initial)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let chat = ChatController()
        chat.bind(host: host)
        await chat.refresh()
        let main = try #require(chat.main)
        let worker = try #require(initial.agents.last)
        let draft = chat.drafts.drafts(for: main.target).draft
        draft.text = "Review the latest changes"
        let other = chat.drafts.drafts(for: worker.target).draft
        other.text = "Worker only"

        func workerTarget(_ snapshot: NativeHostSnapshot) throws -> WorkerChatTarget {
            let portfolio = try PortfolioSnapshot(native: snapshot, home: host.home)
            let task = try #require(portfolio.tasks.first { $0.nativeTarget?.conversationID == "worker" })
            return WorkerChatTarget(task: task, statePath: portfolio.statePath)
        }
        var selection = ChatSelection()
        let original = try workerTarget(initial)
        let selected = selection.select(original, in: chat)
        try #require(selected)
        selection.hasWorkerDraft = true
        let route = selection.routeID
        await peer.restart(with: next)
        await chat.refresh()
        #expect(!chat.isReady)
        await chat.refresh()
        try #require(chat.isReady)
        let restored = try #require(chat.displayedAgent(for: main.target))
        let currentWorker = try #require(chat.displayedAgent(for: worker.target))
        #expect(restored == next.main && currentWorker == next.agents.last)
        #expect(chat.drafts.drafts(for: restored.target).draft === draft)
        #expect(chat.drafts.drafts(for: currentWorker.target).draft === other)
        #expect(chat.agent(for: main.target) == nil && chat.agent(for: worker.target) == nil)
        #expect(!chat.canManageQueue(main.target) && !chat.canSend(worker))
        let staleSelection = selection.select(original, in: chat)
        #expect(!staleSelection)
        let destination = try workerTarget(next)
        let reselected = selection.select(destination, in: chat)
        try #require(reselected)
        #expect(selection.routeID == route && selection.selectedWorker?.task.nativeTarget == currentWorker.target)
        await #expect(throws: NativeHostError.stale) {
            try await chat.send("Old request", attachments: [], target: main.target, mode: "queue")
        }
        #expect(await peer.writes.isEmpty)
        try await chat.enqueue(draft.text, attachments: [], target: restored.target, mode: "queue", from: draft).value
        #expect(await peer.writes.map(\.target) == [restored.target])
        #expect(await peer.writes.first?.text == "Review the latest changes")
        #expect(other.text == "Worker only")
    }
}
