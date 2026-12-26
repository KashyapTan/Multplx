import SwiftUI
import Testing
@testable import Multplx

private actor CapacityPeer: NativeHostTransport {
    private let workspace = SettingsPeer("connected")
    private(set) var actions: [String] = []

    private var failNextRead = false
    func interruptReadback() { failNextRead = true }
    func revise() async { await workspace.revise() }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let action = request["action"] as? [String: Any], let kind = action["kind"] as? String {
            actions.append(kind)
            if kind == "concurrency", failNextRead {
                failNextRead = false
                return try JSONSerialization.data(withJSONObject: [
                    "v": 1, "id": id, "type": "error", "code": "busy", "message": "Read deferred."
                ])
            }
            if kind == "save_concurrency" {
                #expect(action["expected"] as? Int == 8)
                #expect(action["limit"] as? Int == 500)
            }
        }
        return try await workspace.exchange(data, id: id, observe: observe)
    }
}

@MainActor
@Suite(.serialized)
struct WorkspaceOptionsTests {
    private final class Fixture {
        let peer = CapacityPeer()
        let host: NativeHostStore
        let suite = "WorkspaceOptions.\(UUID())"
        let defaults: UserDefaults
        let view: HostedView<AnyView>

        @MainActor
        init(keyboard: Bool = false, zoom: Int = 100) async throws {
            let defaults = try #require(UserDefaults(suiteName: suite))
            defaults.set("queue", forKey: "busyFollowUp")
            defaults.set(zoom, forKey: MacPreference.workspaceZoom.rawValue)
            self.defaults = defaults
            let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                       transport: peer)
            self.host = host
            await host.refresh()
            let workspace = Workspace(host: host, welcomeDefaults: defaults)
            #expect(workspace.zoom.percent == zoom)
            let content = RuntimeSetup(workspace: workspace, restoreStatusItem: { "" },
                                       section: .appearance, displayLimit: CGSize(width: 1080, height: 760))
                .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true)
                .transaction { $0.animation = nil }
            let mounted = HostedView(AnyView(content), width: 1080, height: 760)
            view = mounted
            let domain = suite
            var ready = false
            defer {
                if !ready {
                    mounted.close()
                    defaults.removePersistentDomain(forName: domain)
                }
            }
            try await mounted.wait(for: "settings navigation") { mounted.views(NSScrollView.self).count >= 2 }
            mounted.window.displayIfNeeded()
            if keyboard { try shortcut(chat: true) }
            ready = true
        }

        @MainActor func close() {
            view.close()
            defaults.removePersistentDomain(forName: suite)
        }

        @MainActor func shortcut(chat: Bool) throws {
            let key = chat ? "1" : "2"
            let shortcut = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: chat ? 18 : 19
            ))
            try #require(view.window.performKeyEquivalent(with: shortcut))
        }

        @MainActor func field(_ value: String) -> NSTextField? {
            view.views(NSTextField.self).first { $0.isEditable && $0.isEnabled && $0.stringValue == value }
        }

        @MainActor func editCapacity() async throws -> CGRect {
            #expect(field("8") == nil)
            #expect(await peer.actions.isEmpty)
            try shortcut(chat: false)
            try await view.wait(for: "workspace concurrency limit") { self.field("8") != nil }
            #expect(await peer.actions == ["concurrency"])
            let control = try #require(field("8"))
            let frame = control.convert(control.bounds, to: view.host)
            try #require(view.window.makeFirstResponder(control))
            let editor = try #require(control.currentEditor() as? NSTextView)
            editor.insertText("500", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await view.wait(for: "unsaved limit") {
                self.view.widgetElements().contains { $0.id == "settings-save-concurrency" && $0.isEnabled }
            }
            #expect(await peer.actions == ["concurrency"])
            return frame
        }
    }

    @Test func workspaceShortcutPersistsSteerAndQueueWithoutWritingToHost() async throws {
        let fixture = try await Fixture(keyboard: true)
        defer { fixture.close() }
        let stored = try #require(UserDefaults(suiteName: fixture.suite))
        try await fixture.view.clickButton("Steer")
        try await fixture.view.wait(for: "Steer preference") { stored.string(forKey: "busyFollowUp") == "steer" }
        try await fixture.view.clickButton("Queue")
        try await fixture.view.wait(for: "Queue preference") { stored.string(forKey: "busyFollowUp") == "queue" }
        #expect(await fixture.peer.actions.isEmpty)
    }

    @Test(arguments: [100, 120])
    func preferencesOnlySaveCapacityAfterExplicitIntentAndReadItBack(zoom: Int) async throws {
        let fixture = try await Fixture(zoom: zoom)
        defer { fixture.close() }
        let control = try await fixture.editCapacity()
        try await fixture.view.clickButton("Save", nearY: control.midY)
        try await fixture.view.wait(for: "confirmed workspace limit") {
            fixture.field("500") != nil && !fixture.view.widgetElements().contains { $0.id == "settings-save-concurrency" }
        }
        #expect(await fixture.peer.actions == ["concurrency", "save_concurrency", "concurrency"])
    }

    @Test func unconfirmedSaveRetriesOnlyReadback() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let control = try await fixture.editCapacity()
        await fixture.peer.interruptReadback()
        try await fixture.view.clickButton("Save", nearY: control.midY)
        try await fixture.view.wait(for: "readback recovery") {
            fixture.field("500") != nil && fixture.view.widgetElements().contains { $0.id == "settings-reload-concurrency" }
        }
        try await fixture.view.clickButton("Check again", nearY: control.midY)
        try await fixture.view.wait(for: "reconciled saved value") {
            fixture.field("500") != nil && !fixture.view.widgetElements().contains {
                ["settings-save-concurrency", "settings-reload-concurrency"].contains($0.id)
            }
        }
        #expect(await fixture.peer.actions == ["concurrency", "save_concurrency", "concurrency", "concurrency"])
    }

    @Test(arguments: [100, 120])
    func preferencesRejectStaleTargetAndKeepDraftDuringReadOnlyRetry(zoom: Int) async throws {
        let fixture = try await Fixture(zoom: zoom)
        defer { fixture.close() }
        let control = try await fixture.editCapacity()
        await fixture.peer.revise()
        await fixture.host.refresh()
        try await fixture.view.clickButton("Save", nearY: control.midY)
        try await fixture.view.wait(for: "stale proposal requires a fresh read") {
            fixture.field("500") != nil && fixture.view.widgetElements().contains { $0.id == "settings-reload-concurrency" }
        }
        #expect(await fixture.peer.actions == ["concurrency"])
        try await fixture.view.clickButton("Check again", nearY: control.midY)
        try await fixture.view.wait(for: "reloaded concurrency control") {
            fixture.field("500") != nil && fixture.view.widgetElements().contains { $0.id == "settings-save-concurrency" }
        }
        #expect(await fixture.peer.actions == ["concurrency", "concurrency"])
    }
}
