import AppKit
import Foundation
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testMenuBarActivityAndReopenWorkspace() throws {
        let app = try launch(demo: true)
        let workspace = app.windows["Multplx"]
        let identifiedItem = app.descendants(matching: .any).matching(identifier: "multplx-status-item").firstMatch
        let statusItem = identifiedItem.exists ? identifiedItem : app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        XCTAssertTrue(statusItem.isHittable)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))

        XCUIApplication(bundleIdentifier: "com.apple.finder").activate()
        XCTAssertTrue(statusItem.isHittable)
        statusItem.click()
        let open = app.buttons["Open workspace"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Add invoice payment to checkout")).firstMatch.exists)
        capture(XCUIScreen.main.screenshot(), named: "Multplx menu bar · needs attention")

        app.buttons["status-tab-active"].click()
        XCTAssertTrue(app.buttons["status-task-/sample/Multplx#task:commerce"].waitForExistence(timeout: 5))
        app.buttons["status-tab-completed"].click()
        let completed = app.buttons["status-task-/sample/Multplx#task:docs"]
        XCTAssertTrue(completed.waitForExistence(timeout: 5))
        capture(XCUIScreen.main.screenshot(), named: "Multplx menu bar · completed work")
        completed.click()
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        let completedRow = app.buttons["task-row-/sample/Multplx#task:docs"]
        XCTAssertTrue(completedRow.waitForExistence(timeout: 5))
        XCTAssertTrue(completedRow.isSelected)
        XCTAssertTrue(completedRow.label.hasPrefix("Document local setup"))
        XCTAssertTrue(workspace.buttons["task-view-agent"].waitForExistence(timeout: 5))

        // On a reopened window AppKit exposes selectable text in the AX snapshot
        // even when the predicate index misses its label. Verify the detail header
        // directly, excluding the sidebar button and its combined label.
        var pending = [try workspace.snapshot()]
        var detailText = Set<String>()
        while let element = pending.popLast() {
            if element.elementType == .staticText {
                detailText.insert(element.label)
                if let value = element.value as? String { detailText.insert(value) }
            }
            pending.append(contentsOf: element.children)
        }
        XCTAssertTrue(detailText.contains("docs"))
        XCTAssertTrue(detailText.contains("Document local setup"))
        let activeTab = workspace.buttons["workspace-tab-tasks"]
        XCTAssertTrue(activeTab.isSelected)
        XCTAssertTrue(activeTab.isHittable)
        capture(app.screenshot(), named: "Workspace navigation after reopening from the menu bar")

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        statusItem.click()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.click()
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertEqual(app.windows.matching(identifier: "Multplx").count, 1)

        workspace.buttons["workspace-activity"].click()
        let activity = workspace.sheets.firstMatch
        XCTAssertTrue(activity.waitForExistence(timeout: 5))
        let activeScope = activity.buttons["status-tab-active"]
        XCTAssertTrue(activeScope.waitForExistence(timeout: 5))
        activeScope.click()
        XCTAssertTrue(activity.buttons["status-task-/sample/Multplx#task:commerce"].waitForExistence(timeout: 5))
        activity.buttons["Done"].click()
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
    }

    @MainActor @objc
    func testMenuBarActivityStaysInTheOtherAppsFullscreenSpace() throws {
        let app = try launch(demo: true)
        let statusItem = app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        let menuX = statusItem.frame.midX
        let fixture = try XCTUnwrap(Bundle(for: MultplxUITests.self)
            .object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        let helperURL = URL(fileURLWithPath: fixture).appendingPathComponent("Fullscreen Fixture.app")
        let helper = XCUIApplication(url: helperURL)
        helper.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        helper.launchEnvironment = ["HOME": fixture + "/user", "CFFIXED_USER_HOME": fixture + "/user"]
        addTeardownBlock { @MainActor in
            if helper.state != .notRunning { helper.terminate() }
        }
        helper.launch()
        let fullscreen = helper.windows["Fullscreen fixture ready"]
        XCTAssertTrue(fullscreen.waitForExistence(timeout: 12))
        let helperID = "com.kashyaptan.multplx.fullscreen-fixture"
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, helperID)

        let fullscreenOrigin = fullscreen.coordinate(withNormalizedOffset: .zero)
        let fullscreenFrame = fullscreen.frame
        func click(at element: XCUIElement) {
            // XCTest activates the element's app for a direct click. Keep the event in the fullscreen fixture.
            let frame = element.frame
            fullscreenOrigin.withOffset(CGVector(dx: frame.midX - fullscreenFrame.minX,
                                                 dy: frame.midY - fullscreenFrame.minY)).click()
        }
        fullscreenOrigin.withOffset(CGVector(dx: menuX - fullscreenFrame.minX, dy: 1)).hover()
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: statusItem)
        XCTAssertEqual(XCTWaiter.wait(for: [hittable], timeout: 5), .completed)
        click(at: statusItem)
        let open = app.buttons["Open workspace"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(open.isHittable)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, helperID)
        let bundleID = "com.kashyaptan.multplx"
        let pid = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first).processIdentifier
        let popupLevel = NSWindow.Level.popUpMenu.rawValue
        let onscreen = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
            return windows.contains { window in
                guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                      window[kCGWindowLayer as String] as? Int == popupLevel,
                      let bounds = window[kCGWindowBounds as String] as? [String: Any],
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
                return fullscreenFrame.contains(frame)
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [onscreen], timeout: 5), .completed,
                       "WindowServer did not show the activity popup in the fullscreen window's display")

        click(at: app.buttons["status-tab-completed"])
        XCTAssertTrue(app.buttons["status-task-/sample/Multplx#task:docs"].waitForExistence(timeout: 5))
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, helperID)

        fullscreen.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.8)).click()
        XCTAssertTrue(open.waitForNonExistence(timeout: 5))
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, helperID)
    }

    @MainActor @objc
    func testFirstLaunchInstallsWorkspaceAndShowsDetectedHarnesses() throws {
        let app = try launch(demo: false, freshWorkspace: true)
        let start = app.buttons["Start Fresh"]
        XCTAssertTrue(start.waitForExistence(timeout: 45))
        for harness in ["codex", "claude", "cursor", "pi"] {
            let choice = app.buttons["chat-harness-\(harness)"]
            XCTAssertTrue(choice.exists)
            XCTAssertTrue(choice.isEnabled)
        }
        let selectedProvider = app.buttons["chat-harness-pi"]
        selectedProvider.click()
        XCTAssertTrue(selectedProvider.isSelected)
        XCTAssertTrue(start.isEnabled)
        XCTAssertTrue(app.buttons["Resume Conversation"].isEnabled)
        app.toolbars.buttons["workspace-setup"].click()
        XCTAssertTrue(app.staticTexts["Multplx installed"].waitForExistence(timeout: 10))
        let fixture = try XCTUnwrap(Bundle(for: MultplxUITests.self)
            .object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        assertInstallerCopyAction(in: app, path: fixture + "/first-run/bin/multplx")
        XCTAssertTrue(app.buttons["Run diagnostics"].exists)
        app.buttons["settings-square-terminal"].click()
        XCTAssertTrue(app.buttons["Open Models"].exists)
        app.buttons["settings-bell"].click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "notification-preference").firstMatch.exists)
        app.buttons["settings-panel-top"].click()
        XCTAssertTrue(app.buttons["Restore menu bar item"].exists)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(selectedProvider.isSelected)
        XCTAssertTrue(start.isEnabled)
        let alternative = app.buttons["chat-harness-claude"]
        alternative.click()
        XCTAssertTrue(alternative.isSelected)
        XCTAssertFalse(selectedProvider.isSelected)
        XCTAssertTrue(app.buttons["Resume Conversation"].isEnabled)
    }

    @MainActor @objc
    func testNewChatKeepsExternallyOwnedProviderRunning() throws {
        let app = try launch(demo: false, connectedChat: true)
        let window = app.windows["Multplx"]
        let connected = window.staticTexts["Codex · Connected"]
        XCTAssertTrue(connected.waitForExistence(timeout: 20))
        let newChat = app.buttons["chat-new"]
        XCTAssertTrue(newChat.isHittable)
        newChat.click()
        let openConsole = window.sheets.buttons["Open Console"]
        XCTAssertTrue(openConsole.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Start Fresh"].exists)
        window.sheets.buttons["OK"].click()
        XCTAssertTrue(openConsole.waitForNonExistence(timeout: 5))
        XCTAssertTrue(connected.exists)
    }

    @MainActor @objc
    func testConnectedHistoryResumesAnOlderChatAndStartsNewWithDraftGuard() throws {
        let app = try launch(demo: false, composerGraph: true, managedChat: true)
        let window = app.windows["Multplx"]
        let previous = window.staticTexts["Previous response"]
        XCTAssertTrue(previous.waitForExistence(timeout: 20))
        let history = window.toolbars.buttons["workspace-history"]
        let activity = window.toolbars.buttons["workspace-activity"]
        let settings = window.toolbars.buttons["workspace-setup"]
        let console = window.buttons["chat-console"]
        let newChat = window.buttons["chat-new"]
        XCTAssertLessThan(history.frame.midX, activity.frame.midX)
        XCTAssertLessThan(activity.frame.midX, settings.frame.midX)
        XCTAssertLessThan(console.frame.midX, newChat.frame.midX)
        XCTAssertEqual(console.frame.midX, activity.frame.midX, accuracy: 2)
        XCTAssertEqual(newChat.frame.midX, settings.frame.midX, accuracy: 2)
        XCTAssertEqual(console.frame.midY, newChat.frame.midY, accuracy: 0.5)
        XCTAssertFalse(window.buttons["Reconnect"].exists)
        XCTAssertFalse(window.buttons["chat-appearance"].exists)
        capture(window.screenshot(), named: "Connected Chat · toolbar and header controls")

        let composer = window.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        composer.click()
        composer.typeText("Keep this draft")
        newChat.click()
        XCTAssertTrue(app.staticTexts["Send or clear your draft, including attachments, before changing conversations."].waitForExistence(timeout: 5))
        window.sheets.buttons["OK"].click()
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Keep this draft")

        clickToolbarButton(history)
        let historySheet = window.sheets.firstMatch
        XCTAssertTrue(historySheet.waitForExistence(timeout: 5))
        let older = historySheet.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Orchestrator conversation")).firstMatch
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        older.click()
        XCTAssertTrue(app.staticTexts["Saved answer"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Resume in Chat"].isEnabled)
        historySheet.buttons["Done"].click()
        XCTAssertTrue(historySheet.waitForNonExistence(timeout: 5))
        composer.click()
        composer.typeKey("a", modifierFlags: .command)
        composer.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])

        let agent = window.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "worker-chat-", "#task:nested")).firstMatch
        let worker = window.descendants(matching: .any).matching(identifier: "worker-composer").firstMatch
        XCTAssertTrue(agent.waitForExistence(timeout: 10))
        agent.click()
        XCTAssertTrue(worker.waitForExistence(timeout: 5))
        clickWorkerControl(worker, in: app)
        app.typeText("Worker draft")
        XCTAssertEqual(worker.value as? String, "Worker draft")
        clickToolbarButton(history)
        let current = historySheet.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Latest conversation")).firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 10))
        current.click()
        let open = historySheet.buttons["Open Current Chat"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.click()
        XCTAssertTrue(historySheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertTrue(composer.isEnabled)
        XCTAssertEqual(composer.value as? String, "")
        window.buttons["Return to agent draft"].click()
        XCTAssertTrue(worker.waitForExistence(timeout: 5))
        XCTAssertEqual(worker.value as? String, "Worker draft")
        clickWorkerControl(worker, in: app)
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])

        clickToolbarButton(history)
        XCTAssertTrue(historySheet.waitForExistence(timeout: 5))
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        older.click()
        let resume = app.buttons["Resume in Chat"]
        XCTAssertTrue(resume.isEnabled)
        resume.click()
        let confirmResume = window.sheets.buttons["Resume Conversation"]
        XCTAssertTrue(confirmResume.waitForExistence(timeout: 5))
        confirmResume.click()
        XCTAssertTrue(window.staticTexts["Resumed conversation response"].waitForExistence(timeout: 12))
        XCTAssertFalse(previous.exists)
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertTrue(composer.isEnabled)
        XCTAssertFalse(worker.exists)

        newChat.click()
        let confirmNew = window.sheets.buttons["Start New Chat"]
        XCTAssertTrue(confirmNew.waitForExistence(timeout: 5))
        confirmNew.click()
        let heading = window.staticTexts["What would you like to work on?"]
        XCTAssertTrue(heading.waitForExistence(timeout: 12))
        let mark = window.descendants(matching: .any).matching(identifier: "chat-empty-mark").firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 4))
        XCTAssertEqual(mark.frame.midX, heading.frame.midX, accuracy: 1)
        XCTAssertEqual(mark.frame.width, 89, accuracy: 1)
        XCTAssertEqual(mark.frame.height, 89 * 400 / 579.0, accuracy: 1)
        XCTAssertLessThan(mark.frame.maxY, heading.frame.minY)
        XCTAssertFalse(window.staticTexts["Resumed conversation response"].exists)
        XCTAssertFalse(app.staticTexts["Conversations"].exists)
    }

    @MainActor @objc
    func testConsoleFillsSheetAndResizesProviderWithTextControls() async throws {
        let app = try openConsole(dark: false)
        let title = app.staticTexts["Orchestrator CLI"]
        let close = app.buttons["Back to chat"]
        XCTAssertTrue(close.isHittable)
        XCTAssertGreaterThan(close.frame.maxX - title.frame.minX, app.windows["Multplx"].frame.width * 0.85)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.exists)
        let primaryScreen = try XCTUnwrap(NSScreen.screens.first)
        XCTAssertTrue(NSScreen.screens.contains { screen in
            let visible = screen.visibleFrame
            let screenInAccessibilityCoordinates = CGRect(x: visible.minX, y: primaryScreen.frame.maxY - visible.maxY,
                                                           width: visible.width, height: visible.height)
            return screenInAccessibilityCoordinates.insetBy(dx: -1, dy: -1).contains(sheet.frame)
        }, "The entire console sheet should fit inside the usable display.")
        let reset = app.buttons["console-font-size"]
        XCTAssertTrue(reset.waitForExistence(timeout: 10))
        reset.click()
        XCTAssertEqual(reset.value as? String, "13 points")
        let initial = try await readConsoleGrid(appearance: "light") { $0.columns >= 96 && $0.rows >= 28 }
        try captureConsole(app.screenshot(), dark: false, named: "Provider console · light · 13 pt")

        let increase = app.buttons["Increase console text size"]
        XCTAssertTrue(increase.isHittable)
        increase.click()
        _ = try await readConsoleGrid(appearance: "light") { $0.columns < initial.columns || $0.rows < initial.rows }
        try captureConsole(app.screenshot(), dark: false, named: "Provider console · light · 14 pt")
        XCTAssertTrue(close.isHittable)
        app.buttons["Decrease console text size"].click()
        XCTAssertEqual(reset.value as? String, "13 points")
        reset.click()
        _ = try await readConsoleGrid(appearance: "light") { $0 == initial }
        close.click()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Console"].waitForExistence(timeout: 5))
    }

    @MainActor @objc
    func testConsoleRendersProviderContentInDarkAppearance() async throws {
        let app = try openConsole(dark: true)
        let reset = app.buttons["console-font-size"]
        XCTAssertTrue(reset.waitForExistence(timeout: 10))
        reset.click()
        _ = try await readConsoleGrid(appearance: "dark") { $0.columns >= 96 && $0.rows >= 28 }
        try captureConsole(app.screenshot(), dark: true, named: "Provider console · dark · 13 pt")
    }

    @MainActor
    private func openConsole(dark: Bool) throws -> XCUIApplication {
        let app = try launch(demo: false, connectedChat: true, extraEnvironment: [
            "MX_TEST_CONSOLE_FIXTURE": "1", "MX_TEST_CONSOLE_APPEARANCE": dark ? "dark" : "light"
        ])
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        let console = app.buttons["Console"]
        XCTAssertTrue(console.waitForExistence(timeout: 5))
        console.click()
        XCTAssertTrue(app.staticTexts["Orchestrator CLI"].waitForExistence(timeout: 10))
        return app
    }

    private struct ConsoleGrid: Equatable {
        let columns: Int
        let rows: Int
    }

    @MainActor
    private func readConsoleGrid(appearance: String, matching predicate: (ConsoleGrid) -> Bool) async throws -> ConsoleGrid {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        var lastReport = "none"
        while clock.now < deadline {
            let text = String(decoding: try await fixtureResponse("console-size"), as: UTF8.self)
            if let row = text.split(separator: "\n").last {
                lastReport = String(row)
                let fields = row.split(separator: " ")
                if fields.count == 3, fields[2] == appearance, let columns = Int(fields[0]), let rows = Int(fields[1]) {
                    let grid = ConsoleGrid(columns: columns, rows: rows)
                    if predicate(grid) { return grid }
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(nil as ConsoleGrid?,
                            "Expected a matching \(appearance) terminal grid. Last provider report: \(lastReport).")
    }

    @MainActor
    private func captureConsole(_ screenshot: XCUIScreenshot, dark: Bool, named name: String) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot.pngRepresentation))
        // The fixture leaves the lower center of the terminal clear in both appearances.
        let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh * 2 / 3)?
            .usingColorSpace(.sRGB))
        capture(screenshot, named: name)
        XCTAssertEqual(color.redComponent, dark ? 25.0 / 255 : 249.0 / 255, accuracy: 0.08)
        XCTAssertEqual(color.blueComponent, dark ? 37.0 / 255 : 252.0 / 255, accuracy: 0.08)
    }

    @MainActor
    private func capture(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension WorkspaceUITestCase {
    @MainActor
    func clickWorkerControl(_ control: XCUIElement, in app: XCUIApplication) {
        // XCTest attempts to scroll already-visible controls in the nested
        // transcript and slash menu. Click their measured window positions.
        let window = app.windows["Multplx"]
        let bounds = window.frame
        let frame = control.frame
        XCTAssertTrue(control.isEnabled)
        XCTAssertTrue(bounds.contains(frame))
        XCTAssertFalse(frame.isEmpty)
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - bounds.minX, dy: frame.midY - bounds.minY))
            .click()
    }

    @MainActor
    func resizeWorkspace(window: XCUIElement, toWidth width: CGFloat) {
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.65))
            .withOffset(CGVector(dx: -1, dy: 0))
        edge.click(forDuration: 0.2, thenDragTo: edge.withOffset(CGVector(dx: width - window.frame.width, dy: 0)))
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(window.frame.width - width) < 6
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 5), .completed)
    }

    @MainActor
    func clickToolbarButton(_ button: XCUIElement) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        button.click()
    }

    @MainActor
    func assertWorkspaceActions(in app: XCUIApplication) {
        let window = app.windows["Multplx"]
        let actions = [("workspace-history", "Conversation history"),
                       ("workspace-activity", "Workspace activity"),
                       ("workspace-setup", "Workspace settings")]
        let settings = app.toolbars.buttons["workspace-setup"]
        // The native toolbar can move between AX windows during a full-screen transition.
        let aligned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            settings.exists && abs(settings.frame.maxX - window.frame.maxX + 8) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [aligned], timeout: 5), .completed)
        for (index, action) in actions.enumerated() {
            let button = app.toolbars.buttons[action.0]
            XCTAssertEqual(button.label, action.1)
            XCTAssertTrue(button.isHittable)
            XCTAssertEqual(button.frame.width, 36, accuracy: 2)
            XCTAssertEqual(button.frame.midX, settings.frame.midX - CGFloat(2 - index) * 36, accuracy: 2)
        }
        XCTAssertFalse(app.toolbars.buttons["workspace-freshness"].exists)
        XCTAssertEqual(window.buttons["chat-new"].frame.midX, settings.frame.midX, accuracy: 2)
        XCTAssertEqual(window.buttons["chat-console"].frame.midX, app.toolbars.buttons["workspace-activity"].frame.midX, accuracy: 2)
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testNarrowTitleBarButtonsRemainClickableAfterClosingSheets() throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        resizeWorkspace(window: window, toWidth: 860)
        assertCenteredNavigation(in: app)
        assertWorkspaceActions(in: app)
        let sheet = window.sheets.firstMatch
        for identifier in ["workspace-setup", "workspace-activity", "workspace-history", "workspace-setup"] {
            let button = window.toolbars.buttons[identifier]
            clickToolbarButton(button)
            let done = sheet.buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            done.click()
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        }
        assertWorkspaceActions(in: app)
        capture(window.screenshot(), named: "Chat · narrow toolbar after dismissing sheets")

        window.buttons["workspace-tab-tasks"].click()
        XCTAssertTrue(window.textFields["task-search"].waitForExistence(timeout: 5))
        assertCenteredNavigation(in: app)
        // The default 328-point split crosses the Chat segment at this width.
        // Sample the empty padding above its text, including the divider pixel.
        let tab = window.buttons["workspace-tab-chat"].frame
        let split = window.buttons["task-sidebar-toggle"].frame.midX + 24
        XCTAssertTrue((tab.minX + 6 ... tab.maxX - 6).contains(split))
        let screenshot = window.screenshot()
        capture(screenshot, named: "Tasks · narrow sidebar behind centered navigation")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot.pngRepresentation))
        let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
        let x = Int((split - window.frame.minX) * scale)
        let y = Int((tab.minY - window.frame.minY + 2) * scale)
        let strip = try (x - 4 ... x + 4).map { point in
            try XCTUnwrap(bitmap.colorAt(x: point, y: y)?.usingColorSpace(.sRGB)).redComponent
        }
        XCTAssertLessThan(try XCTUnwrap(strip.max()) - XCTUnwrap(strip.min()), 0.01,
                          "The task sidebar divider should not show through the Chat tab")
    }

    @MainActor @objc
    func testBlankTitleBarZoomAndRestore() throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true,
                             extraArguments: ["-AppleActionOnDoubleClick", "Maximize"])
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        resizeWorkspace(window: window, toWidth: 860)
        let original = window.frame
        func doubleClickBlankArea() {
            window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 200, dy: 24)).doubleClick()
        }
        doubleClickBlankArea()
        let larger = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.width > original.width + 50
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [larger], timeout: 5), .completed)
        assertCenteredNavigation(in: app)
        assertWorkspaceActions(in: app)
        doubleClickBlankArea()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(window.frame.width - original.width) < 2 && abs(window.frame.height - original.height) < 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed)
        assertCenteredNavigation(in: app)
        assertWorkspaceActions(in: app)
    }

    @MainActor @objc
    func testWorkspaceZoomResizesAllTabsAndKeepsDraft() throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        let window = app.windows["Multplx"]
        let response = window.staticTexts["Previous response"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        let composer = window.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let toggle = window.buttons["chat-sidebar-toggle"]
        let originalHeight = response.frame.height
        let originalWidth = toggle.frame.width
        let tab = window.buttons["workspace-tab-agents"]
        let originalTabWidth = tab.frame.width
        composer.click()
        composer.typeText("Keep this draft")
        app.typeKey("=", modifierFlags: .command)
        XCTAssertGreaterThan(toggle.frame.width, originalWidth)
        app.typeKey("+", modifierFlags: .command)
        XCTAssertGreaterThan(toggle.frame.width, originalWidth * 1.15)
        XCTAssertGreaterThan(response.frame.height, originalHeight)
        XCTAssertGreaterThan(tab.frame.width, originalTabWidth)
        // A growing minimum window size must not push either edge behind the Dock
        // or off the screen, even before returning to Actual Size.
        XCTAssertTrue(composer.isHittable)
        clickToolbarButton(window.toolbars.buttons["workspace-setup"])
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.buttons["Done"].waitForExistence(timeout: 5))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        tab.click()
        XCTAssertTrue(window.staticTexts["Agent hierarchy"].waitForExistence(timeout: 5))
        app.typeKey("-", modifierFlags: .command)
        XCTAssertEqual(tab.frame.width, originalTabWidth * 1.1, accuracy: 2)
        window.buttons["workspace-tab-tasks"].click()
        XCTAssertTrue(window.textFields["task-search"].waitForExistence(timeout: 5))
        app.typeKey("0", modifierFlags: .command)
        XCTAssertEqual(tab.frame.width, originalTabWidth, accuracy: 2)
        window.buttons["workspace-tab-chat"].click()
        XCTAssertTrue(response.waitForExistence(timeout: 5))
        XCTAssertEqual(response.frame.height, originalHeight, accuracy: 1)
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        assertWorkspaceActions(in: app)
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testStaticHTMLScrollAndSourceInNarrowWorkspace() async throws {
        _ = try await fixtureResponse("reader/1", method: "POST")
        addTeardownBlock { @MainActor in _ = try await self.fixtureResponse("reader/0", method: "POST") }
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        resizeWorkspace(window: window, toWidth: 860)
        window.buttons["workspace-tab-tasks"].click()
        let browse = window.buttons["Browse artifacts"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10))
        browse.click()
        let report = app.buttons["artifact-result-/artifact/data/reader.html"]
        XCTAssertTrue(report.waitForExistence(timeout: 5))
        report.click()

        let reader = window.sheets.firstMatch
        let source = reader.buttons["View source"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        let size = reader.frame.size
        XCTAssertTrue((0.70...0.90).contains(size.width / window.frame.width))
        XCTAssertTrue((0.70...0.90).contains(size.height / window.frame.height))
        // Test the pixels displayed by the signed app. A blank WebKit view,
        // a source fallback or the embedded script's red page must not pass.
        @MainActor func expectSection(_ name: String, matching predicate: (NSColor) -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(8))
            while clock.now < deadline {
                let shot = reader.screenshot()
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
                let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
                    .usingColorSpace(.sRGB))
                if predicate(color) {
                    capture(shot, named: name)
                    return
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            XCTFail("Did not render \(name)")
        }
        try await expectSection("Checkout summary") { $0.greenComponent > max($0.redComponent, $0.blueComponent) + 0.15 }
        reader.scroll(byDeltaX: 0, deltaY: -1500)
        try await expectSection("Payment details") { $0.blueComponent > max($0.redComponent, $0.greenComponent) + 0.2 }
        source.click()
        let raw = reader.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "<section>Payment details</section>")).firstMatch
        XCTAssertTrue(raw.waitForExistence(timeout: 5))
        XCTAssertEqual(reader.frame.size, size)
        reader.buttons["Preview"].click()
        XCTAssertTrue(raw.waitForNonExistence(timeout: 5))
        try await expectSection("Restored preview") { $0.greenComponent > max($0.redComponent, $0.blueComponent) + 0.15 }
        XCTAssertEqual(reader.frame.size, size)
        reader.buttons["Close preview"].click()
        XCTAssertTrue(reader.waitForNonExistence(timeout: 5))
        let calls = String(decoding: try await fixtureResponse("calls"), as: UTF8.self)
        XCTAssertFalse(calls.contains("unexpected-reader-request"))
    }

    @MainActor @objc
    func testLargeTaskHistorySearchSelectionAndDelayedArtifactPreview() async throws {
        _ = try await fixtureResponse("large-history/1", method: "POST")
        addTeardownBlock { @MainActor in _ = try await self.fixtureResponse("large-history/0", method: "POST") }
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        window.buttons["workspace-tab-tasks"].click()
        let history = window.descendants(matching: .any).matching(identifier: "task-history-heading").firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        func row(_ suffix: String) -> XCUIElement {
            window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                                                 "task-row-", "#task:" + suffix)).firstMatch
        }
        let first = row("history-0000")
        XCTAssertFalse(first.exists)
        history.click()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.isSelected)
        XCTAssertTrue(window.staticTexts["Archived report 0000"].exists)
        XCTAssertFalse(window.buttons["task-message-agent"].isEnabled)
        let retired = row("history-0001")
        XCTAssertTrue(retired.waitForExistence(timeout: 5))
        retired.click()
        XCTAssertTrue(window.staticTexts["Archived report 0001"].waitForExistence(timeout: 5))
        let recorded = window.buttons["task-recorded"]
        recorded.click()
        XCTAssertEqual(recorded.value as? String, "Expanded")
        recorded.click()
        XCTAssertEqual(recorded.value as? String, "Collapsed")
        history.click()
        XCTAssertTrue(first.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row("coordinator").isSelected)

        window.buttons["task-project-picker"].click()
        let findProject = app.textFields["task-project-search"]
        XCTAssertTrue(findProject.waitForExistence(timeout: 5))
        findProject.click()
        findProject.typeText("Research documents")
        app.buttons["task-project-reports"].click()
        XCTAssertTrue(window.buttons["Open completed work"].waitForExistence(timeout: 5))
        window.buttons["Open completed work"].click()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let search = window.textFields["task-search"]
        search.click()
        search.typeText("Archived report 0999")
        XCTAssertTrue(row("history-0999").waitForExistence(timeout: 5))
        XCTAssertFalse(first.exists)
        search.typeText("missing")
        XCTAssertTrue(window.buttons["Reset search"].waitForExistence(timeout: 5))
        window.buttons["Reset search"].click()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.isSelected)
        capture(window.screenshot(), named: "Completed task with a large evidence catalog")

        window.buttons["Browse artifacts"].click()
        let findArtifact = app.textFields["artifact-search"]
        XCTAssertTrue(findArtifact.waitForExistence(timeout: 5))
        findArtifact.click()
        findArtifact.typeText("missing")
        let noMatches = app.staticTexts["artifact-no-results"]
        XCTAssertTrue(noMatches.waitForExistence(timeout: 5))
        XCTAssertTrue(noMatches.label == "No matching files" || noMatches.value as? String == "No matching files")
        app.buttons["Clear search"].click()
        let missing = app.buttons["artifact-result-/artifact/data/report-0001.md"]
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        missing.click()
        let retry = window.sheets.buttons["Refresh workspace"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        retry.click()
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        window.sheets.buttons["Close preview"].click()
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        window.buttons["Browse artifacts"].click()
        XCTAssertTrue(app.buttons["Close artifacts"].waitForExistence(timeout: 5))
        app.buttons["Close artifacts"].click()
        XCTAssertTrue(findArtifact.waitForNonExistence(timeout: 5))
        let document = window.buttons["task-artifact-/artifact/data/report-0000.md"]
        XCTAssertTrue(document.waitForExistence(timeout: 5))
        document.click()
        let progress = window.sheets.descendants(matching: .any).matching(identifier: "workspace-loading").firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertEqual(progress.label, "Loading preview…")
        XCTAssertTrue(window.sheets.buttons["Done"].isHittable)
        capture(window.screenshot(), named: "Reservoir during a delayed preview")
        _ = try await fixtureResponse("large-history/preview", method: "POST")
        XCTAssertTrue(progress.waitForNonExistence(timeout: 5))
        window.sheets.buttons["View source"].click()
        window.sheets.buttons["Preview"].click()
        window.sheets.buttons["Done"].click()
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        window.buttons["task-project-picker"].click()
        app.buttons["task-project-all"].click()
        XCTAssertTrue(row("coordinator").waitForExistence(timeout: 5))
    }

    @MainActor @objc
    func testActivityRoutesToCurrentQuestionAndSendsToFixtureOnly() async throws {
        _ = try await fixtureResponse("large-history/1", method: "POST")
        addTeardownBlock { @MainActor in _ = try await self.fixtureResponse("large-history/0", method: "POST") }
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        window.buttons["workspace-activity"].click()
        let activity = window.sheets.firstMatch
        XCTAssertTrue(activity.buttons["status-tab-completed"].waitForExistence(timeout: 5))
        activity.buttons["status-tab-completed"].click()
        let archived = activity.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", "#task:history-0000"))
            .firstMatch
        XCTAssertTrue(archived.waitForExistence(timeout: 8))

        // A failed revalidation must retain the archive, including during retry.
        _ = try await fixtureResponse("large-history/failed", method: "POST")
        let warning = activity.links["workspace-freshness"]
        XCTAssertTrue(warning.waitForExistence(timeout: 10))
        XCTAssertTrue(archived.exists)
        warning.click()
        XCTAssertTrue(app.staticTexts["Showing the last update"].waitForExistence(timeout: 5))
        app.buttons["status-refresh-retry"].click()
        let dismiss = app.buttons["Dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
        dismiss.click()
        XCTAssertTrue(warning.exists)
        XCTAssertTrue(archived.exists)
        _ = try await fixtureResponse("large-history/1", method: "POST")
        XCTAssertTrue(warning.waitForNonExistence(timeout: 10))
        XCTAssertTrue(archived.exists)
        activity.buttons["status-tab-active"].click()
        activity.buttons["status-tab-attention"].click()
        let question = activity.buttons.matching(NSPredicate(format: "identifier ENDSWITH %@", "#decision:fixture-answer:3")).firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        question.click()
        let answer = window.buttons["Answer in conversation"]
        XCTAssertTrue(answer.waitForExistence(timeout: 5))
        answer.click()
        let send = window.sheets.buttons["Send to orchestrator"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertFalse(send.isEnabled)
        window.sheets.buttons["Cancel"].click()
        XCTAssertTrue(send.waitForNonExistence(timeout: 5))
        answer.click()
        let field = window.sheets.descendants(matching: .any).matching(identifier: "task-answer").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.click()
        field.typeText("Use the final report")
        XCTAssertTrue(send.isEnabled)
        send.click()
        XCTAssertTrue(send.waitForNonExistence(timeout: 10))
        let calls = String(decoding: try await fixtureResponse("calls"), as: UTF8.self)
        XCTAssertTrue(calls.split(separator: "\n").contains { line in
            line.contains("turn/start") && line.contains("decision fixture-answer") &&
                line.contains("brief 3") && line.contains("My answer: Use the final report")
        })
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testWorkspaceDiagnosticsNotificationsMenuBarAndHistorySearch() throws {
        // Start enabled with no pending notices and only switch off. Never request
        // notification permission or submit a notification to the system.
        let app = try launch(demo: false, connectedChat: true, composerGraph: true, alertsInitiallyEnabled: true)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        let settings = window.buttons["workspace-setup"]
        settings.click()
        let sheet = window.sheets.firstMatch
        let checks = sheet.buttons["Run diagnostics"]
        XCTAssertTrue(checks.waitForExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: checks)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        checks.click()
        XCTAssertTrue(sheet.staticTexts["Fixture WARN"].waitForExistence(timeout: 8))
        sheet.buttons["Back"].click()
        sheet.buttons["Review upgrade and cleanup…"].click()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        sheet.buttons["settings-square-terminal"].click()
        sheet.buttons["Open Models"].click()
        XCTAssertTrue(sheet.buttons["models-refresh"].waitForExistence(timeout: 5))
        app.typeKey("8", modifierFlags: [.command, .option])
        XCTAssertTrue(sheet.buttons["chat-font-size"].waitForExistence(timeout: 5))
        sheet.buttons["settings-panels-top-left"].click()
        XCTAssertTrue(checks.exists)
        sheet.buttons["settings-bell"].click()
        let toggle = sheet.descendants(matching: .any).matching(identifier: "notification-preference").firstMatch
        XCTAssertTrue(toggle.isHittable)
        guard (toggle.value as? NSNumber)?.boolValue == true || toggle.value as? String == "1" else {
            return XCTFail("Expected alerts to start enabled in this fixture")
        }
        toggle.click()
        sheet.buttons["Preview menu bar"].click()
        XCTAssertTrue(sheet.buttons["Enable alerts"].waitForExistence(timeout: 5))
        sheet.buttons["Quit Multplx"].click()
        XCTAssertTrue(sheet.staticTexts["Quit Multplx?"].waitForExistence(timeout: 4))
        sheet.buttons["Cancel"].click()
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        app.typeKey(",", modifierFlags: .command)
        let projects = sheet.buttons["settings-folders"]
        XCTAssertTrue(projects.waitForExistence(timeout: 5))
        projects.click()
        XCTAssertTrue(sheet.buttons["New group"].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.buttons["Add project"].exists)
        sheet.buttons["settings-panel-top"].click()
        sheet.buttons["Restore menu bar item"].click()
        XCTAssertTrue(app.statusItems["Multplx"].firstMatch.waitForExistence(timeout: 5))
        sheet.buttons["Workspace activity"].click()
        XCTAssertTrue(sheet.buttons["status-tab-active"].waitForExistence(timeout: 5))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        window.buttons["workspace-history"].click()
        let search = sheet.textFields["history-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let current = sheet.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Latest conversation")).firstMatch
        XCTAssertTrue(current.waitForExistence(timeout: 8))
        search.click()
        search.typeText("Unrelated")
        XCTAssertTrue(sheet.staticTexts["No matching conversations"].waitForExistence(timeout: 5))
        sheet.buttons["Clear search"].click()
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        current.click()
        XCTAssertTrue(sheet.staticTexts["Saved answer"].waitForExistence(timeout: 5))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }
}
