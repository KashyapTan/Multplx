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

extension NativeSessionTests {
    @Test @MainActor func orbitReadinessDeferredSetupKeepsCompactHomeAndDraft() async throws {
        let home = try WelcomeHome()
        defer { home.remove() }
        let peer = SettingsPeer("installed")
        await peer.supportsCLI(true)
        let workspace = await home.open(peer)
        let view = home.mount(workspace)
        defer { view.close() }
        func editor() -> NSTextView? { view.views(NSTextView.self).first { $0.isEditable } }
        func escape() throws {
            view.window.displayIfNeeded()
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            _ = view.window.performKeyEquivalent(with: key)
        }
        try await view.wait(for: "verified account preview") {
            workspace.providerConnections.setup.hasConnectionPreview && !view.views(NSScrollView.self).isEmpty
        }
        try escape()
        try await view.wait(for: "Set up later returns to the editor") {
            workspace.setupHomeID == nil && editor() != nil
        }
        let field = try #require(editor())
        let target = try #require(workspace.chat.main?.target)
        let draft = workspace.chat.drafts.drafts(for: target).draft
        draft.text = "Keep this draft"
        try await view.wait(for: "draft in the visible editor") { field.string == draft.text }
        // Exercise the actual overflow viewport in a minimum 850 × 540 content
        // area. The first row of this empty Home is the provider button.
        let input = try #require(field.enclosingScrollView)
        let dock = try #require(input.superview?.enclosingScrollView)
        let document = try #require(dock.documentView)
        try await view.wait(for: "entire dock fits without scrolling") {
            view.host.layoutSubtreeIfNeeded()
            return document.bounds.height > 0 && document.visibleRect.height >= document.bounds.height - 1
        }
        let bounds = document.convert(document.bounds, to: view.host)
        let editorBounds = input.convert(input.bounds, to: view.host)
        #expect(view.host.bounds.contains(bounds))
        #expect(view.host.bounds.contains(editorBounds))
        let button = CGPoint(x: bounds.midX, y: view.host.isFlipped ? bounds.minY + 16 : bounds.maxY - 16)
        #expect(!editorBounds.contains(button))
        #expect(view.displayedText { $0.contains("te…@ex…") || $0.contains("AGENTS.md") } == nil)
        try view.click(button)
        try await view.wait(for: "explicit account review above the draft") {
            workspace.providerReviewTarget == target && !field.isEditable &&
                view.views(NSScrollView.self).contains { $0 !== dock && $0 !== input && $0.bounds.width > 300 }
        }
        try escape()
        try await view.wait(for: "Escape returns to the same composer") {
            workspace.providerReviewTarget == nil && editor() === field
        }
        #expect(field.string == "Keep this draft" && draft.text == field.string)
        #expect(await peer.changes.isEmpty)
        #expect(await peer.connectSources.isEmpty)
    }

    // AppKit can flatten the scroll documents behind the native graph in
    // hidden windows. Drive their real AX controls in independent hosts.
    @Test @MainActor func orbitReadinessDeferredSetupExposesOnlyExplicitConsent() async throws {
        let home = try WelcomeHome()
        defer { home.remove() }
        let peer = SettingsPeer("installed")
        await peer.supportsCLI(true)
        let workspace = await home.open(peer)
        let connections = workspace.providerConnections
        let homeID = try #require(workspace.setupHomeID)
        let target = try #require(workspace.chat.main?.target)
        let snapshot = try #require(workspace.store.snapshot)
        let consent: Set<String> = ["chat-connect", "provider-setup-access", "provider-setup-detail",
                                    "provider-setup-workspace", "provider-setup-later"]
        do {
            let welcome = ProviderSetupView(connections: connections, onSkip: { workspace.finishWelcome(homeID: homeID) },
                                            onReady: { Issue.record("Consent required") })
            let first = HostedView(welcome.environment(\.accessibilityEnabled, true), width: 396, height: 480)
            defer { first.close() }
            try await first.wait(for: "all three notices and Set up later") {
                connections.setup.hasConnectionPreview && consent.isSubset(of: Set(first.widgetElements().map(\.id)))
            }
            try #require(first.widgetElements().first { $0.id == "provider-setup-later" }).press()
            try await first.wait(for: "deferred setup") { workspace.setupHomeID == nil }
        }
        let terms = try #require(connections.setup.connectionConsent)
        let notices = ["provider-setup-access": terms.access, "provider-setup-detail": terms.billing,
                       "provider-setup-workspace": try #require(terms.workspace)]

        let dock = OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(false))
            .environment(workspace).environment(workspace.host).environment(\.accessibilityEnabled, true)
        let view = HostedView(dock, width: 630, height: 144)
        defer { view.close() }
        try await view.wait(for: "enabled Connect provider button") {
            view.widgetElements().contains { $0.id == "home-provider-setup" && $0.isEnabled }
        }
        let rows = view.widgetElements()
        let actions = rows.filter { $0.id == "home-provider-setup" }
        try #require(actions.count == 1)
        let action = try #require(actions.first)
        #expect(action.label == "Connect provider")
        let button = view.host.convert(view.window.convertFromScreen(try #require(action.frame)), from: nil)
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        let input = try #require(field.enclosingScrollView)
        let editor = input.convert(input.bounds, to: view.host)
        #expect(view.host.bounds.contains(button) && view.host.bounds.contains(editor))
        #expect(!button.intersects(editor))
        let hidden = consent.union(["provider-setup-status", "provider-profile-details", "provider-more-options",
                                    "provider-check-again"])
        #expect(rows.allSatisfy { !hidden.contains($0.id) })
        #expect(!rows.contains { $0.label.contains("te…@ex…") || $0.value.contains("te…@ex…") })
        try action.press()
        try await view.wait(for: "explicit review request") { workspace.providerReviewTarget == target }
        #expect(await peer.changes.isEmpty)
        #expect(await peer.connectSources.isEmpty)

        let card = HomeProviderReview(workspace: workspace, connections: connections,
                                      controller: workspace.chat, target: target)
        // The full window test drives the overlay and verifies its scroll area.
        // Here mount the same scroll document directly so AppKit exposes
        // every text node, including rows missed by scroll-area hit tests.
        let review = HostedView(card.review.environment(\.accessibilityEnabled, true),
                                width: 456 - AstraScrollGutter.reserved.width, height: 500)
        defer { review.close() }
        try await review.wait(for: "three consent notices before authorization") {
            consent.isSubset(of: Set(review.widgetElements().map(\.id)))
        }
        let controls = review.widgetElements()
        #expect(!controls.contains { $0.id == "provider-setup-status" })
        #expect(!controls.contains { $0.label.contains("te…@ex…") || $0.value.contains("te…@ex…") })
        let connect = try #require(controls.first { $0.id == "chat-connect" })
        let frame = try #require(connect.frame)
        #expect(connect.isEnabled && connect.label == "Connect Codex")
        #expect(review.host.bounds.contains(review.host.convert(review.window.convertFromScreen(frame), from: nil)))
        for (id, text) in notices {
            let row = try #require(controls.first { $0.id == id })
            #expect(row.value == text || row.label == text)
            let rect = try #require(row.frame)
            #expect(rect.minY >= frame.maxY)
            #expect(review.host.bounds.contains(review.host.convert(review.window.convertFromScreen(rect), from: nil)))
        }
        #expect(workspace.providerReviewTarget == target)
        #expect(await peer.connectSources.isEmpty)
        try connect.press()
        try await review.wait(for: "verified connection closes review") {
            workspace.providerReviewTarget == nil && connections.status(.codex) == .connected
        }
        #expect(await peer.changes == ["connect"])
        #expect(await peer.connectSources == ["cli"])
    }
}

private extension ChatPeer {
    func publishInstallation(_ next: NativeHostSnapshot) { snapshot = next }
}

extension NativeSessionTests {
    @Test @MainActor func orbitReadinessReviewsTheInstallationWithoutChangingProvidersOrSending() async throws {
        let home = try WelcomeHome()
        defer { home.remove() }
        let main = home.snapshot("main").agents[0]
        func projection(_ hold: ProviderBlock?, cursor: UInt64) -> NativeHostSnapshot {
            var snapshot = ChatFixture.projection([main], cursor: cursor)
            var provider = snapshot.providers[0]
            provider.authSource = "cli"
            provider.supportsCLILogin = true
            provider.roles = [main.role]
            provider.executionBlocked = hold != nil
            provider.executionBlockReason = hold?.rawValue
            if hold == .workspaceChanged || hold == .installationChanged {
                provider.recoveryExpected = "fixture-binding"
            }
            snapshot.providers = [provider]
            return snapshot
        }

        let peer = ChatPeer(projection(nil, cursor: 1))
        let workspace = await home.open(peer)
        let snapshot = try #require(workspace.store.snapshot)
        let draft = workspace.chat.drafts.drafts(for: main.target).draft
        draft.text = "Keep this draft"
        let dock = OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(true))
            .environment(workspace).environment(workspace.host).environment(\.accessibilityEnabled, true)
        let view = HostedView(dock, width: 630, height: 164)
        defer { view.close() }
        let cases: [(ProviderBlock, String, String, String)] = [
            (.workspaceChanged, "Review installation", "installation changed", "Recover Multplx"),
            (.workspaceUnverified, "Review installation", "couldn’t verify", "Recheck installation"),
            (.installationChanged, "Review provider", "provider setup", "Recover installation")
        ]
        for (index, item) in cases.enumerated() {
            let (hold, label, help, primary) = item
            await peer.publishInstallation(projection(hold, cursor: UInt64(index + 2)))
            await workspace.host.refresh()
            try await view.wait(for: "current Home review action") {
                view.widgetElements().contains { $0.id == "home-provider-setup" && $0.help.contains(help) }
            }
            let rows = view.widgetElements()
            let buttons = rows.filter { $0.id == "home-provider-setup" }
            try #require(buttons.count == 1)
            let button = try #require(buttons.first)
            #expect(button.label == label && button.isEnabled)
            #expect(rows.first { $0.id == "chat-composer-send" }?.isEnabled == false)
            #expect(!workspace.chat.canDisplaySend(main))
            try button.press()
            try await view.wait(for: "review above the draft") { workspace.providerReviewTarget == main.target }
            let card = HomeProviderReview(workspace: workspace, connections: workspace.providerConnections,
                                          controller: workspace.chat, target: main.target)
            let review = HostedView(card.review.environment(\.accessibilityEnabled, true), width: 440, height: 420)
            defer { review.close() }
            try await review.wait(for: "appropriate installation control") {
                review.widgetElements().contains { $0.label == primary && $0.isEnabled }
            }
            try #require(review.widgetElements().first { $0.id == "provider-setup-later" }).press()
            try await view.wait(for: "dismissal without confirmation") { workspace.providerReviewTarget == nil }
            #expect(!workspace.chat.canDisplaySend(main))
            #expect(draft.text == "Keep this draft")
        }
        await peer.publishInstallation(projection(nil, cursor: UInt64(cases.count + 2)))
        await workspace.host.refresh()
        try await view.wait(for: "restored draft after refreshed readiness") {
            let rows = view.widgetElements()
            return !rows.contains { $0.id == "home-provider-setup" } &&
                rows.contains { $0.id == "chat-composer-send" && $0.isEnabled }
        }
        #expect(draft.text == "Keep this draft")
        #expect(await peer.writes.isEmpty)
    }
}
