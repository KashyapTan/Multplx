import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct WidgetWorkspaceLayerTests {
    @Test(arguments: WorkspaceZoom.levels)
    func settingsButtonsReceiveHitsWithNoWidgetOverlay(zoom: Int) async throws {
        let name = "WidgetSettingsHitTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let workspace = Workspace(demo: true, welcomeDefaults: defaults)
        workspace.zoom.set(zoom)
        let shell = WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .defaultAppStorage(defaults)
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        let view = HostedView(shell, width: 1100, height: 800)
        defer { view.close() }
        try await view.wait(for: "Home") { view.views(OrbitSurface.self).first?.scene != nil }
        // The title bar schedules one resize when the window attaches.
        view.host.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        view.window.displayIfNeeded()
        workspace.sheet = .setup
        try await view.wait(for: "Settings") {
            view.widgetElements().contains { $0.id == "settings-window" }
        }
        #expect(workspace.widgetOverlay == nil)
        #expect(workspace.widgets.extensions.items.isEmpty)

        // Existence alone misses an ancestor intercepting a center hit. Check
        // both the pinned close button and the scrollable section selector.
        for id in ["settings-close", "settings-models"] {
            func button() -> HostedWidgetElement? {
                view.widgetElements(scanVisibleContent: id == "settings-models").first {
                    $0.id == id && $0.isEnabled && $0.role == .button
                }
            }
            try await view.wait(for: id) { button()?.frame?.isEmpty == false }
            let rect = try #require(button()?.frame)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let hit = view.host.accessibilityHitTest(center) as AnyObject?
            // AppKit returns the enclosing scroll area at window level.
            if id == "settings-close" {
                let windowHit = view.window.accessibilityHitTest(center) as AnyObject?
                #expect(windowHit?.accessibilityIdentifier?() == id, "\(zoom)% \(id) at \(rect)")
            }
            #expect(hit?.accessibilityIdentifier?() == id, "\(zoom)% \(id) at \(rect)")
        }
    }

    @Test func settingsCloseReceivesHitsInANarrowZoomedViewport() async throws {
        let name = "WidgetSettingsHitTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let workspace = Workspace(demo: true, welcomeDefaults: defaults)
        workspace.zoom.set(130)
        // Pin the content viewport independently of the test Mac's display
        // and the workspace title bar's asynchronous fit to that display.
        let viewport = CGSize(width: 1024, height: 642)
        let settings = RuntimeSetup(workspace: workspace, restoreStatusItem: { "" },
                                    displayLimit: viewport, onClose: workspace.closeSettings)
            .defaultAppStorage(defaults)
            .environment(workspace)
            .environment(workspace.store)
            .environmentObject(workspace.chat)
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        let view = HostedView(settings, width: viewport.width, height: viewport.height)
        defer { view.close() }

        func closeFrame() -> CGRect? {
            view.widgetElements().first { $0.id == "settings-close" && $0.isEnabled && $0.role == .button }?.frame
        }
        try await view.wait(for: "Settings Close") { closeFrame()?.isEmpty == false }
        let rect = try #require(closeFrame())
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let hit = view.host.accessibilityHitTest(center) as AnyObject?
        let windowHit = view.window.accessibilityHitTest(center) as AnyObject?
        #expect(hit?.accessibilityIdentifier?() == "settings-close")
        #expect(windowHit?.accessibilityIdentifier?() == "settings-close")
    }
}
