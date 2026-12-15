import AppKit
import Foundation
import Testing
@testable import Multplx

@Test func workspaceZoomIsBoundedAndReversible() {
    var zoom = WorkspaceZoom()
    #expect(zoom.scale == 1)
    for _ in 0..<10 { zoom.increase() }
    #expect(!zoom.canIncrease && zoom.scale == 1.3)
    for _ in 0..<10 { zoom.decrease() }
    #expect(!zoom.canDecrease && zoom.scale == 0.8)
    zoom.reset()
    #expect(zoom.scale == 1)
    zoom.increase()
    zoom.decrease()
    #expect(zoom.scale == 1)
}

@Test @MainActor
func workspaceZoomExcludesWindowButtonsAndRespectsDoubleClickPreferences() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    let blank = CGPoint(x: 220, y: window.frame.height - 12)
    let shouldZoom = WorkspaceTitlebar.WindowAttachment.shouldZoom
    #expect(shouldZoom(window, blank, nil))
    #expect(shouldZoom(window, blank, "Maximize"))
    for preference in ["Fill", "Minimize", "None"] {
        #expect(!shouldZoom(window, blank, preference))
    }
    #expect(!shouldZoom(window, CGPoint(x: 220, y: 50), nil))
    for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
        let button = try #require(window.standardWindowButton(type))
        let center = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        #expect(!shouldZoom(window, center, nil))
    }
}

@Test @MainActor
func workspaceYieldsTheTitlebarDuringFullScreenAndRestoresItOnExit() {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.title = "Multplx"
    let attachment = WorkspaceTitlebar.WindowAttachment()
    window.contentView?.addSubview(attachment)
    #expect(window.title == "Multplx")
    #expect(window.titleVisibility == .hidden)
    #expect(window.titlebarAppearsTransparent)
    #expect(window.styleMask.contains(.fullSizeContentView))

    let center = NotificationCenter.default
    center.post(name: NSWindow.willEnterFullScreenNotification, object: window)
    #expect(!window.titlebarAppearsTransparent)
    #expect(!window.styleMask.contains(.fullSizeContentView))
    attachment.viewDidMoveToWindow()
    #expect(!window.titlebarAppearsTransparent)

    center.post(name: NSWindow.willExitFullScreenNotification, object: window)
    #expect(!window.titlebarAppearsTransparent)
    center.post(name: NSWindow.didExitFullScreenNotification, object: window)
    #expect(window.titlebarAppearsTransparent)
    #expect(window.styleMask.contains(.fullSizeContentView))

    attachment.detach()
    #expect(window.title == "Multplx")
    #expect(window.titleVisibility == .visible)
    #expect(!window.titlebarAppearsTransparent)
    #expect(!window.styleMask.contains(.fullSizeContentView))
}

@Test @MainActor func menuBarGeometryUsesTheDisplayTopAndExcludesTheNotch() {
    let display = CGRect(x: -500, y: 100, width: 1_000, height: 600)
    let strip = CGRect(x: -500, y: 670, width: 1_000, height: 30)
    let workArea = CGRect(x: -500, y: 100, width: 1_000, height: 570)
    #expect(StatusMenu.usableMenuAreas(display: display, workArea: workArea, thickness: 22,
                                     left: nil, right: nil) == [strip])
    #expect(StatusMenu.usableMenuAreas(display: display, workArea: display, thickness: 30,
                                     left: nil, right: nil) == [strip])
}

@Test @MainActor func statusItemFitsInFullHeightBesideCameraNotch() {
    let display = CGRect(x: 0, y: 0, width: 1_512, height: 982)
    let workArea = CGRect(x: 0, y: 0, width: 1_512, height: 949)
    let left = CGRect(x: 0, y: 949, width: 663, height: 33)
    let right = CGRect(x: 848, y: 949, width: 664, height: 33)
    let areas = StatusMenu.usableMenuAreas(display: display, workArea: workArea, thickness: 22,
                                         left: left, right: right)
    #expect(areas == [left, right])
    #expect(StatusMenu.statusItemFits(CGRect(x: 642, y: 954.5, width: 22, height: 22), in: areas))
    #expect(!StatusMenu.statusItemFits(CGRect(x: 660, y: 954.5, width: 22, height: 22), in: areas))
}

@Test @MainActor func statusPopupFitsBelowTheItemOnTheInvokingDisplay() {
    let workArea = CGRect(x: -1_024, y: 130, width: 1_024, height: 600)
    let menuArea = CGRect(x: -1_024, y: 730, width: 1_024, height: 28)
    let primaryItem = CGRect(x: 900, y: 960, width: 24, height: 24)
    let click = CGPoint(x: -16, y: 748)
    let item = StatusMenu.statusItemAnchor(primaryItem, at: click, in: menuArea)
    #expect(item.midX == click.x && item.midY == menuArea.midY)
    #expect(StatusMenu.statusItemAnchor(item, at: click, in: menuArea) == item)
    let popup = StatusPopupWindow.placement(below: item, in: workArea)
    #expect(workArea.contains(popup))
    #expect(popup.size == StatusPanel.preferredSize)
    #expect(popup.maxX < workArea.maxX)
    #expect(popup.maxY < item.minY)

    let compact = CGRect(x: 800, y: -200, width: 340, height: 300)
    let compactItem = CGRect(x: 820, y: 102, width: 24, height: 24)
    let compactPopup = StatusPopupWindow.placement(below: compactItem, in: compact)
    #expect(compact.contains(compactPopup))
    #expect(compactPopup.width < popup.width && compactPopup.height < popup.height)
}

@Test @MainActor func statusPopupCanReceiveKeysAcrossFullscreenSpacesWithoutActivating() {
    _ = NSApplication.shared
    let popup = StatusPopupWindow()
    #expect(popup.styleMask.contains(.nonactivatingPanel))
    #expect(popup.collectionBehavior.contains([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]))
    #expect(!popup.hidesOnDeactivate)
    #expect(popup.canBecomeKey && !popup.canBecomeMain)
}

@Test @MainActor
func statusMarksUseTemplateRenderingAtMenuBarSize() {
    let mark = AppBrand.statusMark
    let attention = AppBrand.attentionMark
    #expect(mark.isTemplate && attention.isTemplate)
    #expect(mark.size == NSSize(width: 21, height: 17))
    #expect(attention.size == mark.size)
    #expect(mark.tiffRepresentation != attention.tiffRepresentation)
}

@Test
func statusSectionsKeepCompletedWorkAvailableAlongsideAttention() throws {
    let sample = PortfolioSnapshot.preview
    let active = Set(StatusScope.active.tasks(in: sample).map(\.taskID))
    let completed = Set(StatusScope.completed.tasks(in: sample).map(\.taskID))
    #expect(active.contains("checkout"))
    #expect(completed == ["inventory", "docs"])
    #expect(active.isDisjoint(with: completed))
    #expect(sample.attention.contains { $0.taskKey.hasSuffix("#task:inventory") })
    #expect(StatusScope.active.tasks(in: nil).isEmpty)

    let claimed = try PortfolioSnapshot.decode(Data("""
        {"snapshot":{"mx_home":"/example","portfolio":{"schema":"mx-portfolio.v1","tasks":[
          {"key":"claim","id":"claim","state":"done","completion":{"kind":"worker-reported-done"}},
          {"key":"archived","id":"archived","state":"retired"}
        ]}}}
        """.utf8))
    #expect(StatusScope.active.tasks(in: claimed).map(\.taskID) == ["claim"])
    #expect(StatusScope.completed.tasks(in: claimed).isEmpty)
}

@Test @MainActor
func workspaceZoomFitsTheVisibleDisplayWithoutHidingSettingsOrTheComposer() {
    let fit = WorkspaceTitlebar.WindowAttachment.fittedFrame
    let display = CGRect(x: 0, y: 62, width: 1024, height: 675)
    let zoomed = CGRect(x: 54, y: 37, width: 1020, height: 700)
    let corrected = fit(zoomed, display)
    #expect(corrected == CGRect(x: 4, y: 62, width: 1020, height: 675))
    #expect(fit(corrected, display) == corrected)

    let secondary = CGRect(x: -1350, y: -460, width: 1280, height: 800)
    let shifted = CGRect(x: -1430, y: -240, width: 1060, height: 680)
    #expect(fit(shifted, secondary) == CGRect(x: -1350, y: -340, width: 1060, height: 680))
    let placed = CGRect(x: -1300, y: -320, width: 1060, height: 620)
    #expect(fit(placed, secondary) == placed)

    var zoom = WorkspaceZoom()
    for _ in 0..<3 { zoom.increase() }
    #expect(zoom.minimumContentSize(in: secondary.size) == CGSize(width: 1105, height: 702))
    let content = CGSize(width: display.width, height: display.height - 52)
    #expect(zoom.minimumContentSize(in: content) == content)
    zoom.reset()
    #expect(zoom.minimumContentSize(in: content) == CGSize(width: 850, height: 540))
}

extension NativeSessionTests {
    @Test(arguments: [CGSize(width: 1174, height: 827), CGSize(width: 2560, height: 1440)]) @MainActor
    func settingsShowsMenuBarFailureAndActivityFallbackWithoutChangingTheSystemMenu(display: CGSize) async throws {
        let workspace = Workspace(demo: true)
        let warning = "The item is hidden. Open Workspace Activity instead."
        var requests = 0
        let size = RuntimeSetup.size(on: display, scale: workspace.zoom.scale)
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: {
            requests += 1
            return warning
        }, section: .menuBar, displayLimit: display), width: size.width, height: size.height)
        defer { view.close() }
        // The navigation rail and the selected pane scroll independently.
        func content() -> NSScrollView? {
            view.views(NSScrollView.self).first { $0.bounds.width > size.width / 2 }
        }
        try await view.wait(for: "menu bar settings") { content() != nil }
        view.window.displayIfNeeded()
        await Task.yield()
        let scroll = try #require(content())
        let area = scroll.convert(scroll.bounds, to: view.host)
        // Rows are centered inside the scroll viewport on wide displays.
        let trailing = area.midX + min(area.width, RuntimeSetup.optionsWidth) / 2
        try view.click(CGPoint(x: trailing - 84, y: area.minY + 72))
        try await view.wait(for: "Restore button in pane \(area)") { requests == 1 }
        func result() -> NSView? { view.displayedText(warning) }
        try await view.wait(for: "item visibility diagnostic") { result() != nil }
        #expect(requests == 1)
        #expect(workspace.sheet == nil)
        let field = try #require(result())
        let line = field.convert(field.bounds, to: view.host)
        // The keyboard shortcut hint sits between the result and the activity button.
        try view.click(CGPoint(x: line.minX + 85, y: line.maxY + 56))
        try await view.wait(for: "workspace activity fallback") { workspace.sheet?.id == WorkspaceSheet.activity.id }
        #expect(requests == 1)
    }
}
