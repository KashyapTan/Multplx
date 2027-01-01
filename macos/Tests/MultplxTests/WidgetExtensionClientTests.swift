import Foundation
import SwiftUI
import HostBridge
import Testing
@testable import Multplx

private actor ExtensionPeer: NativeHostTransport {
    let liveToken = String(repeating: "a", count: 32)
    let previewToken = String(repeating: "b", count: 32)
    var revision: UInt64?
    var state = "active"
    var generation = 1
    var turn = 1
    var role = "orchestrator"
    var busy = false
    var cursor = 5
    var projectionHeld = false
    func beginTurn() { busy = true }
    enum Interruption: Sendable {
        case nextTurn, newRole, newSession, denied, lostReceipt, missingValue, afterReceipt
    }
    var interruptions: [String: [Interruption]] = [:]
    func interrupt(_ action: String, with reason: Interruption = .nextTurn, count: Int = 1) {
        interruptions[action] = Array(repeating: reason, count: count)
    }
    var calls: [String] = []
    var results: [Bool] = []
    var lastArgs: String?
    var saved: [String] = []
    var held: CheckedContinuation<Void, Never>?
    var holdNext = false
    var readHolds: [CheckedContinuation<Void, Never>] = []
    var delayedReads = 0
    var placements = ["widget"]
    var enabled = true
    var deleted = false
    var projectID: String?
    var revoked: Bool?
    func allowBinding() {
        permissions += ["git.changes", "window.open"]
        revoked = true
    }
    var permissions = ["storage", "agent.draft"]
    var grants = ["storage", "agent.draft"]
    func allowNotifications() {
        permissions.append("notifications.propose")
        grants = permissions
    }
    func replaceActiveCode() {
        activeVersion += 1
        revision = (revision ?? 0) + 1
    }
    var startupError: String?
    var brokenCatalog = false
    var liveVerified = true
    var startupFailure: String?
    var otherRevision: UInt64?
    var otherEnabled = true
    var previewWithoutStorage = false
    func omitCandidateStorage() { previewWithoutStorage = true }
    var releaseOverloads = 0
    var staleReports = 0
    func rejectNext(releases: Int = 0, reports: Int = 0) {
        releaseOverloads = releases
        staleReports = reports
    }
    var activeVersion = 1
    func stageOther() { otherRevision = (revision ?? 0) + 1 }
    var storageGeneration = 1
    var documentRevision: UInt64?
    func serveDocument() { documentRevision = 0 }

    func configure(enabled: Bool = true, startupError: String? = nil, brokenCatalog: Bool = false) {
        self.enabled = enabled
        self.startupError = startupError
        self.brokenCatalog = brokenCatalog
    }

    func holdReads(_ count: Int) { delayedReads = count }
    func resumeReads() {
        for read in readHolds { read.resume() }
        readHolds.removeAll()
    }

    func update(_ revision: UInt64?, _ state: String = "active", generation: Int = 1) {
        self.revision = revision
        self.state = state
        if state == "staging" { startupFailure = nil }
        self.generation = generation
    }

    func changeTurn() { turn += 1 }
    func delay() { holdNext = true }
    func resume() { held?.resume(); held = nil }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        typealias Object = [String: Any]
        let object = try #require(JSONSerialization.jsonObject(with: request) as? Object)
        let op = try #require(object["op"] as? String)
        var target: Object = [
            "home_id": "root", "owner_id": "fixture", "epoch": 1, "conversation_id": "primary",
            "task_id": "main", "attempt_id": "a", "generation": generation, "revision": 1, "execution_id": "e\(turn)"
        ]
        if busy { target["turn_id"] = "turn" }
        if op == "hello" || op == "snapshot" {
            if projectionHeld {
                projectionHeld = false
                await withCheckedContinuation { held = $0 }
            }
            var snapshot: Object = [
                "owner_id": "fixture", "home_id": "root", "cursor": cursor, "service": "foreground",
                "read_only": false, "observed_at_ms": 2, "agents": [["target": target, "name": "Main",
                    "role": role, "provider": "codex", "state": busy ? "busy" : "idle"]]
            ]
            if permissions.contains("git.changes") {
                snapshot["projects"] = [["id": "p", "name": "Project", "path": "/fixture"]]
            }
            snapshot["widget_revision"] = otherRevision ?? revision
            snapshot["widget_error"] = startupError
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "snapshot", "id": id, "snapshot": snapshot])
        }
        if op == "release_widget_mount" {
            calls.append(op)
            #expect(object["target"] == nil && object["viewer"] == nil)
            #expect(object["token"] as? String == liveToken || object["token"] as? String == previewToken)
            if releaseOverloads > 0 {
                releaseOverloads -= 1
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "error", "id": id,
                    "code": "overloaded", "message": "Try later"])
            }
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id, "value": NSNull()])
        }
        if op == "release_widget_viewer" {
            calls.append(op)
            #expect(object["viewer"] == nil)
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id, "value": NSNull()])
        }
        #expect(op == "settings")
        #expect((object["target"] as? NSDictionary) == target as NSDictionary)
        let action = try #require(object["action"] as? Object)
        #expect(action["kind"] as? String == "widgets")
        let input = try #require(action["request"] as? Object)
        let kind = try #require(input["action"] as? String)
        calls.append(kind)
        let interruption = interruptions[kind]?.first
        if let interruption {
            interruptions[kind]?.removeFirst()
            switch interruption {
            case .nextTurn, .newRole, .newSession:
                turn += 1
                busy = false
                cursor += 1
                if interruption == .newRole { role = "worker" }
                if interruption == .newSession { generation += 1 }
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "error", "id": id,
                    "code": "stale_target", "message": "The main turn changed"])
            case .denied:
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                    "value": ["ok": false, "error": "Permission denied"]])
            case .lostReceipt, .missingValue, .afterReceipt: break
            }
        }
        let manifest: Object = ["id": "clock", "name": "Clock", "sdkVersion": 1,
                                "surfaces": ["widget", "window", "expanded", "inspector"], "permissions": permissions]
        let release: Object = ["version": activeVersion, "manifest": manifest]
        var item: Object = [
            "id": "clock", "revision": revision ?? 0, "generation": storageGeneration, "enabled": enabled,
            "state": state, "active": release, "placements": placements, "shared": true,
            "grants": grants, "previous": 2
        ]
        item["project_id"] = projectID
        item["revoked"] = revoked
        item["error"] = startupFailure
        var candidate = manifest
        if previewWithoutStorage { candidate["permissions"] = [] as [String] }
        if ["pending", "staging", "rejected"].contains(state) { item["candidate"] = ["version": 2, "manifest": candidate] }
        func neighbor(_ revision: UInt64) -> Object {
            var definition = manifest
            definition["id"] = "other"
            return ["id": "other", "revision": revision, "generation": 1, "enabled": otherEnabled,
                    "state": "active", "active": ["version": 1, "manifest": definition],
                    "placements": ["widget"], "shared": true, "grants": grants]
        }
        let value: Any
        switch kind {
        case "catalog":
            if brokenCatalog {
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                    "value": ["ok": false, "error": "Catalog unavailable"]])
            }
            var items: [Object] = deleted ? [] : [item]
            if let otherRevision { items.append(neighbor(otherRevision)) }
            value = ["revision": otherRevision ?? revision ?? 0, "items": items] as Object
        case "mount":
            let preview = try #require(input["preview"] as? Bool)
            if documentRevision != nil, input["id"] as? String == "other", let otherRevision {
                var other = manifest
                other["id"] = "other"
                value = ["token": liveToken, "id": "other", "version": 1, "revision": otherRevision,
                         "generation": 1, "preview": false, "manifest": other,
                         "html": "<p>Other</p>", "grants": grants] as Object
                break
            }
            #expect(input["id"] as? String == "clock")
            #expect(input["revision"] as? UInt64 == revision)
            #expect(["widget", "window"].contains(input["surface"] as? String ?? ""))
            value = ["token": preview ? previewToken : liveToken, "id": "clock", "version": preview ? 2 : activeVersion,
                     "revision": revision ?? 0, "generation": storageGeneration, "preview": preview, "manifest": preview ? candidate : manifest,
                     "html": "<p>Clock</p>", "grants": preview ? (previewWithoutStorage ? [] : ["storage"]) : grants] as Object
        case "preview_result":
            #expect(input["token"] as? String == previewToken)
            let ok = try #require(input["ok"] as? Bool)
            results.append(ok)
            state = ok ? "active" : "failed"
            if ok {
                activeVersion = 2
                liveVerified = false
                storageGeneration += 1
            }
            value = item
        case "call":
            if previewWithoutStorage, input["token"] as? String == previewToken {
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                    "value": ["ok": false, "error": "Permission denied"]])
            }
            let args = try #require(input["args_json"] as? String)
            if input["method"] as? String == "storage.write" {
                guard enabled else {
                    return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                        "value": ["ok": false, "error": "Permission revoked"]])
                }
                if let documentRevision {
                    let raw = try #require(JSONSerialization.jsonObject(with: Data(args.utf8)) as? Object)
                    guard raw["expected_revision"] as? UInt64 == documentRevision else {
                        if holdNext { holdNext = false; await withCheckedContinuation { held = $0 } }
                        return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                            "value": ["ok": false, "error": "Widget changed. Refresh and try again."]])
                    }
                    self.documentRevision = documentRevision + 1
                }
                saved.append(args)
            }
            lastArgs = args
            #expect(input["token"] as? String == liveToken || input["method"] as? String == "storage.read")
            value = ["result_json": documentRevision.map { #"{"revision":\#($0),"value":null}"# } ?? args]
        case "manage":
            let change = try #require(input["request"] as? Object)
            if change["id"] as? String == "other", let revision = otherRevision {
                #expect(change["op"] as? String == "disable")
                #expect(change["expected_revision"] as? UInt64 == revision)
                otherEnabled = false
                otherRevision = revision + 1
                value = neighbor(revision + 1)
                break
            }
            #expect(change["id"] as? String == "clock")
            #expect(change["expected_revision"] as? UInt64 == revision)
            switch change["op"] as? String {
            case "select_project":
                #expect(change["version"] as? Int == activeVersion)
                #expect(change["project_id"] as? String == "p")
                #expect(change["grants"] == nil)
                projectID = "p"
                item["project_id"] = projectID
                grants.append("git.changes")
                item["grants"] = grants
                storageGeneration += 1
            case "restore":
                #expect(change["version"] as? Int == activeVersion)
                #expect(change["project_id"] == nil && change["grants"] == nil)
                revoked = nil
                item["revoked"] = nil
                grants.append("window.open")
                item["grants"] = grants
                storageGeneration += 1
            case "rollback":
                #expect(change["version"] as? Int == 2)
                state = "staging"
                item["state"] = state
                item["candidate"] = ["version": 2, "manifest": candidate]
            case "revoke":
                grants = ["storage"]
                item["grants"] = grants
                storageGeneration += 1
            case "place":
                placements = try #require(change["placements"] as? [String])
                storageGeneration += 1
                item["placements"] = placements
            case "disable":
                enabled = false
                storageGeneration += 1
                item["enabled"] = false
            case "remove":
                deleted = true
            default: throw NativeHostError.invalidFrame
            }
            revision = (revision ?? 0) + 1
            item["revision"] = revision
            item["generation"] = storageGeneration
            if deleted { value = NSNull() } else { value = item }
        case "runtime_error":
            if staleReports > 0 {
                staleReports -= 1
                turn += 1
                return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "error", "id": id,
                    "code": "stale_target", "message": "Turn changed"])
            }
            if !liveVerified {
                state = "failed"
                startupFailure = "Widget startup failed. Restored the previous version."
                activeVersion = 1
                storageGeneration += 1
                liveVerified = true
            }
            value = NSNull()
        case "live_ready":
            #expect(input["token"] as? String == liveToken)
            liveVerified = true
            value = NSNull()
        default: throw NativeHostError.invalidFrame
        }
        if interruption == .afterReceipt || (interruption == .lostReceipt && busy) {
            turn += 1
            busy = false
            cursor += 1
            projectionHeld = true
            observe(.changed(owner: "fixture", cursor: UInt64(cursor)))
        }
        if interruption == .missingValue {
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                "value": ["ok": true]])
        }
        if interruption == .lostReceipt {
            // Simulate a committed operation whose result is unreadable.
            return try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                "value": ["ok": true, "value": "invalid receipt"]])
        }
        let reply = try JSONSerialization.data(withJSONObject: ["v": 1, "type": "settings", "id": id,
                                                                   "value": ["ok": true, "value": value]])
        if holdNext { holdNext = false; await withCheckedContinuation { held = $0 } }
        else if delayedReads > 0 && (kind == "call" || kind == "catalog") {
            delayedReads -= 1
            await withCheckedContinuation { readHolds.append($0) }
        }
        return reply
    }
}

@MainActor
struct WidgetExtensionClientTests {
    private func eventually(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await predicate()) {
            if ContinuousClock.now > deadline { throw NativeHostError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func rpc(_ method: String, _ args: String = "{}") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["method": method, "args_json": args])
    }

    @Test func liveBoardKeepsComposerAndHTMLAccessible() async throws {
        // Model a visible canvas for mounting without activating a real window.
        final class BoardWindow: NSWindow {
            override var occlusionState: NSWindow.OcclusionState { .visible }
            override var canBecomeKey: Bool { false }
        }
        let peer = ExtensionPeer()
        await peer.update(1)
        let name = "WidgetComposer." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appending(path: name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let host = NativeHostStore(home: root.appending(path: "Workspace"), transport: peer)
        let delivery = Notices.Delivery(available: false, authorize: { false }, add: { _ in }, remove: { _ in })
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults, noticeDelivery: delivery,
                                  updates: HomebrewUpdateStore(tap: nil))
        await host.refresh()
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true)
            .environment(\.scenePhase, .active)
            .transaction { $0.disablesAnimations = true }
        _ = NSApplication.shared
        let bounds = NSRect(x: 0, y: 0, width: 1024, height: 624)
        let window = BoardWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        let view = NSHostingView(rootView: shell)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = view
        view.frame = bounds
        window.orderBack(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        func find<T: NSView>(_ type: T.Type, in parent: NSView, matching: (T) -> Bool) -> T? {
            if let node = parent as? T, matching(node) { return node }
            for child in parent.subviews {
                if let node = find(type, in: child, matching: matching) { return node }
            }
            return nil
        }
        try await eventually {
            view.layoutSubtreeIfNeeded()
            return find(WidgetViewport.self, in: view) { !$0.regions.isEmpty } != nil
        }
        try await eventually { await peer.calls.contains("live_ready") }
        let viewport = try #require(find(WidgetViewport.self, in: view) { !$0.regions.isEmpty })
        let editor = try #require(find(NSTextView.self, in: view) { $0.accessibilityIdentifier() == "chat-composer" })
        let rect = editor.accessibilityFrame()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let local = viewport.convert(window.convertPoint(fromScreen: center), from: nil)
        #expect(viewport.bounds.contains(local))
        #expect(!viewport.regions.contains { $0.contains(local) })
        // The native pointer alone can reach the editor even when the AX hit
        // is intercepted by the transparent portion of the shared browser.
        #expect(view.accessibilityHitTest(center) as AnyObject? === editor)
        #expect(window.accessibilityHitTest(center) as AnyObject? === editor)
        let region = try #require(viewport.regions.first)
        let screen = window.convertToScreen(viewport.convert(region, to: nil))
        let html = CGPoint(x: screen.midX, y: screen.midY)
        let browser = try #require(viewport.subviews.first)
        #expect(view.accessibilityHitTest(html) as AnyObject? === browser)
    }

    @Test func nestedReadClassificationAndUntrustedArguments() throws {
        func read(_ action: String, _ method: String = "") throws -> Bool {
            let bytes = try JSONSerialization.data(withJSONObject: ["op": "settings", "action": [
                "kind": "widgets", "request": ["action": action, "method": method]
            ]])
            return HostOperation(nil, ordinary: 15, request: bytes).readOnly
        }
        #expect(try read("catalog"))
        #expect(try read("call", "storage.read"))
        #expect(try read("call", "data.read"))
        #expect(try !read("call", "storage.write"))
        #expect(try !read("manage", "storage.read"))
        #expect(try !read("mount"))
        let tooDeep = "{\"value\":" + String(repeating: "[", count: 25) + "0" + String(repeating: "]", count: 25) + "}"
        #expect(throws: NativeHostError.tooLarge) { try WidgetExtensionRPC.parse(rpc("storage.write", tooDeep)) }
        #expect(throws: NativeHostError.tooLarge) { try WidgetExtensionRPC.parse(Data(count: 257 * 1024 + 1)) }
        #expect(throws: NativeHostError.invalidFrame) { try WidgetExtensionRPC.parse(rpc("storage.write", "[]")) }
    }

    @Test func revisionOnlyRefreshAndLateResponseAfterIdentityChange() async throws {
        let peer = ExtensionPeer()
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        #expect(!registry.available)
        await peer.update(0)
        await host.refresh()
        #expect(registry.available)
        #expect(await peer.calls.isEmpty)
        await peer.update(1)
        await host.refresh()
        try await eventually { registry.items.count == 1 }
        await peer.changeTurn()
        await host.refresh()
        #expect(await peer.calls == ["catalog"])
        let item = try #require(registry.items.first)
        #expect(item.mounted(on: "expanded") && item.mounted(on: "window"))
        #expect(!item.mounted(on: "chat"))
        let session = try await registry.mount(item, on: "widget")
        await peer.delay()
        let read = Task { try await session.request(rpc("storage.read")) }
        try await eventually { await peer.held != nil }
        await peer.update(2, generation: 2)
        await host.refresh()
        await peer.resume()
        await #expect(throws: NativeHostError.stale) { try await read.value }
        #expect(!session.current)
        try await eventually { registry.items.first?.revision == 2 }
        await registry.perform(.disable, on: item)
        #expect(await !peer.calls.contains("manage"))
    }

    @Test func automaticPreviewRequiresVisibilityAndReadiness() async throws {
        let peer = ExtensionPeer()
        await peer.update(3)
        let host = NativeHostStore(transport: peer)
        var initialized = false
        let registry = WidgetExtensionRegistry { session async throws in
            #expect(session.preview)
            #expect(session.html == "<p>Clock</p>")
            await #expect(throws: NativeHostError.stale) { try await session.request(rpc("storage.write")) }
            #expect(try await session.request(rpc("storage.read")) == Data("{}".utf8))
            if initialized { try await session.ready() }
            session.disposed()
        }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { registry.items.first?.state == "active" }
        #expect(await peer.calls == ["catalog"])
        let prior = try await registry.mount(try #require(registry.items.first), on: "widget")
        registry.workspaceVisible(false)
        await peer.update(4, "staging")
        await host.refresh()
        try await eventually { registry.items.first?.state == "staging" }
        #expect(await peer.results.isEmpty)
        registry.workspaceVisible(true)
        try await eventually { registry.items.first?.state == "failed" }
        #expect(prior.current)
        #expect(await peer.results == [false])
        initialized = true
        await peer.update(5, "staging")
        await host.refresh()
        try await eventually { await peer.results == [false, true] }
        prior.disposed()
    }

    @Test func storagePreservesOpaqueJSONAndQuitFence() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        let gate = WidgetHandoff()
        registry.bind(host, handoff: gate) { true }
        await host.refresh()
        try await eventually { !registry.items.isEmpty }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await session.ready()
        let args = #"{"expected_revision":0,"value":{"CaseID":"[]\"{}","price":0.0000000000000000000001234}}"#
        await peer.delay()
        let write = Task { try await session.request(rpc("storage.write", args)) }
        try await eventually { await peer.held != nil }
        #expect(gate.extensionWrites == 1)
        await #expect(throws: UpdateIssue.self) { try await gate.requestUpdate { true } }
        await peer.resume()
        #expect(try await write.value == Data(args.utf8))
        #expect(await peer.lastArgs == args)
        #expect(gate.extensionWrites == 0)
        await #expect(throws: NativeHostError.invalidFrame) { try await session.request(rpc("manage")) }
        session.failed()
        session.disposed()
        try await eventually { await peer.calls.suffix(2) == ["runtime_error", "catalog"] }
        #expect(await peer.calls == ["catalog", "mount", "live_ready", "call", "runtime_error", "catalog"])
    }

    @Test func builtInReadsExplainMissingDeclarationsWithoutCallingHost() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { !registry.items.isEmpty }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await session.ready()
        for name in WidgetMissingPermission.allCases {
            let bytes = try rpc("data.read", #"{"name":"\#(name.rawValue)"}"#)
            await #expect(throws: name) { try await session.request(bytes) }
            let message = WidgetFrameMessage.missingPermission(name)
            #expect(message.contains(name.rawValue) && message.contains("manifest permissions"))
        }
        #expect(await peer.calls == ["catalog", "mount", "live_ready"])
        #expect(WidgetMissingPermission(rawValue: "private.account") == nil)
        #expect(WidgetFrameMessage.reviewDelayed(.init(seconds: 1)).contains("1 second."))
        #expect(WidgetFrameMessage.reviewDelayed(.init(seconds: 30)).contains("30 seconds."))
        session.disposed()
    }

    @Test func nativeReviewRevalidatesOnceAndThrottlesRepeatedRequests() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { !registry.items.isEmpty }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await session.ready()
        let bytes = try rpc("agent.draft", #"{"text":"review"}"#)
        let draft = Task { try await session.request(bytes) }
        try await eventually { registry.proposal != nil }
        let proposal = try #require(registry.proposal)
        #expect(proposal.text == "review")
        await #expect(throws: NativeHostError.overloaded) { try await session.request(bytes) }
        var applied = 0
        let accepted = await registry.resolve(proposal, accepted: true) { applied += 1; return true }
        #expect(accepted)
        #expect(try await draft.value == Data(#"{"accepted":true}"#.utf8))
        #expect(await !registry.resolve(proposal, accepted: true))
        #expect(applied == 1)
        #expect(await peer.calls == ["catalog", "mount", "live_ready", "call", "call"])
        await #expect(throws: WidgetReviewDelay.self) { try await session.request(bytes) }
        session.disposed()
    }

    @Test func teardownWhileReviewingRejectsEffect() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { !registry.items.isEmpty }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await session.ready()
        let bytes = try rpc("agent.draft", #"{"text":"review"}"#)
        let other = Task { try await session.request(bytes) }
        try await eventually { registry.proposal != nil }
        let stale = try #require(registry.proposal)
        session.disposed()
        #expect(await !registry.resolve(stale, accepted: true))
        await #expect(throws: NativeHostError.stale) { try await other.value }
        #expect(registry.proposal == nil)
    }

    @Test func hidingDuringPreviewIgnoresLateReadinessAndReleasesTheToken() async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        let host = NativeHostStore(transport: peer)
        var held: CheckedContinuation<Void, Never>?
        var count = 0
        let registry = WidgetExtensionRegistry { session async throws in
            count += 1
            if count == 1 { await withCheckedContinuation { held = $0 } }
            try await session.ready()
        }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { held != nil }
        registry.workspaceVisible(false)
        held?.resume()
        try await eventually { await peer.calls.contains("release_widget_mount") }
        #expect(await peer.results.isEmpty)
        #expect(count == 1)
        registry.workspaceVisible(true)
        try await eventually { await peer.results == [true] }
        #expect(count == 2)
    }

    @Test func resizeAndStagedUpdatePreserveOneSessionUntilHidden() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { !registry.items.isEmpty }
        let pool = WidgetExtensionPool()
        let slot = WidgetExtensionSlot(id: "clock", frame: CGRect(x: 5, y: 10, width: 100, height: 90), placement: "widget")
        let plan = WidgetExtensionPool.Plan([slot], in: registry)
        pool.update(plan, in: registry)
        try await eventually { !pool.mounts(for: [slot], plan: plan).isEmpty }
        let session = try #require(pool.mounts(for: [slot], plan: plan).first?.session as? WidgetExtensionSession)
        await peer.update(2, "pending")
        await host.refresh()
        try await eventually { registry.items.first?.revision == 2 }
        let resized = WidgetExtensionSlot(id: slot.id, frame: slot.frame.insetBy(dx: 10.5, dy: 2.5), placement: "widget")
        let next = WidgetExtensionPool.Plan([resized], in: registry)
        #expect(next == plan)
        pool.update(next, in: registry)
        let mounted = try #require(pool.mounts(for: [resized], plan: next).first)
        #expect(mounted.frame == resized.frame)
        #expect((mounted.session as? WidgetExtensionSession) === session)
        pool.update(.init([], in: registry), in: registry)
        #expect(!session.current)
        try await eventually { await peer.calls.last == "release_widget_mount" }
        #expect(await peer.calls == ["catalog", "mount", "catalog", "release_widget_mount"])
    }

    @Test func lateMountAndFailedRendererNeedExplicitRetry() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { !registry.items.isEmpty }
        let pool = WidgetExtensionPool()
        let slot = WidgetExtensionSlot(id: "clock", frame: CGRect(x: 5, y: 10, width: 100, height: 90), placement: "widget")
        let plan = WidgetExtensionPool.Plan([slot], in: registry)
        await peer.delay()
        pool.update(plan, in: registry)
        try await eventually { await peer.held != nil }
        pool.stop()
        await peer.resume()
        try await eventually { await peer.calls.last == "release_widget_mount" }
        #expect(pool.mounts(for: [slot], plan: plan).isEmpty)
        pool.update(plan, in: registry)
        try await eventually { !pool.mounts(for: [slot], plan: plan).isEmpty }
        let session = try #require(pool.mounts(for: [slot], plan: plan).first?.session as? WidgetExtensionSession)
        session.failed()
        try await eventually { pool.failed.contains(slot.id) }
        pool.update(plan, in: registry)
        try await eventually { await peer.calls.suffix(2) == ["runtime_error", "catalog"] }
        #expect(await peer.calls == ["catalog", "mount", "release_widget_mount", "mount", "runtime_error", "catalog"])
        pool.retry(slot.id, in: registry)
        try await eventually { !pool.mounts(for: [slot], plan: plan).isEmpty }
        #expect(!pool.failed.contains(slot.id))
        pool.stop()
    }

    @Test func managementChangesUseOnlyTheActiveReleaseAndExactRevision() throws {
        let bytes = Data(#"""
        {"id":"clock","revision":8,"generation":3,"enabled":true,"state":"staging","previous":1,"revoked":true,
         "grants":[],"placements":[],"project_id":"p","shared":true,
         "active":{"version":3,"manifest":{"id":"clock","name":"Clock","sdkVersion":1,"surfaces":["widget"],
         "permissions":["storage","git.changes","window.open"]}},
         "candidate":{"version":4,"manifest":{"id":"clock","name":"Clock","sdkVersion":1,"surfaces":["widget"],
         "permissions":["public.weather","git.changes"],"sources":[{"name":"public.weather","url":"https://example.org/report"}]}}}
        """#.utf8)
        let item = try JSONDecoder().decode(WidgetExtensionItem.self, from: bytes)
        #expect(item.name == "Clock" && !item.mounted(on: "widget"))
        #expect(item.projectID == "p" && item.shared)
        #expect(item.candidate?.manifest.sources?.first?.url == "https://example.org/report")
        let project = NativeProject(id: "p", name: "Project", path: "/fixture")
        let change = try WidgetExtensionAction.selectProject(project).change(for: item)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let wire = try #require(JSONSerialization.jsonObject(with: encoder.encode(change)) as? [String: Any])
        #expect(wire["project_id"] as? String == "p")
        #expect(wire["expected_revision"] as? UInt64 == 8)
        #expect(wire["version"] as? UInt64 == 3)
        #expect(wire["op"] as? String == "select_project")
        #expect(Set(wire.keys) == ["id", "op", "project_id", "expected_revision", "version"])
        let restore = try WidgetExtensionAction.restore.change(for: item)
        let restored = try #require(JSONSerialization.jsonObject(with: encoder.encode(restore)) as? [String: Any])
        #expect(Set(restored.keys) == ["id", "op", "expected_revision", "version"])
        #expect(restore.op == "restore" && restore.expectedRevision == 8 && restore.version == 3)
        #expect(try WidgetExtensionAction.rollback.change(for: item).version == 1)
        #expect(try WidgetExtensionAction.place(["sidebar"]).change(for: item).placements == ["sidebar"])
        let simple: [WidgetExtensionAction] = [.disable, .enable, .revoke, .remove]
        let operations = try simple.map { try $0.change(for: item).op }
        #expect(operations == ["disable", "enable", "revoke", "remove"])
    }

    @Test func projectSelectionRequiresTheExactRegisteredProjectAndDeclaredGitPermission() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let original = try #require(registry.items.first)
        let differentPath = NativeProject(id: "p", name: "Project", path: "/other")
        #expect(throws: NativeHostError.stale) { try WidgetExtensionAction.selectProject(differentPath).change(for: original) }
        #expect(throws: NativeHostError.stale) { try WidgetExtensionAction.restore.change(for: original) }
        await peer.allowBinding()
        await peer.update(2)
        await host.refresh()
        try await eventually { registry.items.first?.revision == 2 }
        let current = try #require(registry.items.first)
        #expect(await !registry.perform(.selectProject(differentPath), on: current))
        #expect(await !peer.calls.contains("manage"))
        let project = try #require(host.snapshot?.projects.first)
        #expect(await registry.perform(.selectProject(project), on: current))
        let bound = try #require(registry.items.first)
        #expect(bound.projectID == "p" && bound.revoked == true)
        #expect(bound.grants.contains("git.changes") && !bound.grants.contains("window.open"))
        #expect(await !registry.perform(.restore, on: current))
        #expect(await registry.perform(.restore, on: bound))
        let restored = try #require(registry.items.first)
        #expect(restored.projectID == "p" && restored.revoked == nil && restored.grants.contains("window.open"))
        #expect(await peer.calls.filter { $0 == "manage" }.count == 2)
    }

    @Test func supersededCatalogNeverLaunchesAnObsoletePreview() async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        await peer.delay()
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry { _ in Issue.record("Obsolete preview launched") }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { await peer.held != nil }
        await peer.update(2, "pending")
        await host.refresh()
        await peer.update(3, "active")
        await host.refresh()
        await peer.resume()
        try await eventually { registry.items.first?.revision == 3 }
        #expect(await peer.calls == ["catalog", "catalog"])
        #expect(registry.error == nil)
    }

    @Test func nativeRefusalStopsTheCallWithoutRemountingOrReauthorizing() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { !registry.items.isEmpty }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await session.ready()
        let bytes = try rpc("agent.draft", #"{"text":"review"}"#)
        let draft = Task { try await session.request(bytes) }
        try await eventually { registry.proposal != nil }
        let proposal = try #require(registry.proposal)
        let result = await registry.resolve(proposal, accepted: false) { Issue.record("Unexpected effect"); return true }
        #expect(!result)
        #expect(try await draft.value == Data(#"{"accepted":false}"#.utf8))
        do {
            _ = try await session.request(bytes)
            Issue.record("A declined action should enter cooldown")
        } catch let delay as WidgetReviewDelay {
            #expect((1...30).contains(delay.seconds))
        }
        #expect(await peer.calls == ["catalog", "mount", "live_ready", "call"])
        session.disposed()
    }

    @Test func verifiedAbsenceAndPlacementWaitForTheCorrectCatalog() async throws {
        let peer = ExtensionPeer()
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await peer.update(1)
        await peer.delay()
        await host.refresh()
        try await eventually { await peer.held != nil }
        #expect(registry.available && !registry.catalogLoaded && registry.items.isEmpty)
        await peer.resume()
        try await eventually { registry.catalogLoaded }
        let original = try #require(registry.items.first)
        await peer.delay()
        let older = Task { await registry.refresh() }
        try await eventually { await peer.held != nil }
        await peer.holdReads(1)
        let placement = Task { await registry.perform(.place(["widget", "inspector"]), on: original) }
        try await eventually { registry.items.first?.mounted(on: "inspector") == true }
        #expect(!registry.catalogLoaded && registry.busy.contains(original.id))
        await peer.resume()
        try await eventually { await peer.readHolds.count == 1 }
        #expect(!registry.catalogLoaded && registry.busy.contains(original.id))
        #expect(registry.items.first?.mounted(on: "inspector") == true)
        await peer.resumeReads()
        await older.value
        #expect(await placement.value)
        #expect(registry.catalogLoaded && registry.busy.isEmpty)
        #expect(registry.items.first?.mounted(on: "inspector") == true)
        #expect(await peer.calls == ["catalog", "catalog", "manage", "catalog"])
    }

    @Test func removalAndFailedRefreshCannotExposePriorData() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let original = try #require(registry.items.first)
        let live = try await registry.mount(original, on: "widget")
        await peer.holdReads(1)
        let disable = Task { await registry.perform(.disable, on: original) }
        try await eventually { await peer.readHolds.count == 1 }
        #expect(!live.current && registry.items.first?.enabled == false)
        #expect(!registry.catalogLoaded)
        await peer.resumeReads()
        #expect(await disable.value)
        let disabled = try #require(registry.items.first)
        await peer.configure(enabled: false, brokenCatalog: true)
        #expect(await !registry.perform(.remove, on: disabled))
        #expect(registry.items.isEmpty && !registry.catalogLoaded && registry.error != nil)
        await peer.configure(enabled: false)
        await registry.refresh()
        #expect(registry.catalogLoaded && registry.items.isEmpty && registry.error == nil)
        live.disposed()
    }

    @Test func ownerChangeInvalidatesPlacementReceipt() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let item = try #require(registry.items.first)
        let binding = registry.binding
        await peer.delay()
        let placement = Task { await registry.perform(.place(["widget", "inspector"]), on: item) }
        try await eventually { await peer.held != nil }
        await peer.update(3, generation: 2)
        await host.refresh()
        await peer.resume()
        #expect(await !placement.value)
        #expect(registry.binding != binding)
        try await eventually { registry.catalogLoaded && registry.items.first?.revision == 3 }
        #expect(registry.busy.isEmpty)
    }

    @Test func startupFailureHasAnExplicitRecoveryPath() async throws {
        let peer = ExtensionPeer()
        await peer.update(0)
        await peer.configure(startupError: "Widget catalog unavailable", brokenCatalog: true)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        #expect(registry.available && !registry.catalogLoaded)
        #expect(registry.error == "Widget catalog unavailable")
        await registry.refresh()
        #expect(!registry.catalogLoaded && registry.error != nil)
        await peer.update(1)
        await peer.configure()
        await registry.refresh()
        #expect(registry.catalogLoaded && registry.error == nil && registry.items.count == 1)
    }

    @Test func queuedSaveAlreadyBlocksUpdateAndQuit() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        let handoff = WidgetHandoff()
        registry.bind(host, handoff: handoff) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await session.ready()
        let read = try rpc("storage.read")
        await peer.holdReads(6)
        let reads = (0..<6).map { _ in Task { try await session.request(read) } }
        try await eventually { await peer.readHolds.count == 6 }
        let write = Task { try await session.request(rpc("storage.write", #"{"expected_revision":0,"value":1}"#)) }
        try await eventually { handoff.extensionWrites == 1 }
        #expect(await peer.calls.filter { $0 == "call" }.count == 6)
        await #expect(throws: UpdateIssue.self) { try await handoff.requestUpdate { true } }
        let reply = handoff.requestQuit { Issue.record("Unexpected shutdown during save"); return .terminateNow }
        #expect(reply == .terminateCancel)
        await peer.resumeReads()
        for task in reads { _ = try await task.value }
        _ = try await write.value
        #expect(handoff.extensionWrites == 0)
        #expect(await peer.calls.filter { $0 == "call" }.count == 7)
        session.disposed()
    }

    @Test func disabledCandidateSleepsAndLiveFailureRestoresTheVerifiedRelease() async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        await peer.configure(enabled: false)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry { session async throws in try await session.ready() }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let disabled = try #require(registry.items.first)
        await #expect(throws: NativeHostError.stale) { try await registry.mount(disabled, on: "widget", preview: true) }
        #expect(await peer.calls == ["catalog"])
        await peer.configure()
        await peer.update(2, "staging")
        await host.refresh()
        try await eventually { registry.items.first?.version == 2 }
        let live = try await registry.mount(try #require(registry.items.first), on: "widget")
        for method in ["agent.draft", "storage.write", "data.read", "window.open"] {
            await #expect(throws: NativeHostError.stale) { try await live.request(rpc(method)) }
        }
        #expect(try await live.request(rpc("storage.read")) == Data("{}".utf8))
        live.failed()
        try await eventually { registry.items.first?.version == 1 }
        #expect(await !peer.calls.contains("live_ready"))
        await peer.update(3, "staging")
        await host.refresh()
        try await eventually { registry.items.first?.version == 2 }
        let working = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await working.ready()
        await #expect(throws: NativeHostError.stale) { try await working.ready() }
        working.failed()
        try await eventually { await peer.calls.suffix(3) == ["live_ready", "runtime_error", "catalog"] }
        #expect(registry.items.first?.version == 2)
        #expect(await peer.activeVersion == 2)
    }

    @Test func escapedDocumentStaysWithinTheDistinctWireBudgets() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await session.ready()
        let document = String(repeating: "\"", count: 44 * 1024)
        let args = String(decoding: try JSONSerialization.data(withJSONObject: ["expected_revision": 0, "value": document]),
                          as: UTF8.self)
        let request = try rpc("storage.write", args)
        #expect(args.utf8.count < 96 * 1024)
        #expect(request.count > 128 * 1024)
        #expect(try await session.request(request) == Data(args.utf8))
        let tooLarge = "{\"value\":\"" + String(repeating: "x", count: 128 * 1024) + "\"}"
        await #expect(throws: NativeHostError.tooLarge) { try await session.request(rpc("storage.write", tooLarge)) }
        session.disposed()
    }

    @Test func wakeDropsOnlyCurrentViewerAndRefreshesBinding() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let old = try await registry.mount(try #require(registry.items.first), on: "widget")
        #expect(host.hasWidgetMounts)
        await host.revalidateAfterWake()
        try await eventually { registry.catalogLoaded && registry.binding != old.binding }
        #expect(!old.current && !host.hasWidgetMounts)
        let new = try await registry.mount(try #require(registry.items.first), on: "widget")
        #expect(new.current)
        await host.releaseWidgetViewer()
        await host.releaseWidgetViewer()
        #expect(!host.hasWidgetMounts)
        #expect(await peer.calls == ["catalog", "mount", "release_widget_viewer", "catalog", "mount", "release_widget_viewer"])
        new.disposed()
    }

    @Test func staleProjectChoiceLeavesAnActiveWidgetAndOtherCapabilitiesUsable() async throws {
        let peer = ExtensionPeer()
        await peer.allowBinding()
        await peer.update(8)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let item = try #require(registry.items.first)
        let session = try await registry.mount(item, on: "widget")
        defer { session.disposed() }
        try await session.ready()
        let stale = NativeProject(id: "p", name: "Project", path: "/moved")
        #expect(await !registry.perform(.selectProject(stale), on: item))
        #expect(session.current && registry.items == [item] && registry.busy.isEmpty)
        #expect(try await session.request(rpc("storage.read")) == Data("{}".utf8))
        #expect(await !peer.calls.contains("manage"))
        let project = try #require(host.snapshot?.projects.first)
        #expect(await registry.perform(.selectProject(project), on: item))
        #expect(registry.items.first?.projectID == project.id)
        #expect(await !registry.perform(.selectProject(project), on: item))
        #expect(await peer.calls.filter { $0 == "manage" }.count == 1)
    }

    @Test func unrelatedCatalogReadRetainsWindowInputReviewAndBoardUntilInvalidated() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let item = try #require(registry.items.first)
        let destination = WidgetDestination(home: "root", session: "primary", id: item.id, placement: .window)
        func state(_ available: Bool = true, session: String = "primary") -> WidgetWindowState {
            WidgetWindowState(destination: destination, available: available, home: "root",
                              session: session, registry: registry)
        }
        let board = WidgetExtensionPool(), window = WidgetExtensionPool()
        func active(_ pool: WidgetExtensionPool, _ placement: String) -> WidgetExtensionSession? {
            let slot = WidgetExtensionSlot(id: item.id, frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                           placement: placement)
            let plan = WidgetExtensionPool.Plan([slot], in: registry)
            pool.update(plan, in: registry)
            return pool.mounts(for: [slot], plan: plan).first?.session as? WidgetExtensionSession
        }
        try await eventually { active(window, "window") != nil && active(board, "widget") != nil }
        let editor = try #require(active(window, "window"))
        let tile = try #require(active(board, "widget"))
        try await editor.ready()
        let draft = Task { try await editor.request(rpc("agent.draft", #"{"text":"unsent text"}"#)) }
        try await eventually { registry.proposal != nil }
        let proposal = try #require(registry.proposal)
        await peer.stageOther()
        await peer.holdReads(1)
        await host.refresh()
        try await eventually { await peer.readHolds.count == 1 }
        #expect(!registry.catalogLoaded)
        #expect(state() == .visible(item))
        #expect(state(false) == .waiting)
        #expect(state(session: "other") == .waiting)
        #expect(active(window, "window") === editor && active(board, "widget") === tile)
        #expect(registry.proposal == proposal)
        await peer.resumeReads()
        try await eventually { registry.catalogLoaded && registry.items.count == 2 }
        #expect(active(window, "window") === editor && active(board, "widget") === tile)
        #expect(registry.proposal == proposal)
        await peer.configure(brokenCatalog: true)
        await registry.refresh()
        #expect(state() == .waiting)
        #expect(!editor.current && !tile.current && registry.proposal == nil)
        await #expect(throws: NativeHostError.stale) { try await draft.value }
        board.stop()
        window.stop()
    }

    @Test func disappearanceDuringTurnChangeReleasesOnlyThisViewerToken() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        await peer.changeTurn()
        await peer.rejectNext(releases: 1)
        session.disposed()
        session.disposed()
        try await eventually { await peer.calls.count == 4 }
        #expect(await peer.calls == ["catalog", "mount", "release_widget_mount", "release_widget_mount"])
        #expect(registry.error == nil)
    }

    @Test func startupFailureSurvivesAnExplicitStaleTurnRejection() async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry { session async throws in try await session.ready() }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { registry.items.first?.version == 2 }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        await peer.rejectNext(reports: 1)
        session.failed()
        try await eventually { registry.items.first?.version == 1 }
        #expect(await peer.calls.suffix(3) == ["runtime_error", "runtime_error", "catalog"])
        #expect(await peer.activeVersion == 1)
    }

    @Test(arguments: ["healthy", "other", "save"])
    func authorRecoveryRetiresOnlyTheConfirmedStop(_ remaining: String) async throws {
        let peer = ExtensionPeer()
        await peer.serveDocument()
        await peer.update(1, "staging")
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry { session in try await session.ready() }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { registry.items.first?.version == 2 }
        let live = try await registry.mount(try #require(registry.items.first), on: "widget")
        live.failed()
        try await eventually { registry.catalogLoaded && registry.items.first?.version == 1 }
        let stopped = "A widget stopped responding. Check its status in Settings."
        #expect(registry.items.first?.error != nil)
        #expect(registry.error == stopped)

        // A new candidate erases the per-item error before it is known to work.
        registry.workspaceVisible(false)
        await peer.update(2, "staging")
        await peer.stageOther()
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.items.count == 2 }
        #expect(registry.items.first?.error == nil)
        #expect(registry.error == stopped)
        if remaining == "other" {
            let other = try await registry.mount(try #require(registry.items.last), on: "widget")
            try await other.ready()
            await peer.holdReads(1)
            other.failed()
            try await eventually { await peer.readHolds.count == 1 }
            await peer.resumeReads()
            try await eventually { registry.catalogLoaded }
        } else if remaining == "save" {
            registry.unconfirmedSave(in: try #require(registry.binding))
        }

        // The author activates a replacement without manual Refresh or Manage.
        registry.workspaceVisible(true)
        try await eventually { registry.catalogLoaded && registry.items.first?.version == 2 }
        #expect(await peer.results == [true, true])
        switch remaining {
        case "other": #expect(registry.error == stopped)
        case "save": #expect(registry.error?.contains("save") == true)
        default: #expect(registry.error == nil)
        }
    }

    @Test func editingAnotherWidgetDoesNotDismissAConfirmedStop() async throws {
        let (peer, host, registry, item) = try await documentPeers()
        await peer.stageOther()
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.items.count == 2 }
        let other = try #require(registry.items.last)
        let live = try await registry.mount(item, on: "widget")
        try await live.ready()
        live.failed()
        try await eventually { registry.catalogLoaded && registry.error != nil }
        #expect(await registry.perform(.disable, on: other))
        #expect(registry.error?.contains("stopped responding") == true)
        #expect(await registry.perform(.remove, on: item))
        #expect(registry.error == nil)
    }

    @Test func rejectedRecoveryStopsRetryingAndFallsBackToReleaseOnly() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let session = try await registry.mount(try #require(registry.items.first), on: "widget")
        await peer.rejectNext(reports: 10)
        session.failed()
        try await eventually { await peer.calls.contains("release_widget_mount") }
        #expect(await peer.calls.filter { $0 == "runtime_error" }.count == 3)
        #expect(registry.error?.contains("confirm recovery") == true)
    }

    @Test func staleFailureCanOnlyReleaseAfterScopeChange() async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let old = try await registry.mount(try #require(registry.items.first), on: "widget")
        await peer.update(2, generation: 2)
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.binding != old.binding }
        old.failed()
        try await eventually { await peer.calls.last == "release_widget_mount" }
        #expect(await !peer.calls.contains("runtime_error"))
        #expect(registry.error == nil)
    }

    @Test(arguments: ["hide", "revoke", "reconnect"])
    func disappearingSessionDrainsOnlyAuthorizedSaves(_ change: String) async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        let handoff = WidgetHandoff()
        registry.bind(host, handoff: handoff) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let item = try #require(registry.items.first)
        let session = try await registry.mount(item, on: "window")
        try await session.ready()
        let read = try rpc("storage.read")
        await peer.holdReads(6)
        let reads = (0..<6).map { _ in Task { try await session.request(read) } }
        try await eventually { await peer.readHolds.count == 6 }
        let args = #"{"expected_revision":0,"value":"saved before closing"}"#
        let write = Task { try await session.request(rpc("storage.write", args)) }
        try await eventually { handoff.extensionWrites == 1 }
        session.disposed()
        session.disposed()
        #expect(!session.current)
        await #expect(throws: NativeHostError.overloaded) { try await session.request(read) }
        #expect(await !peer.calls.contains("release_widget_mount"))
        if change == "revoke" {
            await peer.configure(enabled: false)
        } else if change == "reconnect" {
            await peer.update(2, generation: 2)
            await host.refresh()
            #expect(registry.binding != session.binding)
        }
        await peer.resumeReads()
        for task in reads {
            await #expect(throws: NativeHostError.stale) { try await task.value }
        }
        if change == "revoke" {
            await #expect(throws: WidgetExtensionFailure.self) { try await write.value }
            #expect(registry.error?.contains("save") == true)
        } else {
            await #expect(throws: NativeHostError.stale) { try await write.value }
        }
        try await eventually { await peer.calls.contains("release_widget_mount") }
        #expect(await peer.saved == (change == "hide" ? [args] : []))
        #expect(await peer.calls.filter { $0 == "release_widget_mount" }.count == 1)
        if change != "reconnect" {
            #expect(await peer.calls.suffix(2) == ["call", "release_widget_mount"])
        } else {
            #expect(await peer.calls.filter { $0 == "call" }.count == 6)
        }
        #expect(handoff.extensionWrites == 0)
    }

    @Test(arguments: ["select_project", "restore", "place", "rollback", "disable", "remove", "revoke"])
    func windowKeepsOnlyUnchangedLiveAuthorityThroughSameItemChange(_ operation: String) async throws {
        let peer = ExtensionPeer()
        await peer.allowBinding()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let original = try #require(registry.items.first)
        let destination = WidgetDestination(home: "root", session: "primary", id: original.id, placement: .window)
        func state() -> WidgetWindowState {
            WidgetWindowState(destination: destination, available: true, home: "root", session: "primary", registry: registry)
        }
        let window = WidgetExtensionPool()
        let slot = WidgetExtensionSlot(id: original.id, frame: CGRect(x: 0, y: 0, width: 200, height: 140), placement: "window")
        func mounted() -> WidgetExtensionSession? {
            let plan = WidgetExtensionPool.Plan([slot], in: registry)
            window.update(plan, in: registry)
            return window.mounts(for: [slot], plan: plan).first?.session as? WidgetExtensionSession
        }
        try await eventually { mounted() != nil }
        let editor = try #require(mounted())
        try await editor.ready()
        let draft = Task { try await editor.request(rpc("agent.draft", #"{"text":"keep editing"}"#)) }
        try await eventually { registry.proposal != nil }
        let proposal = try #require(registry.proposal)
        let action: WidgetExtensionAction = switch operation {
        case "select_project": .selectProject(try #require(host.snapshot?.projects.first))
        case "restore": .restore
        case "place": .place(["widget", "inspector"])
        case "rollback": .rollback
        case "disable": .disable
        case "remove": .remove
        default: .revoke
        }
        await peer.holdReads(1)
        let change = Task { await registry.perform(action, on: original) }
        try await eventually { await peer.readHolds.count == 1 }
        #expect(!registry.catalogLoaded && registry.busy.contains(original.id))
        let preserves = operation == "rollback"
        if preserves {
            let updated = try #require(registry.items.first)
            #expect(state() == .visible(updated))
            #expect(mounted() === editor && registry.proposal == proposal)
        } else {
            #expect(state() == .waiting)
            #expect(!editor.current && registry.proposal == nil)
        }
        await peer.resumeReads()
        #expect(await change.value)
        if preserves {
            #expect(mounted() === editor && registry.proposal == proposal)
            _ = await registry.resolve(proposal, accepted: false)
            #expect(try await draft.value == Data(#"{"accepted":false}"#.utf8))
        } else {
            await #expect(throws: NativeHostError.stale) { try await draft.value }
        }
        window.stop()
    }

    @Test(arguments: ["target", "scope", "code", "placement", "disable", "remove", "revoke"])
    func deferredNotificationChecksTheApprovedMountAndTarget(_ transition: String) async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        await peer.allowNotifications()
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let target = try #require(host.snapshot?.main?.target)
        let original = try #require(registry.items.first)
        let session = try await registry.mount(original, on: "widget")
        try await session.ready()
        let request = Task { try await session.request(rpc("notifications.propose", #"{"text":"review me"}"#)) }
        try await eventually { registry.proposal != nil }
        let approved = try #require(registry.proposal)
        #expect(registry.notificationCheck(approved, target: target) == nil)
        await peer.update(2, "staging")
        await host.refresh()
        try await eventually { registry.items.first?.revision == 2 }
        let changed = WidgetExtensionProposal(id: approved.id, item: original, method: approved.method,
                                              text: "different message", placement: approved.placement)
        var check: (@MainActor () -> Bool)?
        let accepted = await registry.resolve(approved, accepted: true) {
            #expect(registry.notificationCheck(changed, target: target) == nil)
            check = registry.notificationCheck(approved, target: target)
            return check?() == true
        }
        #expect(accepted)
        _ = try await request.value
        #expect(registry.notificationCheck(approved, target: target) == nil)
        let stillAuthorized = try #require(check)
        await peer.update(3, "failed")
        await host.refresh()
        try await eventually { registry.items.first?.revision == 3 }
        #expect(stillAuthorized())
        let item = try #require(registry.items.first)
        switch transition {
        case "target": await peer.changeTurn(); await host.refresh()
        case "scope": await peer.update(4, generation: 2); await host.refresh()
        case "code": await peer.replaceActiveCode(); await host.refresh()
        case "placement": _ = await registry.perform(.place([]), on: item)
        case "disable": _ = await registry.perform(.disable, on: item)
        case "remove": _ = await registry.perform(.remove, on: item)
        default: _ = await registry.perform(.revoke, on: item)
        }
        try await eventually { registry.catalogLoaded }
        #expect(!stillAuthorized())
        session.disposed()
    }

    @Test(arguments: [true, false])
    func turnFinishKeepsTheOriginalPreviewDecision(_ works: Bool) async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        for op in ["catalog", "mount", "call", "preview_result"] { await peer.interrupt(op) }
        let host = NativeHostStore(transport: peer)
        var boots = 0
        let registry = WidgetExtensionRegistry { session in
            boots += 1
            _ = try await session.request(rpc("storage.read"))
            if works { try await session.ready() } else { session.failed() }
        }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.items.first?.state == (works ? "active" : "failed") }
        #expect(boots == 1)
        #expect(await peer.results == [works])
        #expect(await peer.calls == ["catalog", "catalog", "mount", "mount", "call", "call",
                                     "preview_result", "preview_result", "catalog"])
        #expect(registry.error == nil)
        let live = try await registry.mount(try #require(registry.items.first), on: "widget")
        await peer.interrupt("live_ready")
        try await live.ready()
        #expect(live.initialized)
        #expect(await peer.calls.suffix(2) == ["live_ready", "live_ready"])
        live.disposed()
    }

    @Test(arguments: ["denied", "repeated", "lostReceipt"])
    func unconfirmedPreviewNeverInventsARejection(_ reason: String) async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        switch reason {
        case "lostReceipt": await peer.interrupt("preview_result", with: .lostReceipt)
        case "denied": await peer.interrupt("call", with: .denied)
        default: await peer.interrupt("call", count: 6)
        }
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry { session in
            _ = try await session.request(rpc("storage.read"))
            try await session.ready()
        }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually {
            guard registry.catalogLoaded else { return false }
            return await peer.calls.contains("release_widget_mount")
        }
        let committed = reason == "lostReceipt"
        #expect((registry.error == nil) == committed)
        #expect(registry.items.first?.state == (committed ? "active" : "staging"))
        #expect(await peer.results == (committed ? [true] : []))
        #expect(await peer.calls.filter { $0 == "call" }.count == (reason == "repeated" ? 3 : 1))
        #expect(await peer.calls.filter { $0 == "mount" }.count == 1)
        if !committed {
            await peer.interrupt("call", count: 0)
            await registry.refresh()
            try await eventually { await peer.results == [true] }
        }
    }

    @Test(arguments: ["read", "denied", "lostReceipt", "missingValue", "inFlight"])
    func transientStartupIsNotARuntimeError(_ reason: String) async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let live = try await registry.mount(try #require(registry.items.first), on: "widget")
        if reason == "read" {
            await peer.interrupt("call", count: 5)
            await #expect(throws: NativeHostError.self) { try await live.request(rpc("storage.read")) }
        } else if reason == "inFlight" {
            await peer.delay()
            let initializing = Task { try await live.ready() }
            try await eventually { await peer.held != nil }
            live.failed()
            await peer.resume()
            await #expect(throws: NativeHostError.stale) { try await initializing.value }
        } else {
            let failure: ExtensionPeer.Interruption = switch reason {
            case "denied": .denied
            case "missingValue": .missingValue
            default: .lostReceipt
            }
            await peer.interrupt("live_ready", with: failure)
            await #expect(throws: (any Error).self) { try await live.ready() }
        }
        live.failed()
        try await eventually { await peer.calls.contains("release_widget_mount") }
        #expect(!live.initialized && !live.current)
        #expect(await !peer.calls.contains("runtime_error"))
        #expect(await peer.calls.filter { $0 == "live_ready" }.count <= 1)
        #expect(registry.error != nil)
    }

    @Test(arguments: ["role", "scope", "proposal", "project"])
    func staleRejectionNeverFollowsAuthorityOrSideEffects(_ change: String) async throws {
        let peer = ExtensionPeer()
        await peer.allowBinding()
        await peer.update(1)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let item = try #require(registry.items.first)
        let live = try await registry.mount(item, on: "widget")
        try await live.ready()
        switch change {
        case "project":
            await peer.interrupt("manage")
            let project = try #require(host.snapshot?.projects.first)
            #expect(await !registry.perform(.selectProject(project), on: item))
            #expect(await peer.calls.filter { $0 == "manage" }.count == 1)
            #expect(await peer.projectID == nil)
        case "proposal":
            await peer.interrupt("call")
            await #expect(throws: NativeHostError.self) { try await live.request(rpc("agent.draft")) }
            #expect(registry.proposal == nil)
        default:
            await peer.interrupt("call", with: change == "role" ? .newRole : .newSession)
            await #expect(throws: NativeHostError.self) { try await live.request(rpc("storage.read")) }
            #expect(!live.current)
        }
        #expect(await peer.calls.filter { $0 == "call" }.count <= 1)
        live.disposed()
    }

    @Test(arguments: ["before", "after", "lost"])
    func saveCrossingTurnFinishCommitsOnce(_ timing: String) async throws {
        let peer = ExtensionPeer()
        await peer.update(1)
        await peer.beginTurn()
        let host = NativeHostStore(transport: peer)
        let handoff = WidgetHandoff()
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: handoff) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let live = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await live.ready()
        await peer.interrupt("call", with: timing == "before" ? .nextTurn : timing == "lost" ? .lostReceipt : .afterReceipt)
        let args = #"{"expected_revision":1,"value":{"counter":2}}"#
        let write = Task { try await live.request(rpc("storage.write", args)) }
        if timing != "before" {
            try await eventually { await peer.held != nil }
            if timing == "after" { #expect(handoff.extensionWrites == 1) }
            await peer.resume()
        }
        if timing == "lost" {
            await #expect(throws: (any Error).self) { try await write.value }
            #expect(registry.error?.contains("save") == true)
            live.failed()
            try await eventually { await peer.calls.contains("release_widget_mount") }
            #expect(await !peer.calls.contains("runtime_error"))
        } else {
            #expect(try await write.value == Data(args.utf8))
            #expect(live.current && registry.error == nil)
            live.disposed()
        }
        try await eventually { host.isReady && host.snapshot?.main?.state == "idle" }
        #expect(await peer.calls.filter { $0 == "call" }.count == (timing == "before" ? 2 : 1))
        #expect(await peer.saved == [args])
        #expect(handoff.extensionWrites == 0)
    }

    @Test func interruptedCandidateRemainsRetryableAfterDisablingAnotherWidget() async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        await peer.stageOther()
        await peer.interrupt("call", with: .denied)
        let host = NativeHostStore(transport: peer)
        var boots = 0
        var resume: CheckedContinuation<Void, Never>?
        let registry = WidgetExtensionRegistry { session in
            boots += 1
            if boots == 2 { await withCheckedContinuation { resume = $0 } }
            _ = try await session.request(rpc("storage.read"))
            try await session.ready()
        }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.error != nil }
        let other = try #require(registry.items.first { $0.id == "other" })
        #expect(await registry.perform(.disable, on: other))
        #expect(registry.items.last?.enabled == false)
        #expect(registry.error?.contains("Refresh") == true)
        #expect(boots == 1)
        #expect(await peer.results.isEmpty)
        await registry.refresh()
        try await eventually { resume != nil }
        #expect(registry.error == nil)
        await registry.refresh()
        #expect(boots == 2)
        resume?.resume()
        try await eventually { registry.catalogLoaded && registry.items.first?.version == 2 }
        #expect(registry.error == nil)
        #expect(await peer.results == [true])
        #expect(boots == 2)
    }

    @Test func undeclaredStorageRejectsTheCandidateWithoutInterruptingTheLiveRelease() async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        await peer.omitCandidateStorage()
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry { session in
            _ = try await session.request(rpc("storage.read"))
            try await session.ready()
        }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        let live = try await registry.mount(try #require(registry.items.first), on: "widget")
        try await live.ready()
        registry.workspaceVisible(true)
        try await eventually { registry.catalogLoaded && (registry.items.first?.state != "staging" || registry.error != nil) }
        #expect(registry.items.first?.state == "failed")
        #expect(await peer.results == [false])
        #expect(await !peer.calls.contains("call"))
        #expect(registry.error == nil)
        #expect(live.current)
        #expect(try await live.request(rpc("storage.read")) == Data("{}".utf8))
        await registry.refresh()
        #expect(await peer.results == [false])
        live.disposed()
    }

    @Test(arguments: ["disable", "replace", "remove"])
    func interruptedPreviewNoticeEndsWithItsRevision(_ change: String) async throws {
        let peer = ExtensionPeer()
        await peer.update(1, "staging")
        await peer.interrupt("call", with: .denied)
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry { session in
            _ = try await session.request(rpc("storage.read"))
            try await session.ready()
        }
        registry.bind(host, handoff: WidgetHandoff()) { true }
        registry.workspaceVisible(true)
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.error != nil }
        let original = try #require(registry.items.first)
        switch change {
        case "disable": #expect(await registry.perform(.disable, on: original))
        case "remove": #expect(await registry.perform(.remove, on: original))
        default:
            await peer.update(2, "pending")
            await host.refresh()
            try await eventually { registry.items.first?.revision == 2 }
        }
        #expect(registry.error == nil)
        #expect(await peer.results.isEmpty)
        #expect(await peer.calls.filter { $0 == "mount" }.count == 1)
    }
}

extension WidgetExtensionClientTests {
    private func documentPeers(_ state: String = "active") async throws
        -> (ExtensionPeer, NativeHostStore, WidgetExtensionRegistry, WidgetExtensionItem) {
        let peer = ExtensionPeer()
        await peer.update(1, state)
        await peer.serveDocument()
        let host = NativeHostStore(transport: peer)
        let registry = WidgetExtensionRegistry()
        registry.bind(host, handoff: WidgetHandoff()) { true }
        await host.refresh()
        try await eventually { registry.catalogLoaded }
        return (peer, host, registry, try #require(registry.items.first))
    }

    private func save(_ revision: UInt64) throws -> Data {
        try rpc("storage.write", #"{"expected_revision":\#(revision),"value":null}"#)
    }

    @Test func onlyAnOutdatedLiveSiblingGetsTheNewestRevisionAtStartup() async throws {
        let (peer, host, registry, item) = try await documentPeers("staging")
        await peer.stageOther()
        await host.refresh()
        try await eventually { registry.items.count == 2 }
        let home = try await registry.mount(item, on: "widget")
        let writer = try await registry.mount(item, on: "window")
        let fresh = try await registry.mount(item, on: "window")
        let preview = try await registry.mount(item, on: "widget", preview: true)
        let other = try await registry.mount(try #require(registry.items.last), on: "widget")
        defer { [home, writer, fresh, preview, other].forEach { $0.disposed() } }
        var revisions: [UInt64] = []
        home.observeStorage { revisions.append($0) }
        for excluded in [writer, fresh, preview, other] {
            excluded.observeStorage { _ in Issue.record("Unexpected storage event") }
        }
        try await writer.ready()
        try await other.ready()
        try await preview.ready()
        await peer.delay()
        let late = Task { try await home.request(rpc("storage.read")) }
        try await eventually { await peer.held != nil }
        _ = try await writer.request(save(0))
        _ = try await writer.request(save(1))
        _ = try await fresh.request(rpc("storage.read"))
        try await fresh.ready()
        await peer.resume()
        #expect(try await late.value == Data(#"{"revision":0,"value":null}"#.utf8))
        #expect(revisions.isEmpty && home.storage.notice == nil)
        try await home.ready()
        try await eventually { revisions == [2] }
        #expect(home.storage.notice == .updated)
        #expect([writer, fresh, preview, other].allSatisfy { $0.storage.notice == nil })
        #expect(await peer.calls.filter { $0 == "call" }.count == 4)
        _ = try await home.request(rpc("storage.read"))
        #expect(home.storage.notice == nil)
        #expect(await peer.documentRevision == 2)
    }

    @Test func staleSavePreservesTheEditorUntilAnExplicitReconciliation() async throws {
        let (peer, _, registry, item) = try await documentPeers()
        let editor = try await registry.mount(item, on: "widget")
        let writer = try await registry.mount(item, on: "window")
        defer { editor.disposed(); writer.disposed() }
        try await editor.ready()
        try await writer.ready()
        _ = try await writer.request(save(0))
        #expect(editor.storage.notice == .updated)
        await peer.delay()
        let read = Task { try await editor.request(rpc("storage.read")) }
        try await eventually { await peer.held != nil }
        await #expect(throws: WidgetStorageConflict.self) { try await editor.request(save(0)) }
        await peer.resume()
        _ = try await read.value
        #expect(editor.current && editor.storage.notice == .conflict)
        #expect(registry.error == nil && writer.storage.notice == nil)
        #expect(await peer.saved.count == 1)
        _ = try await editor.request(rpc("storage.read"))
        #expect(editor.storage.notice == nil)
        _ = try await editor.request(save(1))
        #expect(writer.storage.notice == .updated)
        #expect(await peer.documentRevision == 2)
        #expect(await peer.saved.count == 2)
    }

    @Test(arguments: ["lost", "denied"])
    func noStorageEventOrConflictForUnconfirmedOrDeniedWrites(_ failure: String) async throws {
        let (peer, host, registry, item) = try await documentPeers()
        let home = try await registry.mount(item, on: "widget")
        let writer = try await registry.mount(item, on: "window")
        defer { home.disposed(); writer.disposed() }
        try await home.ready()
        try await writer.ready()
        home.observeStorage { _ in Issue.record("Unconfirmed save was published") }
        await peer.interrupt("call", with: failure == "lost" ? .lostReceipt : .denied)
        do {
            _ = try await writer.request(save(0))
            Issue.record("Expected save failure")
        } catch { #expect(!(error is WidgetStorageConflict)) }
        #expect(home.storage.notice == nil && writer.storage.notice == nil)
        let warning = try #require(registry.error)
        #expect(warning.contains("save"))

        await peer.stageOther()
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.items.count == 2 }
        let other = try #require(registry.items.last)
        #expect(registry.error == warning)
        if failure == "lost" {
            await peer.interrupt("manage", with: .denied)
            #expect(await !registry.perform(.disable, on: other))
            #expect(registry.error == "Permission denied")
        }
        #expect(await registry.perform(.disable, on: other))
        #expect(home.current && writer.current && registry.error == warning)
        await registry.refresh(dismissingSave: registry.displayedSaveID)
        #expect(registry.catalogLoaded && registry.error == nil)
        #expect(await peer.saved.count == (failure == "lost" ? 1 : 0))
        #expect(await peer.calls.filter { $0 == "call" }.count == 1)
    }

    @Test(arguments: [true, false])
    func refreshDismissesOnlyTheDisplayedSaveWarning(_ saveFirst: Bool) async throws {
        let (peer, host, registry, _) = try await documentPeers()
        await peer.stageOther()
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.items.count == 2 }
        let scope = try #require(registry.binding)
        let other = try #require(registry.items.last)
        if saveFirst { registry.unconfirmedSave(in: scope) }
        let queued = registry.displayedSaveID
        await peer.interrupt("manage", with: .denied)
        #expect(await !registry.perform(.disable, on: other))
        if saveFirst {
            // An earlier click must not dismiss the newer management error.
            let earlier = try #require(queued)
            await registry.refresh(dismissingSave: earlier)
        } else {
            registry.unconfirmedSave(in: scope)
        }
        #expect(registry.error == "Permission denied")
        #expect(registry.displayedSaveID == nil)

        await registry.refresh(dismissingSave: registry.displayedSaveID)
        let displayed = try #require(registry.displayedSaveID)
        #expect(registry.error?.contains("save") == true)
        await registry.refresh() // Window Retry does not display the Settings warning.
        #expect(registry.displayedSaveID == displayed)

        // A queued click on the old warning cannot acknowledge the next save.
        registry.unconfirmedSave(in: scope)
        await registry.refresh(dismissingSave: displayed)
        let latest = try #require(registry.displayedSaveID)
        #expect(latest != displayed)
        await registry.refresh(dismissingSave: latest)
        #expect(registry.error == nil)
        #expect(await !peer.calls.contains("call"))
    }

    @Test(arguments: ["close", "rollback", "revoke", "remove", "disable", "scope", "upgrade"])
    func receiptAfterCloseStillRequiresCurrentStorageAuthority(_ change: String) async throws {
        let (peer, host, registry, item) = try await documentPeers()
        let home = try await registry.mount(item, on: "widget")
        let writer = try await registry.mount(item, on: "window")
        defer { home.disposed() }
        try await home.ready()
        try await writer.ready()
        var revisions: [UInt64] = []
        home.observeStorage { revisions.append($0) }
        await peer.delay()
        let write = Task { try await writer.request(save(0)) }
        try await eventually { await peer.held != nil }
        writer.disposed()
        switch change {
        case "rollback": #expect(await registry.perform(.rollback, on: item))
        case "revoke": #expect(await registry.perform(.revoke, on: item))
        case "remove": #expect(await registry.perform(.remove, on: item))
        case "disable": #expect(await registry.perform(.disable, on: item))
        case "scope":
            registry.unconfirmedSave(in: writer.binding)
            #expect(registry.error?.contains("save") == true)
            await peer.update(2, generation: 2)
            await host.refresh()
            #expect(registry.binding != nil && registry.binding != writer.binding)
            #expect(registry.error == nil)
        case "upgrade":
            await peer.replaceActiveCode()
            await host.refresh()
            try await eventually { registry.items.first?.version == 2 }
        default: break
        }
        await peer.resume()
        await #expect(throws: NativeHostError.stale) { try await write.value }
        try await eventually { await peer.calls.contains("release_widget_mount") }
        #expect(await peer.saved.count == 1)
        if change == "scope" {
            try await eventually { registry.catalogLoaded && registry.binding != writer.binding }
            #expect(registry.error == nil)
        }
        if change == "close" || change == "rollback" {
            try await eventually { revisions == [1] }
            #expect(home.current && home.storage.notice == .updated)
        } else {
            #expect(!home.current && home.storage.notice == nil)
            #expect(revisions.isEmpty)
        }
    }

    @Test func lateReceiptCannotReplaceNewerHintsOrNotifyAFreshRead() async throws {
        let (peer, _, registry, item) = try await documentPeers()
        let home = try await registry.mount(item, on: "widget")
        let first = try await registry.mount(item, on: "window")
        let second = try await registry.mount(item, on: "window")
        defer { home.disposed(); first.disposed(); second.disposed() }
        for session in [home, first, second] { try await session.ready() }
        var received: [UInt64] = []
        home.observeStorage { received.append($0) }
        await peer.delay()
        let late = Task { try await first.request(save(0)) }
        try await eventually { await peer.held != nil }
        _ = try await second.request(rpc("storage.read"))
        _ = try await second.request(save(1))
        try await eventually { received == [2] }
        _ = try await home.request(rpc("storage.read"))
        await peer.resume()
        _ = try await late.value
        #expect(home.storage.notice == nil && second.storage.notice == nil)
        #expect(first.storage.notice == .updated)
        #expect(received == [2])
        #expect(await peer.documentRevision == 2)
    }

    @Test func removingAListenerOrSessionCancelsQueuedDelivery() async throws {
        let (_, _, registry, item) = try await documentPeers()
        let home = try await registry.mount(item, on: "widget")
        let writer = try await registry.mount(item, on: "window")
        var old: WidgetExtensionSession? = try await registry.mount(item, on: "window")
        let released = { [weak old] in old == nil }
        defer { home.disposed(); writer.disposed() }
        try await home.ready()
        try await writer.ready()
        try await old?.ready()
        var revisions: [UInt64] = []
        home.observeStorage { _ in Issue.record("Detached listener") }
        old?.observeStorage { _ in Issue.record("Disposed listener") }
        registry.storageWritten(1, by: writer)
        registry.storageWritten(2, by: writer)
        home.observeStorage(nil)
        old?.disposed()
        old = nil
        try await eventually { released() }
        home.observeStorage { revisions.append($0) }
        try await eventually { revisions == [2] }
    }

    @Test func reloadRequiresTheSameStaleSlotAndLeavesEveryOtherEditorMounted() async throws {
        let (peer, host, registry, item) = try await documentPeers()
        await peer.stageOther()
        await host.refresh()
        try await eventually { registry.items.count == 2 }
        let pool = WidgetExtensionPool()
        defer { pool.stop() }
        let slots = registry.items.map {
            WidgetExtensionSlot(id: $0.id, frame: CGRect(x: 0, y: 0, width: 90, height: 60), placement: "widget")
        }
        let plan = WidgetExtensionPool.Plan(slots, in: registry)
        pool.update(plan, in: registry)
        try await eventually { pool.mounts(for: slots, plan: plan).count == 2 }
        let home = try #require(pool.session(for: slots[0], plan: plan))
        let other = try #require(pool.session(for: slots[1], plan: plan))
        let writer = try await registry.mount(item, on: "window")
        defer { writer.disposed() }
        for session in [home, other, writer] { try await session.ready() }
        _ = try await writer.request(save(0))
        #expect(home.storage.notice == .updated && other.storage.notice == nil)
        pool.update(plan, in: registry)
        let stale = pool.mounts(for: slots, plan: plan)
        #expect(stale.map(\.frame) == [slots[0].recoveryFrames.content, slots[1].frame])
        #expect(stale.first?.session === home)
        _ = try await home.request(rpc("storage.read"))
        pool.reload(home, in: registry)
        #expect(home.current)
        #expect(pool.mounts(for: slots, plan: plan).map(\.frame) == slots.map(\.frame))
        _ = try await writer.request(save(1))
        await peer.delay()
        let pending = Task { try await home.request(save(2)) }
        try await eventually { await peer.held != nil }
        pool.reload(home, in: registry)
        #expect(home.current)
        await peer.resume()
        _ = try await pending.value
        _ = try await writer.request(rpc("storage.read"))
        _ = try await writer.request(save(3))
        pool.reload(home, in: registry)
        #expect(!home.current)
        try await eventually { pool.session(for: slots[0], plan: plan) != nil }
        let replacement = try #require(pool.session(for: slots[0], plan: plan))
        #expect(try await replacement.request(rpc("storage.read")) == Data(#"{"revision":4,"value":null}"#.utf8))
        try await replacement.ready()
        _ = try await writer.request(save(4))
        pool.reload(home, in: registry)
        #expect(replacement.current && replacement.storage.notice == .updated)
        #expect(pool.session(for: slots[1], plan: plan) === other)
        #expect(await peer.calls.filter { $0 == "mount" }.count == 4)
    }

    @Test func staleControlReservesItsOwnHitRegionWithoutCoveringEditorContent() {
        for (width, height) in [(320, 240), (284, 168), (90, 60), (80, 30), (24, 80), (48, 24), (14, 9)] {
            let rect = CGRect(x: 15, y: 19, width: width, height: height)
            let slot = WidgetExtensionSlot(id: "editor", frame: rect, placement: "widget")
            let (control, content) = slot.recoveryFrames
            #expect(rect.contains(control) && rect.contains(content))
            #expect(!content.isEmpty && content.origin == rect.origin)
            #expect(content.intersection(control).isEmpty)
            #expect(!content.contains(CGPoint(x: control.midX, y: control.midY)))
            #expect(content.union(control) == rect)
            if min(width, height) >= 24 {
                #expect(control.width >= 24 && control.height >= 24)
            }
            if height >= 72 { #expect(content.width == rect.width) }
        }
    }

    @Test(arguments: [true, false])
    func closedWriterConflictNeverLabelsTheFreshEditorOrRepeatsTheSave(_ uncertainFirst: Bool) async throws {
        let (peer, host, registry, other) = try await documentPeers()
        await peer.stageOther()
        await host.refresh()
        try await eventually { registry.catalogLoaded && registry.items.count == 2 }
        let item = try #require(registry.items.last)
        let home = try await registry.mount(item, on: "widget")
        let stale = try await registry.mount(item, on: "window")
        defer { home.disposed() }
        try await home.ready()
        try await stale.ready()
        _ = try await home.request(save(0))
        await peer.delay()
        let rejected = Task { try await stale.request(save(0)) }
        try await eventually { await peer.held != nil }
        stale.disposed()
        if uncertainFirst { registry.unconfirmedSave(in: home.binding) }
        await peer.resume()
        await #expect(throws: NativeHostError.stale) { try await rejected.value }
        let visible = uncertainFirst ? "confirm a widget save" : "saved copy changed"
        #expect(registry.error?.contains(visible) == true)

        #expect(await registry.perform(other.onBoard(false), on: other))
        #expect(registry.error?.contains(visible) == true)
        if !uncertainFirst { registry.unconfirmedSave(in: home.binding) }
        #expect(registry.error?.contains("confirm a widget save") == true)
        let uncertain = try #require(registry.displayedSaveID)
        await registry.refresh(dismissingSave: uncertain)
        #expect(registry.error?.contains("saved copy changed") == true)
        let conflict = try #require(registry.displayedSaveID)
        await registry.refresh()
        #expect(registry.displayedSaveID == conflict)
        await registry.refresh(dismissingSave: uncertain)
        #expect(registry.displayedSaveID == conflict)
        await registry.refresh(dismissingSave: conflict)
        #expect(registry.error == nil)
        #expect(home.current && home.storage.notice == nil)
        #expect(await peer.documentRevision == 1)
        #expect(await peer.calls.filter { $0 == "call" }.count == 2)
    }
}
