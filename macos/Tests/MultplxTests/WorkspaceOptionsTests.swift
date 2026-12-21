import SwiftUI
import Testing
@testable import Multplx

private actor CapacityPeer: NativeHostTransport {
    private let workspace = SettingsPeer("connected")
    private(set) var actions: [String] = []

    func revise() async { await workspace.revise() }

    func exchange(_ data: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let action = request["action"] as? [String: Any], let kind = action["kind"] as? String {
            actions.append(kind)
            if kind == "save_concurrency" {
                #expect(action["expected"] as? Int == 8)
                #expect(action["limit"] as? Int == 9)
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
                                       section: .graph, displayLimit: CGSize(width: 1174, height: 827))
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
            if keyboard {
                let shortcut = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: mounted.window.windowNumber,
                    context: nil, characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18
                ))
                try #require(mounted.window.performKeyEquivalent(with: shortcut))
            } else {
                // In this host, accessibility hit tests over the rail return
                // the window group. Click the Workspace row in sidebar units
                // so the same pointer path works at both workspace scales.
                let sidebar = try #require(mounted.views(NSScrollView.self).min {
                    $0.convert($0.bounds, to: mounted.host).minX < $1.convert($1.bounds, to: mounted.host).minX
                })
                let frame = sidebar.convert(sidebar.bounds, to: mounted.host)
                let rowY: CGFloat = 12 + 36 + 2 + 18 // Inset, Chat, spacing, half a row.
                let point = CGPoint(x: frame.minX + 55 * workspace.zoom.scale,
                                    y: frame.minY + rowY * workspace.zoom.scale)
                try #require(frame.contains(point))
                try mounted.click(point)
            }
            _ = try #require(mounted.views(NSScrollView.self).first { $0.bounds.width > 540 })
            ready = true
        }

        @MainActor func close() {
            view.close()
            defaults.removePersistentDomain(forName: suite)
        }

        @MainActor func stepper() -> CGRect? {
            guard let control = view.views(NSStepper.self).first else { return nil }
            return control.convert(control.bounds, to: view.host)
        }

        @MainActor func openAdvanced() async throws -> CGRect {
            #expect(stepper() == nil)
            #expect(await peer.actions.isEmpty)
            try await view.clickButton("Advanced")
            try await view.wait(for: "workspace concurrency limit") { self.stepper() != nil }
            #expect(await peer.actions == ["concurrency"])
            return try #require(stepper())
        }

        @MainActor func adjust(_ original: CGRect, increase: Bool) async throws {
            let position = original.minY + original.height * (increase ? 0.25 : 0.75)
            try view.click(CGPoint(x: original.midX, y: position))
            // Save appears at the trailing edge and moves the stepper to the left.
            try await view.wait(for: "unsaved limit") { self.stepper().map { $0.midX < original.midX - 30 } == true }
            #expect(await peer.actions == ["concurrency"])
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
    func advancedOnlySavesCapacityAfterExplicitIntentAndReadsItBack(zoom: Int) async throws {
        let fixture = try await Fixture(zoom: zoom)
        defer { fixture.close() }
        let control = try await fixture.openAdvanced()
        try await fixture.adjust(control, increase: true)
        try await fixture.view.clickButton("Save", nearY: control.midY)
        try await fixture.view.wait(for: "confirmed workspace limit") {
            fixture.stepper().map { abs($0.midX - control.midX) < 2 } == true
        }
        #expect(await fixture.peer.actions == ["concurrency", "save_concurrency", "concurrency"])
    }

    @Test(arguments: [100, 120])
    func advancedRejectsAStaleTargetAndOffersAReadOnlyRetry(zoom: Int) async throws {
        let fixture = try await Fixture(zoom: zoom)
        defer { fixture.close() }
        let control = try await fixture.openAdvanced()
        try await fixture.adjust(control, increase: false)
        await fixture.peer.revise()
        await fixture.host.refresh()
        try await fixture.view.clickButton("Save", nearY: control.midY)
        try await fixture.view.wait(for: "obsolete proposal removed") { fixture.stepper() == nil }
        #expect(await fixture.peer.actions == ["concurrency"])
        // Both status and the rejected proposal offer a retry. Select the stepper's row.
        try await fixture.view.clickButton("Check again", nearY: control.midY)
        try await fixture.view.wait(for: "reloaded concurrency control") { fixture.stepper() != nil }
        #expect(await fixture.peer.actions == ["concurrency", "concurrency"])
    }
}
