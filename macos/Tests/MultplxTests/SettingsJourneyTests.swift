import Foundation
import Testing
@testable import Multplx

/// Controlled peer on the same typed wire as the workspace. No provider,
/// browser, real home or download participates.
actor SettingsPeer: NativeHostTransport {
    struct Instructions: Sendable {
        var text: String?
        var approved = false
        var editable = true
        var fault: String?
        var discardSave = false
        var revision = "original"
        var reads = 0
        var writes = 0
    }
    private(set) var instructions = Instructions()
    func setInstructions(_ value: Instructions) {
        instructions = value
        cursor += 1
    }

    private var cursor = 1
    private var state: String
    private var loginURL: String?
    private var notify: (@Sendable (NativeHostChange) -> Void)?
    private var binding = "private-account"
    private var connectID: String?
    private var requested = "base"
    private var defaults: [String: Any] = [:]
    private var limit: UInt = 8
    private(set) var changes: [String] = []
    private var revision = 1
    private var cliSupport = false
    private(set) var previews = 0
    private var preview: [String: Any]?
    private(set) var migration: String?
    private var homebrew = false
    func enableInstallation() { homebrew = true }

    private var authSource: String?
    private var cliMode = "ready"
    private(set) var connectSources = [String]()
    func supportsCLI(_ enabled: Bool, source: String? = nil, mode: String = "ready") {
        cliSupport = enabled
        authSource = source
        cliMode = mode
        cursor += 1
    }
    private var usageMode = "allowed"
    private var usage: [String: Any]?
    private(set) var usageIDs: [String] = []
    func setUsageMode(_ mode: String) { usageMode = mode }
    private var signOutMode = "saved"
    private(set) var signOutIDs: [String] = []

    func setSignOutMode(_ mode: String) { signOutMode = mode }
    private var version: String
    private var onDetect: (@MainActor @Sendable () -> Void)?
    func onDetection(_ action: @escaping @MainActor @Sendable () -> Void) { onDetect = action }

    private var candidate: [String: String]?
    private var alternatives: [[String: String]] = []
    private var rejected: [[String: String]] = []
    private var profileHint: Bool?
    func setScan(alternatives: [[String: String]], rejected: [[String: String]], profile: Bool) {
        self.alternatives = alternatives
        self.rejected = rejected
        profileHint = profile
    }
    private var adoption = "saved"
    private(set) var detections = 0
    private(set) var adoptions: [(path: String, expected: String?)] = []

    func setCandidate(_ value: [String: String]?, adoption: String = "saved") {
        candidate = value
        self.adoption = adoption
    }

    init(_ state: String = "installed", loginURL: String? = nil, version: String = "1.2.3") {
        self.version = version
        self.state = state
        self.loginURL = loginURL
    }

    func changeAccount() { binding = "new-account"; cursor += 1 }
    func revise() { revision += 1; cursor += 1 }
    func finish() { state = "connected"; cursor += 1 }

    /// Only the host event can prompt the app to read this result. No test
    /// refresh or foreground action should be needed after browser login.
    func publishLogin(_ outcome: String, version: String? = nil) {
        #expect(state == "connecting")
        state = outcome
        if let version { self.version = version }
        cursor += 1
        notify?(.changed(owner: "owner", cursor: UInt64(cursor)))
    }

    func signedInExternally() { loginURL = nil }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        notify = observe
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let operation = try #require(body["op"] as? String)
        let target: [String: Any] = [
            "home_id": "home", "owner_id": "owner", "epoch": 1, "conversation_id": "main",
            "task_id": "main", "attempt_id": "a", "generation": 1, "revision": revision, "execution_id": "e"
        ]
        func reply(_ type: String, _ content: [String: Any]) throws -> Data {
            var frame = content
            frame["id"] = id
            frame["v"] = 1
            frame["type"] = type
            return try JSONSerialization.data(withJSONObject: frame)
        }
        if ["hello", "snapshot"].contains(operation) {
            var provider: [String: Any] = ["id": "codex", "state": state]
            provider["preview"] = preview
            if state != "missing" { provider["version"] = version }
            if cliSupport { provider["supports_cli_login"] = true }
            if state == "connected" || state == "connecting" { provider["auth_source"] = authSource }
            if state == "verification_required" {
                provider["account"] = binding
                provider["auth_source"] = authSource
                provider["account_display"] = "te…@ex… · Acme… · plus"
            }
            if state == "failed" { provider["reason"] = "No compatible sign-in was confirmed." }
            if instructions.approved { provider["personal_instructions_approved"] = true }
            if state == "connected" {
                provider["models"] = usageMode == "no-models" ? [] : ["base", "base", "custom/v2", "--invalid"]
                provider["efforts"] = ["base": ["low", "high"]]
                provider["usage"] = usage
                provider["account"] = binding
                provider["account_display"] = "te…@ex… · Acme… · plus"
            } else if state == "connecting" {
                provider["login_url"] = loginURL
                provider["connect_id"] = connectID
            }
            let main: [String: Any] = [
                "name": "Sensitive task", "target": target, "state": "idle", "provider": "codex",
                "role": "orchestrator", "requested_model": requested
            ]
            let snapshot: [String: Any] = [
                "owner_id": "owner", "home_id": "home", "cursor": cursor, "observed_at_ms": 1,
                "read_only": false, "service": "foreground", "agents": [main], "providers": [provider]
            ]
            return try reply("snapshot", ["snapshot": snapshot])
        }
        guard let supplied = body["target"] as? NSDictionary, supplied.isEqual(to: target) else {
            throw NativeHostError.stale
        }
        switch operation {
        case "connect":
            #expect(body["auth_source"] as? String == "cli" && cliSupport)
            if body["preview"] as? Bool == true {
                #expect(body["approve_codex_workspace"] == nil && body["approve_codex_hooks"] == nil)
                #expect(body["inherit_personal_instructions"] == nil && body["expected_account"] == nil)
                previews += 1
                if loginURL != nil {
                    state = "signed_out"
                } else if cliMode == "failed" {
                    state = "failed"
                } else {
                    if state == "failed" { state = "installed" }
                    preview = ["account": binding, "account_display": "te…@ex… · Acme… · enterprise",
                               "organization": "Ac…", "verified_at_ms": previews]
                    if authSource == "private" { preview?["matches_legacy"] = cliMode != "mismatch" }
                }
                cursor += 1
                return try reply("receipt", ["cursor": cursor, "status": "saved", "message": "Checking"])
            }
            #expect(body["expected_account"] as? String == preview?["account"] as? String)
            #expect(body["inherit_personal_instructions"] as? Bool == true)
            #expect(body["approve_codex_hooks"] as? Bool == true)
            #expect(body["approve_codex_workspace"] as? Bool == true)
            migration = body["migrate_from"] as? String
            connectID = id
            authSource = body["auth_source"] as? String
            connectSources.append(authSource ?? "legacy")
            preview = nil
            if authSource == "cli", cliMode == "rejected" {
                return try reply("error", ["code": "invalid_state", "message": "A personal ChatGPT workspace is required."])
            }
            state = loginURL == nil ? "connected" : "connecting"
            if cliMode == "wrong-account" { binding = "replacement" }
            if authSource == "cli" {
                switch cliMode {
                case "failed": state = "failed"
                case "wrong-source": authSource = "private"
                case "unexpected-browser": break
                default: break
                }
            }
        case "verify_account":
            #expect(state == "verification_required")
            #expect(body["account"] as? String == binding)
            #expect(body["provider"] as? String == "codex")
            state = "connected"
        case "refresh_usage":
            #expect(body["provider"] as? String == "codex")
            #expect(body["account"] as? String == binding)
            usageIDs.append(id)
            switch usageMode {
            case "changed":
                state = "verification_required"
                cursor += 1
                return try reply("error", ["code": "invalid_state", "message": "The account changed."])
            case "pending":
                usageMode = "allowed"
                return try reply("receipt", ["cursor": cursor, "status": "pending", "message": "Pending"])
            case "denied":
                return try reply("error", ["code": "invalid_state", "message": "private-account"])
            default:
                usage = ["observed_at_ms": 1_800_000_000_000 + cursor, "primary": 40, "primary_minutes": 300,
                         "primary_reset_at": 1_800_010_000, "secondary": 20, "secondary_minutes": 10_080]
                if usageMode != "unknown" { usage?["allowed"] = usageMode == "allowed" }
            }
        case "sign_out", "disconnect":
            #expect(operation == "disconnect")
            #expect(body["provider"] as? String == "codex")
            #expect(body["account"] as? String == binding)
            signOutIDs.append(id)
            switch signOutMode {
            case "pending":
                signOutMode = "saved"
                return try reply("receipt", ["cursor": cursor, "status": "pending", "message": "Pending"])
            case "denied":
                return try reply("error", ["code": "invalid_state", "message": "private-account"])
            case "contradictory": break
            default: state = "installed"; authSource = nil; preview = nil
            }
        case "adopt_provider":
            let path = try #require(body["path"] as? String)
            let expected = body["expected_version"] as? String
            adoptions.append((path, expected))
            if let expected {
                let eligible = [candidate].compactMap { $0 } + alternatives
                #expect(eligible.contains { path == $0["path"] && expected == $0["version"] })
                if adoption == "changed" {
                    return try reply("error", ["code": "invalid_state", "message": "The detected installation changed."])
                }
            } else {
                if body["install_with_homebrew"] as? Bool == true {
                    #expect(homebrew && path.isEmpty)
                } else { #expect(path == "/fixture/codex") }
            }
            state = "installed"
            if cliMode == "revoked" { cliSupport = false }
            version = adoption == "wrong" ? "1.2.3" : expected ?? "0.179.0"
        case "cancel_login":
            #expect(body["connect_id"] as? String == connectID)
            state = "signed_out"
        case "settings":
            let action = try #require(body["action"] as? [String: Any])
            if let kind = action["kind"] as? String, ["personal_instructions", "save_personal_instructions"].contains(kind) {
                let source = authSource ?? "private"
                #expect(action["auth_source"] as? String == source)
                if kind == "personal_instructions" { instructions.reads += 1 } else { instructions.writes += 1 }
                if let fault = instructions.fault {
                    return try reply("error", ["code": fault, "message": "sensitive detail"])
                }
                if kind == "personal_instructions" {
                    #expect(action.keys.sorted() == ["auth_source", "kind"])
                    let file: [String: Any] = [
                        "auth_source": source, "text": instructions.text ?? "", "exists": instructions.text != nil,
                        "editable": instructions.editable, "revision": instructions.revision, "limit_bytes": 65_536
                    ]
                    return try reply("settings", ["value": file])
                }
                #expect(action.keys.sorted() == ["auth_source", "expected", "kind", "text"])
                guard action["expected"] as? String == instructions.revision else {
                    return try reply("error", ["code": "conflict", "message": "sensitive detail"])
                }
                if instructions.discardSave { break }
                instructions.text = try #require(action["text"] as? String)
                instructions.approved = true
                instructions.revision = "changed"
                break
            }
            if action["kind"] as? String == "detect_provider" {
                #expect(action["provider"] as? String == "codex")
                detections += 1
                if detections == 1 && adoption == "busy" {
                    return try reply("error", ["code": "busy", "message": "Other reads pending."])
                }
                await onDetect?()
                #expect(!Task.isCancelled)
                var value: [String: Any] = ["candidate": candidate as Any? ?? NSNull()]
                value["homebrew"] = homebrew
                if let profileHint {
                    value["cli_profile"] = profileHint
                    value["alternatives"] = alternatives
                    value["rejected"] = rejected
                }
                return try reply("settings", ["value": value])
            }
            if action["kind"] as? String == "models" { return try reply("settings", ["value": defaults]) }
            if action["kind"] as? String == "concurrency" {
                return try reply("settings", ["value": ["limit": limit, "active": 4, "min": 1]])
            }
            if action["kind"] as? String == "save_concurrency" {
                guard action["expected"] as? UInt == limit,
                      let value = action["limit"] as? UInt, value > 0 else {
                    return try reply("error", ["code": "conflict", "message": "Limit changed."])
                }
                limit = value
                break
            }
            guard let expected = action["expected"] as? NSDictionary, expected.isEqual(to: defaults) else {
                return try reply("error", ["code": "conflict", "message": "Settings changed."])
            }
            defaults = try #require(action["defaults"] as? [String: Any])
        case "set_model": requested = try #require(body["model"] as? String)
        default: throw NativeHostError.invalidFrame
        }
        changes.append(operation)
        cursor += 1
        return try reply("receipt", ["cursor": cursor, "status": "saved", "message": "Saved"])
    }
}

@MainActor func settingsHost(_ peer: SettingsPeer) async -> NativeHostStore {
    let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                               transport: peer)
    await host.refresh()
    return host
}

@MainActor func waitForSettings(_ condition: () -> Bool) async throws {
    for _ in 0..<100 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
}

@MainActor @Test func settingsJourneyBindsConsentToAccountAndBuild() async throws {
    let peer = SettingsPeer("missing", loginURL: "https://auth.openai.com/authorize?private=secret")
    let host = await settingsHost(peer)
    var opened = 0
    await peer.supportsCLI(true)
    await host.refresh()
    let connections = ProviderConnections(choose: { _ in URL(fileURLWithPath: "/fixture/codex") },
                                           open: { _ in opened += 1; return true })
    connections.bind(host: host)
    try await waitForSettings { connections.setup.phase == .package }
    #expect(await peer.changes.isEmpty)
    connections.select(.choose, from: connections.setup)
    try await waitForSettings { connections.setup.offers(.connect) }
    let review = connections.setup
    connections.select(.connect, from: review)
    connections.select(.connect, from: review)
    try await waitForSettings { connections.browser == .ready }
    #expect(opened == 0)
    connections.select(.open, from: connections.setup)
    await connections.refresh()
    #expect(opened == 1)
    #expect(connections.status(.codex) == .connecting)
    #expect(connections.models(.codex).isEmpty)
    let exported = try RuntimeSetup.diagnostics(snapshot: host.snapshot, ready: true)
    let diagnostic = String(decoding: exported, as: UTF8.self)
    #expect(!diagnostic.contains("secret"))
    #expect(!diagnostic.contains("Sensitive task"))
    await peer.publishLogin("connected")
    try await waitForSettings { connections.active == nil }
    #expect(connections.status(.codex) == .connected)
    #expect(connections.models(.codex) == ["base", "custom/v2"])
    #expect(connections.active == nil)
    #expect(await peer.changes == ["adopt_provider", "connect"])
    let connected = try RuntimeSetup.diagnostics(snapshot: host.snapshot, ready: true)
    #expect(!String(decoding: connected, as: UTF8.self).contains("private-account"))
}

@Test func updatesBindOnlyEligibleControlsToTheObservedVersion() throws {
    let component = try JSONDecoder().decode(UpdateComponent.self, from: Data("""
    {"component":"codex","expected":"observed","version":"1","candidate":"2","state":"blocked",
     "can_defer":true,"can_recover":false,"can_rollback":true}
    """.utf8))
    #expect(component.actions.map(\.kind) == ["defer", "rollback"])
    #expect(component.actions.allSatisfy { $0.expected == "observed" && $0.component == "codex" })
}

@MainActor @Test func providerUpgradePreservesAccountAndInvalidatesOldReview() async throws {
    let peer = SettingsPeer("connected", version: "0.174.0")
    await peer.supportsCLI(true, source: "cli")
    let host = await settingsHost(peer)
    let connections = ProviderConnections()
    connections.bind(host: host)
    let review = try #require(connections.reviewSignOut())
    await peer.revise()
    await host.refresh()
    await connections.signOut(review)
    #expect(connections.status(.codex) == .connected)
    #expect(await peer.changes.isEmpty)
}

@MainActor @Test func concurrencyLimitUsesReviewedValueAndTarget() async throws {
    let peer = SettingsPeer()
    let host = await settingsHost(peer)
    let target = try #require(host.snapshot?.main?.target)
    let initial = try await ConcurrencyLimit.load(host, target: target)
    #expect(initial.limit == 8)
    #expect(initial.active == 4)
    for value: UInt in [0, 8] {
        do {
            _ = try await initial.save(value, host: host, target: target)
            Issue.record("Invalid or unchanged value accepted")
        } catch {}
    }
    #expect(await peer.changes.isEmpty)
    let lowered = try await initial.save(2, host: host, target: target)
    #expect(lowered.limit == 2 && lowered.active == 4)
    do {
        _ = try await initial.save(12, host: host, target: target)
        Issue.record("Stale review accepted")
    } catch {}
    let raised = try await lowered.save(100_000, host: host, target: target)
    #expect(raised.limit == 100_000)
    await peer.revise()
    await host.refresh()
    do {
        _ = try await raised.save(8, host: host, target: target)
        Issue.record("Stale target accepted")
    } catch {}
    #expect(await peer.changes == ["settings", "settings"])
    #expect(!ConcurrencyLimit(limit: 0, active: 4).valid)
    #expect(!ConcurrencyLimit(limit: 8, active: -1).valid)
}

@Test func concurrencyAcceptsPastedWholeNumbersAndRejectsOverflow() throws {
    typealias Input = ConcurrencyLimit.Input
    for value: UInt in [1, 20, 100, 101, 500, 100_000, UInt.max] {
        #expect(Input(" \(value)\n") == .value(value))
    }
    for invalid in ["", "   ", "0", "000", "-1", "+1", "1.5", "1.0", "1e3", "1 0", "1,200"] {
        #expect(Input(invalid) == .invalid)
    }
    #expect(Input("\(UInt.max)0") == .overflow)
    for data in [#"{"limit":8,"min":1,"max":20,"active":4}"#, #"{"limit":8,"active":4}"#] {
        let result = try JSONDecoder().decode(ConcurrencyLimit.self, from: Data(data.utf8))
        #expect(result.valid && result.limit == 8 && result.active == 4)
    }
}

@Test func settingsDisclosureKeepsRecoveryAndChangesVisible() {
    func component(_ state: String, id: String = "codex", rollback: Bool = false) -> UpdateComponent {
        UpdateComponent(component: id, expected: "seen", state: state, version: nil,
                        candidate: nil, reason: nil, canRecover: false, canRollback: rollback, canDefer: false)
    }
    #expect(!component("current").needsAttention)
    #expect(!component("missing").needsAttention)
    #expect(component("current", rollback: true).needsAttention)
    #expect(component("missing", id: "runtime").needsAttention)
    for state in ["blocked", "changed", "deferred", "unrecognized"] {
        #expect(component(state).needsAttention)
    }
}
