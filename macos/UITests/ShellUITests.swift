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
        XCTAssertTrue(workspace.staticTexts["Document local setup"].firstMatch.exists)
        let activeTab = workspace.buttons["workspace-tab-tasks"]
        XCTAssertTrue(activeTab.exists)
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
        XCTAssertTrue(app.buttons["Restore menu bar item"].exists)
    }

    @MainActor @objc
    func testSwitchConversationKeepsLiveProviderUntilItExits() throws {
        let app = try launch(demo: false, connectedChat: true)
        let switchConversation = app.buttons["Switch conversation"]
        let connected = app.staticTexts["Codex · Connected"]
        XCTAssertTrue(switchConversation.waitForExistence(timeout: 20))
        XCTAssertTrue(connected.waitForExistence(timeout: 10))
        switchConversation.click()
        let openConsole = app.buttons["Open provider console"]
        XCTAssertTrue(openConsole.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Start Fresh"].exists)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(openConsole.waitForNonExistence(timeout: 5))
        XCTAssertTrue(connected.exists)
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
