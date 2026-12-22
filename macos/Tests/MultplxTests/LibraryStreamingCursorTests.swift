import SwiftUI
import Testing
@testable import Multplx

/// Fence the second catalog reply behind a newer, still pending snapshot.
private actor StreamingLibraryPeer: NativeHostTransport {
    enum Change { case cursor, account, revision }
    private let change: Change
    private let peer: ExtensionSettingsPeer
    private var awaitingProjection = false

    init(change: Change = .cursor) {
        self.change = change
        let original = ExtensionSettingsPeer.Response.catalog(#"{"items":[],"warnings":[]}"#)
        let revised = ExtensionSettingsPeer.Response.catalog(#"{"items":[],"warnings":["revised"]}"#)
        peer = ExtensionSettingsPeer([original, original, revised], discoveryAccount: change == .account ? "first" : nil)
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let op = try #require(frame["op"] as? String)
        if op == "snapshot", awaitingProjection {
            awaitingProjection = false
            // Only delay the catch-up snapshot, not the healthy catalog.
            try await Task.sleep(for: .milliseconds(250))
        }
        let reply = try await peer.exchange(request, id: id, observe: observe)
        if op == "settings", await peer.kinds.count == 2 {
            switch change {
            case .cursor: await peer.inventoryChanged()
            case .account: await peer.switchAccount("second")
            case .revision: await peer.inventoryChanged(native: 1)
            }
            awaitingProjection = true
            observe(.changed(owner: "owner", cursor: 1))
            // Deliver the response only after the store has fenced the old cursor.
            let limit = ContinuousClock.now.advanced(by: .seconds(2))
            while awaitingProjection && ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(1))
            }
            try #require(!awaitingProjection)
        }
        return reply
    }

    func requests() async -> [String] { await peer.kinds }
}

extension ExtensionSettingsTests {
    @Test func libraryStreamingCursorPreservesHealthyReadAndDraft() async throws {
        let peer = StreamingLibraryPeer()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let host = NativeHostStore(home: home, transport: peer)
        let domain = "LibraryStreaming." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: home)
        }
        await host.refresh()
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        let view = HostedView(LibrarySettings(workspace: workspace, model: model)
            .defaultAppStorage(defaults).astraPanel(), width: 840, height: 640)
        defer { view.close() }
        try await view.wait(for: "initial catalog") { model.current(host) }
        let context = LibraryContext(host)
        let version = LibraryVersion(host)
        model.query = "notes"
        await model.scan(host: host)
        // No explicit host refresh, manual retry or other change to rescue the scan.
        try await view.wait(for: "the streaming update") {
            host.isReady && host.snapshot?.cursor == 1 && !model.scanning
        }
        #expect(LibraryContext(host) == context && LibraryVersion(host) == version)
        #expect(model.query == "notes")
        #expect(model.error == nil)
        #expect(model.current(host))
        let requests = await peer.requests()
        #expect(requests == ["library_scan", "library_scan"])
    }

    @Test(arguments: [false, true])
    func libraryStreamingCursorRejectsChangedScopeOrRevision(accountChanged: Bool) async throws {
        let peer = StreamingLibraryPeer(change: accountChanged ? .account : .revision)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let host = NativeHostStore(home: home, transport: peer)
        await host.refresh()
        let model = LibraryModel()
        await model.scan(host: host)
        try #require(model.current(host))
        let context = LibraryContext(host)
        let version = LibraryVersion(host)
        await model.scan(host: host)
        #expect(host.isReady && host.snapshot?.cursor == 1)
        let requests = await peer.requests()
        if accountChanged {
            #expect(LibraryContext(host) != context)
            #expect(!model.current(host) && model.error != nil)
            #expect(requests == ["library_scan", "library_scan"])
        } else {
            #expect(LibraryContext(host) == context && LibraryVersion(host) != version)
            #expect(model.current(host) && model.error == nil)
            #expect(model.catalog?.warnings == ["revised"])
            #expect(requests == ["library_scan", "library_scan", "library_scan"])
        }
    }
}
