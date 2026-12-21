import SwiftUI
import Testing
@testable import Multplx

/// All launch data, defaults and drafts are local to one test. The synthetic
/// host can return snapshots but cannot adopt packages or start providers.
private actor WelcomePeer: NativeHostTransport {
    let snapshot: NativeHostSnapshot
    init(_ snapshot: NativeHostSnapshot) { self.snapshot = snapshot }

    func exchange(_ data: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Request: Decodable { let op: String }
        struct Response: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        let op = try JSONDecoder().decode(Request.self, from: data).op
        guard ["hello", "snapshot"].contains(op) else {
            Issue.record("Unexpected startup operation \(op)")
            throw NativeHostError.invalidFrame
        }
        return try JSONEncoder().encode(Response(id: id, snapshot: snapshot))
    }
}

@MainActor
private struct WelcomeHome {
    let root: URL
    let domain: String
    let defaults: UserDefaults

    init() throws {
        try #require(Bundle.main.bundleURL.pathExtension != "app")
        let id = UUID().uuidString
        root = FileManager.default.temporaryDirectory.appending(path: id)
        domain = "OrbitReadiness." + id
        defaults = try #require(UserDefaults(suiteName: "OrbitReadiness." + id))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func remove() {
        defaults.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: root)
    }

    func open(_ peer: any NativeHostTransport) async -> Workspace {
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        await workspace.reconcile()
        return workspace
    }

    func mount(_ workspace: Workspace) -> HostedView<AnyView> {
        let view = WorkspaceView(workspace: workspace, registerWindow: { _ in },
                                 restoreStatusItem: { "" }).defaultAppStorage(defaults)
        return HostedView(AnyView(view), width: 850, height: 540)
    }

    func snapshot(_ id: String, readOnly: Bool = false) -> NativeHostSnapshot {
        let target = NativeTarget(homeID: id, ownerID: "owner", epoch: 1, conversationID: "main",
                                  taskID: "main", attemptID: "a", generation: 1, revision: 1,
                                  executionID: "initial", sessionID: nil, turnID: nil)
        let main = NativeAgent(target: target, name: "Main", role: "orchestrator", provider: "codex", state: "idle")
        var provider = NativeProviderInfo(id: "codex", state: "installed")
        provider.version = "1.0"
        return NativeHostSnapshot(ownerID: "owner", homeID: id, cursor: 1, service: "foreground",
                                  readOnly: readOnly, observedAtMs: 100, agents: [main], providers: [provider])
    }
}

extension NativeSessionTests {
    @Test @MainActor func orbitReadinessDetectsOnceAndLaterReturnsToTheComposer() async throws {
        let home = try WelcomeHome()
        defer { home.remove() }
        let peer = SettingsPeer("missing")
        await peer.supportsCLI(true)
        await peer.setCandidate(["origin": "homebrew", "version": "0.174.0",
                                 "path": "/opt/homebrew/Caskroom/codex/0.174.0/bin/codex"])
        let workspace = await home.open(peer)
        let view = home.mount(workspace)
        defer { view.close() }
        try await view.wait(for: "native account preview") {
            workspace.providerConnections.setup.offers(.connect) && !view.views(NSScrollView.self).isEmpty
        }
        #expect(workspace.setupHomeID == "home")
        #expect(workspace.sheet == nil)
        #expect(workspace.providerConnections.setup.title.contains("te…@ex…"))
        await workspace.reconcile()
        #expect(await peer.detections == 1)
        #expect(await peer.changes == ["adopt_provider"])
        #expect(await peer.adoptions.first?.expected == "0.174.0")
        #expect(await peer.previews == 1)
        #expect(await peer.connectSources.isEmpty)

        view.window.displayIfNeeded()
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        _ = view.window.performKeyEquivalent(with: escape)
        try await view.wait(for: "Set up later reveals the message editor") {
            workspace.setupHomeID == nil && view.views(NSTextView.self).contains(where: \.isEditable)
        }
        #expect(workspace.sheet == nil)
        #expect(await peer.detections == 1)
        #expect(await peer.changes == ["adopt_provider"])
        let reopened = await home.open(SettingsPeer("installed"))
        #expect(reopened.setupHomeID == nil)
        let different = await home.open(WelcomePeer(home.snapshot("other")))
        #expect(different.setupHomeID == "other")
        different.finishWelcome(homeID: "home")
        #expect(different.setupHomeID == "other")
    }

    @Test @MainActor func orbitReadinessWaitsForVerifiedAccountAndDoesNotRepeatAfterSignOut() async throws {
        let home = try WelcomeHome()
        defer { home.remove() }
        let peer = SettingsPeer("installed")
        await peer.supportsCLI(true)
        let workspace = await home.open(peer)
        let view = home.mount(workspace)
        defer { view.close() }
        try await view.wait(for: "initial setup") {
            workspace.setupHomeID != nil && workspace.providerConnections.setup.offers(.connect) && !view.views(NSScrollView.self).isEmpty
        }
        #expect(workspace.providerConnections.setup.phase == .account)
        #expect(await peer.detections == 0)
        await peer.setUsageMode("no-models")
        await peer.supportsCLI(true, source: "cli")
        await peer.finish()
        await workspace.reconcile()
        #expect(workspace.setupHomeID == "home")
        await peer.setUsageMode("allowed")
        await workspace.reconcile()
        try await view.wait(for: "verified account returns to the normal home") {
            workspace.setupHomeID == nil && view.views(NSTextView.self).contains(where: \.isEditable)
        }
        #expect(workspace.providerConnections.status(.codex) == .connected)
        #expect(workspace.offeringLibrary)
        #expect(workspace.sheet == nil)
        workspace.finishLibraryOffer(open: false)
        #expect(!workspace.offeringLibrary)
        #expect(workspace.sheet == nil)
        #expect(await peer.changes.isEmpty)
        let returning = await home.open(SettingsPeer("signed_out"))
        #expect(returning.setupHomeID == nil)
    }

    @Test @MainActor func orbitReadinessPreservesConnectedAndReturningWorkspaces() async throws {
        let home = try WelcomeHome()
        defer { home.remove() }
        let connected = SettingsPeer("connected")
        let workspace = await home.open(connected)
        #expect(workspace.setupHomeID == nil)
        #expect(workspace.sheet == nil)
        #expect(!workspace.offeringLibrary)
        #expect(await connected.detections == 0)
        let signedOut = await home.open(SettingsPeer("installed"))
        #expect(signedOut.setupHomeID == nil)

        var project = home.snapshot("project")
        project.projects = [NativeProject(id: "project", name: "Existing", path: "/fixture")]
        var chat = home.snapshot("chat")
        chat.agents[0].messages = [NativeMessage(id: "1", role: "user", text: "Earlier", status: "sent")]
        var held = home.snapshot("held")
        held.agents[0].queue = [NativeQueueItem(id: "1", text: "A held edit", held: true)]
        var unknown = home.snapshot("no-provider")
        unknown.providers = []
        for snapshot in [project, chat, held, unknown, home.snapshot("offline", readOnly: true)] {
            let existing = await home.open(WelcomePeer(snapshot))
            #expect(existing.setupHomeID == nil)
            #expect(existing.sheet == nil)
        }
    }

    @Test @MainActor func orbitReadinessKeepsPendingAndFailedSetupDismissible() async throws {
        let home = try WelcomeHome()
        defer { home.remove() }
        for state in ["connecting", "failed", "unavailable", "signed_out"] {
            let peer = SettingsPeer(state)
            let workspace = await home.open(peer)
            #expect(workspace.setupHomeID == "home")
            #expect(workspace.providerConnections.status(.codex) != .connected)
            #expect(workspace.sheet == nil)
            #expect(await peer.changes.isEmpty)
        }
    }
}
