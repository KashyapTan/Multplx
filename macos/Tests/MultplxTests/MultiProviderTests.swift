import Foundation
import Testing
@testable import Multplx

private actor MultiPeer: NativeHostTransport {
    var installed: [NativeProviderInfo]
    var changes: [String] = []
    var selections: [String] = []
    var sources: [String] = []
    var hold = false
    func holdConnection() { hold = true }
    var provider = "codex"
    var revision: UInt64 = 1
    var session: String?
    var permitted = ["claude", "cursor"]

    init(_ installed: [NativeProviderInfo], main: String = "codex") {
        self.installed = installed
        self.provider = main
    }

    func revise(_ installed: [NativeProviderInfo], pinned: Bool = false) {
        self.installed = installed
        if pinned { session = "saved" }
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let fields = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(fields["op"] as? String)
        var reply: [String: Any] = ["v": 1, "id": id]
        if op == "hello" || op == "snapshot" {
            let target = NativeTarget(homeID: "root", ownerID: "owner", epoch: 1, conversationID: "main", taskID: "main",
                                      attemptID: "attempt", generation: 1, revision: 1, executionID: "exec",
                                      sessionID: session, turnID: nil)
            let prefs = NativePreferences(model: revision > 1 ? "sonnet" : nil, permission: "read_only",
                                          permissions: ["read_only"], editable: true, revision: revision, providers: permitted)
            let main = NativeAgent(target: target, name: "Root", role: "orchestrator", provider: provider,
                                   state: "idle", preferences: prefs)
            let snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "root", cursor: revision, service: "foreground",
                                              readOnly: false, observedAtMs: 1, agents: [main], providers: installed)
            reply["type"] = "snapshot"
            var data = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
            // The app deliberately omits transient connection data when encoding.
            var providers = try #require(data["providers"] as? [[String: Any]])
            for index in providers.indices {
                providers[index]["connect_id"] = installed[index].connectID
                providers[index]["account_display"] = installed[index].accountDisplay
            }
            data["providers"] = providers
            reply["snapshot"] = data
        } else if op == "settings" {
            let action = try #require(fields["action"] as? [String: String])
            #expect(action["kind"] == "detect_provider" && action["provider"] == "claude")
            reply["type"] = "settings"
            reply["value"] = ["candidate": ["origin": "vendor", "version": "2.1.332",
                                            "path": "/fixture/.local/share/claude/versions/2.1.332"]]
        } else {
            let selected = try #require(fields["provider"] as? String)
            changes.append(op)
            selections.append(selected)
            let index = try #require(installed.firstIndex { $0.id == selected })
            let previous = installed[index]
            var current = NativeProviderInfo(id: selected, state: "installed", version: previous.version ?? "2.1.332",
                                             supportsCLILogin: previous.supportsCLILogin,
                                             supportsPrivateLogin: previous.supportsPrivateLogin)
            switch op {
            case "adopt_provider":
                #expect(fields["expected_version"] as? String == "2.1.332")
                #expect(fields["path"] as? String == "/fixture/.local/share/claude/versions/2.1.332")
                installed[index] = current
            case "connect":
                let source = try #require(fields["auth_source"] as? String)
                sources.append(source)
                current = NativeProviderInfo(id: selected, state: hold ? "connecting" : "connected",
                                             models: hold ? [] : ["test-model"], account: hold ? nil : "account-1",
                                             version: previous.version, connectID: hold ? id : nil, authSource: source,
                                             supportsCLILogin: previous.supportsCLILogin,
                                             supportsPrivateLogin: previous.supportsPrivateLogin,
                                             requiresPlanConsent: selected == "cursor",
                                             roles: selected == "cursor" ? [] : ["orchestrator"])
                installed[index] = current
            case "cancel_login":
                #expect(fields["connect_id"] as? String == previous.connectID)
                installed[index] = current
                hold = false
            case "approve_plan":
                #expect(selected == "cursor")
                #expect(fields["auth_source"] as? String == "private")
                #expect(fields["account"] as? String == previous.account)
                current = previous
                current.planApproved = try #require(fields["approved"] as? Bool)
                current.roles = current.planApproved ? ["orchestrator"] : []
                installed[index] = current
            case "disconnect":
                #expect(fields["account"] as? String == previous.account)
                installed[index] = current
            case "set_preferences":
                #expect(fields["revision"] as? Int == 1)
                #expect(fields["permission"] as? String == "read_only")
                #expect(fields["account"] as? String == "account-1")
                #expect(fields["model"] as? String == "sonnet")
                provider = selected
                revision += 1
            default: throw NativeHostError.invalidFrame
            }
            reply["type"] = "receipt"
            reply["cursor"] = revision
            reply["status"] = "saved"
            reply["message"] = "Saved"
        }
        return try JSONSerialization.data(withJSONObject: reply)
    }
}

@MainActor
struct MultiProviderTests {
    private func start(_ peer: MultiPeer) async -> NativeHostStore {
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        return host
    }

    private let claude = NativeProviderInfo(id: "claude", state: "connected", models: ["sonnet"],
                                             account: "account-1", version: "2.1.332", accountDisplay: "mo…@ex… · Claude · max",
                                             authSource: "cli", supportsCLILogin: true, roles: ["orchestrator", "researcher"])
    private let cursor = NativeProviderInfo(id: "cursor", state: "connected", models: ["auto"],
                                             account: "account-2", version: "2026.10.01-e373342", accountDisplay: "a…@e…",
                                             authSource: "private", supportsPrivateLogin: true, requiresPlanConsent: true,
                                             planApproved: true, roles: ["implementer"])

    @Test func multiProviderRoleAndIdentityAreRequired() async throws {
        #expect(ProviderAccount(claude).display == "mo…@ex… · Claude Max")
        #expect(ProviderAccount.maskedLabel("Claude · ultra", provider: "claude") == "Claude Ultra")
        #expect(ProviderAccount(cursor).display == "a…@e…")
        #expect(ProviderAccount.maskedLabel("person@example.com", provider: "cursor") == nil)
        var unavailable = cursor
        unavailable.authSource = "cli"
        unavailable.supportsCLILogin = true
        #expect(ProviderAccount(unavailable).models.isEmpty)
        unavailable = claude
        unavailable.roles = nil
        #expect(unavailable.models(for: "researcher").isEmpty)
        unavailable.authSource = nil
        #expect(ProviderAccount(unavailable).status == .unknown)
        let peer = MultiPeer([claude, cursor])
        let host = await start(peer)
        let snapshot = try #require(host.snapshot)
        var item = TaskCreationItem.suggested(snapshot)
        #expect(item.provider.isEmpty)
        item.text = "Look for regressions"
        item.provider = "cursor"
        #expect(item.issue(in: snapshot) != nil)
        item.provider = "claude"
        #expect(item.issue(in: snapshot) == nil)
        var duplicate = snapshot
        duplicate.providers.append(unavailable)
        #expect(throws: NativeHostError.self) { try duplicate.validate() }
    }

    @Test func multiProviderExplicitSelectionBindsRoleAndAccount() async throws {
        let peer = MultiPeer([claude, cursor])
        let host = await start(peer)
        let snapshot = try #require(host.snapshot)
        let root = try #require(snapshot.main)
        let review = AgentSettings(agent: root, snapshot: snapshot)
        #expect(review.restriction == nil)
        let choice = ModelChoice(harness: .claude, model: "sonnet")
        let editor = ModelEditor(role: .current, host: host, target: root.target, defaults: .init(), review: review) { _ in }
        #expect(editor.providerOptions.compactMap(\.firstChoice) == [choice])
        let defaults = ModelEditor(role: .worker, host: host, target: root.target, defaults: .init()) { _ in }
        #expect(defaults.providerOptions.compactMap(\.firstChoice) == [ModelChoice(harness: .cursor, model: "auto")])
        #expect(!review.permits(choice, permission: .workspaceEdit, host: host))
        #expect(!review.permits(ModelChoice(harness: .cursor, model: "auto"), permission: .readOnly, host: host))
        #expect(await peer.changes.isEmpty)
        try await review.save(choice, permission: .readOnly, allowEditing: false, host: host)
        #expect(await peer.changes == ["set_preferences"])
        #expect(await peer.selections == ["claude"])
        #expect(host.snapshot?.main?.provider == "claude")
    }

    @Test func multiProviderPinnedOrStaleAccountsCannotRetarget() async throws {
        let peer = MultiPeer([claude])
        let host = await start(peer)
        let snapshot = try #require(host.snapshot)
        let review = AgentSettings(agent: try #require(snapshot.main), snapshot: snapshot)
        let choice = ModelChoice(harness: .claude, model: "sonnet")
        #expect(review.permits(choice, permission: .readOnly, host: host))
        var changed = claude
        changed.account = "another"
        await peer.revise([changed])
        await host.refresh()
        #expect(!review.permits(choice, permission: .readOnly, host: host))
        await peer.revise([claude], pinned: true)
        await host.refresh()
        let current = try #require(host.snapshot)
        let pinned = AgentSettings(agent: try #require(current.main), snapshot: current)
        #expect(pinned.eligible.isEmpty)
        #expect(await peer.changes.isEmpty)
    }

    @Test func multiProviderClaudeDetectionRequiresConsentAndDisconnectKeepsLogin() async throws {
        let peer = MultiPeer([NativeProviderInfo(id: "claude", state: "missing", supportsCLILogin: true)])
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        try await waitForSettings { connections.setup(for: .claude).phase == .package }
        let setup = connections.setup(for: .claude)
        #expect(setup.primary?.action == .useCLI(.detected))
        #expect(setup.detail.contains("384 MB") && setup.detail.contains("Pro, Max or Ultra"))
        #expect(setup.detail.contains("Claude history") && setup.detail.contains("extra usage off"))
        #expect(!setup.detail.contains("fixture") && !setup.offers(.use(.download)))
        connections.select(.use(.detected), from: setup)
        #expect(await peer.changes.isEmpty)
        connections.select(.useCLI(.detected), from: setup)
        try await waitForSettings { connections.active == nil }
        #expect(connections.setup(for: .claude).phase == .ready)
        #expect(await peer.sources == ["cli"])
        let review = try #require(connections.reviewSignOut(.claude))
        #expect(review.disconnect && !connections.canRefreshUsage(.claude))
        await connections.signOut(review)
        #expect(await peer.changes == ["adopt_provider", "connect", "disconnect"])
        #expect(await peer.selections == ["claude", "claude", "claude"])
        #expect(connections.setup(for: .claude).phase == .account)
        #expect(connections.notice(.claude)?.contains("Claude CLI") == true)
    }

    @Test func multiProviderPrivateCursorCancellationAndRetryCannotRetarget() async throws {
        let peer = MultiPeer([
            NativeProviderInfo(id: "cursor", state: "installed", version: ProviderCandidate.cursorVersion,
                               supportsPrivateLogin: true),
            NativeProviderInfo(id: "claude", state: "installed", version: ProviderCandidate.claudeVersion,
                               supportsCLILogin: true)
        ])
        await peer.holdConnection()
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        let cursor = connections.setup(for: .cursor)
        let claude = connections.setup(for: .claude)
        #expect(cursor.primary?.action == .use(.connect))
        #expect(cursor.primary?.title == "Connect Cursor Agent")
        #expect(cursor.detail.contains("private sign-in") && cursor.detail.contains("expires"))
        #expect(cursor.detail.contains("browser") && cursor.detail.contains("choose whether to allow plan charges"))
        #expect(!cursor.offers(.useCLI(.connect)))
        connections.select(.use(.connect), from: cursor)
        try await waitForSettings { host.snapshot?.providers.first?.state == "connecting" }
        connections.select(.useCLI(.connect), from: claude)
        #expect(!connections.setup(for: .claude).offers(.useCLI(.connect)))
        #expect(await peer.sources == ["private"])
        #expect(connections.browser == nil)
        connections.cancel()
        try await waitForSettings { connections.active == nil }
        #expect(connections.notice(.cursor)?.contains("separately") == true)
        connections.select(.use(.connect), from: connections.setup(for: .cursor))
        try await waitForSettings { connections.active == nil }
        #expect(connections.status(.cursor) == .planReview)
        #expect(connections.models(.cursor).isEmpty)
        let plan = connections.setup(for: .cursor)
        #expect(plan.detail.contains("may charge") && plan.detail.contains("can’t check"))
        #expect(plan.primary?.action == .approvePlan)
        #expect(await peer.changes == ["connect", "cancel_login", "connect"])
        connections.select(.approvePlan, from: plan)
        try await waitForSettings { !connections.changingPlan && connections.status(.cursor) == .connected }
        #expect(connections.models(.cursor) == ["test-model"])
        let returning = ProviderConnections()
        returning.bind(host: host)
        #expect(returning.setup(for: .cursor).phase == .ready)
        let review = try #require(returning.reviewSignOut(.cursor))
        #expect(review.disconnect)
        await returning.changePlan(review, approved: false)
        #expect(returning.models(.cursor).isEmpty)
        #expect(returning.status(.cursor) == .planReview)
        let revocation = try #require(returning.reviewSignOut(.cursor))
        await returning.signOut(revocation)
        #expect(await peer.changes == ["connect", "cancel_login", "connect", "approve_plan", "approve_plan", "disconnect"])
        #expect(await peer.selections.allSatisfy { $0 == "cursor" })
        #expect(await peer.sources == ["private", "private"])
    }

    @Test func multiProviderStalePlanReviewCannotEnableBillingOrDispatch() async throws {
        var declined = cursor
        declined.planApproved = false
        declined.roles = ["orchestrator", "researcher"]
        let peer = MultiPeer([declined])
        let host = await start(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        let setup = connections.setup(for: .cursor)
        let review = try #require(connections.reviewSignOut(.cursor))
        #expect(declined.models(for: "researcher").isEmpty)
        let snapshot = try #require(host.snapshot)
        let item = TaskCreationItem(text: "Review", provider: "cursor", model: "auto")
        #expect(item.issue(in: snapshot) != nil)
        declined.account = "other"
        await peer.revise([declined])
        await host.refresh()
        #expect(setup != connections.setup(for: .cursor))
        connections.select(.approvePlan, from: setup)
        await connections.changePlan(review, approved: true)
        #expect(await peer.changes.isEmpty)
        declined.requiresPlanConsent = false
        declined.planApproved = true
        #expect(ProviderAccount(declined).status == .unknown)
    }

    @Test func multiProviderChatRequiresPlanAndRoleBeforeDispatch() async throws {
        var pending = cursor
        pending.roles = ["orchestrator"]
        pending.planApproved = false
        let peer = MultiPeer([pending], main: "cursor")
        let host = await start(peer)
        let controller = ChatController()
        controller.bind(host: host)
        let main = try #require(controller.main)
        #expect(!controller.providerReady(main))
        #expect(!controller.canSend(main))
        do {
            try await controller.send("offline fixture", attachments: [], target: main.target, mode: "queue")
            Issue.record("An unapproved profile reached dispatch.")
        } catch let error as NativeHostError {
            #expect(error.code == "stale_target")
        }
        #expect(await peer.changes.isEmpty)
        await peer.revise([cursor]) // Approved, but only for the implementer role.
        await host.refresh()
        #expect(!controller.providerReady(main))
        pending.planApproved = true
        await peer.revise([pending])
        await host.refresh()
        #expect(controller.canSend(main))
        #expect(await peer.changes.isEmpty)
    }

    @Test func multiProviderUnknownOrIncorrectPackageCannotBeOffered() {
        let path = "/fixture/.local/share/cursor-agent/versions/2026.10.01-e373342/cursor-agent"
        let build = ProviderCandidate.cursorVersion
        let cursor = ProviderCandidate(origin: "vendor", path: path, version: build)
        #expect(cursor.matches(.cursor))
        #expect(!cursor.matches(.claude))
        #expect(!ProviderCandidate(origin: "vendor", path: "/tmp/.." + path, version: build).matches(.cursor))
        #expect(!ProviderCandidate(origin: "homebrew", path: path, version: build).matches(.cursor))
        let claude = "/opt/homebrew/Caskroom/claude-code/2.1.332/claude"
        #expect(ProviderCandidate(origin: "homebrew", path: claude, version: "2.1.332").matches(.claude))
        #expect(!ProviderCandidate(origin: "homebrew", path: claude, version: "2.1.333").matches(.claude))
    }
}
