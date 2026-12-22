import Foundation
import Testing
@testable import Multplx

private actor IntakeFixture: NativeHostTransport {
    enum Response { case saved, refused, lost, unknown }
    let response: Response
    var owner = "owner-a"
    var turn: String?
    var submissions: [Data] = []
    var inspections: [Data] = []

    init(_ response: Response) { self.response = response }

    func move(owner: String, turn: String?) { self.owner = owner; self.turn = turn }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        switch fields?["op"] as? String {
        case "hello", "snapshot":
            let target = NativeTarget(homeID: "root", ownerID: owner, epoch: 1, conversationID: "main", taskID: "main",
                                      attemptID: "attempt", generation: 1, revision: 1, executionID: "exec",
                                      sessionID: nil, turnID: turn)
            let main = NativeAgent(target: target, name: "Orchestrator", role: "orchestrator", provider: "codex",
                                   state: "idle", requestedModel: "model-2")
            let providers = ["codex", "claude", "cursor"].map {
                NativeProviderInfo(id: $0, state: "connected", models: ["model-1", "model-2"],
                                   account: "fixture", version: "1", authSource: "private", supportsPrivateLogin: true,
                                   requiresPlanConsent: $0 == "cursor", planApproved: $0 == "cursor",
                                   roles: TaskCreationRole.allCases.map(\.rawValue))
            }
            let snapshot = NativeHostSnapshot(ownerID: owner, homeID: "root", cursor: 4, service: "foreground",
                                              readOnly: false, observedAtMs: 1, agents: [main], providers: providers,
                                              projects: [NativeProject(id: "checkout", name: "Example", path: "/test")])
            let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot))
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "snapshot", "snapshot": body])
        case "batch":
            submissions.append(request)
            if response == .lost || response == .unknown { throw NativeHostError.disconnected }
            if response == .refused {
                return Data(#"{"v":1,"id":"\#(id)","type":"error","code":"invalid_state","message":"Project unavailable."}"#.utf8)
            }
        case "inspect_batch":
            inspections.append(request)
            if response == .unknown {
                return Data(#"{"v":1,"id":"\#(id)","type":"error","code":"unconfirmed","message":"No receipt."}"#.utf8)
            }
        default: throw NativeHostError.invalidFrame
        }
        return Data(#"{"v":1,"id":"\#(id)","type":"receipt","cursor":4,"status":"saved","message":"Saved"}"#.utf8)
    }
}

@MainActor struct TaskCreationTests {
    private func start(_ response: IntakeFixture.Response) async throws -> (NativeHostStore, IntakeFixture, TaskCreationModel) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "intake-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let fixture = IntakeFixture(response)
        let host = NativeHostStore(home: directory.appending(path: "Workspace"), transport: fixture)
        await host.refresh()
        let model = TaskCreationModel()
        model.open(host)
        return (host, fixture, model)
    }

    @Test func testFiveWorkersOneRequestAndNoReplay() async throws {
        let (host, fixture, model) = try await start(.saved)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        var draft = try #require(model.draft)
        #expect(draft.items.first?.provider == "codex")
        #expect(draft.items.first?.model == "model-2")
        draft.items = ["codex", "codex", "codex", "claude", "cursor"].enumerated().map {
            TaskCreationItem(text: "Worker \($0.offset + 1)\nReturn a result.", provider: $0.element,
                             model: "model-1", holdSeconds: 120)
        }
        model.edit(draft)
        await model.submit(host)
        await model.submit(host)
        #expect(model.receipt?.status == "saved")
        let submissions = await fixture.submissions
        #expect(submissions.count == 1)
        let bodyData = try #require(submissions.first)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["id"] as? String == draft.id)
        let items = try #require(body["items"] as? [[String: Any]])
        #expect(items.compactMap { $0["id"] as? String } == draft.items.map(\.id))
        #expect(items.compactMap { $0["provider"] as? String } == draft.items.map(\.provider))
        #expect(Set(draft.items.map(\.id)).count == 5)
        #expect(items.allSatisfy { $0["project_id"] == nil && $0["hold_seconds"] as? Int == 120 })
        #expect(items.first?["name"] as? String == "Worker 1")
        #expect(await model.finish())
        let next = TaskCreationModel()
        next.open(host)
        #expect(next.pending.isEmpty)
        #expect(next.draft?.id != draft.id)
    }

    @Test func testInvalidSlotAndChangedTurnBlockTheWholeBatch() async throws {
        let (host, fixture, model) = try await start(.saved)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        var draft = try #require(model.draft)
        draft.items[0].text = "Review"
        draft.items.append(TaskCreationItem(text: "Implement", role: .implementer))
        model.edit(draft)
        await model.submit(host)
        #expect(model.problem?.contains("Task 2") == true)
        draft.items[1].projectID = "checkout"
        model.edit(draft)
        #expect(model.issue(host) == nil)
        await fixture.move(owner: "owner-a", turn: "a-new-turn")
        await host.refresh()
        await model.submit(host)
        let blocked = await fixture.submissions
        #expect(blocked.isEmpty)
        model.review(try #require(host.snapshot?.main?.target))
        await model.submit(host)
        let all = await fixture.submissions
        #expect(all.count == 1)
        let data = try #require(all.first)
        #expect(String(decoding: data, as: UTF8.self).contains(#""project_id":"checkout""#))
        #expect(String(decoding: data, as: UTF8.self).contains(#""turn_id":"a-new-turn""#))
    }

    @Test func testDraftRecoveryAfterDefinitiveRejection() async throws {
        let (host, _, model) = try await start(.refused)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        var draft = try #require(model.draft)
        draft.items[0].text = "Preserve my brief\nwith line breaks."
        model.edit(draft)
        await model.submit(host)
        #expect(model.problem == "Project unavailable.")
        #expect(model.pending.isEmpty)
        let restored = TaskCreationModel()
        restored.open(host)
        #expect(restored.draft?.items == draft.items)
        #expect(restored.draft?.id != draft.id)
    }

    @Test func testLostResponseChecksOriginalIntentUnderNewOwnerWithoutResubmission() async throws {
        let (host, fixture, model) = try await start(.lost)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        var draft = try #require(model.draft)
        draft.items[0].text = "Check dates"
        model.edit(draft)
        await model.submit(host)
        #expect(model.receipt == nil)
        let restored = TaskCreationModel()
        restored.open(host)
        #expect(restored.displayed == draft)
        await fixture.move(owner: "owner-b", turn: nil)
        await restored.submit(host)
        await restored.inspect(host)
        #expect(restored.receipt?.status == "saved")
        let sends = await fixture.submissions
        let inspections = await fixture.inspections
        #expect(sends.count == 1)
        #expect(inspections.count == 1)
        let bodyData = try #require(inspections.first)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["request_id"] as? String == draft.id)
        #expect((body["target"] as? [String: Any])?["owner_id"] as? String == "owner-b")
        #expect((body["original_target"] as? [String: Any])?["owner_id"] as? String == "owner-a")
        let originalData = try #require(sends.first)
        let original = try #require(try JSONSerialization.jsonObject(with: originalData) as? [String: Any])
        #expect(body["items"] as? NSArray == original["items"] as? NSArray)
        #expect(await restored.finish())
        #expect(restored.pending.isEmpty)
    }

    @Test func testUnconfirmedInspectionStaysLockedAndAllowsSeparateWork() async throws {
        let (host, fixture, model) = try await start(.unknown)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        var draft = try #require(model.draft)
        draft.items[0].text = "First task"
        model.edit(draft)
        await model.submit(host)
        await model.inspect(host)
        await model.submit(host)
        let sends = await fixture.submissions
        #expect(sends.count == 1)
        #expect(model.receipt == nil)
        #expect(model.pending == [draft])
        model.show(nil)
        #expect(model.draft?.id != draft.id)
        #expect(model.draft?.items.first?.text == "")
    }

    @Test func testConcurrentDraftConflictBlocksSubmission() async throws {
        let (host, fixture, model) = try await start(.saved)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let second = TaskCreationModel()
        second.open(host)
        var first = try #require(model.draft)
        first.items[0].text = "Original"
        model.edit(first)
        var other = try #require(second.draft)
        other.items[0].text = "Competing"
        second.edit(other)
        await second.submit(host)
        let sends = await fixture.submissions
        #expect(sends.isEmpty)
        #expect(second.storageProblem?.contains("another window") == true)
        #expect(second.draft == other)
        #expect(await second.finish() == false)
        let reopened = TaskCreationModel()
        reopened.open(host)
        #expect(reopened.draft == first)
    }

    @Test func burstOfLargeEditsStaysInMemoryUntilCloseAndSavesLatest() async throws {
        let (host, fixture, model) = try await start(.saved)
        let root = host.home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        var draft = try #require(model.draft)
        draft.items = (0..<5).map { _ in TaskCreationItem(text: String(repeating: "x", count: 60_000)) }
        // Every edit used to read, encode and rewrite the entire ~300 KB
        // archive inline. No disk work should run in this main actor turn.
        for index in 0..<256 {
            draft.items[0].name = "Pass \(index)"
            model.edit(draft)
        }
        #expect(model.draft == draft)
        #expect(model.needsSave)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "TaskDrafts").path)
        #expect(files.isEmpty)
        try #require(await model.finish())
        #expect(!model.needsSave)
        let reopened = TaskCreationModel()
        reopened.open(host)
        #expect(reopened.draft == draft)
        #expect(await fixture.submissions.isEmpty)
    }

    @Test func heldDirectoryLockBlocksDispatchAndPreservesEditableIntent() async throws {
        let (host, fixture, model) = try await start(.saved)
        let root = host.home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = Darwin.open(root.appending(path: "TaskDrafts").path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(dir >= 0)
        defer { close(dir) }
        try #require(flock(dir, LOCK_EX | LOCK_NB) == 0)
        var draft = try #require(model.draft)
        draft.items[0].text = "Don't send without a durable intent"
        model.edit(draft)
        let submission = try #require(model.startSubmission(host))
        #expect(model.sending && model.selectedRequest == nil)
        await submission.value
        #expect(await fixture.submissions.isEmpty)
        #expect(model.storageProblem != nil)
        #expect(model.pending.isEmpty && model.draft == draft)
        #expect(!model.sending && model.needsSave)
        try #require(flock(dir, LOCK_UN) == 0)
        try #require(await model.finish())
        let reopened = TaskCreationModel()
        reopened.open(host)
        #expect(reopened.draft == draft)
    }

    @Test func terminationFlushesLatestEditBeforeTheAutosaveTimer() async throws {
        let (host, _, model) = try await start(.saved)
        let root = host.home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        var draft = try #require(model.draft)
        draft.items[0].text = "Before quit"
        model.edit(draft)
        draft.items[0].text = "Last edit"
        model.edit(draft)
        TaskDraftWriter.flushPendingWrites()
        let reopened = TaskCreationModel()
        reopened.open(host)
        #expect(reopened.draft == draft)
    }

    @Test func onlyNewestQueuedEditRunsItsCompletion() async throws {
        let (host, _, model) = try await start(.saved)
        let root = host.home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        var draft = try #require(model.draft)
        let file = root.appending(path: "TaskDrafts/fixture.json")
        let writer = TaskDraftWriter(file: file, previous: nil)
        var saved: [Int] = []
        for index in 0..<256 {
            draft.items[0].name = "Pass \(index)"
            writer.stage(TaskDraftArchive(draft: draft)) { failure in
                #expect(failure == nil)
                saved.append(index)
            }
        }
        try await waitForSettings { saved.last == 255 }
        #expect(saved == [255])
        let savedData = try #require(try TaskDraftWriter.read(file))
        #expect(try JSONDecoder().decode(TaskDraftArchive.self, from: savedData).draft == draft)
    }

    @Test func testUnsupportedCombinationsAndMalformedInputs() async throws {
        let (host, _, model) = try await start(.saved)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        let snapshot = try #require(host.snapshot)
        let batch = try #require(model.draft)
        #expect(batch.issue(in: snapshot) != nil)
        #expect(TaskCreationItem(text: "a", role: .reviewer, holdSeconds: 1).issue(in: snapshot) != nil)
        #expect(TaskCreationItem(text: "a", holdSeconds: 86_401).issue(in: snapshot) != nil)
        #expect(TaskCreationItem(text: "a", projectID: "missing").issue(in: snapshot) != nil)
        #expect(TaskCreationItem(text: "a", provider: "missing").issue(in: snapshot) != nil)
        #expect(TaskCreationItem(text: "a", provider: "codex", model: "other").issue(in: snapshot) != nil)
        #expect(TaskCreationItem(text: String(repeating: "a", count: 65_537)).issue(in: snapshot) != nil)
        #expect(TaskCreationItem(text: "a", role: .coordinator).issue(in: snapshot) == nil)
    }

    @Test func testRefuseDuplicateIdentitiesAndAmbiguousObservation() async throws {
        let (host, _, model) = try await start(.saved)
        defer { try? FileManager.default.removeItem(at: host.home.deletingLastPathComponent()) }
        var snapshot = try #require(host.snapshot)
        var batch = try #require(model.draft)
        batch.items[0].text = "Original"
        let item = batch.items[0]
        func child(_ id: String, _ parent: String) -> NativeAgent {
            let target = NativeTarget(homeID: id, ownerID: snapshot.ownerID, epoch: 1, conversationID: id,
                                      taskID: item.id, attemptID: "a", generation: 1, revision: 1,
                                      executionID: id, sessionID: nil, turnID: nil)
            return NativeAgent(target: target, name: item.title, role: "researcher", provider: "codex",
                               state: "idle", parentID: parent)
        }
        let first = child("a", "main")
        let nested = child("b", "a")
        let collision = child("c", "main")
        snapshot.agents.append(contentsOf: [first, nested])
        #expect(batch.observation(for: item, in: snapshot) == first)
        snapshot.agents.append(collision)
        #expect(batch.observation(for: item, in: snapshot) == nil)
        batch.items.append(item)
        #expect(batch.issue(in: snapshot) != nil)
    }

    @Test func testDraftFilesArePrivateAndSymlinksRefused() async throws {
        let (host, _, model) = try await start(.saved)
        let root = host.home.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        var draft = try #require(model.draft)
        draft.items[0].text = "Private brief"
        model.edit(draft)
        try #require(await model.finish())
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: root.appending(path: "TaskDrafts"), includingPropertiesForKeys: nil)
        let file = try #require(files.first)
        let attributes = try fm.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let moved = root.appending(path: "preserved.json")
        try fm.moveItem(at: file, to: moved)
        try fm.createSymbolicLink(at: file, withDestinationURL: moved)
        let next = TaskCreationModel()
        next.open(host)
        #expect(next.storageProblem != nil)
        #expect(next.draft == nil)
    }
}
