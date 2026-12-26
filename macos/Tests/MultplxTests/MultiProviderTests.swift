import Foundation
import SwiftUI
import Testing
@testable import Multplx

private actor MultiPeer: NativeHostTransport {
    var installed: [NativeProviderInfo]
    var changes: [String] = []
    var selections: [String] = []
    var sources: [String] = []
    var loginRetries: [Bool?] = []
    private var previewed = Set<String>()
    private let authenticated: Bool
    private var nextCLIFailure: String?
    func refuseNextCLI(_ message: String) { nextCLIFailure = message }
    private var workspaceChanged = false
    func replaceWorkspace() { workspaceChanged = true }
    var hold = false
    func holdConnection() { hold = true }
    var provider = "codex"
    var revision: UInt64 = 1
    var session: String?
    var permitted = ["claude", "cursor"]

    init(_ installed: [NativeProviderInfo], main: String = "codex", authenticated: Bool = false) {
        self.authenticated = authenticated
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
                providers[index]["verified_from"] = installed[index].verifiedFrom
                if installed[index].canRetryPrivateLogin { providers[index]["can_retry_private_login"] = true }
                providers[index]["account_display"] = installed[index].accountDisplay
                if previewed.contains(installed[index].id) {
                    let display: String = switch installed[index].id {
                    case "claude": "a…@e… · Claude · team"
                    case "codex": "c…@e… · Personal · plus"
                    default: "b…@e…"
                    }
                    providers[index]["preview"] = ["account": "account-1", "verified_at_ms": 1,
                                                     "account_display": display, "organization": "Fixture Group"]
                }
            }
            data["providers"] = providers
            reply["snapshot"] = data
        } else if op == "settings" {
            let action = try #require(fields["action"] as? [String: String])
            if action["kind"] == "review_workspace" || action["kind"] == "trust_workspace" {
                #expect(action["provider"] == "cursor" && action["conversation_id"] == "main")
                let token = String(repeating: "f", count: 64)
                if action["kind"] == "review_workspace" {
                    #expect(action["token"] == nil)
                    reply["type"] = "settings"
                    reply["value"] = ["account": "account-2", "token": token, "scratch": true,
                                      "path": "/fixture/scratch", "profile": "opaque"]
                } else {
                    #expect(action["token"] == token)
                    #expect(action["path"] == nil && action["profile"] == nil)
                    if workspaceChanged {
                        reply["type"] = "error"
                        reply["code"] = "invalid_state"
                        reply["message"] = "The reviewed folder changed."
                        return try JSONSerialization.data(withJSONObject: reply)
                    }
                    changes.append("trust_workspace")
                    reply["type"] = "receipt"
                    reply["cursor"] = revision
                    reply["status"] = "saved"
                    reply["message"] = "Approved"
                }
                return try JSONSerialization.data(withJSONObject: reply)
            }
            #expect(action["kind"] == "detect_provider" && action["provider"] == "claude")
            reply["type"] = "settings"
            reply["value"] = ["candidate": ["origin": "vendor", "version": "2.1.332",
                                            "path": "/fixture/.local/share/claude/versions/2.1.332"]]
        } else {
            let selected = try #require(fields["provider"] as? String)
            if fields["preview"] as? Bool == true {
                #expect(op == "connect" && fields["auth_source"] as? String == "cli")
                let index = try #require(installed.firstIndex { $0.id == selected })
                let previous = installed[index]
                if authenticated { previewed.insert(selected) }
                installed[index] = NativeProviderInfo(id: selected, state: authenticated ? "installed" : "signed_out",
                                                       version: previous.version, supportsCLILogin: true)
                reply["type"] = "receipt"
                reply["cursor"] = revision
                reply["status"] = "saved"
                reply["message"] = "Checked"
                return try JSONSerialization.data(withJSONObject: reply)
            }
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
                if authenticated {
                    #expect(fields["expected_account"] as? String == "account-1")
                    previewed.remove(selected)
                }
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
                if selected == "claude", let alias = previous.verifiedFrom {
                    installed[index] = NativeProviderInfo(id: selected, state: "connected", models: ["sonnet"],
                                                          account: "promoted", version: previous.version,
                                                          authSource: "cli", supportsCLILogin: true, verifiedFrom: alias)
                    break
                }
                if selected == "cursor" {
                    installed[index] = NativeProviderInfo(id: selected, state: "connected", models: ["auto"],
                                                          account: previous.account, version: previous.version,
                                                          accountDisplay: previous.accountDisplay, authSource: previous.authSource,
                                                          supportsCLILogin: true, requiresPlanConsent: true)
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
                #expect(fields["auth_source"] as? String == "cli")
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
                                             authSource: "cli", supportsCLILogin: true, requiresPlanConsent: true,
                                             planApproved: true, roles: ["implementer"])

    @Test func multiProviderRoleAndIdentityAreRequired() async throws {
        #expect(ProviderAccount(claude).display == "mo…@ex… · Claude Max")
        for label in ["mo…@ex… · Claude Enterprise", "mo…@ex… · Claude", "Claude Enterprise"] {
            #expect(ProviderAccount.maskedLabel(label, provider: "claude") == label)
        }
        #expect(ProviderAccount.maskedLabel("mo…@ex… · Claude Future", provider: "claude") == "mo…@ex… · Claude")
        #expect(ProviderAccount.maskedLabel("raw@example.com · Claude Enterprise", provider: "claude") == nil)
        #expect(ProviderAccount.maskedLabel("Claude · ultra", provider: "claude") == "Claude Ultra")
        #expect(ProviderAccount(cursor).display == "a…@e…")
        #expect(ProviderAccount.maskedLabel("person@example.com", provider: "cursor") == nil)
        var unavailable = cursor
        unavailable.authSource = "private"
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
        let eligible = snapshot.providers.filter { !$0.models(for: "researcher").isEmpty }
        #expect(eligible.map(\.id) == ["claude"])
        #expect(cursor.models(for: "researcher").isEmpty)
        #expect(claude.models(for: "researcher") == ["sonnet"])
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
        try await waitForSettings { connections.setup(for: .claude).offers(.connect) }
        let setup = connections.setup(for: .claude)
        #expect(setup.detail.contains("official CLI") && setup.detail.contains("organization"))
        #expect(await peer.changes == ["adopt_provider"])
        connections.select(.connect, from: setup)
        try await waitForSettings { connections.active == nil }
        #expect(connections.setup(for: .claude).phase == .ready)
        #expect(await peer.sources == ["cli"])
        let review = try #require(connections.reviewSignOut(.claude))
        #expect(review.source == .cli && connections.canRefreshUsage(.claude))
        await connections.signOut(review)
        #expect(await peer.changes == ["adopt_provider", "connect", "disconnect"])
        #expect(await peer.selections == ["claude", "claude", "claude"])
        #expect(connections.setup(for: .claude).phase == .account)
        #expect(connections.notice(.claude)?.contains("CLI sign-in") == true)
    }

    @Test func multiProviderClaudeFailurePreservesDiagnosticsAndRequiresAnotherCheck() async throws {
        let peer = MultiPeer([NativeProviderInfo(id: "claude", state: "installed", version: "2.1.332",
                                                 supportsCLILogin: true)])
        let host = await start(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        try await waitForSettings { connections.setup(for: .claude).offers(.connect) }
        await peer.refuseNextCLI("Certificate unavailable")
        let original = connections.setup(for: .claude)
        connections.select(.connect, from: original)
        try await waitForSettings { connections.active == nil }
        let failed = connections.setup(for: .claude)
        #expect(failed.primary?.action == .check && failed.diagnostics.contains("Certificate unavailable"))
        #expect(!failed.offers(.connect))
        connections.select(.connect, from: original)
        #expect(await peer.sources == ["cli"])
        #expect(connections.models(.claude).isEmpty)
    }

    @Test func multiProviderClaudeVerificationAcceptsOnlyHostProvenPriorBinding() async throws {
        for alias in ["prior", "other"] {
            let held = NativeProviderInfo(id: "claude", state: "verification_required", account: "prior",
                                          version: "2.1.353", authSource: "cli", supportsCLILogin: true, verifiedFrom: alias)
            let peer = MultiPeer([held], main: "claude")
            let host = await start(peer)
            let connections = ProviderConnections()
            connections.bind(host: host)
            let account = try #require(connections.reviewAccount(.claude))
            await connections.verify(account)
            #expect((connections.notice(.claude) == nil) == (alias == "prior"))
            #expect(await peer.changes == ["verify_account"])
            let cache = String(decoding: try JSONEncoder().encode(host.snapshot), as: UTF8.self)
            #expect(!cache.contains("verified_from"))
        }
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
        #expect(failed.offers(.verifyAccount) && !failed.offers(.connect))
        #expect(connections.models(.claude).isEmpty)
        connections.select(.connect, from: failed)
        let account = try #require(connections.reviewSignOut(.claude))
        #expect(account.source == .cli)
        await connections.signOut(account)
        #expect(connections.status(.claude) == .installed)
        #expect(await peer.changes == ["verify_account", "disconnect"])
        #expect(await peer.sources.isEmpty)
    }

    @Test func multiProviderClaudeUnownedLoginAndChangedPackageBlockStaleActions() async throws {
        let installed = NativeProviderInfo(id: "claude", state: "installed", version: "2.1.332",
                                           supportsCLILogin: true, supportsPrivateLogin: true)
        let peer = MultiPeer([installed])
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        try await waitForSettings { connections.setup(for: .claude).offers(.connect) }
        let original = connections.setup(for: .claude)
        await peer.revise([NativeProviderInfo(id: "claude", state: "connecting", version: installed.version,
                                             connectID: "another-request", authSource: "private",
                                             supportsCLILogin: true, supportsPrivateLogin: true)])
        await host.refresh()
        let ongoing = connections.setup(for: .claude)
        #expect(ongoing.phase == .checking && ongoing.primary == nil)
        #expect(!ongoing.offers(.cancel) && !ongoing.offers(.open))
        connections.select(.cancel, from: ongoing)
        connections.select(.connect, from: original)
        #expect(connections.active == nil)

        let reason = "The installed package changed."
        await peer.revise([NativeProviderInfo(id: "claude", state: "changed", reason: reason,
                                             version: installed.version, supportsCLILogin: true, supportsPrivateLogin: true)])
        await host.refresh()
        let changed = connections.setup(for: .claude)
        #expect(changed.phase == .package && changed.diagnostics.contains(reason))
        #expect(!changed.offers(.connect))
        connections.select(.connect, from: original)
        #expect(connections.active == nil)
        #expect(await peer.changes.isEmpty)
    }

    @Test func competingLoginDoesNotReportAnUnsentUsageCheckAsSuccessful() async throws {
        let peer = MultiPeer([
            NativeProviderInfo(id: "cursor", state: "installed", version: "2026.12.15-99da7c2", supportsCLILogin: true),
            NativeProviderInfo(id: "codex", state: "connected", models: ["base"], account: "bound", version: "1",
                               authSource: "cli", supportsCLILogin: true, executionBlocked: true, executionBlockReason: "usage_limit")
        ])
        await peer.holdConnection()
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        try await waitForSettings { connections.setup(for: .cursor).offers(.connect) }
        #expect(connections.canSelect(.refreshUsage, from: connections.setup))
        connections.select(.connect, from: connections.setup(for: .cursor))
        try await waitForSettings { host.snapshot?.providers.first?.state == "connecting" }
        let review = connections.setup
        #expect(review.offers(.refreshUsage))
        #expect(!connections.canSelect(.refreshUsage, from: review))
        connections.select(.refreshUsage, from: review)
        await Task.yield()
        #expect(connections.notice(.codex) == nil)
        #expect(await peer.changes == ["connect"])
        connections.cancel()
        try await waitForSettings { connections.active == nil }
    }

    @Test func multiProviderNativeCursorCancellationAndRetryCannotRetarget() async throws {
        let peer = MultiPeer([
            NativeProviderInfo(id: "cursor", state: "installed", version: "2026.12.15-99da7c2",
                               supportsCLILogin: true),
            NativeProviderInfo(id: "claude", state: "installed", version: "2.1.332",
                               supportsCLILogin: true)
        ])
        await peer.holdConnection()
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser launch"); return false })
        connections.bind(host: host)
        try await waitForSettings { connections.setup(for: .cursor).offers(.connect) && connections.setup(for: .claude).offers(.connect) }
        let cursor = connections.setup(for: .cursor)
        let claude = connections.setup(for: .claude)
        #expect(cursor.primary?.title == "Sign in to Cursor Agent")
        #expect(cursor.detail.contains("Review plan access"))
        connections.select(.connect, from: cursor)
        try await waitForSettings { host.snapshot?.providers.first?.state == "connecting" }
        connections.select(.connect, from: claude)
        #expect(!connections.setup(for: .claude).offers(.connect))
        #expect(await peer.sources == ["cli"])
        #expect(connections.browser == nil)
        connections.cancel()
        try await waitForSettings { connections.active == nil }
        #expect(connections.notice(.cursor)?.contains("separately") == true)
        connections.preview(.cursor)
        try await waitForSettings { connections.setup(for: .cursor).offers(.connect) }
        connections.select(.connect, from: connections.setup(for: .cursor))
        try await waitForSettings { connections.active == nil }
        #expect(connections.status(.cursor) == .planReview)
        #expect(connections.models(.cursor).isEmpty)
        let plan = connections.setup(for: .cursor)
        #expect(plan.detail.contains("charges") && plan.detail.contains("team"))
        #expect(plan.primary?.action == .approvePlan)
        #expect(await peer.changes == ["connect", "cancel_login", "connect"])
        connections.select(.approvePlan, from: plan)
        try await waitForSettings { !connections.changingPlan && connections.status(.cursor) == .connected }
        #expect(connections.models(.cursor) == ["test-model"])
        let returning = ProviderConnections()
        returning.bind(host: host)
        #expect(returning.setup(for: .cursor).phase == .ready)
        let review = try #require(returning.reviewSignOut(.cursor))
        #expect(review.source == .cli)
        await returning.changePlan(review, approved: false)
        #expect(returning.models(.cursor).isEmpty)
        #expect(returning.status(.cursor) == .planReview)
        let revocation = try #require(returning.reviewSignOut(.cursor))
        await returning.signOut(revocation)
        #expect(await peer.changes == ["connect", "cancel_login", "connect", "approve_plan", "approve_plan", "disconnect"])
        #expect(await peer.selections.allSatisfy { $0 == "cursor" })
        #expect(await peer.sources == ["cli", "cli"])
    }

    @Test func multiProviderCursorVerificationKeepsModelsOffUntilFreshPlanConsent() async throws {
        let reason = "Verify the original Cursor account and team."
        var held = NativeProviderInfo(id: "cursor", state: "verification_required", reason: reason,
                                      account: cursor.account, version: cursor.version, accountDisplay: cursor.accountDisplay,
                                      authSource: "cli", supportsCLILogin: true)
        let peer = MultiPeer([held], main: "cursor")
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        let verify = connections.setup(for: .cursor)
        #expect(verify.primary?.action == .verifyAccount && verify.detail == reason)
        #expect(!verify.offers(.approvePlan) && !verify.offers(.connect))
        #expect(connections.reviewSignOut(.cursor)?.source == .cli)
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
        held.authSource = nil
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
        #expect(initial.providers.first { $0.id == "cursor" }?.models(for: "researcher").contains(choice.model) == true)

        let account = try #require(connections.displayedAccount(.cursor))
        await connections.changePlan(account, approved: false)
        #expect(connections.status(.cursor) == .planReview)
        #expect(connections.setup(for: .cursor).offers(.approvePlan))
        #expect(connections.reviewSignOut(.cursor)?.source == .cli)
        #expect(current.providerOptions.allSatisfy { $0.firstChoice == nil })
        #expect(defaults.providerOptions.allSatisfy { $0.firstChoice == nil })
        let locked = try #require(host.snapshot)
        #expect(locked.providers.first { $0.id == "cursor" }?.models(for: "researcher").isEmpty == true)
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
        #expect(snapshot.providers.first { $0.id == "cursor" }?.models(for: "researcher").isEmpty == true)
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

    @Test(arguments: [ColorScheme.light, .dark])
    func multiProviderWelcomeSwitchesWithoutTransferringConsent(scheme: ColorScheme) async throws {
        let profiles = ChatHarness.allCases.map {
            NativeProviderInfo(id: $0.rawValue, state: "installed", version: $0.minimumRelease, supportsCLILogin: true)
        }
        let peer = MultiPeer(profiles, main: "claude", authenticated: true)
        let host = await start(peer)
        let connections = ProviderConnections(open: { _ in Issue.record("Unexpected browser"); return false })
        connections.bind(host: host)
        var skipped = 0
        let pane = ProviderWelcomePane(connections: connections, onSkip: { skipped += 1 },
                                       onReady: { Issue.record("Consent required") })
        let view = HostedView(pane.environment(\.accessibilityEnabled, true).environment(\.colorScheme, scheme),
                              width: scheme == .dark ? 360 : 680, height: 780)
        defer { view.close() }
        func button(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id && $0.isEnabled }
        }
        func checkProviderLabels(except primary: ChatHarness) throws {
            for extra in ChatHarness.allCases where extra != primary {
                let option = try #require(button("provider-add-" + extra.rawValue))
                #expect(option.label == extra.packageName)
                #expect(view.displayedText(connections.setup(for: extra).title) == nil)
            }
            let text = view.widgetElements().flatMap { [$0.label, $0.value] }
            for privateField in ["account-1", "…@e…", "Claude Team", "Plan Plus", "Workspace Personal", "Fixture Group"] {
                #expect(!text.contains { $0.contains(privateField) })
            }
        }
        try await view.wait(for: "three reviewed accounts") {
            ChatHarness.allCases.allSatisfy { connections.setup(for: $0).canConnectTogether } &&
                button("provider-add-cursor") != nil
        }
        try checkProviderLabels(except: .claude)
        try #require(button("provider-add-cursor")).press()
        try await view.wait(for: "explicit batch selection") { button("provider-connect-selected") != nil }
        try checkProviderLabels(except: .claude)
        for provider in [ChatHarness.cursor, .codex, .claude] {
            let selector = try #require(button("provider-select-" + provider.rawValue))
            let frame = view.host.convert(view.window.convertFromScreen(try #require(selector.frame)), from: nil)
            #expect(view.host.bounds.contains(frame))
            try selector.press()
            try await view.wait(for: "individual action for " + provider.packageName) {
                button("chat-connect")?.label == "Connect " + provider.packageName
            }
            #expect(button("provider-connect-selected") == nil)
            try checkProviderLabels(except: provider)
        }
        try #require(button("provider-setup-later")).press()
        try await view.wait(for: "skip setup") { skipped == 1 }
        #expect(await peer.changes.isEmpty)
    }

    @Test func multiProviderWelcomeReviewsFailedAccountWithoutReplayingSuccessfulConnection() async throws {
        let profiles = [ChatHarness.claude, .cursor].map {
            NativeProviderInfo(id: $0.rawValue, state: "installed", version: $0.minimumRelease, supportsCLILogin: true)
        }
        let peer = MultiPeer(profiles, main: "claude", authenticated: true)
        let host = await start(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        let view = HostedView(ProviderWelcomePane(connections: connections, onSkip: { Issue.record("Unexpected skip") },
                                                  onReady: { Issue.record("Cursor plan is still pending") })
            .environment(\.accessibilityEnabled, true), width: 540, height: 780)
        defer { view.close() }
        try await view.wait(for: "two verified accounts") {
            connections.setup(for: .claude).canConnectTogether && connections.setup(for: .cursor).canConnectTogether
        }
        await peer.refuseNextCLI("Certificate unavailable")
        connections.connectSelected([connections.setup(for: .claude), connections.setup(for: .cursor)])
        try await view.wait(for: "failure review and separate plan decision") {
            let ids = Set(view.widgetElements().filter(\.isEnabled).map(\.id))
            return ids.contains("provider-review-claude") && ids.contains("provider-cursor-plan-on")
        }
        try #require(view.widgetElements().first { $0.id == "provider-review-claude" }).press()
        try await view.wait(for: "back to the unconnected account") {
            connections.reviewedProviders.isEmpty && view.widgetElements().contains { $0.id == "provider-select-claude" }
        }
        #expect(connections.status(.cursor) == .planReview)
        #expect(await peer.changes == ["connect", "connect"])
        #expect(await peer.selections == ["claude", "cursor"])
    }

    @Test func multiProviderWelcomeRequiresExplicitOptInAndSeparatePlanApproval() async throws {
        let profiles = [
            NativeProviderInfo(id: "claude", state: "installed", version: "2.1.332", supportsCLILogin: true),
            NativeProviderInfo(id: "cursor", state: "installed", version: "2026.12.15-99da7c2", supportsCLILogin: true)
        ]
        let peer = MultiPeer(profiles, main: "claude", authenticated: true)
        let host = await start(peer)
        let connections = ProviderConnections()
        connections.bind(host: host)
        var ready = false
        let view = HostedView(ProviderSetupView(connections: connections, onSkip: { Issue.record("Unexpected skip") },
                                                onReady: { ready = true }).environment(\.accessibilityEnabled, true),
                              width: 498, height: 820)
        defer { view.close() }
        try await view.wait(for: "optional native account") {
            view.widgetElements().contains { $0.id == "provider-add-cursor" && $0.isEnabled }
        }
        #expect(view.widgetElements().contains { $0.id == "chat-connect" })
        #expect(!view.widgetElements().contains { $0.id == "provider-connect-selected" })
        let checkbox = try #require(view.widgetElements().first { $0.id == "provider-add-cursor" && $0.isEnabled })
        try checkbox.press()
        #expect(await peer.changes.isEmpty)
        try await view.pressWidget("Connect 2 accounts")
        try await view.wait(for: "Cursor plan consent") {
            view.widgetElements().contains { $0.id == "provider-cursor-plan-on" && $0.isEnabled }
        }
        #expect(!ready)
        #expect(await peer.changes == ["connect", "connect"])
        try await view.pressWidget("Use my Cursor plan")
        try await view.wait(for: "welcome complete") { ready }
        #expect(await peer.changes == ["connect", "connect", "approve_plan"])
    }

    @Test func multiProviderFirstRunBindsExplicitSelectionsAndIsolatesFailures() async throws {
        let profiles = [
            NativeProviderInfo(id: "claude", state: "installed", version: "2.1.332", supportsCLILogin: true),
            NativeProviderInfo(id: "cursor", state: "installed", version: "2026.12.15-99da7c2", supportsCLILogin: true)
        ]
        for fails in [true, false] {
            let peer = MultiPeer(profiles, main: "claude", authenticated: true)
            let host = await start(peer)
            let connections = ProviderConnections()
            connections.bind(host: host)
            try await waitForSettings {
                connections.setup(for: .claude).canConnectTogether && connections.setup(for: .cursor).canConnectTogether
            }
            let first = connections.setup(for: .claude)
            let second = connections.setup(for: .cursor)
            connections.connectSelected([first, first])
            #expect(await peer.changes.isEmpty)
            if fails { await peer.refuseNextCLI("Certificate unavailable") }
            connections.connectSelected([first, second])
            connections.connectSelected([first, second])
            try await waitForSettings { connections.active == nil }
            #expect(connections.reviewedProviders == [.claude, .cursor])
            #expect(await peer.changes == ["connect", "connect"])
            #expect(await peer.selections == ["claude", "cursor"])
            #expect(connections.status(.cursor) == .planReview)
            #expect(connections.models(.cursor).isEmpty)
            #expect((connections.setup(for: .claude).phase == .ready) != fails)
            if fails { #expect(connections.message(.claude) == "Certificate unavailable") }
            connections.endReview()
            #expect(connections.reviewedProviders.isEmpty)
            connections.connectSelected([first, second])
            #expect(await peer.changes == ["connect", "connect"])
        }
    }

    @Test func multiProviderMountedTrustDiscardsCancelledAndStaleReviews() async throws {
        let peer = MultiPeer([cursor], main: "cursor")
        let host = await start(peer)
        let chat = try #require(host.snapshot?.main?.target)
        let view = HostedView(CursorTrustView(host: host, selected: chat)
            .environment(\.accessibilityEnabled, true), width: 480, height: 720)
        defer { view.close() }
        func shows(_ text: String) -> Bool {
            view.widgetElements().contains { $0.label == text || $0.value == text }
                || view.displayedText(text) != nil
        }
        func review() async throws {
            try await view.pressWidget("Review folder…")
            try await view.wait(for: "exact folder and choice") {
                shows("/fixture/scratch") && shows("Trust this folder")
            }
        }
        func waitForReset() async throws {
            try await view.wait(for: "fresh review required") {
                shows("Review folder…") && !shows("Trust this folder") && !shows("/fixture/scratch")
            }
            #expect(await peer.changes.isEmpty)
        }

        try await view.pressWidget("Workspace trust")
        try await review()
        try await view.pressWidget("Cancel")
        try await waitForReset()

        try await review()
        await peer.revise([cursor], pinned: true)
        await host.refresh()
        try await waitForReset()

        try await review()
        await peer.replaceWorkspace()
        try await view.pressWidget("Trust this folder")
        try await view.wait(for: "rejected stale directory") { shows("The reviewed folder changed.") }
        try await waitForReset()
    }

    @Test func multiProviderWorkspaceTrustRequiresExactReviewedAccountAndConversation() async throws {
        for change in ["account", "target", "none"] {
            let peer = MultiPeer([cursor], main: "cursor")
            let host = await start(peer)
            let chat = try #require(host.snapshot?.main?.target)
            let review = try await CursorWorkspaceReview.inspect(host: host, chat: chat)
            #expect(review.path == "/fixture/scratch" && review.scratch)
            #expect(await peer.changes.isEmpty)
            var account = cursor
            if change == "account" { account.account = "other" }
            await peer.revise([account], pinned: change == "target")
            await host.refresh()
            if change == "none" {
                try await review.approve(host: host)
                #expect(await peer.changes == ["trust_workspace"])
            } else {
                await #expect(throws: NativeHostError.self) { try await review.approve(host: host) }
                #expect(await peer.changes.isEmpty)
            }
        }
    }

    @Test func multiProviderRejectsUnrecognizedOrMalformedHints() {
        let path = "/fixture/.local/bin/cursor-agent"
        let build = "2026.12.15-99da7c2"
        #expect(ProviderCandidate(origin: "vendor", path: path, version: build).matches(.cursor))
        #expect(!ProviderCandidate(origin: "vendor", path: "/tmp/.." + path, version: build).matches(.cursor))
        #expect(!ProviderCandidate(origin: "unknown", path: path, version: build).matches(.cursor))
    }
}
