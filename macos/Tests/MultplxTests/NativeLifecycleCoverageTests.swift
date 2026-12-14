import SwiftUI
import Testing
@testable import Multplx

/// The pair share a short task name. Only the second owner has an open
/// permission, and the next projection replaces its execution.
private actor LifecyclePeer: NativeHostTransport {
    private(set) var calls: [String] = []
    private var revision: UInt64 = 1
    private var offline = false

    func replaceWorker() { revision += 1 }
    func setOffline(_ value: Bool) { offline = value }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Operation: Decodable { let op: String }
        let op = try JSONDecoder().decode(Operation.self, from: request).op
        calls.append(op)
        guard !offline else { throw NativeHostError.disconnected }
        guard op == "hello" || op == "snapshot" else { throw NativeHostError.stale }

        let agents = ["main", "first", "second"].map { key in
            let main = key == "main"
            let generation = key == "second" ? revision : 1
            let target = NativeTarget(homeID: key, ownerID: "owner", epoch: 1, conversationID: key,
                                      taskID: main ? key : "writer", attemptID: "attempt-\(generation)",
                                      generation: generation, revision: generation, executionID: "run-\(key)-\(generation)",
                                      sessionID: nil, turnID: nil)
            return NativeAgent(target: target, name: main ? "Main" : "Writer",
                               role: main ? "orchestrator" : "worker", provider: "codex", state: "idle",
                               parentID: main ? nil : "main")
        }
        let permission = NativeQuestion(id: "consent", target: agents[2].target,
                                        kind: "permission", text: "Allow the change?", status: "pending")
        let snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "main", cursor: revision,
                                          service: "foreground", readOnly: false, observedAtMs: 1234,
                                          agents: agents, questions: revision == 1 ? [permission] : [])
        struct Reply: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        return try JSONEncoder().encode(Reply(id: id, snapshot: snapshot))
    }
}

@MainActor
@Suite(.serialized)
struct NativeLifecycleCoverageTests {
    private func withWorkspace(_ run: (Workspace, LifecyclePeer) async throws -> Void) async throws {
        // Notices.system is disabled outside a real app process.
        try #require(Bundle.main.bundleURL.pathExtension != "app")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = LifecyclePeer()
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host)
        try await run(workspace, peer)
    }

    @Test func startOnceRoutesConsentToItsOwnerAndRetiresResolvedNotice() async throws {
        try await withWorkspace { workspace, peer in
            workspace.start { _ in Issue.record("Startup must not open a notification") }
            workspace.start { _ in Issue.record("Repeated start must remain passive") }
            let deadline = ContinuousClock.now + .seconds(3)
            while workspace.home == nil || workspace.opening {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await peer.calls == ["hello"])
            #expect(workspace.attentionCount == 1)
            let notice = try #require(workspace.prompts.first)
            let key = try #require(notice.task)
            workspace.tab = .agents
            workspace.openNotice(task: key)
            #expect(workspace.tab == .chat)
            #expect(workspace.chatSelection.selectedWorker?.task.nativeTarget?.homeID == "second")
            await peer.replaceWorker()
            await workspace.reconcile()
            #expect(workspace.prompts.isEmpty)
            #expect(workspace.attentionCount == 0)
            workspace.openNotice(task: key)
            #expect(workspace.tab == .tasks && workspace.selected == key)
            #expect(await peer.calls == ["hello", "snapshot"])
        }
    }

    @Test func changedAssignmentAndWrongHomeCannotRedirectASend() async throws {
        try await withWorkspace { workspace, peer in
            await workspace.reconcile()
            let task = try #require(workspace.store.snapshot?.tasks.first { $0.nativeTarget?.homeID == "second" })
            // No provider readiness was advertised, even though the workspace is connected.
            for recipient in [ChatRecipient.orchestrator, .managedTask(task)] {
                await #expect(throws: NativeHostError.stale) {
                    try await workspace.send("Review", to: recipient, attachments: [])
                }
            }
            await peer.replaceWorker()
            await workspace.reconcile()
            await #expect(throws: WorkspaceFailure.self) {
                try await workspace.send("Old assignment", to: .managedTask(task), attachments: [])
            }
            workspace.home = workspace.host.home.appending(path: "other")
            await #expect(throws: WorkspaceFailure.self) {
                try await workspace.send("Wrong home", to: .orchestrator, attachments: [])
            }
            #expect(await peer.calls == ["hello", "snapshot"])
        }
    }

    @Test func reconnectPreservesHistoryWithoutReplayingUncertainWork() async throws {
        try await withWorkspace { workspace, peer in
            await workspace.reconcile()
            let task = try #require(workspace.store.snapshot?.tasks.first)
            workspace.showConversation(WorkerChatTarget(task: task, statePath: nil))
            await peer.setOffline(true)
            await workspace.reconcile()
            #expect(workspace.startupError?.contains("Read-only history") == true)
            #expect(workspace.store.snapshot?.tasks.first?.nativeTarget == task.nativeTarget)
            #expect(workspace.chatSelection.selectedWorker?.id == task.id)
            await #expect(throws: WorkspaceFailure.self) {
                try await workspace.send("Held", to: .managedTask(task), attachments: [])
            }
            await peer.setOffline(false)
            await workspace.reconcile()
            #expect(workspace.startupError == nil && workspace.host.isReady)
            #expect(await peer.calls == ["hello", "snapshot", "hello"])
            workspace.showConversation(nil)
            #expect(workspace.chatSelection.selectedWorker == nil)
        }
    }

    @Test func historySelectionNeverClaimsAProviderOrStartsATurn() async throws {
        try await withWorkspace { workspace, peer in
            await workspace.reconcile()
            for provider in ChatHarness.allCases {
                workspace.resumeConversation(in: provider)
                #expect(workspace.sheet?.id == "conversations-" + provider.rawValue)
                #expect(workspace.chat.primaryProvider == .codex)
            }
            #expect(await peer.calls == ["hello"])
        }
    }

    @Test func unavailableBackgroundSettingsArePassiveAndCannotDrainForegroundWork() async throws {
        try await withWorkspace { workspace, peer in
            let host = workspace.host
            try #require(Bundle.main.object(forInfoDictionaryKey: "MultplxTeamIdentifier") == nil)
            let status = host.background.status
            try #require(!status.canEnable && !status.canDisable && !status.allowsConnection)
            await workspace.reconcile()
            let view = HostedView(BackgroundSettings(host: host).fixedSize(horizontal: false, vertical: true),
                                  width: 1080, height: 760)
            defer { view.close() }
            try await view.wait(for: "background setting with an explanatory row") {
                view.host.layoutSubtreeIfNeeded()
                return view.host.fittingSize.height > 32
            }
            #expect(!status.message.isEmpty)
            #expect(view.views(NSButton.self).isEmpty)
            for enable in [true, false] {
                await #expect(throws: NativeHostError.self) { try await host.switchBackground(enable) }
                #expect(!host.draining && host.isReady)
            }
            #expect(await peer.calls == ["hello"])
        }
    }
}
