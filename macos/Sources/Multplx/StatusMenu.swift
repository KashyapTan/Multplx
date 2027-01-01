import ScrollChrome
import SwiftUI
import OSLog

enum AppBrand {
    static let workspaceMark = artwork("Multplx-White")
    static let horizontal = artwork("Multplx-Horizontal-White")

    private static func artwork(_ name: String) -> NSImage {
        // Signed apps copy the SVGs directly. Only SwiftPM has a module bundle.
        let url = Bundle.main.url(forResource: name, withExtension: "svg")
            ?? (Bundle.main.bundleURL.pathExtension == "app" ? nil
                : Bundle.module.url(forResource: name, withExtension: "svg"))
        return url.flatMap(NSImage.init(contentsOf:)) ?? NSImage(size: NSSize(width: 1, height: 1))
    }

    static let statusMark = makeStatusMark(attention: false)
    static let attentionMark = makeStatusMark(attention: true)

    private static func makeStatusMark(attention: Bool) -> NSImage {
        let source = Bundle.main.url(forResource: "StatusLogo", withExtension: "png")
            .flatMap(NSImage.init(contentsOf:)) ?? workspaceMark
        // The SVG's outer circle spans 200 of 240 units. Keep its full
        // canvas centered, leaving the corner free for the attention dot.
        let side: CGFloat = 20
        let image = NSImage(size: NSSize(width: 21, height: 17), flipped: false) { rect in
            source.draw(in: NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side))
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
    private enum ItemVisibility: String {
        case visible, unavailable, hidden, occluded, outsideMenuArea, unknownDisplay
    }

    #if MULTPLX_UI_TESTS
    let workspace = Workspace(github: CompanionGitHubReader(defaults: NativeUITestHome.preferences),
                              welcomeDefaults: NativeUITestHome.preferences)
    #else
    let workspace = Workspace()
    #endif
    private var openWorkspace: OpenWindowAction?
    private var statusItem: NSStatusItem?
    private var secretLifecycle: WidgetSecretLifecycle?
    private lazy var popup = StatusPopupWindow()
    private let logger = Logger(subsystem: "com.kashyaptan.multplx", category: "Menu bar")

    func register(window: OpenWindowAction) { openWorkspace = window }

    // macOS may restore only the widget if Home was closed before Quit.
    // A later main-window registration always takes precedence.
    func registerFallback(window: OpenWindowAction) {
        if openWorkspace == nil { openWorkspace = window }
    }

    @objc private func revalidateConnection(_ note: Notification) {
        guard !workspace.demo else { return }
        workspace.widgets.recoverSleepIfNeeded(demo: workspace.demo)
        Task { await workspace.host.revalidateAfterWake() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !workspace.demo else { return }
        Task {
            await workspace.host.becameActive()
            guard !workspace.widgets.quitting, !workspace.updateHandoff else { return }
            await workspace.providerConnections.updates.becameActive()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        ChatDrafts.flushPendingWrites()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if MacAppUpdateLaunch.handingOff { return .terminateNow }
        if MacAppUpdateLaunch.installing { return .terminateCancel }
        if workspace.widgets.handoff.extensionWrites > 0 { return waitForSave("A widget") }
        return workspace.widgets.handoff.requestQuit { reviewQuit(sender) }
    }

    private func waitForSave(_ name: String) -> NSApplication.TerminateReply {
        let alert = NSAlert()
        alert.messageText = name + " is still saving"
        alert.informativeText = "Wait for saving to finish, then quit again."
        alert.runModal(outsideCancel: .alertFirstButtonReturn)
        return .terminateCancel
    }

    private func reviewQuit(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if workspace.copyTrayWrites.busy { return waitForSave("Copy Tray") }
        guard workspace.widgetNotes.confirmQuit() else { return .terminateCancel }
        let host = workspace.host
        guard !workspace.demo, let snapshot = host.snapshot, snapshot.main != nil else { return finishQuit(sender) }
        let connection = host.connectionGeneration
        let activation = host.wakeGeneration
        let affected = snapshot.affectedAttempts
        let background = snapshot.service == "background" && host.isReady
        let needsReview = !affected.isEmpty || snapshot.otherSessionsNeedAttention
        if !host.isReady && needsReview {
            let prompt = NSAlert()
            prompt.messageText = "Work could still be running"
            prompt.informativeText = "The workspace connection is unverified. Reconnect to check active work before quitting."
            prompt.addButton(withTitle: "Cancel Quit")
            prompt.addButton(withTitle: "Quit Without Confirmation")
            return prompt.runModal(outsideCancel: .alertFirstButtonReturn) == .alertSecondButtonReturn ? finishQuit(sender) : .terminateCancel
        }
        if needsReview {
            let prompt = NSAlert()
            prompt.messageText = background ? "Keep active work running?" : "Stop active work and quit?"
            let details = (affected.map { "\($0.name) · \($0.target.attemptID)" }
                + snapshot.otherSessionSummaries).joined(separator: "\n")
            let explanation = background
                ? "The background service will continue these attempts after Quit."
                : "Quit & Stop will pause admission and checkpoint these attempts. Unconfirmed work will need review."
            prompt.informativeText = explanation + "\n\n" + details
            prompt.addButton(withTitle: "Cancel Quit")
            if background { prompt.addButton(withTitle: "Quit") }
            prompt.addButton(withTitle: "Quit & Stop")
            let answer = prompt.runModal(outsideCancel: .alertFirstButtonReturn)
            if answer == .alertFirstButtonReturn { return .terminateCancel }
            if background && answer == .alertSecondButtonReturn { return finishQuit(sender) }
        } else if background || !host.isReady { return finishQuit(sender) }
        return finishQuit(sender) {
            guard connection == host.connectionGeneration, activation == host.wakeGeneration else {
                throw NativeHostError.stale
            }
            try await host.stopForUserQuit(snapshot)
        }
    }

    private func finishQuit(_ sender: NSApplication,
                            stopHost: (@MainActor () async throws -> Void)? = nil) -> NSApplication.TerminateReply {
        if stopHost == nil && !workspace.widgets.awake.needsCleanup && !workspace.host.hasWidgetMounts {
            workspace.host.finishSession()
            return .terminateNow
        }
        Task {
            if workspace.widgets.awake.needsCleanup, !(await workspace.widgets.awake.prepareToQuit()) {
                let warning = NSAlert()
                warning.messageText = "Stay Awake could not confirm that the timer stopped"
                warning.informativeText = "Sleep may still be disabled on this Mac. Cancel and check Stay Awake in Settings → Widgets to restore it."
                warning.addButton(withTitle: "Cancel Quit")
                warning.addButton(withTitle: "Quit Anyway")
                guard warning.runModal(outsideCancel: .alertFirstButtonReturn) == .alertSecondButtonReturn else {
                    workspace.widgets.handoff.cancelQuit()
                    showWorkspace()
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            do {
                if stopHost == nil { await workspace.host.releaseWidgetViewer() }
                try await stopHost?()
                workspace.host.finishSession()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                workspace.widgets.handoff.cancelQuit()
                let failure = NSAlert()
                failure.messageText = "Couldn’t confirm that work stopped"
                failure.informativeText = error.localizedDescription
                failure.addButton(withTitle: "Return to Workspace")
                failure.runModal(outsideCancel: .alertFirstButtonReturn)
                showWorkspace()
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AstraInputMode.shared.install()
        NSApp.mainMenu?.applyAstraTypography()
        NotificationCenter.default.addObserver(self, selector: #selector(prepareMenu(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
        guard MacAppUpdateLaunch.mayOpenWorkspace() else {
            NSApp.terminate(nil)
            return
        }
        #if MULTPLX_UI_TESTS
        // Exercise both system appearances without writing a preference or
        // changing the runner's desktop. AppKit can ignore -AppleInterfaceStyle.
        switch ProcessInfo.processInfo.environment["MX_UI_TEST_APPEARANCE"] {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        #endif
        workspace.widgets.recoverSleepIfNeeded(demo: workspace.demo)
        if !workspace.demo {
            secretLifecycle = WidgetSecretLifecycle(vault: workspace.widgets.extensions.secretVault,
                                                    center: NSWorkspace.shared.notificationCenter)
            secretLifecycle?.bind(workspace.host)
        }
        installStatusItem()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(revalidateConnection),
                                                         name: NSWorkspace.didWakeNotification, object: nil)
        workspace.start { [weak self] key in
            guard let self else { return }
            workspace.openNotice(task: key)
            showWorkspace()
        }
        if MacAppUpdateLaunch.reviewAfterLaunch {
            Task {
                await workspace.host.refresh()
                workspace.sheet = .setup
            }
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "Multplx.status"
        item.isVisible = true
        item.button?.setAccessibilityLabel("Multplx")
        item.button?.setAccessibilityIdentifier("multplx-status-item")
        item.button?.target = self
        item.button?.action = #selector(toggleStatusPopup)
        statusItem = item
        updateAttention()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Another visible window can belong to a widget. Only the main
        // workspace installs this focus anchor.
        let main = workspace.overlayFocus.anchor?.window
        guard openWorkspace != nil, !flag || main?.isVisible != true || main?.isMiniaturized == true else { return true }
        showWorkspace()
        return false
    }

    @objc private func prepareMenu(_ notification: Notification) {
        (notification.object as? NSMenu)?.applyAstraTypography()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.applyAstraTypography()
        let item = NSMenuItem(title: "Workspace Activity", action: #selector(openActivityInWorkspace), keyEquivalent: "")
        item.target = self
        if let image = AstraResources.image("Icons/activity.svg")?.copy() as? NSImage {
            image.size = NSSize(width: 16, height: 16)
            image.isTemplate = true
            item.image = image
        }
        menu.addItem(item)
        return menu
    }

    func restoreStatusItem() -> String {
        if let statusItem { statusItem.isVisible = true }
        else { installStatusItem() }
        let (_, visibility) = statusButton(logGeometry: true)
        let fallback = "Open Workspace Activity from the toolbar or with Shift-Command-M."
        switch visibility {
        case .visible:
            return "The Multplx menu bar item is visible."
        case .outsideMenuArea:
            return "The Multplx item is outside the display’s usable menu bar. \(fallback)"
        case .occluded:
            return "macOS reports that the Multplx item is obscured. \(fallback)"
        case .unavailable, .hidden, .unknownDisplay:
            return "Check Multplx in System Settings → Menu Bar. \(fallback)"
        }
    }

    func showWorkspaceActivity() {
        if let button = statusButton().button {
            toggleStatusPopup(button)
        } else {
            openActivityInWorkspace()
        }
    }

    @objc private func openActivityInWorkspace() {
        showWorkspace()
        workspace.sheet = .activity
    }

    private func statusButton(logGeometry: Bool = false) -> (button: NSStatusBarButton?, visibility: ItemVisibility) {
        let button = statusItem?.button
        let window = button?.window
        let frame = button.flatMap(statusAnchor)
        let screen = frame.flatMap { frame in
            NSScreen.screens.first { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }
        } ?? window?.screen ?? NSScreen.main
        let nominalThickness = NSStatusBar.system.thickness
        let auxiliaryLeft = screen?.auxiliaryTopLeftArea
        let auxiliaryRight = screen?.auxiliaryTopRightArea
        let areas = screen.map { screen in
            Self.usableMenuAreas(display: screen.frame, workArea: screen.visibleFrame, thickness: nominalThickness,
                                 left: auxiliaryLeft, right: auxiliaryRight)
        } ?? []
        let itemVisible = statusItem?.isVisible == true
        let windowVisible = window?.isVisible == true
        let buttonHidden = button?.isHidden == true
        let windowUnoccluded = window?.occlusionState.contains(.visible) == true
        let visibility: ItemVisibility
        if button == nil || window == nil { visibility = .unavailable }
        else if !itemVisible || !windowVisible || buttonHidden { visibility = .hidden }
        else if let frame, !frame.isEmpty, screen != nil {
            if !Self.statusItemFits(frame, in: areas) { visibility = .outsideMenuArea }
            else { visibility = windowUnoccluded ? .visible : .occluded }
        } else { visibility = .unknownDisplay }
        if logGeometry {
            let buttonFrame = frame.map(NSStringFromRect) ?? "none"
            let displayFrame = screen.map { NSStringFromRect($0.frame) } ?? "none"
            let workArea = screen.map { NSStringFromRect($0.visibleFrame) } ?? "none"
            let left = auxiliaryLeft.map(NSStringFromRect) ?? "none"
            let right = auxiliaryRight.map(NSStringFromRect) ?? "none"
            let menuAreas = areas.map(NSStringFromRect).joined(separator: ", ")
            logger.notice("Restore status item: reason=\(visibility.rawValue, privacy: .public) itemVisible=\(itemVisible) buttonHidden=\(buttonHidden) windowVisible=\(windowVisible) windowUnoccluded=\(windowUnoccluded) frame=\(buttonFrame, privacy: .public) display=\(displayFrame, privacy: .public) workArea=\(workArea, privacy: .public) nominalThickness=\(nominalThickness) auxiliaryLeft=\(left, privacy: .public) auxiliaryRight=\(right, privacy: .public) usableMenuAreas=[\(menuAreas, privacy: .public)]")
        }
        return (visibility == .visible ? button : nil, visibility)
    }

    static func usableMenuAreas(display: NSRect, workArea: NSRect, thickness: CGFloat,
                                left: NSRect?, right: NSRect?) -> [NSRect] {
        // AppKit supplies the unobscured areas on either side of a camera notch in screen coordinates.
        let auxiliary = [left, right].compactMap { $0?.intersection(display) }.filter { !$0.isEmpty }
        if !auxiliary.isEmpty { return auxiliary }

        // The display can reserve more room than the system status bar's nominal thickness.
        let height = min(display.height, max(thickness, display.maxY - workArea.maxY))
        return [NSRect(x: display.minX, y: display.maxY - height, width: display.width, height: height)]
    }

    static func statusItemFits(_ frame: NSRect, in areas: [NSRect]) -> Bool {
        areas.contains { $0.insetBy(dx: -1, dy: -1).contains(frame) }
    }

    static func statusItemAnchor(_ reported: NSRect, at click: NSPoint, in menuArea: NSRect) -> NSRect {
        if menuArea.intersects(reported) { return reported }
        // A mirrored status item can report its window on a different display from the click.
        return NSRect(x: click.x - reported.width / 2, y: menuArea.midY - reported.height / 2,
                      width: reported.width, height: reported.height)
    }

    private func statusAnchor(_ button: NSStatusBarButton) -> NSRect? {
        button.window?.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func updateAttention() {
        let count = withObservationTracking {
            workspace.application.menuBarAttention ? workspace.attentionCount : 0
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateAttention() }
        }
        guard let button = statusItem?.button else { return }
        let image = count > 0 ? AppBrand.attentionMark : AppBrand.statusMark
        if button.image !== image { button.image = image }
        let detail = count > 0 ? "\(count) need attention" : "Workspace overview"
        let hint = "Multplx · \(detail)"
        if button.toolTip != hint {
            button.toolTip = hint
            button.setAccessibilityValue(detail)
        }
    }

    @objc private func toggleStatusPopup(_ button: NSStatusBarButton) {
        if popup.isVisible {
            popup.dismiss()
            return
        }
        guard var anchor = statusAnchor(button), !anchor.isEmpty,
              var screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) })
                ?? button.window?.screen else { return }
        if NSApp.currentEvent?.type == .leftMouseUp {
            let click = NSEvent.mouseLocation
            if let clickedScreen = NSScreen.screens.first(where: { $0.frame.contains(click) }), clickedScreen != screen {
                let menuAreas = Self.usableMenuAreas(display: clickedScreen.frame, workArea: clickedScreen.visibleFrame,
                                                     thickness: NSStatusBar.system.thickness,
                                                     left: clickedScreen.auxiliaryTopLeftArea, right: clickedScreen.auxiliaryTopRightArea)
                if let area = menuAreas.first(where: { $0.contains(click) }) {
                    anchor = Self.statusItemAnchor(anchor, at: click, in: area)
                    screen = clickedScreen
                }
            }
        }
        let frame = StatusPopupWindow.placement(below: anchor, in: screen.visibleFrame)
        popup.present(at: frame, anchor: anchor, statusWindow: button.window) {
            StatusPanel(workspace: workspace, notices: workspace.notices, size: frame.size) { [weak self] in
                self?.showWorkspace()
            }
            .environment(workspace.host)
            .environment(workspace.store)
            .environmentObject(workspace.chat)
        }
    }

    func showWorkspace() {
        popup.dismiss()
        NSApp.activate(ignoringOtherApps: true)
        openWorkspace?(id: "workspace", value: WorkspaceWindow.main)
    }
}
