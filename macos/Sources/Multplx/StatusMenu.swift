import SwiftUI
import OSLog

enum AppBrand {
    private static let source: NSImage? = {
        let url = Bundle.main.url(forResource: "StatusLogo", withExtension: "png")
            ?? Bundle.module.url(forResource: "xpdite-logo-github-bg", withExtension: "svg")
        return url.flatMap(NSImage.init(contentsOf:))
    }()

    static let statusMark = makeStatusMark(attention: false)
    static let attentionMark = makeStatusMark(attention: true)

    private static func makeStatusMark(attention: Bool) -> NSImage {
        let source = source ?? NSImage(systemSymbolName: "arrow.up.right.circle", accessibilityDescription: nil)!
        let width: CGFloat = 17
        let height = width * source.size.height / source.size.width
        let image = NSImage(size: NSSize(width: 21, height: 17), flipped: false) { rect in
            source.draw(in: NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height))
            if attention {
                NSColor.white.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 3, y: rect.maxY - 3, width: 3, height: 3)).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Multplx"
        return image
    }
}

enum WorkspaceWindow: Codable, Hashable { case main }

@MainActor
final class StatusMenu: NSObject, NSApplicationDelegate {
    let workspace = Workspace()
    private var openWorkspace: OpenWindowAction?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let logger = Logger(subsystem: "com.kashyaptan.multplx", category: "Menu bar")

    func register(window: OpenWindowAction) { openWorkspace = window }

    func applicationWillFinishLaunching(_ notification: Notification) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MX_TEST_CONSOLE_FIXTURE"] == "1" else { return }
        switch environment["MX_TEST_CONSOLE_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStatusItem()
        workspace.start { [weak self] key in
            guard let self else { return }
            if let key { workspace.showTask(key) } else { workspace.tab = .chat }
            showWorkspace()
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "Multplx.status"
        item.isVisible = true
        item.button?.setAccessibilityLabel("Multplx")
        item.button?.setAccessibilityIdentifier("multplx-status-item")
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        statusItem = item
        popover.behavior = .transient
        updateAttention()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, openWorkspace != nil else { return true }
        showWorkspace()
        return false
    }

    func restoreStatusItem() -> String {
        if let statusItem { statusItem.isVisible = true }
        else { installStatusItem() }
        if visibleStatusButton() != nil { return "The Multplx menu bar item is visible." }
        return "Check Multplx in System Settings → Menu Bar. If the menu bar is full, open Workspace Activity here or with Shift-Command-M."
    }

    func showWorkspaceActivity() {
        if visibleStatusButton() != nil {
            togglePopover()
        } else {
            showWorkspace()
            workspace.showingActivity.toggle()
        }
    }

    private func visibleStatusButton() -> NSStatusBarButton? {
        guard let statusItem, statusItem.isVisible,
              let button = statusItem.button, let window = button.window,
              window.isVisible, window.occlusionState.contains(.visible), !button.isHidden else {
            logger.debug("The registered status item has no visible window.")
            return nil
        }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard !frame.isEmpty, NSScreen.screens.contains(where: { screen in
            guard screen.frame.contains(frame) else { return false }
            let left = screen.auxiliaryTopLeftArea
            let right = screen.auxiliaryTopRightArea
            guard let left, let right, frame.minY >= left.minY else { return true }
            return left.contains(frame) || right.contains(frame)
        }) else {
            logger.debug("Status item frame is outside the visible menu bar: \(NSStringFromRect(frame), privacy: .public)")
            return nil
        }
        return button
    }

    private func updateAttention() {
        let count = withObservationTracking { workspace.attentionCount } onChange: { [weak self] in
            Task { @MainActor in self?.updateAttention() }
        }
        let detail = count > 0 ? "\(count) need attention" : "Workspace overview"
        statusItem?.button?.image = count > 0 ? AppBrand.attentionMark : AppBrand.statusMark
        statusItem?.button?.toolTip = "Multplx · \(detail)"
        statusItem?.button?.setAccessibilityValue(detail)
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        popover.contentViewController = NSHostingController(rootView:
            StatusPanel(workspace: workspace, notices: workspace.notices) { [weak self] in self?.showWorkspace() })
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func showWorkspace() {
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        openWorkspace?(id: "workspace", value: WorkspaceWindow.main)
    }
}
