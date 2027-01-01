import Foundation
import Testing
@testable import Multplx

@MainActor struct WidgetExtensionDataTests {
    private let summary = #"{"name":"workspace.summary"}"#
    private let git = #"{"name":"git.changes"}"#
    private let feed = #"{"name":"public.scores"}"#
    private let missing = Data(#"{"version":0,"stale":true,"data":null,"error":"private-detail","reason":"unavailable"}"#.utf8)
    private let fresh = Data(#"{"version":32,"stale":false,"data":{"projects":[]}}"#.utf8)

    private func widget(_ id: String = "score-card", version: UInt64 = 2, generation: UInt64 = 4,
                        enabled: Bool = true, revoked: Bool = false, retired: Bool = false) -> WidgetExtensionItem {
        let sources = [WidgetExtensionSource(name: "public.scores", url: "https://scores.example.invalid")]
        let permissions = ["workspace.summary", "git.changes", "public.scores", "storage"]
        let manifest = WidgetExtensionManifest(id: id, name: "Untrusted title", sdkVersion: 1,
                                             surfaces: ["widget"], permissions: permissions + (retired ? ["legacy.feed"] : []),
                                             sources: sources)
        return WidgetExtensionItem(id: id, revision: 5, generation: generation, enabled: enabled, state: "active",
                                  active: .init(version: version, manifest: manifest), candidate: nil, previous: nil,
                                  error: nil, grants: revoked ? [] : permissions, placements: ["widget"])
    }

    @Test func pendingAndFreshEmptyDataAreDifferentFromMissingOrStale() throws {
        let status = WidgetExtensionData()
        let item = widget()
        let pending = Data(#"{"retry_after_ms":500}"#.utf8)
        status.finish(status.begin(summary, for: item), with: pending)
        #expect(status.problem(for: item) == nil)
        status.finish(status.begin(summary, for: item), with: missing)
        #expect(status.problem(for: item) == "No data available")
        status.finish(status.begin(summary, for: item), with: pending)
        #expect(status.problem(for: item) == "No data available")
        let stale = Data(#"{"version":32,"stale":true,"data":{"projects":[]},"error":"private-detail"}"#.utf8)
        status.finish(status.begin(summary, for: item), with: stale)
        #expect(status.problem(for: item) == "Showing older data")
        status.finish(status.begin(summary, for: item), with: fresh)
        #expect(status.problem(for: item) == nil)
        #expect(status.help(for: item) == nil)
        for valid in ["[]", "{}", "0", "false"] {
            status.finish(status.begin(feed, for: item), with: nil)
            #expect(status.problem(for: item) == "No data available")
            let empty = Data(#"{"version":1,"stale":false,"data":\#(valid)}"#.utf8)
            status.finish(status.begin(feed, for: item), with: empty)
            #expect(status.problem(for: item) == nil)
        }
    }

    @Test func helpUsesOnlyTheWidgetIdentifierAndATrustedReason() throws {
        let status = WidgetExtensionData()
        let item = widget()
        status.finish(status.begin(feed, for: item), with: missing)
        #expect(status.problem(for: item) == "No data available")
        status.finish(status.begin(git, for: item),
                      with: Data(#"{"version":0,"stale":true,"data":null,"reason":"project"}"#.utf8))
        #expect(status.problem(for: item) == "Choose a project")
        let help = try #require(status.help(for: item))
        #expect(help.contains("score-card") && help.contains("project"))
        for excluded in ["Untrusted", "private-detail", "https:", "example.invalid", "public.scores"] {
            #expect(!help.contains(excluded))
        }
        #expect(status.problem(for: widget("other")) == nil)
        status.finish(status.begin(git, for: item), with: fresh)
        #expect(status.problem(for: item) == "No data available")
        status.finish(status.begin(feed, for: item), with: fresh)
        #expect(status.problem(for: item) == nil)
        let malformed = widget("bad\nidentifier")
        status.finish(status.begin(summary, for: malformed), with: missing)
        #expect(status.help(for: malformed) == nil)
    }

    @Test func earlyReadsRespectDeclarationsAndCannotReplaceCurrentReadsOrFailures() {
        let status = WidgetExtensionData()
        let item = widget()
        status.reportEarlyReads(["public.unknown", "storage", "private.undeclared"], for: item)
        status.reportEarlyReads(["public.scores"], for: widget(revoked: true))
        #expect(status.problem(for: item) == nil)
        let active = status.begin(feed, for: item)
        status.reportEarlyReads(["public.scores"], for: item)
        #expect(status.problem(for: item) == nil)
        status.finish(active, with: missing)
        status.reportEarlyReads(["public.scores"], for: item)
        #expect(status.problem(for: item) == "No data available")
        status.finish(status.begin(feed, for: item), with: fresh)
        status.reportEarlyReads(["public.scores"], for: item)
        #expect(status.problem(for: item) == "Data requested too early")
        #expect(status.problem(for: widget(version: 3)) == nil)
        status.retain([])
        #expect(status.problem(for: item) == nil)
    }

    @Test func changedProjectBindingCanBeRepairedWithTheSameProjectID() {
        let status = WidgetExtensionData()
        var item = widget()
        item.projectID = "current"
        let response = Data(#"{"version":0,"stale":true,"data":null,"reason":"project"}"#.utf8)
        status.finish(status.begin(feed, for: item), with: response)
        #expect(!status.projectMissing(for: item))
        status.finish(status.begin(git, for: item), with: response)
        #expect(status.projectMissing(for: item))
        status.finish(status.begin(feed, for: item), with: fresh)
        #expect(status.projectMissing(for: item))
        let delayed = status.begin(git, for: item)
        var rebound = widget(generation: item.generation + 1)
        rebound.projectID = item.projectID
        status.retain([rebound])
        status.finish(delayed, with: response)
        #expect(!status.projectMissing(for: rebound))
        status.finish(status.begin(git, for: rebound), with: response)
        status.finish(status.begin(git, for: rebound), with: fresh)
        #expect(!status.projectMissing(for: rebound))
    }

    @Test func retiredPermissionIsDiagnosableWithoutRunningOrTrustingAnUnknownSource() throws {
        let status = WidgetExtensionData()
        let retired = widget(retired: true)
        #expect(status.problem(for: retired) == "No data available")
        #expect(status.begin(#"{"name":"legacy.feed"}"#, for: retired) == nil)
        let help = try #require(status.help(for: retired))
        #expect(help.contains(retired.id) && !help.contains("legacy.feed"))
        #expect(status.problem(for: widget(enabled: false, retired: true)) == nil)
        #expect(status.problem(for: widget(version: 3)) == nil)
    }

    @Test func changedAuthorityOrLateReadCannotRestoreAProblem() {
        let status = WidgetExtensionData()
        let item = widget()
        let delayed = status.begin(summary, for: item)
        status.finish(status.begin(summary, for: item), with: fresh)
        status.finish(delayed, with: missing)
        #expect(status.problem(for: item) == nil)
        #expect(status.begin(summary, for: widget(revoked: true)) == nil)
        #expect(status.begin(git, for: widget(enabled: false)) == nil)
        #expect(status.begin(#"{"name":"public.unknown"}"#, for: item) == nil)
        #expect(status.begin(#"{"name":"storage"}"#, for: item) == nil)
        #expect(status.begin(#"{"name":"git.changes","extra":"field"}"#, for: item) == nil)
        for replacement in [widget(generation: 5), widget(version: 3), widget(enabled: false),
                            widget(revoked: true), widget("different")] {
            status.finish(status.begin(summary, for: item), with: missing)
            let old = status.begin(git, for: item)
            status.retain([replacement])
            status.finish(old, with: nil)
            #expect(status.problem(for: replacement) == nil && status.problem(for: item) == nil)
        }
        let priorSession = status.begin(summary, for: item)
        status.retain([])
        status.finish(priorSession, with: missing)
        #expect(status.problem(for: item) == nil)
    }

    @Test func helpDraftPreservesOriginalInputReferencesAndAttachmentsAcrossRestart() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let target = ChatFixture.agent().target
        let store = ChatAttachmentStore(home: root.appending(path: "Workspace"))
        func open() -> ChatDrafts {
            ChatDraftShelf(directory: root.appending(path: "Drafts"), attachments: store).drafts(for: target)
        }
        let status = WidgetExtensionData()
        let item = widget()
        status.finish(status.begin(summary, for: item), with: missing)
        let text = try #require(status.help(for: item))
        let drafts = open()
        let original = drafts.draft
        original.text = "Keep these edits"
        original.attachments = [ChatAttachment(reference: "test-file")]
        original.chatReferences = [ChatReference(id: "thread", name: "Private note", role: "reviewer",
                                                sessionTitle: "Draft test", state: "idle", updatedAtMs: 1, currentSession: true)]
        #expect(drafts.prepareUnsentDraft(text))
        #expect(drafts.prepareUnsentDraft(text))
        #expect(drafts.draft.isWidgetDraft && !original.isWidgetDraft)
        #expect(drafts.draft.text == text && drafts.alternates.count == 1 && drafts.alternates.first === original)
        #expect(drafts.draft.attachments.isEmpty && drafts.draft.chatReferences.isEmpty)
        #expect(!drafts.draft.busy && drafts.draft.deliveryID == nil && drafts.deliveries.isEmpty)
        ChatDrafts.flushPendingWrites()
        let reopened = open()
        #expect(reopened.draft.text == text && reopened.alternates.count == 1)
        #expect(!reopened.draft.isWidgetDraft)
        reopened.switchDraft()
        #expect(reopened.draft.text == original.text)
        #expect(reopened.draft.attachments == original.attachments)
        #expect(reopened.draft.chatReferences == original.chatReferences)
        #expect(reopened.alternates.first?.text == text && reopened.deliveries.isEmpty)
    }

    @Test(arguments: ["sending", "importing", "unconfirmed", "settings", "operation", "edit"])
    func helpCannotInterruptDraftOperations(_ state: String) {
        let drafts = ChatDrafts()
        let original = drafts.draft
        original.text = "Previous"
        switch state {
        case "sending": original.sending = true
        case "importing": original.importing = true
        case "unconfirmed": original.deliveryID = "pending"
        case "settings": original.changingSettings = true
        case "operation": drafts.beginOperation("Updating", for: ChatFixture.agent().target)
        default: drafts.beginEditing(.init(id: "held", text: "Editing", held: true))
        }
        #expect(!drafts.prepareUnsentDraft("Help"))
        #expect(drafts.draft === original && original.text == "Previous")
        #expect(drafts.alternates.isEmpty && drafts.deliveries.isEmpty)
    }
}

/// A scripted transport exercises the real catalog, live mount and broker
/// envelope. There is no app window, provider or external data source.
private actor WidgetDataPeer: NativeHostTransport {
    let item: WidgetExtensionItem
    let chat: ChatPeer
    let html: String
    var results: [Data]
    var calls = 0

    init(item: WidgetExtensionItem, results: [Data], html: String = "<p>Test</p>") {
        self.html = html
        self.item = item
        self.results = results
        var snapshot = ChatFixture.projection([ChatFixture.agent()])
        snapshot.providers = []
        snapshot.widgetRevision = item.revision
        chat = ChatPeer(snapshot)
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        typealias Object = [String: Any]
        let frame = try #require(JSONSerialization.jsonObject(with: request) as? Object)
        switch frame["op"] as? String {
        case "hello", "snapshot": return try await chat.exchange(request, id: id, observe: observe)
        case "release_widget_mount":
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "settings", "value": NSNull()])
        case "settings": break
        default: throw NativeHostError.invalidFrame
        }
        let action = try #require(frame["action"] as? Object)
        let input = try #require(action["request"] as? Object)
        let value: Any
        switch input["action"] as? String {
        case "catalog":
            let entry = try JSONSerialization.jsonObject(with: JSONEncoder().encode(item))
            value = ["revision": item.revision, "items": [entry]] as Object
        case "mount":
            let release = try #require(item.active)
            let manifest = try JSONSerialization.jsonObject(with: JSONEncoder().encode(release.manifest))
            value = ["token": String(repeating: "a", count: 32), "id": item.id, "revision": item.revision,
                     "version": release.version, "generation": item.generation, "grants": item.grants,
                     "manifest": manifest, "html": html, "preview": false] as Object
        case "live_ready": value = NSNull()
        case "call":
            #expect(input["method"] as? String == "data.read")
            guard !results.isEmpty else { throw NativeHostError.invalidFrame }
            calls += 1
            value = ["result_json": String(decoding: results.removeFirst(), as: UTF8.self)]
        default: throw NativeHostError.invalidFrame
        }
        return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "settings",
                                                            "value": ["ok": true, "value": value]])
    }
}

extension WidgetExtensionDataTests {
    @Test func aCaughtInitializerReadOffersHelpWithoutCallingTheBroker() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = widget()
        let peer = WidgetDataPeer(item: item, results: [fresh], html: """
        <output></output>
        <script>
        multplx.initialize(async ({preview}) => {
            if (preview) return;
            try { await multplx.http.get("public.scores") }
            catch { document.querySelector("output").textContent = "No data" }
        });
        </script>
        """)
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        await registry.refresh()
        let session = try await registry.mount(item, on: "widget")
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 320, height: 180))
        let renderer = WidgetRenderer()
        defer { renderer.stop() }
        renderer.update(viewport, mounts: [.init(frame: viewport.bounds, session: session)], dark: false)
        let limit = ContinuousClock.now + .seconds(8)
        while !session.initialized && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.initialized && session.current)
        #expect(await peer.calls == 0)
        #expect(registry.data.problem(for: item) == "Data requested too early")
        let help = try #require(registry.data.help(for: item))
        #expect(help.contains("ready") && !help.contains("scores") && !help.contains("Untrusted"))
        let call = try JSONSerialization.data(withJSONObject: ["method": "data.read", "args_json": feed])
        #expect(try await session.request(call) == fresh)
        #expect(registry.data.problem(for: item) == nil)
        #expect(await peer.calls == 1)
    }

    @Test func liveReadReportsAndClearsTheIssueWithoutChangingTheDocumentOrDisablingTheWidget() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let item = widget()
        let peer = WidgetDataPeer(item: item, results: [missing, fresh])
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        let limit = ContinuousClock.now + .seconds(3)
        while !registry.catalogLoaded && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(registry.items == [item])
        let session = try await registry.mount(item, on: "widget")
        defer { session.disposed() }
        try await session.ready()
        let call = try JSONSerialization.data(withJSONObject: ["method": "data.read", "args_json": summary])
        #expect(try await session.request(call) == missing)
        #expect(registry.data.problem(for: item) == "No data available")
        #expect(session.current && registry.error == nil && registry.items == [item])
        #expect(try await session.request(call) == fresh)
        #expect(registry.data.problem(for: item) == nil)
        #expect(session.current && registry.error == nil && registry.items == [item])
        #expect(await peer.calls == 2)
    }
}

extension WidgetExtensionDataTests {
    @Test func settingsHelpOpensOnlyTheCurrentPrimaryDraftAndNeverSubmitsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            ChatDrafts.flushPendingWrites()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let item = widget()
        let peer = WidgetDataPeer(item: item, results: [])
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let offline = PanelPeer()
        let reader = CompanionGitHubReader(vault: offline, transport: offline, defaults: defaults)
        let disabled = Notices.Delivery(available: false, authorize: { false }, add: { _ in }, remove: { _ in })
        let workspace = Workspace(demo: false, host: host, github: reader, welcomeDefaults: defaults,
                                  noticeDelivery: disabled, updates: HomebrewUpdateStore(tap: nil))
        await host.refresh()
        let registry = workspace.widgets.extensions
        let limit = ContinuousClock.now + .seconds(3)
        while !registry.catalogLoaded && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(registry.items == [item])
        let main = try #require(workspace.chat.main)
        let drafts = workspace.chat.drafts.drafts(for: main.target)
        let original = drafts.draft
        original.text = "Previous input"
        workspace.sheet = .setup
        #expect(!workspace.prepareWidgetHelp(item))
        registry.data.finish(registry.data.begin(feed, for: item), with: missing)
        #expect(!workspace.prepareWidgetHelp(widget(version: 3)))
        let displayed = workspace.displayedSessionID
        workspace.displayedSessionID = "different"
        #expect(!workspace.prepareWidgetHelp(item))
        workspace.displayedSessionID = displayed
        #expect(drafts.draft === original && workspace.sheet?.isSettings == true)
        try #require(workspace.prepareWidgetHelp(item))
        #expect(workspace.sheet?.agent?.node.isRoot == true)
        #expect(drafts.draft.text == registry.data.help(for: item))
        #expect(drafts.deliveries.isEmpty && drafts.alternates.first === original)
        #expect(!workspace.prepareWidgetHelp(item))
        drafts.switchDraft()
        #expect(drafts.draft === original && original.text == "Previous input")
        #expect(await peer.chat.writes.isEmpty)
        #expect(await offline.requests.isEmpty)
    }
}
