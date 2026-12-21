import Foundation
import Testing
import UserNotifications
@testable import Multplx

/// Hold only the write. Independent snapshots keep returning the old state.
private actor MutationPeer: NativeHostTransport {
    private let gate: AsyncStream<Void>
    private let status: String
    private(set) var writes: [String] = []

    init(_ gate: AsyncStream<Void>, status: String = "saved") {
        self.gate = gate
        self.status = status
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(frame["op"] as? String)
        switch op {
        case "hello", "snapshot":
            var state = AgentFixture.snapshot()
            state.providers = [NativeProviderInfo(id: "codex", state: "connected", models: ["fixture"],
                account: "fixture", version: "1", authSource: "private", supportsPrivateLogin: true,
                roles: TaskCreationRole.allCases.map(\.rawValue))]
            let data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "snapshot", "snapshot": data])
        case "batch", "transfer", "create_group":
            writes.append(op)
            if writes.count == 1 { for await _ in gate { break } }
            return try JSONSerialization.data(withJSONObject: [
                "v": 1, "id": id, "type": "receipt", "cursor": 1, "status": status, "message": "Fixture"
            ])
        default: throw NativeHostError.invalidFrame
        }
    }
}

@MainActor @Suite(.serialized)
struct MutationFeedbackTests {
    @Test func repeatedTaskSubmissionIsClaimedImmediatelyAndPreservedAcrossRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let peer = MutationPeer(gate)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        await host.refresh()
        let model = TaskCreationModel()
        model.open(host)
        var draft = try #require(model.draft)
        draft.items[0].text = "Review the branch"
        model.edit(draft)
        let first = try #require(model.startSubmission(host))
        #expect(model.sending)
        #expect(model.startSubmission(host) == nil)
        try await waitForSettings { model.selectedRequest == draft.id }
        await host.refresh()
        #expect(model.sending && model.receipt == nil && model.displayed == draft)
        let second = TaskCreationModel()
        second.open(host)
        #expect(second.displayed == draft)
        #expect(second.startSubmission(host) == nil)
        release.finish()
        await first.value
        #expect(await peer.writes == ["batch"])
        #expect(!model.sending && model.receipt?.id == draft.id)
    }

    @Test func cancelBeforeTaskDispatchRetainsEditableDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        release.finish()
        let peer = MutationPeer(gate)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        await host.refresh()
        let model = TaskCreationModel()
        model.open(host)
        var draft = try #require(model.draft)
        draft.items[0].text = "Keep this"
        model.edit(draft)
        let task = try #require(model.startSubmission(host))
        task.cancel()
        await task.value
        #expect(!model.sending && model.pending.isEmpty && model.draft == draft)
        #expect(model.problem?.contains("cancelled") == true)
        #expect(await model.finish())
        #expect(await peer.writes.isEmpty)
    }

    @Test func transferIsSharedAcrossViewsAndNeedsANewAttemptAndParent() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let peer = MutationPeer(gate)
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        var state = try #require(host.snapshot)
        let old = state.agents[3].target
        let first = try #require(AgentTransfer.choices(for: old, in: state).first)
        let other = try #require(AgentTransfer.choices(for: old, in: state).first)
        let send = Task { try await first.submit(host: host, drafts: ChatDrafts()) }
        try await waitForSettings { host.pendingTransfers.contains(old) }
        await host.refresh()
        await #expect(throws: NativeHostError.self) {
            try await other.submit(host: host, drafts: ChatDrafts())
        }
        await #expect(throws: WorkspaceFailure.self) {
            try await AgentAction.endSession.perform(on: old, host: host, id: "end-while-transferring")
        }
        release.finish()
        _ = try await send.value
        #expect(host.pendingTransfers.isEmpty)
        #expect(await peer.writes == ["transfer"])
        #expect(!first.confirmsTransfer(in: state))
        let next = NativeTarget(homeID: old.homeID, ownerID: old.ownerID, epoch: old.epoch,
                                conversationID: old.conversationID, taskID: old.taskID, attemptID: "next",
                                generation: old.generation + 1, revision: old.revision,
                                executionID: "next", sessionID: nil, turnID: nil)
        state.agents[3] = NativeAgent(target: next, name: "Dates", role: "researcher",
                                      provider: "cursor", state: "idle", parentID: "main")
        #expect(!first.confirmsTransfer(in: state))
        state.agents[3].parentID = first.parent.conversationID
        #expect(first.confirmsTransfer(in: state))
    }

    @Test func projectWriteKeepsUnrelatedSearchAndRequiresReadAfterUncertainReceipt() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let peer = MutationPeer(gate, status: "uncertain")
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let model = ProjectSettingsModel()
        model.bind(home: host.home, host: host)
        model.begin(.create)
        model.input = "Research"
        let save = Task { await model.submit() }
        try await waitForSettings { model.busy }
        model.search = "Shop"
        await model.submit()
        release.finish()
        await save.value
        #expect(model.error?.contains("unconfirmed") == true)
        #expect(model.target == nil && model.search == "Shop" && model.input == "Research")
        await model.submit()
        #expect(await peer.writes == ["create_group"])
        await model.refresh()
        #expect(model.target != nil)
    }

    @Test func skillSwitchShowsIntentWithoutGrantingAccessOrLosingFilters() async throws {
        func catalog(_ enabled: Bool) -> String {
            """
            {"skills":[{"id":"a","name":"alpha","description":"","path":"","source":"custom",
            "enabled":\(enabled),"available":true,"reason":"","providers":[],"nativeProviders":[],"aliases":[]}],
            "warnings":[],"notice":""}
            """
        }
        let (_, began) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let peer = ExtensionSettingsPeer([.catalog(catalog(false)), .heldDiscovery(began, gate), .catalog(catalog(true))])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let skill = try #require(model.visible.first)
        let expected = try #require(model.target)
        let write = Task { await model.update(.setSkill(skill.id, true), host: host, expected: expected) }
        try await waitForSettings { model.pendingSwitch != nil }
        model.search = "alp"
        await host.refresh()
        await model.refresh(host: host)
        await model.update(.setSkill(skill.id, true), host: host, expected: expected)
        #expect(model.proposedEnabled(for: skill) == true)
        #expect(model.visible.first?.enabled == false && model.catalog?.enabledCount == 0)
        release.finish()
        await write.value
        #expect(model.pendingSwitch == nil && model.visible.first?.enabled == true)
        #expect(model.search == "alp" && model.error == nil)
        #expect(await peer.kinds == ["skills", "set_skill", "skills"])
    }

    @Test func notificationPermissionDoesNotDuplicateOrOverrideALaterOptOut() async throws {
        let domain = "Multplx.AlertTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var calls = 0
        let notices = Notices(defaults: defaults, delivery: .init(available: true, authorize: {
            calls += 1
            if calls == 1 { for await _ in gate { break } }
            return true
        }, add: { _ in }, remove: { _ in }))
        let save = Task { await notices.setEnabled(true) }
        try await waitForSettings { calls == 1 }
        #expect(notices.requestingAuthorization && !notices.enabled)
        await notices.setEnabled(true)
        await notices.setEnabled(false)
        release.finish()
        await save.value
        #expect(calls == 1 && !notices.requestingAuthorization && !notices.enabled)
        #expect(!defaults.bool(forKey: MacPreference.alertsEnabled.rawValue))
    }

    @Test func personalInstructionTimeoutPreservesTextWithoutBlindRetry() async throws {
        let peer = SettingsPeer()
        let model = PersonalInstructions(host: await settingsHost(peer), demo: false)
        await model.open()
        model.draft = "Still editing"
        await peer.setInstructions(.init(fault: "timeout"))
        await model.save()
        #expect(!model.canSave && !model.saved && model.draft == "Still editing")
        #expect(model.issue?.contains("reopen") == true)
        await model.save()
        #expect(await peer.instructions.writes == 1)
    }

    @Test func uncertainHistoryRemovalRequiresCheckingTheListWithoutRepeatingTheWrite() async throws {
        let rows = #"{"folders":{},"rows":[{"digest":"one","provider":"cursor","project":"","title":"A chat"}]}"#
        let chat = #"{"provider":"cursor","project":"","messages":[{"user":true,"text":"Example"}]}"#
        let peer = ExtensionSettingsPeer([.catalog(rows), .catalog(chat), .uncertain, .catalog(#"{"rows":[],"folders":{}}"#)])
        let host = await peer.connect()
        let model = HistoryImportModel(host: host, target: try #require(ExtensionSettings.current(host)))
        await model.refresh()
        try #require(model.active == "one")
        await model.remove("one")
        #expect(model.removalNeedsCheck && model.active == "one")
        await model.remove("one")
        await model.refresh()
        #expect(!model.removalNeedsCheck && model.rows.isEmpty && model.active == nil)
        #expect(await peer.kinds == ["history_list", "history_read", "history_remove", "history_list"])
    }

    @Test func lostReplyAndCancelledObserverAreNotRejections() {
        for code in ["timeout", "disconnected", "invalid_frame", "storage", "uncertain", "new_status"] {
            #expect(MutationOutcome.afterDispatch(NativeHostError(code: code, message: "")) == .uncertain)
        }
        #expect(MutationOutcome.afterDispatch(CancellationError()) == .uncertain)
        #expect(MutationOutcome.afterDispatch(NativeHostError.overloaded) == .failed)
        #expect(MutationOutcome.afterDispatch(NativeHostError.stale) == .failed)
    }
}
