import Foundation
import Testing
@testable import Multplx

/// Deliver the host's cursor event separately from the replacement snapshot.
/// Hold that gap open so a fast machine cannot miss the intermediate UI state.
private actor SettingsCursorPeer: NativeHostTransport {
    private var signal: (@Sendable (NativeHostChange) -> Void)?
    private var cursor: UInt64 = 1
    private var held = false
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var writes: [String] = []
    private var state = "connected"
    private var owner = "owner"
    private var usageLimited = false

    func limitUsage() { usageLimited = true }

    func announce(_ next: String = "connected", owner: String = "owner") {
        state = next
        self.owner = owner
        held = true
        cursor += 1
        signal?(.changed(owner: "owner", cursor: cursor))
    }

    func release() {
        held = false
        pending?.resume()
        pending = nil
    }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Command: Decodable { let op: String }
        struct Reply: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        signal = observe
        let op = try JSONDecoder().decode(Command.self, from: data).op
        guard op == "hello" || op == "snapshot" else {
            writes.append(op)
            throw NativeHostError.invalidFrame
        }
        if held { await withCheckedContinuation { pending = $0 } }
        let target = NativeTarget(homeID: "fixture", ownerID: owner, epoch: 1, conversationID: "main", taskID: "main",
                                  attemptID: "attempt", generation: 1, revision: 1, executionID: "execution", sessionID: nil, turnID: nil)
        let prefs = NativePreferences(model: "example", permission: "read_only", permissions: ["read_only"],
                                      editable: true, revision: 1, providers: ["codex"])
        let main = NativeAgent(target: target, name: "Root", role: "orchestrator", provider: "codex",
                               state: "idle", preferences: prefs)
        let provider = NativeProviderInfo(id: "codex", state: state, models: state == "connected" ? ["example"] : [],
                                          account: "fixture-account", version: "0.174.0", authSource: "cli",
                                          supportsCLILogin: true, roles: state == "connected" ? ["orchestrator"] : [],
                                          executionBlocked: usageLimited, executionBlockReason: usageLimited ? "usage_limit" : nil)
        let snapshot = NativeHostSnapshot(ownerID: owner, homeID: "fixture", cursor: cursor, service: "foreground",
                                          readOnly: false, observedAtMs: 1, agents: [main], providers: [provider])
        return try JSONEncoder().encode(Reply(id: id, snapshot: snapshot))
    }
}

@MainActor
struct SettingsCursorTests {
    @Test func liveCursorGapKeepsActionsVisibleButRequiresFreshAuthority() async throws {
        for action in [ProviderSetup.Action.verifyAccount, .refreshUsage] {
            let peer = SettingsCursorPeer()
            let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let host = NativeHostStore(home: home, transport: peer)
            if action == .refreshUsage { await peer.limitUsage() }
            await host.refresh()
            let connections = ProviderConnections()
            connections.bind(host: host)
            if action == .verifyAccount {
                await peer.announce("verification_required")
                try await waitForSettings { !host.isReady }
                await peer.release()
                try await waitForSettings { host.isReady && connections.setup.offers(.verifyAccount) }
            }
            let review = connections.setup
            #expect(review.offers(action))
            #expect(connections.canSelect(action, from: review))
            await peer.announce()
            try await waitForSettings { !host.isReady }
            #expect(host.hasLiveSnapshot)
            #expect(connections.showsAction(action, from: review))
            #expect(!connections.canSelect(action, from: review))
            connections.select(action, from: review)
            await Task.yield()
            #expect(connections.notice(.codex) == nil)
            #expect(await peer.writes.isEmpty)
            await peer.release()
            try await waitForSettings { host.isReady }
        }
    }

    @Test func cursorGapPreservesVisibleAccountModelAndDraftWithoutGrantingEdits() async throws {
        let peer = SettingsCursorPeer()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let connections = ProviderConnections()
        connections.bind(host: host)
        let projects = ProjectSettingsModel()
        projects.bind(home: host.home, host: host)
        projects.begin(.create)
        projects.input = "Typed group name"
        let snapshot = try #require(host.snapshot)
        let main = try #require(snapshot.main)
        let review = AgentSettings(agent: main, snapshot: snapshot)
        let choice = try #require(review.choice)
        let editor = ModelEditor(role: .current, host: host, target: review.id, defaults: .init(), review: review) { _ in
            Issue.record("Refreshing the model menu should not save anything")
        }
        let account = try #require(connections.reviewSignOut())
        let usage = try #require(UsageCache.Scope(host: host, home: host.home))
        let setup = connections.setup
        #expect(setup.phase == .ready)
        #expect(review.permits(choice, permission: .readOnly, host: host))

        for cursor in 2...4 {
            await peer.announce()
            try await waitForSettings { !host.isReady }
            #expect(connections.setup == setup)
            #expect(connections.status(.codex) == .connected)
            #expect(connections.displayedAccount(.codex)?.source == .cli)
            #expect(editor.providerOptions.compactMap(\.firstChoice) == [choice])
            #expect(review.matchesSelection(choice, permission: .readOnly, host: host))
            #expect(UsageCache.Scope(displaying: host, home: host.home) == usage)
            #expect(projects.connectionIssue == nil && !projects.needsReview)
            #expect(projects.input == "Typed group name")

            #expect(projects.target == nil && UsageCache.Scope(host: host, home: host.home) == nil)
            #expect(connections.showsRefreshUsage(.codex))
            #expect(!connections.canRefreshUsage(.codex))
            #expect(connections.reviewSignOut() == nil)
            #expect(!review.permits(choice, permission: .readOnly, host: host))
            await connections.signOut(account)
            await connections.refreshUsage(.codex)
            do {
                try await review.save(choice, permission: .readOnly, allowEditing: false, host: host)
                Issue.record("A save reached the host while its cursor was behind")
            } catch let error as NativeHostError { #expect(error.code == "stale_target") }
            #expect(await peer.writes.isEmpty)
            await peer.release()
            try await waitForSettings { host.isReady && host.snapshot?.cursor == UInt64(cursor) }
            #expect(connections.setup == setup)
            #expect(review.permits(choice, permission: .readOnly, host: host))
        }

        await peer.announce("verification_required")
        try await waitForSettings { !host.isReady }
        await peer.release()
        try await waitForSettings { host.isReady && host.snapshot?.cursor == 5 }
        #expect(connections.status(.codex) == .verificationRequired)
        #expect(connections.setup.offers(.verifyAccount))
        #expect(editor.providerOptions.allSatisfy { $0.firstChoice == nil })
        #expect(!review.matchesSelection(choice, permission: .readOnly, host: host))

        await peer.announce(owner: "different")
        try await waitForSettings { !host.isReady }
        await peer.release()
        try await waitForSettings { host.problem != nil }
        #expect(connections.status(.codex) == .unknown)
        #expect(connections.displayedAccount(.codex) == nil)
        #expect(UsageCache.Scope(displaying: host, home: host.home) == nil)
        #expect(projects.needsReview && projects.connectionIssue != nil)
        #expect(await peer.writes.isEmpty)
    }
}
