import Foundation
import Testing
@testable import HostBridge
@testable import Multplx

/// No Keychain, real host, WebKit, files, or network. Check credentials only
/// inside the peer. Diagnostics receive booleans and counts, never frames.
private actor PrivateWidgetPeer: NativeHostTransport {
    typealias Object = [String: Any]
    enum Response { case pending, immediate, failure, invalid, stale, hold, swapReceipt, latePoll }
    static let synthetic = UUID().uuidString
    static let digest = String(repeating: "d", count: 64)
    static let destination = "https://api.example.org/counts"
    static let name = "private.metrics"
    static let fields = ["count", "ready"]
    static let result = #"{"version":7,"asOf":42,"data":{"count":3,"ready":true},"stale":false,"retry_after_ms":60000}"#
    private let token = String(repeating: "a", count: 32)
    private let receipt = String(repeating: "b", count: 32)
    private let viewer = WidgetViewerScope()
    private var credential: String?
    private var next: Response = .pending
    private var owner = "fixture"
    private var account = "test"
    private var blocked = false
    private var staging = false
    private var digest = PrivateWidgetPeer.digest
    private let generation = 1
    private var cursor = 1
    private var onChange: (@Sendable (NativeHostChange) -> Void)?
    private var previousCatalog: Int?
    private var projection: CheckedContinuation<Void, Never>?
    var syncing: Bool { projection != nil }
    func advanceWithoutEditingWidgets() {
        previousCatalog = cursor
        cursor += 1
        onChange?(.changed(owner: owner, cursor: UInt64(cursor)))
    }

    func publishProjection(replace: Bool = false) {
        if replace { account = "replacement" }
        projection?.resume()
        projection = nil
    }
    private var wrongDigest = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var stalling = false
    private var blockedFrames: [CheckedContinuation<Void, Never>] = []
    private(set) var starts = 0
    private(set) var polls = 0
    private(set) var ordinary = 0
    private(set) var releases = 0

    func respond(_ value: Response) { next = value }
    func mismatchMount() { wrongDigest = true }
    func replaceOwner() { owner = "replacement"; cursor += 1 }
    func replaceAccount() { account = "different"; cursor += 1 }
    func blockProvider() { blocked = true; cursor += 1 }
    func stage() { staging = true; cursor += 1 }
    func replaceCode() { digest = String(repeating: "b", count: 64); cursor += 1 }
    var holding: Bool { waiting != nil }
    func complete() { waiting?.resume(); waiting = nil }
    func stallOrdinary() { stalling = true }
    var stalled: Int { blockedFrames.count }
    func drainOrdinary() {
        stalling = false
        for frame in blockedFrames { frame.resume() }
        blockedFrames.removeAll()
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? Object,
              let operation = object["op"] as? String else { throw NativeHostError.invalidFrame }
        let action = object["action"] as? Object
        let input = action?["request"] as? Object
        let kind = input?["action"] as? String
        let containsCredential = request.range(of: Data(Self.synthetic.utf8)) != nil
        guard containsCredential == (kind == "private_read") else { throw NativeHostError.invalidFrame }
        let target: Object = [
            "home_id": "lab", "owner_id": owner, "epoch": 1, "conversation_id": "main", "task_id": "main",
            "attempt_id": "a", "generation": 1, "revision": 1, "execution_id": "e"
        ]
        if operation == "hello" || operation == "snapshot" {
            onChange = observe
            let catalog = previousCatalog ?? cursor
            if previousCatalog != nil {
                previousCatalog = nil
                await withCheckedContinuation { projection = $0 }
            }
            let snapshot: Object = [
                "owner_id": owner, "home_id": "lab", "cursor": cursor, "service": "foreground",
                "read_only": false, "observed_at_ms": 2, "widget_revision": catalog, "workspace_session_id": "main",
                "workspace_sessions": [["id": "main", "title": "Test", "updated_at_ms": 1,
                                        "active_count": 0, "pending_count": 0]],
                "providers": [["id": "codex", "state": "connected", "account": account, "execution_blocked": blocked]],
                "agents": [["target": target, "name": "Main", "role": "orchestrator", "provider": "codex", "state": "idle"]]
            ]
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "id": id, "snapshot": snapshot])
        }
        if operation == "release_widget_mount" {
            releases += 1
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id, "value": NSNull()])
        }
        guard operation == "settings", let input, let kind, action?["kind"] as? String == "widgets",
              (object["target"] as? NSDictionary) == target as NSDictionary else { throw NativeHostError.invalidFrame }
        if kind == "private_read" || kind == "private_poll" {
            guard let bytes = try viewer.bind(request, operation: operation),
                  let scoped = try JSONSerialization.jsonObject(with: bytes) as? Object,
                  let bound = scoped["action"] as? Object, bound["viewer"] as? String == viewer.id.uuidString,
                  (bound["request"] as? NSDictionary) == input as NSDictionary,
                  (try? viewer.bind(bytes, operation: operation)) == nil else { throw NativeHostError.invalidFrame }
        }
        let declaration: Object = ["name": Self.name, "fields": Self.fields]
        let manifest: Object = [
            "id": "metrics", "name": "Metrics", "sdkVersion": 1, "surfaces": ["widget"],
            "permissions": [Self.name, "workspace.summary"], "privateSources": [declaration]
        ]
        let release: Object = ["version": generation, "manifest": manifest, "release_digest": digest]
        let grants = ["workspace.summary"]
        let value: Any
        switch kind {
        case "catalog":
            var item: Object = [
                "id": "metrics", "revision": cursor, "generation": generation, "enabled": true, "state": "active",
                "active": release, "grants": grants, "placements": ["widget"], "shared": false
            ]
            if staging { item["state"] = "staging"; item["candidate"] = release }
            value = ["revision": cursor, "items": [item]] as Object
        case "mount":
            value = [
                "token": token, "id": "metrics", "version": generation, "revision": cursor, "generation": generation,
                "manifest": manifest, "html": "<p>Test</p>", "preview": input["preview"] as? Bool ?? false,
                "grants": grants,
                "release_digest": wrongDigest ? String(repeating: "0", count: 64) : digest
            ] as Object
        case "live_ready": value = NSNull()
        case "call":
            guard input["method"] as? String == "data.read",
                  input["args_json"] as? String == #"{"name":"workspace.summary"}"# else {
                throw NativeHostError.invalidFrame
            }
            ordinary += 1
            if stalling { await withCheckedContinuation { blockedFrames.append($0) } }
            value = ["result_json": "{}"]
        case "private_read":
            starts += 1
            let policy = HostOperation(nil, ordinary: 15, request: request)
            guard policy.readOnly, policy.name == "settings.widgets", policy.provider == nil,
                  Set(input.keys) == ["action", "id", "version", "generation", "name", "fields", "release_digest",
                                      "url", "token", "credential_revision", "bearer"],
                  input["id"] as? String == "metrics", input["version"] as? Int == generation,
                  input["generation"] as? Int == generation, input["token"] as? String == token,
                  input["name"] as? String == Self.name, input["fields"] as? [String] == Self.fields,
                  input["release_digest"] as? String == digest, input["url"] as? String == Self.destination,
                  input["bearer"] as? String == Self.synthetic,
                  let revision = input["credential_revision"] as? String, UUID(uuidString: revision) != nil
            else { throw NativeHostError.invalidFrame }
            credential = revision
            switch next {
            case .immediate: value = ["result_json": Self.result]
            case .pending, .swapReceipt, .latePoll: value = ["receipt": receipt, "retry_after_ms": 500] as Object
            case .hold:
                await withCheckedContinuation { waiting = $0 }
                value = ["result_json": Self.result]
            case .failure:
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                    "value": ["ok": false, "error": Self.synthetic]])
            case .invalid:
                value = ["result_json": Self.result.replacingOccurrences(of: "true", with: "\"" + Self.synthetic + "\"")]
            case .stale:
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "error", "id": id,
                    "code": "stale_target", "message": "Stale target"])
            }
        case "private_poll":
            polls += 1
            guard HostOperation(nil, ordinary: 15, request: request).readOnly,
                  Set(input.keys) == ["action", "token", "receipt", "credential_revision"],
                  input["token"] as? String == token, input["receipt"] as? String == receipt,
                  input["credential_revision"] as? String == credential else { throw NativeHostError.invalidFrame }
            if next == .latePoll { try await Task.sleep(for: .seconds(1)) }
            if next == .swapReceipt {
                value = ["receipt": String(repeating: "c", count: 32), "retry_after_ms": 500] as Object
            } else {
                value = ["result_json": Self.result]
            }
        default: throw NativeHostError.invalidFrame
        }
        return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                                                           "value": ["ok": true, "value": value]])
    }
}

@MainActor private struct PrivateWidgetFixture {
    let peer: PrivateWidgetPeer
    let vault: WidgetSecretVault
    let host: NativeHostStore
    let registry: WidgetExtensionRegistry

    init() async throws {
        peer = PrivateWidgetPeer()
        vault = WidgetSecretVault.session()
        registry = WidgetExtensionRegistry(secretVault: vault)
        host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                               transport: peer)
        registry.bind(host, handoff: WidgetHandoff()) { true }
        try await refresh()
    }

    func refresh() async throws {
        await host.refresh()
        await registry.refresh()
        guard registry.catalogLoaded else { throw NativeHostError.invalidFrame }
    }

    var scope: WidgetSecretScope {
        get throws { try #require(host.widgetSecretScope) }
    }

    @discardableResult
    func grant() async throws -> WidgetSecretRecord {
        let option = try #require(registry.privateReadOptions.first)
        let binding = WidgetSecretBinding(source: option.source, destination: PrivateWidgetPeer.destination)
        let record = try await vault.add(alias: "test_metric", input: WidgetSecretInput(PrivateWidgetPeer.synthetic), in: scope)
        return try await vault.bind(record, to: binding, in: scope)
    }

    func mount(ready: Bool = true) async throws -> WidgetExtensionSession {
        let item = try #require(registry.items.first)
        let session = try await registry.mount(item, on: "widget")
        if ready { try await session.ready() }
        return session
    }

    func read(_ session: WidgetExtensionSession, _ args: String = #"{"name":"private.metrics"}"#) async throws -> Data {
        let rpc = try JSONSerialization.data(withJSONObject: ["method": "data.read", "args_json": args])
        return try await session.request(rpc)
    }

    func holdWorkspaceRefresh() async throws {
        await peer.advanceWithoutEditingWidgets()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await peer.syncing) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!host.isReady)
    }

    func fillGateway(_ session: WidgetExtensionSession) async throws -> [Task<Data, Error>] {
        await peer.stallOrdinary()
        let frames = (0..<6).map { _ in
            Task { try await read(session, #"{"name":"workspace.summary"}"#) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await peer.stalled < frames.count {
            guard ContinuousClock.now < deadline else {
                await peer.drainOrdinary()
                throw NativeHostError.timedOut
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        return frames
    }
}

@MainActor struct WidgetPrivateReadTests {
    @Test func onlyTheEnabledActiveDeclarationCanBeBound() throws {
        let source = WidgetPrivateSource(name: PrivateWidgetPeer.name, fields: PrivateWidgetPeer.fields)
        func release(_ sources: [WidgetPrivateSource], declared: Bool = true) -> WidgetExtensionRelease {
            let manifest = WidgetExtensionManifest(id: "metrics", name: "Metrics", sdkVersion: 1, surfaces: ["widget"],
                                                   permissions: declared ? [source.name] : [], privateSources: sources)
            return WidgetExtensionRelease(version: 3, manifest: manifest, release_digest: PrivateWidgetPeer.digest)
        }
        func item(_ active: WidgetExtensionRelease?, enabled: Bool = true) -> WidgetExtensionItem {
            WidgetExtensionItem(id: "metrics", revision: 1, generation: 7, enabled: enabled, state: "staging",
                                active: active, candidate: release([source]), previous: nil, error: nil,
                                grants: [], placements: ["widget"])
        }
        #expect(item(nil).privateReadOptions.isEmpty)
        #expect(item(release([source]), enabled: false).privateReadOptions.isEmpty)
        #expect(item(release([source], declared: false)).privateReadOptions.isEmpty)
        #expect(item(release([source, source])).privateReadOptions.isEmpty)
        #expect(item(release([.init(name: source.name, fields: ["bad.key"])])).privateReadOptions.isEmpty)
        var missing = release([source])
        missing.release_digest = nil
        #expect(item(missing).privateReadOptions.isEmpty)
        let available = item(release([source])).privateReadOptions
        #expect(available.count == 1)
        let option = try #require(available.first)
        #expect(option.source.name == source.name && option.source.fields == source.fields)
        #expect(option.source.generation == 7 && option.source.version == 3)
    }

    @Test func exactProjectionAndCanonicalRequestOnly() throws {
        let valid = PrivateWidgetPeer.result
        let selected = try WidgetPrivateProjection.checked(
            Data(valid.replacingOccurrences(of: "{\"version\"", with: "{\"unused\":42,\"version\"").utf8),
            fields: PrivateWidgetPeer.fields
        )
        let object = try JSONSerialization.jsonObject(with: selected) as? [String: Any]
        #expect(object?["unused"] == nil)
        for value in ["null", "{}", "[]", "\"false\"", "1.5", "9007199254740992", "-9007199254740992",
                      "true,\"unknown\":42"] {
            let bytes = Data(valid.replacingOccurrences(of: "true", with: value).utf8)
            #expect(throws: NativeHostError.invalidFrame) {
                try WidgetPrivateProjection.checked(bytes, fields: PrivateWidgetPeer.fields)
            }
        }
        #expect(throws: NativeHostError.invalidFrame) {
            try WidgetPrivateProjection.checked(Data(valid.utf8), fields: ["count"])
        }
        #expect(throws: NativeHostError.invalidFrame) {
            try WidgetPrivateProjection.checked(Data(repeating: 32, count: 2049), fields: ["count"])
        }
        for input in [#"{"name":"private.a","name":"private.b"}"#, #"{"name":"private.a","url":"https://example.org/"}"#,
                      #"{"name":"private.a","fields":["count"]}"#, #"{"name":"private.UPPER"}"#] {
            #expect(throws: NativeHostError.invalidFrame) { try WidgetPrivateSource.requested(in: input) }
        }
    }

    @Test func noBindingNoReadAndPublicRouteIsUnchanged() async throws {
        let fixture = try await PrivateWidgetFixture()
        let session = try await fixture.mount(ready: false)
        await #expect(throws: NativeHostError.stale) { try await fixture.read(session) }
        try await session.ready()
        let unavailable = try await fixture.read(session)
        #expect(unavailable == WidgetPrivateProjection.unavailable)
        await #expect(throws: NativeHostError.invalidFrame) {
            try await fixture.read(session, #"{"name":"private.metrics","alias":"test_metric"}"#)
        }
        let ordinary = try await fixture.read(session, #"{"name":"workspace.summary"}"#)
        #expect(ordinary == Data("{}".utf8))
        #expect(await fixture.peer.ordinary == 1)
        #expect(await fixture.peer.starts == 0)
        #expect(session.current)
        try await fixture.grant()
        #expect(!session.current)
        let newSession = try await fixture.mount()
        let value = try await fixture.read(newSession)
        let expected = try WidgetPrivateProjection.checked(Data(PrivateWidgetPeer.result.utf8), fields: PrivateWidgetPeer.fields)
        let matches = try NSDictionary(dictionary: JSONSerialization.jsonObject(with: value) as? [String: Any] ?? [:])
            .isEqual(JSONSerialization.jsonObject(with: expected))
        #expect(matches)
        try await fixture.vault.add(alias: "other", input: WidgetSecretInput(UUID().uuidString), in: fixture.scope)
        #expect(newSession.current)
        #expect(await fixture.peer.starts == 1)
        #expect(await fixture.peer.polls == 1)
    }

    @Test(arguments: [false, true])
    func privateReadDuringSyncWaitsOnlyForTheSameAccount(replace: Bool) async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        let session = try await fixture.mount()
        await fixture.peer.respond(.immediate)
        try await fixture.holdWorkspaceRefresh()
        let release = Task {
            try await Task.sleep(for: .milliseconds(50))
            #expect(await fixture.peer.starts == 0)
            await fixture.peer.publishProjection(replace: replace)
        }
        let output = await fixture.registry.readPrivate(PrivateWidgetPeer.name, for: session)
        try await release.value
        #expect((output == WidgetPrivateProjection.unavailable) == replace)
        #expect(await fixture.peer.starts == (replace ? 0 : 1))
        #expect(await fixture.peer.polls == 0)
    }

    @Test func aWorkspaceChangeDuringThePollDelayDoesNotResendTheCredential() async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        let session = try await fixture.mount()
        let request = Task { try await fixture.read(session) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await fixture.peer.starts == 0 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await fixture.holdWorkspaceRefresh()
        try await Task.sleep(for: .milliseconds(550))
        #expect(await fixture.peer.polls == 0)
        await fixture.peer.publishProjection()
        let value = try await request.value
        #expect(value != WidgetPrivateProjection.unavailable)
        #expect(await fixture.peer.starts == 1)
        #expect(await fixture.peer.polls == 1)
    }

    @Test func waitingForAProjectionRespectsAShorterReadDeadline() async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        let session = try await fixture.mount()
        try await fixture.holdWorkspaceRefresh()
        let began = ContinuousClock.now
        let output = await fixture.registry.readPrivate(PrivateWidgetPeer.name, for: session, within: .milliseconds(75))
        let elapsed = began.duration(to: .now)
        await fixture.peer.publishProjection()
        #expect(elapsed >= .milliseconds(75) && elapsed < .seconds(1))
        #expect(output == WidgetPrivateProjection.unavailable)
        #expect(await fixture.peer.starts == 0)
    }

    @Test func untrustedErrorsAndLostReceiptsNeverRetryTheCredential() async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        let session = try await fixture.mount()
        for reply in [PrivateWidgetPeer.Response.failure, .invalid, .stale, .swapReceipt] {
            await fixture.peer.respond(reply)
            let value = try await fixture.read(session)
            #expect(value == WidgetPrivateProjection.unavailable)
            #expect(session.current)
        }
        #expect(await fixture.peer.starts == 4)
        #expect(await fixture.peer.polls == 1)
    }

    @Test func neitherPreviewNorBlockedProviderCanExerciseAnExistingGrant() async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        await fixture.peer.stage()
        try await fixture.refresh()
        let item = try #require(fixture.registry.items.first)
        let preview = try await fixture.registry.mount(item, on: "widget", preview: true)
        try await preview.ready()
        await #expect(throws: NativeHostError.stale) { try await fixture.read(preview) }
        preview.disposed()
        await fixture.peer.blockProvider()
        try await fixture.refresh()
        let blocked = try await fixture.read(fixture.mount())
        #expect(blocked == WidgetPrivateProjection.unavailable)
        #expect(await fixture.peer.starts == 0)
    }

    @Test(arguments: [true, false])
    func changedDigestOrAccountNeverReusesAccess(changeAccount: Bool) async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        let session = try await fixture.mount()
        await fixture.peer.respond(.immediate)
        let first = try await fixture.read(session)
        #expect(first != WidgetPrivateProjection.unavailable)
        if changeAccount { await fixture.peer.replaceAccount() }
        else { await fixture.peer.replaceCode() }
        try await fixture.refresh()
        #expect(!session.current)
        let next = try await fixture.mount()
        let missing = try await fixture.read(next)
        #expect(missing == WidgetPrivateProjection.unavailable)
        #expect(await fixture.peer.starts == 1)
        await fixture.peer.mismatchMount()
        await #expect(throws: NativeHostError.stale) { try await fixture.mount() }
    }

    @Test(arguments: [true, false])
    func aFullGatewayDefersBothStartsAndPolls(stallStart: Bool) async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        let session = try await fixture.mount()
        var blockers: [Task<Data, Error>] = []
        if stallStart { blockers = try await fixture.fillGateway(session) }
        let pending = Task { try await fixture.read(session) }
        if !stallStart {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await fixture.peer.starts == 0 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(await fixture.peer.starts == 1)
            blockers = try await fixture.fillGateway(session)
        }
        // For a poll, keep the six slots occupied past the first 500 ms receipt.
        try await Task.sleep(for: .milliseconds(stallStart ? 100 : 650))
        #expect(await fixture.peer.starts == (stallStart ? 0 : 1))
        #expect(await fixture.peer.polls == 0)
        await fixture.peer.drainOrdinary()
        for frame in blockers { _ = try await frame.value }
        let result = try await pending.value
        let delivered = result != WidgetPrivateProjection.unavailable
        #expect(delivered)
        #expect(await fixture.peer.starts == 1)
        #expect(await fixture.peer.polls == 1)
    }

    @Test func lateFinalSuccessIsDiscardedWithoutAnotherRequest() async throws {
        let fixture = try await PrivateWidgetFixture()
        try await fixture.grant()
        let session = try await fixture.mount()
        await fixture.peer.respond(.latePoll)
        let response = await fixture.registry.readPrivate(PrivateWidgetPeer.name, for: session, within: .seconds(1))
        #expect(response == WidgetPrivateProjection.unavailable)
        #expect(await fixture.peer.starts == 1)
        #expect(await fixture.peer.polls == 1)
        #expect(session.current)
    }

    @Test func expiredCancelledAndRevokedWaitersNeverDispatch() async throws {
        let fixture = try await PrivateWidgetFixture()
        let record = try await fixture.grant()
        let session = try await fixture.mount()
        let blockers = try await fixture.fillGateway(session)
        let safety = Task {
            try await Task.sleep(for: .seconds(3))
            await fixture.peer.drainOrdinary()
        }
        defer { safety.cancel() }
        let expired = await fixture.registry.readPrivate(PrivateWidgetPeer.name, for: session, within: .milliseconds(75))
        #expect(expired == WidgetPrivateProjection.unavailable)
        let cancelled = Task { try? await fixture.read(session) }
        try await Task.sleep(for: .milliseconds(40))
        cancelled.cancel()
        #expect(await cancelled.value == nil)
        let revoked = Task { try? await fixture.read(session) }
        try await Task.sleep(for: .milliseconds(40))
        #expect(await fixture.peer.stalled == 6)
        try await fixture.vault.revoke(record, in: fixture.scope)
        await fixture.peer.drainOrdinary()
        for frame in blockers { _ = try? await frame.value }
        #expect(await revoked.value == nil)
        #expect(await fixture.peer.starts == 0)
        #expect(await fixture.peer.polls == 0)
    }

    @Test func revocationRotationOrOwnerReplacementDiscardsInFlightData() async throws {
        enum Change { case revoke, rotate, owner }
        for change in [Change.revoke, .rotate, .owner] {
            let fixture = try await PrivateWidgetFixture()
            let record = try await fixture.grant()
            let session = try await fixture.mount()
            await fixture.peer.respond(.hold)
            let pending = Task { try await fixture.read(session) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while await !fixture.peer.holding && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(await fixture.peer.holding)
            let duplicate = try await fixture.read(session)
            #expect(duplicate == WidgetPrivateProjection.unavailable)
            switch change {
            case .revoke:
                try await fixture.vault.revoke(record, in: fixture.scope)
            case .rotate:
                try await fixture.vault.rotate(record, input: WidgetSecretInput(UUID().uuidString), in: fixture.scope)
            case .owner:
                await fixture.peer.replaceOwner()
                // A changed owner invalidates the old connection. Do not
                // demand a ready catalog until reconnection succeeds.
                await fixture.host.refresh()
            }
            await fixture.peer.complete()
            let result = try? await pending.value
            #expect(result == nil)
            #expect(!session.current)
            #expect(await fixture.peer.starts == 1)
            #expect(await fixture.peer.polls == 0)
        }
    }
}

extension WidgetPrivateReadTests {
    @Test func privateIssueAndHelpAreConditionalAndNeverIncludeCredentialMetadata() async throws {
        let fixture = try await PrivateWidgetFixture()
        let registry = fixture.registry
        let item = try #require(registry.items.first)
        #expect(registry.data.problem(for: item) == nil)
        let session = try await fixture.mount()
        _ = try await fixture.read(session)
        #expect(registry.data.problem(for: item) == "No data. Check Secrets")
        let help = try #require(registry.data.help(for: item))
        let redacted = !help.contains(PrivateWidgetPeer.synthetic) && !help.contains(PrivateWidgetPeer.name)
            && !help.contains(PrivateWidgetPeer.destination) && !help.contains(PrivateWidgetPeer.digest)
        #expect(redacted)
        #expect(help.contains("Settings → Secrets"))
        try await fixture.grant()
        await fixture.peer.respond(.immediate)
        _ = try await fixture.read(fixture.mount())
        #expect(registry.data.problem(for: item) == nil)
        #expect(registry.data.help(for: item) == nil)
    }
}
