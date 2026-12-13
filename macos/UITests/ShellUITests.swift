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
        app.buttons["chat-harness-pi"].click()
        XCTAssertTrue(start.isEnabled)
        XCTAssertTrue(app.buttons["Resume Conversation"].isEnabled)
        app.toolbars.buttons["workspace-setup"].click()
        XCTAssertTrue(app.staticTexts["Multplx installed"].waitForExistence(timeout: 10))
        let fixture = try XCTUnwrap(Bundle(for: MultplxUITests.self)
            .object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        XCTAssertTrue(app.staticTexts[fixture + "/first-run/bin/multplx"].exists)
        XCTAssertTrue(app.buttons["Run diagnostics"].exists)
        app.buttons["settings-square-terminal"].click()
        XCTAssertTrue(app.staticTexts["Codex CLI"].exists)
        app.buttons["settings-bell"].click()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "notification-preference").firstMatch.exists)
        app.buttons["settings-panel-top"].click()
        XCTAssertTrue(app.buttons["Restore menu bar item"].exists)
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

extension MultplxUITests {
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
