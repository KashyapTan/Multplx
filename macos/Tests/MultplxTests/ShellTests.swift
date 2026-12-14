import AppKit
import Foundation
import SwiftTerm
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

@Test
func consoleSheetUsesMostOfCompactDisplayAndCapsOnLargeDisplay() {
    let compact = CGSize(width: 1024, height: 673)
    let size = ConsoleSheetLayout.size(on: compact)
    #expect(size.width > 0.90 * compact.width)
    #expect(size.height > 0.90 * compact.height)
    #expect(size.width < compact.width && size.height < compact.height)
    let smaller = ConsoleSheetLayout.size(on: CGSize(width: 800, height: 500))
    #expect(smaller.width < 800 && smaller.height < 500)
    #expect(ConsoleSheetLayout.size(on: CGSize(width: 3840, height: 2160)) == CGSize(width: 1440, height: 960))
}

@Test
func consoleStylesOnlyTheAppOwnedTmuxSessionWithStockColors() async throws {
    let fixture = try ChatProviderFixture()
    try fixture.mark("console-owned")
    try fixture.mark("custom-console-style")
    _ = try await ChatRuntime.terminalCommand(home: fixture.home, environment: fixture.environment)
    #expect(fixture.calls("set-option").isEmpty)

    try fixture.unmark("custom-console-style")
    _ = try await ChatRuntime.terminalCommand(home: fixture.home, environment: fixture.environment)
    #expect(fixture.calls("set-option").count == 1)
    #expect(fixture.calls("set-option").first?["args"] as? [String] == [
        "-L", ChatRuntime.socketName(fixture.home), "set-option", "-o", "-t", "=orchestrator:",
        "status-style", "fg=default,bg=default,dim"
    ])
}

@Test @MainActor
func consoleRethemesProviderColorsAndKeepsDimTruecolorLegible() throws {
    _ = NSApplication.shared
    let light = ConsolePalette(dark: false)
    let viewport = ConsoleViewport(fontSize: ConsoleTypography.defaultSize, palette: light) { _ in }
    viewport.frame = NSRect(x: 0, y: 0, width: 400, height: 120)
    viewport.layoutSubtreeIfNeeded()
    let terminal = viewport.terminal
    terminal.feed(text: "\u{1b}[?25l\u{1b}[2;38;2;117;124;138m\(String(repeating: "M", count: 40))\u{1b}[0m")
    let original = try #require(terminal.terminalContentSnapshot(region: .viewport))
    let firstCell = try #require(original.rows.first?.cells.first)
    #expect(firstCell.attribute.fg == .trueColor(red: 117, green: 124, blue: 138))
    #expect(firstCell.attribute.style.contains(.dim))

    for palette in [light, ConsolePalette(dark: true)] {
        viewport.applyPalette(palette)
        let content = try #require(terminal.terminalContentSnapshot(region: .viewport))
        #expect(Array(content.palette.prefix(16)) == palette.ansi)
        #expect(content.rows == original.rows)
        #expect(terminal.nativeBackgroundColor == palette.background)
        #expect(terminal.nativeForegroundColor == palette.foreground)
        #expect(terminal.selectedTextBackgroundColor == palette.selection)
        #expect(terminal.selectedTextForegroundColor == palette.foreground)
        #expect(terminal.caretColor == palette.accent)
        #expect(terminal.caretTextColor == palette.background)
        #expect(terminal.minimumContrastRatio == 4.5)
        let contrast = try renderedConsoleContrast(terminal)
        #expect(contrast >= 4.2, "Muted RGB glyphs should stay legible in \(palette.dark ? "dark" : "light") appearance.")
    }
}

@MainActor
private func renderedConsoleContrast(_ terminal: TerminalView) throws -> CGFloat {
    let bounds = terminal.bounds
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width),
                                              pixelsHigh: Int(bounds.height), bitsPerSample: 8, samplesPerPixel: 4,
                                              hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                              bytesPerRow: 0, bitsPerPixel: 0))
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    terminal.draw(bounds)
    NSGraphicsContext.restoreGraphicsState()

    func brightness(_ color: NSColor) -> CGFloat {
        func linear(_ value: CGFloat) -> CGFloat {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }

    let canvas = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
    let background = brightness(canvas) + 0.05
    var highest: CGFloat = 1
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide / 2 {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let foreground = brightness(color) + 0.05
            highest = max(highest, foreground / background, background / foreground)
        }
    }
    return highest
}

@Test @MainActor
func consoleProcessStartsAtLaidOutSizeAndReceivesPTYResizes() async throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }

    let sizes = scratch.appendingPathComponent("sizes")
    let script = """
        /bin/stty size > "$1"
        while IFS= read -r line; do
            /bin/stty size >> "$1"
        done
        """
    let viewport = ConsoleViewport(fontSize: ConsoleTypography.defaultSize, palette: ConsolePalette(dark: false)) { terminal in
        terminal.startProcess(executable: "/bin/sh", args: ["-c", script, "console-fixture", sizes.path])
    }
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { viewport.stop(); window.close() }
    window.contentView = viewport
    viewport.layoutSubtreeIfNeeded()

    func gridSize() -> [Int] {
        let grid = viewport.terminal.terminalDimensions
        return [grid.rows, grid.cols]
    }

    func recordedSize(at index: Int) async throws -> [Int] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            let rows = try? String(contentsOf: sizes, encoding: .utf8).split(separator: "\n")
            if let rows, rows.indices.contains(index) {
                let dimensions = rows[index].split(separator: " ").compactMap { Int($0) }
                if dimensions.count == 2 { return dimensions }
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        Issue.record("The console fixture did not report PTY size \(index).")
        return []
    }

    let initial = try await recordedSize(at: 0)
    #expect(initial == gridSize())
    #expect((initial.last ?? 0) >= 72)
    #expect(viewport.terminal.frame == viewport.bounds)

    window.setContentSize(NSSize(width: 790, height: 420))
    viewport.layoutSubtreeIfNeeded()
    viewport.terminal.send(txt: "size\n")
    let resized = try await recordedSize(at: 1)
    #expect(resized == gridSize())
    #expect((resized.last ?? 0) > (initial.last ?? 0))
    #expect((resized.first ?? 0) > (initial.first ?? 0))
    #expect(viewport.terminal.frame == viewport.bounds)

    viewport.setFontSize(ConsoleTypography.defaultSize + 2)
    viewport.terminal.send(txt: "size\n")
    let zoomed = try await recordedSize(at: 2)
    #expect(zoomed == gridSize())
    #expect((zoomed.last ?? 0) < (resized.last ?? 0))
    #expect(viewport.terminal.font.pointSize == CGFloat(ConsoleTypography.defaultSize + 2))
    #expect(ConsoleTypography.clamp(Int.max) == ConsoleTypography.maximumSize)
    #expect(ConsoleTypography.clamp(Int.min) == ConsoleTypography.minimumSize)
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
    @Test @MainActor
    func consoleDraftRequiresAnExplicitClickAndRejectsTerminalEscapeSequences() async throws {
        for (draft, expected) in [("Explain the user's draft", "Explain the user's draft"), ("Unsafe \u{1b}[2J draft", "")] {
            let fixture = try ChatProviderFixture()
            var environment = fixture.environment
            environment["HOME"] = fixture.root.path
            // Two sentinels distinguish an implicit paste from what the click sent.
            // A stray newline or second insertion also changes the recorded bytes.
            let script = #"""
            set -eu
            cd "$MX_TEST_CHAT_ROOT"
            stty raw -echo
            touch ready
            IFS= read -r -d '|' before
            printf '%s' "$before" > before
            IFS= read -r -d '|' input
            printf '%s' "$input" > received
            """#
            let command: ConsoleCommand = (URL(fileURLWithPath: "/bin/bash"), ["--noprofile", "--norc", "-c", script], environment)
            var exited = false
            let view = HostedView(ConsolePane(command: command, draft: draft, onExit: { _ in exited = true }))
            defer { view.close() }
            let ready = fixture.root.appendingPathComponent("ready")
            try await view.wait(for: "private terminal") { FileManager.default.fileExists(atPath: ready.path) }
            let viewport = try #require(view.views(ConsoleViewport.self).first)
            let frame = viewport.convert(viewport.bounds, to: view.host)
            let insert = CGPoint(x: frame.maxX - 48, y: frame.minY - 40)
            func draftVisible() -> Bool {
                view.views(NSTextField.self).contains { $0.stringValue == draft }
            }
            try #require(draftVisible())
            viewport.terminal.pasteText("|")
            try view.click(insert)
            if !expected.isEmpty {
                try await view.wait(for: "draft row to disappear") { !draftVisible() }
            } else {
                #expect(draftVisible())
            }
            viewport.terminal.pasteText("|")
            try await view.wait(for: "private terminal to exit") { exited }
            let received = try String(contentsOf: fixture.root.appendingPathComponent("received"), encoding: .utf8)
            #expect(try Data(contentsOf: fixture.root.appendingPathComponent("before")).isEmpty)
            #expect(received == expected)
        }
    }

    @Test @MainActor
    func settingsShowsMenuBarFailureAndActivityFallbackWithoutChangingTheSystemMenu() async throws {
        let workspace = Workspace(demo: true)
        let warning = "The item is hidden. Open Workspace Activity instead."
        var requests = 0
        let size = RuntimeSetup.size(on: NSScreen.main?.visibleFrame.size, scale: workspace.zoom.scale)
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: {
            requests += 1
            return warning
        }, section: .menuBar), width: size.width, height: size.height)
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
        try view.click(CGPoint(x: area.maxX - 84, y: area.minY + 72))
        try await view.wait(for: "Restore button in pane \(area)") { requests == 1 }
        func result() -> NSTextField? { view.views(NSTextField.self).first { $0.stringValue == warning } }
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

    @Test @MainActor
    func providerCommandsRejectMissingTerminalRoutesWithoutStartingAnotherSession() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("live")
        try fixture.mark("console-provider")
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.primaryProvider == .claude && controller.status.needsTerminal })
        let view = HostedView(ProviderConsole(controller: controller, provider: .claude), width: 920, height: 540)
        defer { view.close() }
        func warnings() -> Int {
            view.views(NSTextField.self).filter { $0.stringValue.contains("no verified live terminal route") }.count
        }
        try await view.wait(for: "missing terminal route") { warnings() == 1 }
        // The Commands action at the top right must recheck ownership independently.
        try view.click(CGPoint(x: view.host.bounds.maxX - 66, y: 30))
        try await view.wait(for: "command rejection") { warnings() == 2 }
        #expect(view.views(ConsoleViewport.self).isEmpty)
        #expect(fixture.calls("launch").isEmpty)
        #expect(fixture.calls("new-session").isEmpty)
        #expect(fixture.calls("send-keys").isEmpty)
    }
}
