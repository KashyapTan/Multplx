import SwiftUI
import Testing
@testable import Multplx

/// The only effects available to these windows are responses from this
/// in-memory peer. No app, installer, service or provider is launched.
private actor RecoveryPeer: NativeHostTransport {
    enum Outcome { case saved, denied, lost }
    static let reason = "Review the verified Codex change before reconnecting."
    static let digest = String(repeating: "a", count: 64)
    private let offered: String
    private let outcome: Outcome
    private var revision = 1
    private var cursor = 9
    private(set) var actions: [String] = []

    init(_ offered: String, _ outcome: Outcome = .saved) {
        self.offered = offered
        self.outcome = outcome
    }

    func revise() { revision += 1; cursor += 1 }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let input = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(input["op"] as? String)
        let target: [String: Any] = [
            "owner_id": "owner", "home_id": "home", "epoch": 1, "conversation_id": "main", "task_id": "main",
            "attempt_id": "first", "generation": 1, "revision": revision, "execution_id": "exec", "session_id": "saved-id"
        ]
        func reply(_ type: String, _ values: [String: Any]) throws -> Data {
            var frame = values
            frame["type"] = type
            frame["id"] = id
            frame["v"] = 1
            return try JSONSerialization.data(withJSONObject: frame)
        }
        if op == "hello" || op == "snapshot" {
            let agent: [String: Any] = ["name": "Main", "role": "orchestrator", "provider": "codex",
                "target": target, "state": "idle", "paused": true,
                "queue": [["id": "draft", "text": "Unfinished edit", "held": true]]]
            let snapshot: [String: Any] = ["home_id": "home", "owner_id": "owner", "service": "foreground",
                "observed_at_ms": 1, "cursor": cursor, "read_only": false, "agents": [agent]]
            return try reply("snapshot", ["snapshot": snapshot])
        }
        #expect(op == "update")
        #expect((input["target"] as? NSDictionary)?.isEqual(to: target) == true)
        let action = try #require(input["action"] as? [String: Any])
        let kind = try #require(action["kind"] as? String)
        #expect(action["approve_codex_hooks"] as? Bool == (kind == "recover" ? true : nil))
        #expect(action["approve_codex_workspace"] == nil)
        actions.append(kind)
        if kind == "status" {
            let codex: [String: Any] = ["component": "codex", "expected": Self.digest,
                "state": "changed", "version": "0.172.0", "candidate": "0.177.4", "reason": Self.reason,
                "can_recover": offered == "recover", "can_defer": offered == "defer", "can_rollback": offered == "rollback"]
            let app: [String: Any] = ["component": "app", "expected": Self.digest, "version": "1.0 (5)",
                "state": "current", "can_recover": false, "can_defer": false, "can_rollback": false]
            return try reply("settings", ["value": ["components": [codex, app]]])
        }
        #expect(kind == offered)
        if kind != "recheck" {
            #expect(action["component"] as? String == "codex")
            #expect(action["expected"] as? String == Self.digest)
        }
        switch outcome {
        case .denied:
            return try reply("error", ["code": "invalid_state", "message": "Finish the pending approval first."])
        case .lost:
            throw NativeHostError.disconnected
        case .saved:
            cursor += 1
            return try reply("receipt", ["cursor": cursor, "status": "saved", "message": "Recorded \(kind) for Codex."])
        }
    }
}

@MainActor
struct MacAppRecoveryViewTests {
    @Test func updateConfirmationDistinguishesSameNamedAppsWithoutShowingPaths() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let files: [SetupFileReview.File] = [
            .init(title: "Installed app", path: "/fixture/Installed/Example.app"),
            .init(title: "Update", path: "/fixture/Download Café #2/Example.app")
        ]
        let view = HostedView(SetupFileReview(files: files, pasteboard: board).environment(\.accessibilityEnabled, true),
                              width: 320, height: 100)
        defer { view.close() }
        try await view.wait(for: "two review controls") {
            view.widgetElements().filter { $0.id == "show-path" }.count == 2
        }
        #expect(view.displayedText { $0.contains("/fixture/") } == nil)
        for file in files {
            try await view.pressWidget("Copy \(file.title.lowercased()) path")
            try await view.wait(for: file.title) { board.string(forType: .string) == file.path }
        }
    }

    private func connection(_ peer: RecoveryPeer) async -> NativeHostStore {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        return host
    }

    private func panel(_ host: NativeHostStore) -> HostedView<some View> {
        let content = UpdateSettings(host: host).environment(\.accessibilityEnabled, true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        return HostedView(content, width: 1080, height: 760)
    }

    /// The layout may wrap at narrow widths. Target the exact component’s
    /// offered action, including when it must reject a stale pointer click.
    private func clickOffer(_ view: HostedView<some View>) async throws {
        func action() -> HostedWidgetElement? {
            view.widgetElements().first { $0.role == .button && $0.id.hasPrefix("settings-update-codex-") }
        }
        try await view.wait(for: "the selected version's recovery reason and action") {
            view.displayedText(RecoveryPeer.reason) != nil && action()?.frame != nil
        }
        let frame = view.host.convert(view.window.convertFromScreen(try #require(action()?.frame)), from: nil)
        try view.click(CGPoint(x: frame.midX, y: frame.midY))
    }

    @Test func unsupportedAppExplainsWhyInstallationIsUnavailable() async throws {
        let peer = RecoveryPeer("recover")
        let host = await connection(peer)
        let workspace = Workspace(demo: true, host: host)
        let content = MacAppUpdateView(workspace: workspace).textSelection(.enabled)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        let view = HostedView(content, width: 1080, height: 760)
        defer { view.close() }
        try await view.wait(for: "standalone release requirement") {
            view.displayedText(UpdateIssue.unsupported.localizedDescription) != nil
        }
        try view.click(CGPoint(x: 1000, y: 31))
        #expect(view.window.attachedSheet == nil)
        #expect(!MacAppUpdateLaunch.installing && !MacAppUpdateLaunch.handingOff)
        #expect(await peer.actions.isEmpty)
    }

    @Test func checkAgainDoesNotAdoptTheDetectedCandidate() async throws {
        let peer = RecoveryPeer("recheck")
        let host = await connection(peer)
        let view = panel(host)
        defer { view.close() }
        try await view.wait(for: "version review") { view.displayedText(RecoveryPeer.reason) != nil }
        try await view.clickButton("Run checks")
        try await view.wait(for: "recheck receipt") { view.displayedText("Recorded recheck for Codex.") != nil }
        #expect(await peer.actions == ["status", "recheck", "status"])
        #expect(host.snapshot?.main?.queue.first?.held == true)
    }

    @Test func laterKeepsTheHeldEditWithoutOpeningApproval() async throws {
        let peer = RecoveryPeer("defer")
        let host = await connection(peer)
        let view = panel(host)
        defer { view.close() }
        try await clickOffer(view)
        try await view.wait(for: "defer receipt") { view.displayedText("Recorded defer for Codex.") != nil }
        #expect(view.window.attachedSheet == nil)
        #expect(await peer.actions == ["status", "defer", "status"])
        #expect(host.snapshot?.main?.queue.first?.text == "Unfinished edit")
    }

    @Test func refusalIsVisibleAndDoesNotRetryOrReleaseWork() async throws {
        let peer = RecoveryPeer("defer", .denied)
        let host = await connection(peer)
        let view = panel(host)
        defer { view.close() }
        try await clickOffer(view)
        try await view.wait(for: "pending approval blocker") { view.displayedText("Finish the pending approval first.") != nil }
        try await clickOffer(view)
        #expect(await peer.actions == ["status", "defer"])
        #expect(host.snapshot?.main?.paused == true)
    }

    @Test func lostReplyDoesNotReplayOnReconnect() async throws {
        let peer = RecoveryPeer("defer", .lost)
        let host = await connection(peer)
        let view = panel(host)
        defer { view.close() }
        try await clickOffer(view)
        try await view.wait(for: "unconfirmed delivery") {
            view.displayedText(NativeHostError.disconnected.localizedDescription) != nil
        }
        #expect(!host.isReady)
        await host.refresh()
        #expect(host.isReady)
        #expect(host.snapshot?.main?.target.sessionID == "saved-id")
        #expect(await peer.actions == ["status", "defer"])
    }

    @Test func changedTargetDisablesAnAlreadyReviewedAction() async throws {
        let peer = RecoveryPeer("defer")
        let host = await connection(peer)
        let view = panel(host)
        defer { view.close() }
        try await view.wait(for: "old version review") { view.displayedText(RecoveryPeer.reason) != nil }
        await peer.revise()
        await host.refresh()
        try await clickOffer(view)
        #expect(host.snapshot?.main?.target.revision == 2)
        #expect(await peer.actions == ["status"])
    }
}

extension MacAppRecoveryViewTests {
    @Test func codexRecoveryRequiresHookNoticeAndCancelLeavesChangesUnsubmitted() async throws {
        let action = UpdateRequest.Action(kind: "recover", component: "codex", expected: RecoveryPeer.digest)
        #expect(action.approveCodexHooks == nil && action.confirmation.contains(ProviderSetup.hookNotice))
        #expect(action.confirmed().approveCodexHooks == true)
        for other in [UpdateRequest.Action(kind: "rollback", component: "codex"),
                      UpdateRequest.Action(kind: "recover", component: "app")] {
            #expect(!other.confirmation.contains(ProviderSetup.hookNotice))
            #expect(other.confirmed().approveCodexHooks == nil)
        }

        let peer = RecoveryPeer("recover")
        let host = await connection(peer)
        let view = panel(host)
        defer { view.close() }
        try await clickOffer(view)
        try await view.wait(for: "Codex approval sheet") { view.window.attachedSheet != nil }
        let sheet = try #require(view.window.attachedSheet)
        func cancel(in node: NSView) -> NSButton? {
            if let button = node as? NSButton, button.title == "Cancel" { return button }
            for child in node.subviews {
                if let button = cancel(in: child) { return button }
            }
            return nil
        }
        let content = try #require(sheet.contentView)
        let button = try #require(cancel(in: content))
        button.performClick(nil)
        try await view.wait(for: "cancelled recovery") { view.window.attachedSheet == nil }
        #expect(await peer.actions == ["status"])
    }

    @Test(arguments: ["recover", "rollback"])
    func confirmationBindsTheExactVersionAndNeverSendsAChat(_ kind: String) async throws {
        let peer = RecoveryPeer(kind)
        let host = await connection(peer)
        let view = panel(host)
        defer { view.close() }
        try await clickOffer(view)
        try await view.wait(for: "confirmation sheet") { view.window.attachedSheet != nil }
        #expect(await peer.actions == ["status"])
        let sheet = try #require(view.window.attachedSheet)
        let confirm = try #require(sheet.defaultButtonCell)
        #expect(confirm.title == (kind == "recover" ? "Recover" : "Roll back"))
        confirm.performClick(nil)
        try await view.wait(for: "confirmed version receipt") {
            view.displayedText("Recorded \(kind) for Codex.") != nil
        }
        #expect(await peer.actions == ["status", kind, "status"])
        #expect(host.snapshot?.main?.messages.isEmpty == true)
        #expect(host.snapshot?.main?.queue.first?.held == true)
    }

    @Test func interruptedStagingArchivesOnlyTheUnverifiedCopy() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let app = root.appending(path: "Current.app", directoryHint: .isDirectory)
        let source = root.appending(path: "Candidate.app", directoryHint: .isDirectory)
        try manager.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: source, withIntermediateDirectories: false)
        let old = MacAppRelease(version: "1.0", build: 4, team: "ABCDE12345", codeHash: "old",
                                manifestHash: "old-manifest", runtimeHash: "old-host")
        let new = MacAppRelease(version: "1.0", build: 5, team: "ABCDE12345", codeHash: "new",
                                manifestHash: "new-manifest", runtimeHash: "new-host")
        let target = NativeTarget(homeID: "one", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
            attemptID: "a", generation: 1, revision: 1, executionID: "e", sessionID: "saved", turnID: nil)
        let record = MacAppUpdateTransaction(id: UUID(), app: app, current: old, candidate: new, target: target,
                                             cursor: 9, parent: getpid())
        try Data("intact".utf8).write(to: app.appending(path: "original"))
        try Data("partial".utf8).write(to: source.appending(path: "copy"))
        #expect(throws: UpdateIssue.identity) {
            try record.stage(from: source) { url in
                if url == app { return old }
                if url == source { return new }
                throw UpdateIssue.identity
            }
        }
        let retained = try MacAppUpdateTransaction.load(app, archived: record.id)
        #expect(retained.receipt == nil)
        #expect(!MacAppUpdateTransaction.exists(record.folder))
        #expect(try Data(contentsOf: app.appending(path: "original")) == Data("intact".utf8))
        #expect(try Data(contentsOf: record.archive.appending(path: "Alternate.app/copy")) == Data("partial".utf8))
    }
}
