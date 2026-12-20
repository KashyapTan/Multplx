import Foundation
import Testing
@testable import Multplx

private actor MultiPeer: NativeHostTransport {
    var installed: [NativeProviderInfo]
    var changes: [String] = []
    var selections: [String] = []
    var sources: [String] = []
    var loginRetries: [Bool?] = []
    private var nextCLIFailure: String?
    func refuseNextCLI(_ message: String) { nextCLIFailure = message }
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
                if installed[index].canRetryPrivateLogin { providers[index]["can_retry_private_login"] = true }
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
                loginRetries.append(fields["retry_private_login"] as? Bool)
                if source == "cli", let reason = nextCLIFailure {
                    nextCLIFailure = nil
                    installed[index] = NativeProviderInfo(id: selected, state: "failed", reason: reason,
                                                          version: previous.version, supportsCLILogin: previous.supportsCLILogin,
                                                          supportsPrivateLogin: previous.supportsPrivateLogin)
                    break
                }
                current = NativeProviderInfo(id: selected, state: hold ? "connecting" : "connected",
                                             models: hold ? [] : ["test-model"], account: hold ? nil : "account-1",
                                             version: previous.version, connectID: hold ? id : nil, authSource: source,
                                             supportsCLILogin: previous.supportsCLILogin,
                                             supportsPrivateLogin: previous.supportsPrivateLogin,
                                             requiresPlanConsent: selected == "cursor",
                                             roles: selected == "cursor" ? [] : ["orchestrator"])
                installed[index] = current
            case "verify_account":
                #expect(previous.state == "verification_required")
                #expect(fields["account"] as? String == previous.account)
                if selected == "cursor" {
                    installed[index] = NativeProviderInfo(id: selected, state: "connected", models: ["auto"],
                                                          account: previous.account, version: previous.version,
                                                          accountDisplay: previous.accountDisplay, authSource: previous.authSource,
                                                          supportsPrivateLogin: true, requiresPlanConsent: true)
                    break
                }
                reply["type"] = "error"
                reply["code"] = "invalid_state"
                reply["message"] = "The original account could not be verified."
                return try JSONSerialization.data(withJSONObject: reply)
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
        #expect(setup.detail.contains("private copy") && setup.detail.contains("Pro, Max or Ultra"))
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

    @Test func multiProviderClaudeFailedCLILeavesPrivateSignInAnExplicitChoice() async throws {
        let installed = NativeProviderInfo(id: "claude", state: "installed", version: ProviderDownload.claudeVersion,
                                           supportsCLILogin: true, supportsPrivateLogin: true)
        let peer = MultiPeer([installed], main: "claude")
        let refusal = "Turn off extra usage before connecting."
        await peer.refuseNextCLI(refusal)
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        let original = connections.setup(for: .claude)
        #expect(original.primary?.action == .useCLI(.connect))
        #expect(original.offers(.use(.connect)))
        connections.select(.useCLI(.connect), from: original)
        try await waitForSettings { connections.active == nil }

        let recovery = connections.setup(for: .claude)
        #expect(recovery.title == refusal)
        #expect(recovery.primary?.action == .use(.connect))
        #expect(recovery.alternateSignIn?.action == .useCLI(.connect))
        #expect(recovery.offers(.useCLI(.connect)))
        #expect(connections.models(.claude).isEmpty && connections.reviewSignOut(.claude) == nil)
        // A button from the old prompt must not authorize a different sign-in after failure.
        connections.select(.use(.connect), from: original)
        #expect(connections.active == nil)
        #expect(await peer.sources == ["cli"])

        await peer.holdConnection()
        connections.select(.use(.connect), from: recovery)
        try await waitForSettings { host.snapshot?.providers.first?.connectID != nil }
        let pending = connections.setup(for: .claude)
        #expect(pending.phase == .signingIn && pending.working && pending.cancel?.action == .cancel)
        #expect(pending.detail.contains("browser") && !pending.offers(.open))
        #expect(!pending.offers(.useCLI(.connect)) && connections.browser == nil)
        connections.select(.cancel, from: pending)
        try await waitForSettings { connections.active == nil }
        #expect(connections.status(.claude) == .installed)
        #expect(connections.notice(.claude)?.contains("separately") == true)
        #expect(await peer.changes == ["connect", "connect", "cancel_login"])

        let retry = connections.setup(for: .claude)
        connections.select(.useCLI(.connect), from: retry)
        try await waitForSettings { connections.active == nil }
        #expect(connections.reviewSignOut(.claude)?.source == .cli)
        #expect(connections.models(.claude) == ["test-model"])
        #expect(await peer.sources == ["cli", "private", "cli"])
    }

    @Test func multiProviderClaudeAlternativeNeedsLiveOfferAndExplicitChoice() async throws {
        let failed = NativeProviderInfo(id: "claude", state: "failed", reason: "Unsupported personal plan.",
                                        version: "2.1.352", supportsPrivateLogin: true, canRetryPrivateLogin: true)
        let cached = try JSONDecoder().decode(NativeProviderInfo.self, from: JSONEncoder().encode(failed))
        #expect(!cached.canRetryPrivateLogin)
        let peer = MultiPeer([failed], main: "claude")
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        let offer = connections.setup(for: .claude)
        #expect(offer.primary?.action == .differentClaudeAccount)
        #expect(!offer.offers(.use(.connect)) && !offer.offers(.useCLI(.connect)))
        #expect(offer.detail.contains("private sign-in") && offer.detail.contains("won’t undo"))
        #expect(await peer.changes.isEmpty)
        for invalid in [cached, claude, cursor,
                        NativeProviderInfo(id: "claude", state: "failed", account: "pinned", version: "2.1.352",
                                           supportsPrivateLogin: true, canRetryPrivateLogin: true),
                        NativeProviderInfo(id: "claude", state: "failed", version: "2.1.352", authSource: "cli",
                                           supportsPrivateLogin: true, canRetryPrivateLogin: true)] {
            await peer.revise([invalid])
            await host.refresh()
            #expect(!connections.setup(for: .claude).offers(.differentClaudeAccount))
            connections.select(.differentClaudeAccount, from: offer)
            #expect(connections.active == nil)
        }
        #expect(await peer.changes.isEmpty)
        await peer.revise([failed])
        await peer.holdConnection()
        await host.refresh()
        let current = connections.setup(for: .claude)
        connections.select(.differentClaudeAccount, from: current)
        connections.select(.differentClaudeAccount, from: current)
        try await waitForSettings { host.snapshot?.providers.first?.connectID != nil }
        #expect(await peer.loginRetries == [true])
        let pending = connections.setup(for: .claude)
        connections.select(.cancel, from: pending)
        try await waitForSettings { connections.active == nil }
        #expect(await peer.changes == ["connect", "cancel_login"])
        let ordinary = connections.setup(for: .claude)
        #expect(!ordinary.offers(.differentClaudeAccount))
        connections.select(.use(.connect), from: ordinary)
        try await waitForSettings { connections.active == nil }
        #expect(await peer.loginRetries == [true, nil])
        #expect(await peer.sources == ["private", "private"])
        #expect(connections.status(.claude) == .connected)
    }

    @Test func multiProviderClaudeDriftDoesNotStartAnotherLoginAfterFailedVerification() async throws {
        let reason = "Verify the original account. If your CLI login expired, run claude auth login and verify again."
        let held = NativeProviderInfo(id: "claude", state: "verification_required", reason: reason, account: claude.account,
                                      version: claude.version, accountDisplay: claude.accountDisplay, authSource: "cli",
                                      supportsCLILogin: true, supportsPrivateLogin: true)
        let peer = MultiPeer([held], main: "claude")
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        let review = connections.setup(for: .claude)
        #expect(review.primary?.action == .verifyAccount)
        #expect(review.detail == reason)
        connections.select(.verifyAccount, from: review)
        try await waitForSettings { connections.refreshingUsage == nil && connections.notice(.claude) != nil }

        let failed = connections.setup(for: .claude)
        #expect(connections.status(.claude) == .verificationRequired)
        #expect(failed.offers(.verifyAccount) && !failed.offers(.use(.connect)) && !failed.offers(.useCLI(.connect)))
        #expect(connections.models(.claude).isEmpty)
        connections.select(.use(.connect), from: failed)
        let account = try #require(connections.reviewSignOut(.claude))
        #expect(account.disconnect && account.source == .cli)
        await connections.signOut(account)
        #expect(connections.status(.claude) == .installed)
        #expect(await peer.changes == ["verify_account", "disconnect"])
        #expect(await peer.sources.isEmpty)
    }

    @Test func multiProviderClaudeUnownedLoginAndChangedPackageBlockStaleActions() async throws {
        let installed = NativeProviderInfo(id: "claude", state: "installed", version: ProviderDownload.claudeVersion,
                                           supportsCLILogin: true, supportsPrivateLogin: true)
        let peer = MultiPeer([installed])
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        let original = connections.setup(for: .claude)
        await peer.revise([NativeProviderInfo(id: "claude", state: "connecting", version: installed.version,
                                             connectID: "another-request", authSource: "private",
                                             supportsCLILogin: true, supportsPrivateLogin: true)])
        await host.refresh()
        let ongoing = connections.setup(for: .claude)
        #expect(ongoing.phase == .unavailable && ongoing.primary?.action == .check)
        #expect(!ongoing.offers(.cancel) && !ongoing.offers(.open))
        connections.select(.cancel, from: ongoing)
        connections.select(.useCLI(.connect), from: original)
        #expect(connections.active == nil)

        let reason = "The installed package changed."
        await peer.revise([NativeProviderInfo(id: "claude", state: "changed", reason: reason,
                                             version: installed.version, supportsCLILogin: true, supportsPrivateLogin: true)])
        await host.refresh()
        let changed = connections.setup(for: .claude)
        #expect(changed.phase == .unavailable && changed.detail == reason)
        #expect(!changed.offers(.use(.connect)) && !changed.offers(.useCLI(.connect)))
        connections.select(.use(.connect), from: original)
        #expect(connections.active == nil)
        #expect(await peer.changes.isEmpty)
    }

    @Test func multiProviderPrivateCursorCancellationAndRetryCannotRetarget() async throws {
        let peer = MultiPeer([
            NativeProviderInfo(id: "cursor", state: "installed", version: ProviderDownload.cursorVersion,
                               supportsPrivateLogin: true),
            NativeProviderInfo(id: "claude", state: "installed", version: ProviderDownload.claudeVersion,
                               supportsCLILogin: true)
        ])
        await peer.holdConnection()
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        let cursor = connections.setup(for: .cursor)
        let claude = connections.setup(for: .claude)
        #expect(cursor.primary?.action == .use(.connect))
        #expect(cursor.primary?.title == "Continue with Cursor")
        #expect(cursor.detail.contains("reuses") && cursor.detail.contains("leaves your CLI login alone"))
        #expect(cursor.alternateSignIn == nil)
        #expect(!cursor.offers(.useCLI(.connect)))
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

    @Test func multiProviderCursorVerificationKeepsModelsOffUntilFreshPlanConsent() async throws {
        let reason = "Verify the original Cursor account and team."
        var held = NativeProviderInfo(id: "cursor", state: "verification_required", reason: reason,
                                      account: cursor.account, version: cursor.version, accountDisplay: cursor.accountDisplay,
                                      authSource: "private", supportsPrivateLogin: true)
        let peer = MultiPeer([held], main: "cursor")
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        let verify = connections.setup(for: .cursor)
        #expect(verify.primary?.action == .verifyAccount && verify.detail == reason)
        #expect(!verify.offers(.approvePlan) && !verify.offers(.use(.connect)))
        #expect(connections.reviewSignOut(.cursor)?.disconnect == true)
        #expect(connections.models(.cursor).isEmpty)
        connections.select(.verifyAccount, from: verify)
        try await waitForSettings { connections.refreshingUsage == nil && connections.status(.cursor) == .planReview }
        #expect(connections.notice(.cursor) == nil)
        #expect(connections.models(.cursor).isEmpty)
        #expect(connections.setup(for: .cursor).primary?.action == .approvePlan)
        #expect(await peer.changes == ["verify_account"])
        #expect(await peer.sources.isEmpty)
        let disconnect = try #require(connections.reviewSignOut(.cursor))
        await connections.signOut(disconnect)
        #expect(connections.status(.cursor) == .installed)
        #expect(await peer.changes == ["verify_account", "disconnect"])
        held.authSource = "cli"
        held.supportsCLILogin = true
        #expect(ProviderAccount(held).status == .unknown)
    }

    @Test func multiProviderRevokingCursorPlanInvalidatesOpenModelEditors() async throws {
        var authorized = cursor
        authorized.roles = ["orchestrator", "researcher"]
        let peer = MultiPeer([authorized], main: "cursor")
        let host = await start(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        let initial = try #require(host.snapshot)
        let main = try #require(initial.main)
        let review = AgentSettings(agent: main, snapshot: initial)
        let current = ModelEditor(role: .current, host: host, target: main.target, defaults: .init(), review: review) { _ in }
        let defaults = ModelEditor(role: .researcher, host: host, target: main.target, defaults: .init()) { _ in }
        let choice = try #require(current.providerOptions.first { $0.id == .cursor }?.firstChoice)
        #expect(defaults.providerOptions.compactMap(\.firstChoice) == [choice])
        #expect(review.permits(choice, permission: .readOnly, host: host))
        let item = TaskCreationItem(text: "Check the release", provider: "cursor", model: choice.model)
        #expect(item.issue(in: initial) == nil)

        let account = try #require(connections.displayedAccount(.cursor))
        await connections.changePlan(account, approved: false)
        #expect(connections.status(.cursor) == .planReview)
        #expect(connections.setup(for: .cursor).offers(.approvePlan))
        #expect(connections.reviewSignOut(.cursor)?.source == .workspace)
        #expect(current.providerOptions.allSatisfy { $0.firstChoice == nil })
        #expect(defaults.providerOptions.allSatisfy { $0.firstChoice == nil })
        let locked = try #require(host.snapshot)
        #expect(item.issue(in: locked) != nil)
        await #expect(throws: NativeHostError.self) {
            try await review.save(choice, permission: .readOnly, allowEditing: false, host: host)
        }
        await #expect(throws: NativeHostError.self) {
            _ = try await ModelDefaults().saving(choice, for: .researcher, host: host, target: main.target, provider: authorized)
        }
        #expect(await peer.changes == ["approve_plan"])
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
        let path = "/fixture/.local/share/cursor-agent/versions/\(ProviderDownload.cursorVersion)/cursor-agent"
        let build = ProviderDownload.cursorVersion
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
