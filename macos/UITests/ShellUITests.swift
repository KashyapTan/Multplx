import AppKit
import Foundation
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testMenuBarActivityAndReopenWorkspace() async throws {
        let app = try await launch(demo: true)
        let workspace = app.windows["Multplx"]
        let identifiedItem = app.descendants(matching: .any).matching(identifier: "multplx-status-item").firstMatch
        let statusItem = identifiedItem.exists ? identifiedItem : app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        XCTAssertTrue(statusItem.isHittable)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))

        let helper = try launchOtherApp(windowed: true)
        XCTAssertTrue(helper.windows["Windowed fixture ready"].waitForExistence(timeout: 8))
        XCTAssertTrue(statusItem.isHittable)
        statusItem.click()
        let open = app.buttons["Open workspace"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Add invoice payment to checkout")).firstMatch.exists)
        // The borderless NSPanel can have a different AX role than
        // a workspace window. Its content has a stable identifier.
        let panels = app.descendants(matching: .any).matching(identifier: "multplx-status-panel")
        XCTAssertEqual(panels.count, 1)
        let popup = panels.element
        XCTAssertTrue(popup.buttons["Open workspace"].exists)
        XCTAssertTrue(popup.buttons["status-tab-active"].exists)
        XCTAssertTrue(popup.buttons["status-tab-completed"].exists)
        capture(popup.screenshot(), named: "Multplx menu bar · needs attention")

        app.buttons["status-tab-active"].click()
        XCTAssertTrue(app.buttons["status-task-/sample/Multplx#task:commerce"].waitForExistence(timeout: 5))
        app.buttons["status-tab-completed"].click()
        let completed = app.buttons["status-task-/sample/Multplx#task:docs"]
        XCTAssertTrue(completed.waitForExistence(timeout: 5))
        capture(popup.screenshot(), named: "Multplx menu bar · completed work")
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
        XCTAssertTrue(workspace.sheets.buttons["Close tasks"].isHittable)
        checkSheet(app)
        capture(app.screenshot(), named: "Workspace navigation after reopening from the menu bar")

        closeSheet(app, "Close tasks")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        statusItem.click()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.click()
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertEqual(app.windows.matching(identifier: "Multplx").count, 1)

        app.typeKey("m", modifierFlags: [.command, .shift])
        button("status-tab-active", app).click()
        XCTAssertTrue(button("status-task-/sample/Multplx#task:commerce", app).isHittable)
        statusItem.click()
        XCTAssertTrue(open.waitForNonExistence(timeout: 5))
    }

    @MainActor @objc
    func testMenuBarActivityStaysInTheOtherAppsFullscreenSpace() async throws {
        let app = try await launch(demo: true)
        let statusItem = app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        let menuX = statusItem.frame.midX
        let helper = try launchOtherApp(windowed: false)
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
        let bundleID = "com.kashyaptan.multplx.tests"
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

    @MainActor
    private func launchOtherApp(windowed: Bool) throws -> XCUIApplication {
        let fixture = try XCTUnwrap(Bundle(for: MultplxUITests.self)
            .object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        let helperURL = URL(fileURLWithPath: fixture).appendingPathComponent("Fullscreen Fixture.app")
        let helper = XCUIApplication(url: helperURL)
        helper.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        if windowed { helper.launchArguments.append("--windowed") }
        helper.launchEnvironment = ["HOME": fixture + "/user", "CFFIXED_USER_HOME": fixture + "/user"]
        addTeardownBlock { @MainActor in
            if helper.state != .notRunning { helper.terminate() }
        }
        helper.launch()
        return helper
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
        // transcript and queue. Click their measured window positions.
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
        let actions = [("workspace-recenter", "Recenter"), ("workspace-terminal", "Terminal"),
                       ("workspace-browser", "Browser"), ("workspace-setup", "Workspace settings")]
        let settings = window.buttons["workspace-setup"]
        let aligned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            settings.exists && abs(settings.frame.maxX - window.frame.maxX + 28) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [aligned], timeout: 5), .completed)
        for (index, action) in actions.enumerated() {
            let control = window.buttons[action.0]
            XCTAssertEqual(control.label, action.1)
            XCTAssertTrue(control.isHittable)
            XCTAssertEqual(control.frame.width, 36, accuracy: 2)
            XCTAssertEqual(control.frame.midY, settings.frame.midY, accuracy: 1)
            XCTAssertEqual(control.frame.midX, settings.frame.midX - CGFloat(3 - index) * 36, accuracy: 2)
        }
        XCTAssertFalse(window.buttons["workspace-freshness"].exists)
        XCTAssertFalse(window.buttons["workspace-github"].exists)
        XCTAssertFalse(window.buttons["tools-button"].exists)
        XCTAssertFalse(window.buttons["chat-history"].exists)
        XCTAssertFalse(window.buttons["chat-model-settings"].exists)
        XCTAssertFalse(window.buttons["queue-toggle"].exists)
        XCTAssertEqual(window.buttons["orbit-inbox-button"].frame.midY, settings.frame.midY, accuracy: 1)
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testNarrowTitleBarButtonsRemainClickableAfterClosingSheets() async throws {
        let app = try await launch(demo: false, connectedChat: true)
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        try received("Previous request", in: app, timeout: 20)
        resizeWorkspace(window: window, toWidth: 860)
        assertCenteredNavigation(in: app)
        assertWorkspaceActions(in: app)
        let sheet = window.sheets.firstMatch
        for (id, dismiss) in [("workspace-setup", "Done"), ("orbit-inbox-button", "orbit-inbox-close"),
                              ("workspace-browser", "companion.hide"), ("workspace-setup", "Done")] {
            clickToolbarButton(window.buttons[id])
            checkSheet(app)
            closeSheet(app, dismiss)
        }
        // Navigate also contains a Conversation history command.
        let agents = window.menuButtons["workspace-agent-menu"]
        agents.click()
        let history = agents.menuItems["workspace-history"]
        try requireSetup(history.exists && history.title == "Conversation history", "Missing header history command")
        history.click()
        try requireSetup(sheet.textFields["Search conversations"].existsOrWait(timeout: 5), "Missing history search")
        closeSheet(app, "Done")
        assertWorkspaceActions(in: app)
        capture(window.screenshot(), named: "Orbit · narrow header after dismissing sheets")

        let tile = element("orbit.tasks", app)
        let editor = element("chat-composer-container", app)
        XCTAssertTrue(tile.isHittable || tile.buttons["Open all tasks"].isHittable)
        XCTAssertLessThan(tile.frame.maxX, editor.frame.minX)
        XCTAssertGreaterThan(tile.frame.midY, window.frame.midY)
        tile.buttons["Open all tasks"].click()
        XCTAssertTrue(window.textFields["task-search"].existsOrWait(timeout: 5))
        checkSheet(app)
        let close = sheet.buttons["Close tasks"]
        let toggle = sheet.buttons["task-sidebar-toggle"]
        XCTAssertLessThan(close.frame.maxY, toggle.frame.minY)
        XCTAssertTrue(close.isHittable && toggle.isHittable)
        capture(window.screenshot(), named: "Tasks · narrow sidebar below header")
    }

    @MainActor @objc
    func testBlankTitleBarZoomAndRestore() async throws {
        let app = try await launch(demo: false, connectedChat: true,
                             extraArguments: ["-AppleActionOnDoubleClick", "Maximize"])
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        try received("Previous request", in: app, timeout: 20)
        resizeWorkspace(window: window, toWidth: 860)
        let original = window.frame
        func doubleClickBlankArea() {
            window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 200, dy: 10)).doubleClick()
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
    func testWorkspaceZoomResizesAllTabsAndKeepsDraft() async throws {
        let app = try await launch(demo: false, connectedChat: true)
        let window = app.windows["Multplx"]
        send("Previous request", in: app)
        let response = message("Received: Previous request", in: app)
        try requireSetup(response.existsOrWait(timeout: 20), "Missing controlled reply")
        let composer = window.textViews["chat-composer"]
        let toggle = window.buttons["workspace-find-agent"]
        let originalHeight = response.frame.height
        let originalWidth = toggle.frame.width
        let tab = window.buttons["orbit-inbox-button"]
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
        clickToolbarButton(window.buttons["workspace-setup"])
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.buttons["Done"].waitForExistence(timeout: 5))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        tab.click()
        XCTAssertTrue(element("orbit-inbox", app).existsOrWait(timeout: 5))
        closeSheet(app, "orbit-inbox-close")
        app.typeKey("-", modifierFlags: .command)
        XCTAssertEqual(tab.frame.width, originalTabWidth * 1.1, accuracy: 2)
        tasks(app)
        closeSheet(app, "Close tasks")
        app.typeKey("0", modifierFlags: .command)
        XCTAssertEqual(tab.frame.width, originalTabWidth, accuracy: 2)
        XCTAssertTrue(response.waitForExistence(timeout: 5))
        XCTAssertEqual(response.frame.height, originalHeight, accuracy: 1)
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        assertWorkspaceActions(in: app)
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testPackagedRuntimeOpensChatAndWorkspace() async throws {
        let app = try await launch(reviewFirstSetup: true)
        func requireForeground(file: StaticString = #filePath, line: UInt = #line) throws {
            guard ownsForeground(app) else {
                XCTFail("The test app lost foreground access. Stopping without activating it.", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
        }
        let window = app.windows["Multplx"]
        let welcome = element("workspace-first-setup", app)
        try requireForeground()
        try inspectCodexOptions(app)
        XCTAssertTrue(welcome.exists)
        XCTAssertTrue(element("provider-setup", app).exists)
        let status = element("provider-setup-status", app)
        XCTAssertEqual(status.value as? String ?? status.label, "Codex CLI missing")
        let check = window.links["provider-check-again"]
        try requireSetup(check.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing installation rescan")
        XCTAssertEqual(check.label.isEmpty ? check.title : check.label, "Check again")
        try requireForeground()
        check.click()
        XCTAssertTrue(try codexOptions(app).isEnabled)
        XCTAssertTrue(window.buttons["provider-setup-later"].isEnabled)
        XCTAssertFalse(window.sheets.firstMatch.exists)
        XCTAssertFalse(window.buttons["provider-open-login"].exists)
        XCTAssertFalse(window.buttons["provider-cancel"].exists)
        XCTAssertFalse(window.textViews["chat-composer"].exists)
        XCTAssertTrue(window.buttons["workspace-setup"].isEnabled)
        XCTAssertFalse(window.buttons["workspace-recenter"].isEnabled)
        let initial = try await peer()
        XCTAssertTrue(initial.isEmpty, "Detection must not start the provider")
        try requireForeground()
        capture(window.screenshot(), named: "First launch · no installation detected")
        try requireForeground()
        try setUpLater(app)
        let connect = button("chat-connect", app)
        XCTAssertFalse(window.buttons["provider-private-sign-in"].exists)
        XCTAssertTrue(connect.isEnabled)
        XCTAssertTrue(element("orbit-home-chat", app).existsOrWait(timeout: 5))
        XCTAssertTrue(element("orbit-graph", app).exists)
        XCTAssertTrue(app.buttons["orbit-node-graph:orchestrator"].exists)
        assertCenteredNavigation(in: app)
        assertWorkspaceActions(in: app)
        let tile = element("orbit.tasks", app)
        XCTAssertTrue(tile.exists)
        XCTAssertLessThan(tile.frame.maxX, element("chat-composer-container", app).frame.minX)
        XCTAssertFalse(app.buttons["chat-history"].exists)
        XCTAssertFalse(element("composer-mode", app).exists)
        XCTAssertFalse(element("composer-pending", app).exists)
        noAgentTerminal(app)
        let editor = window.textViews["chat-composer"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        try requireForeground()
        capture(window.screenshot(), named: "Chat · first launch in an isolated workspace")
        // Set up later gives the empty editor keyboard focus. Typing
        // directly verifies that behavior without scrolling a clipped view.
        try requireForeground()
        editor.typeText("Keep this as a draft")
        XCTAssertEqual(editor.value as? String, "Keep this as a draft")
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        let existing = try existingCodexAction(app)
        XCTAssertTrue(existing.isEnabled)
        try requireForeground()
        existing.click()
        let picker = window.sheets["open-panel"]
        XCTAssertTrue(picker.existsOrWait(timeout: 8))
        let cancel = try alertButton("Cancel", in: picker.buttons)
        XCTAssertEqual(cancel.identifier, "CancelButton")
        try requireForeground()
        cancel.click()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertFalse(welcome.exists)
        XCTAssertFalse(window.buttons["provider-open-login"].exists)
        XCTAssertEqual(editor.value as? String, "Keep this as a draft")
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        let settings = button("workspace-setup", app)
        try requireForeground()
        settings.click()
        try requireForeground()
        button("settings-panels-top-left", app).click()
        XCTAssertTrue(app.staticTexts["Workspace connected · foreground"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Keep active work running after Quit"].exists)
        XCTAssertFalse(app.buttons["Copy launcher path"].exists)
        XCTAssertFalse(app.buttons["Install Multplx"].exists)
        try requireForeground()
        window.sheets.firstMatch.buttons["Done"].click()
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        try requireForeground()
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["No active tasks"].waitForExistence(timeout: 5))
        try requireForeground()
        closeSheet(app, "Close tasks")
        try requireForeground()
        primary(app)
        expect(editor, NSPredicate(format: "value == %@", "Keep this as a draft"))
        let log = try await peer()
        XCTAssertTrue(log.isEmpty)
    }

    @MainActor @objc
    func testUnavailableWorkspaceRejectsSendAndExplainsRecovery() async throws {
        let app = try await launch(profile: "conflict")
        let window = app.windows["Multplx"]
        // The conflict fixture skips the welcome screen. Wait for the failed
        // workspace handshake before interacting with the header.
        let retry = window.buttons["Retry"]
        try requireSetup(retry.existsOrWait(timeout: 18), "Missing workspace recovery action")
        let gear = window.buttons["workspace-setup"]
        try requireSetup(gear.wait(for: \.isHittable, toEqual: true, timeout: 8), "Workspace settings unavailable")
        gear.click()
        let sheet = window.sheets.firstMatch
        let workspace = sheet.buttons["settings-panels-top-left"]
        try requireSetup(workspace.existsOrWait(timeout: 8), "Missing Workspace settings section")
        workspace.click()
        try requireSetup(sheet.staticTexts["Workspace offline"].waitForExistence(timeout: 8), "Missing offline status")
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        XCTAssertFalse(app.buttons["provider-open-login"].exists)
        let models = sheet.buttons["settings-models"]
        try requireSetup(models.existsOrWait(timeout: 8), "Missing Models settings section")
        models.click()
        let check = sheet.buttons["provider-check-again"]
        try requireSetup(check.existsOrWait(timeout: 8), "Missing provider recovery action")
        XCTAssertEqual(check.label.isEmpty ? check.title : check.label, "Check again")
        XCTAssertFalse(app.buttons["provider-open-login"].exists)
        XCTAssertFalse(element("provider-choose-cli", app).exists)
        XCTAssertFalse(app.buttons["models-provider-codex"].exists && app.buttons["models-provider-codex"].isEnabled)
        sheet.buttons["Done"].click()
        try requireSetup(sheet.waitForNonExistence(timeout: 5), "Settings remained open")
        XCTAssertFalse(app.buttons["chat-composer-send"].exists && app.buttons["chat-composer-send"].isEnabled)
        noAgentTerminal(app)
        let log = try await peer()
        XCTAssertTrue(log.isEmpty)
    }

    @MainActor @objc
    func testWindowCloseKeepsOneForegroundOwnerAndOneTurn() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        closeSheet(app)
        let workspace = app.windows["Multplx"]
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        try await peer("finish-wait")
        try await waitForEvent("terminal")
        let item = app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
        button("Open workspace", app).click()
        try received("wait", in: app)
        XCTAssertEqual(app.windows.matching(identifier: "Multplx").count, 1)
        let events = try await observed(["wait"])
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.text), ["completed"])
        XCTAssertEqual(events.filter { $0.name == "thread/start" }.count, 1)
    }

    @MainActor @objc
    func testCancelQuitThenQuitAndStopAndRelaunchDoesNotReplay() async throws {
        let app = try await launch(connectedChat: true)
        mode("queue", in: app)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        send("later", in: app, as: "Queue")
        closeSheet(app)
        app.typeKey("q", modifierFlags: .command)
        let cancel = try alertButton("Cancel Quit", in: app.dialogs.buttons)
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        let live = try await observed(["wait"])
        XCTAssertFalse(live.contains { $0.name == "turn/interrupt" })
        closeSheet(app)
        app.typeKey("q", modifierFlags: .command)
        try alertButton("Quit & Stop", in: app.dialogs.buttons).click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15))
        app.launch()
        primary(app)
        let queue = button("queue-toggle", app)
        XCTAssertTrue(queue.label.contains("1"))
        queue.click()
        XCTAssertTrue(queuedText("later", in: app).existsOrWait(timeout: 5))
        let events = try await observed(["wait"])
        XCTAssertFalse(events.contains { $0.name == "thread/resume" })
    }

    @MainActor @objc
    func testStaleStopConfirmationDoesNotFollowTheNextTurn() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("wait", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        send("ignore-stop", in: app, worker: true, as: "Queue")
        inspectTask(app)
        button("task-view-agent", app).click()
        button("agent-tab-details", app).click()
        noAgentTerminal(app)
        button("agent-action-stop", app).click()
        let confirm = button("agent-confirm-action", app)
        XCTAssertTrue(confirm.isEnabled)
        try await peer("finish-wait")
        try await waitForEvent("terminal")
        try await waitForEvent("input", count: 2)
        expect(confirm, NSPredicate(format: "enabled == false"))
        button("Go back", app).click()
        button("agent-check-delivery", app).click()
        let events = try await observed(["wait", "ignore-stop"])
        let starts = events.filter { $0.name == "input" }
        XCTAssertEqual(starts.first?.session, starts.last?.session)
        XCTAssertNotEqual(starts.first?.turn, starts.last?.turn)
        XCTAssertFalse(events.contains { $0.name == "turn/interrupt" })
    }

    @MainActor @objc
    func testQuestionSurvivesRelaunchAndAnswerTargetsOnlyOriginalConversation() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("progress-then-question", name: "Researcher", in: app)
        selectWorker("Researcher", in: app)
        XCTAssertTrue(element("chat-prompt", app).existsOrWait(timeout: 10))
        XCTAssertTrue(app.staticTexts["Choose the release date"].exists)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        button("agent-tab-tasks", app).click()
        XCTAssertTrue(app.staticTexts["Your answer is needed"].existsOrWait(timeout: 5))
        XCTAssertTrue(button("chat-choice-1", app).isEnabled)
        try await waitForEvent("terminal")
        app.terminate()
        app.launch()
        openInbox(app, summary: "1 open question, 0 approvals")
        let row = inboxRow("question", from: "Researcher", in: app)
        XCTAssertTrue(row.label.contains("Choose the release date"))
        let category = element("orbit-inbox-category", app)
        category.click()
        app.menuItems["Updates"].click()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        func update(_ text: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@ AND label CONTAINS %@",
                "orbit-inbox-row-update-", "Researcher,", text)).element
        }
        let newer = update("Checked release calendar")
        let older = update("Checked dependencies")
        try requireSetup(newer.existsOrWait(timeout: 5), "Missing latest Researcher update")
        XCTAssertFalse(older.exists)
        let eventID = String(newer.identifier.dropFirst("orbit-inbox-row-update-".count))
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let earlier = sheet.groups.matching(
            NSPredicate(format: "identifier == %@", "orbit-inbox-earlier-" + eventID)).element
        let triangle = earlier.disclosureTriangles["1 earlier update"]
        try requireSetup(triangle.existsOrWait(timeout: 5), "Missing disclosure for the latest update")
        // SwiftUI includes the noninteractive label in the disclosure's AX
        // frame. The chevron starts at the Inbox list's 36-point indent.
        let list = sheet.scrollViews.containing(.disclosureTriangle, identifier: "1 earlier update").element
        let chevron = CGPoint(x: list.frame.minX + 36 + 5, y: triangle.frame.midY)
        try requireSetup(list.frame.contains(chevron) && triangle.frame.contains(chevron),
                         "Earlier updates disclosure is clipped")
        list.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: chevron.x - list.frame.minX, dy: chevron.y - list.frame.minY
        )).click()
        try requireSetup(older.existsOrWait(timeout: 5), "Earlier Researcher update did not expand")
        XCTAssertLessThan(newer.frame.midY, older.frame.midY)
        older.click()
        inboxDetail(app)
        XCTAssertFalse(element("chat-answer-field", app).exists)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        let acknowledge = button("orbit-inbox-acknowledge", app)
        expect(acknowledge, NSPredicate(format: "enabled == true"))
        acknowledge.click()
        try requireSetup(acknowledge.waitForNonExistence(timeout: 8), "Acknowledgement did not persist")
        try await observed(["progress-then-question"])
        button("orbit-inbox-detail-close", app).click()
        returnedToInbox(app, category: "Updates")
        XCTAssertTrue(older.exists, "Earlier updates must stay expanded")
        expect(older, NSPredicate(format: "label CONTAINS %@", "Acknowledged"))
        category.click()
        app.menuItems["Questions"].click()
        try requireSetup(row.existsOrWait(timeout: 5), "Question disappeared after acknowledging progress")
        XCTAssertTrue(row.label.contains("Choose the release date"))
        row.click()
        inboxDetail(app)
        XCTAssertTrue(element("orbit-inbox-answer", app).existsOrWait(timeout: 8))
        XCTAssertFalse(element("orbit-inbox-permission", app).exists)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        XCTAssertFalse(app.buttons["chat-decline"].exists)
        XCTAssertFalse(button("chat-answer", app).isEnabled)
        let reply = element("chat-answer-field", app)
        let option = button("chat-choice-1", app)
        expect(option, NSPredicate(format: "enabled == true"))
        option.click()
        expect(reply, NSPredicate(format: "value == %@", "Tuesday"))
        button("orbit-inbox-open-agent", app).click()
        transcript(app, recipient: "Researcher")
        expect(reply, NSPredicate(format: "value == %@", "Tuesday"))
        reply.click()
        reply.typeKey("a", modifierFlags: .command)
        reply.typeText("Monday")
        expect(reply, NSPredicate(format: "value == %@", "Monday"))
        closeSheet(app)
        openInbox(app, summary: "1 open question, 0 approvals")
        inboxRow("question", from: "Researcher", in: app).click()
        inboxDetail(app)
        expect(reply, NSPredicate(format: "value == %@", "Monday"))
        try await observed(["progress-then-question"])
        let answer = button("chat-answer", app)
        expect(answer, NSPredicate(format: "enabled == true"))
        try requireSetup(answer.isHittable, "Researcher answer is unavailable")
        answer.click()
        try await waitForEvent("terminal", count: 2)
        returnedToInbox(app, category: "All")
        XCTAssertTrue(reply.waitForNonExistence(timeout: 8))
        closeSheet(app, "orbit-inbox-close")
        selectWorker("Researcher", in: app)
        XCTAssertFalse(reply.exists)
        let events = try await peer()
        XCTAssertFalse(events.contains { $0.name == "permission" || $0.name == "turn/steer" })
        let inputs = events.filter { $0.name == "input" }
        XCTAssertEqual(inputs.count, 2)
        XCTAssertEqual(inputs.first?.text, "progress-then-question")
        XCTAssertTrue(inputs.last?.text?.hasSuffix("Monday") == true)
        XCTAssertEqual(inputs.first?.session, inputs.last?.session)
        XCTAssertNotEqual(inputs.first?.turn, inputs.last?.turn)
    }

    @MainActor @objc
    func testBrowserBlocksControlLinksAndGitHubStartsDisconnected() async throws {
        let app = try await launch()
        let url = "http://127.0.0.1:" + (try fixtureValue("FixturePort")) + "/"
        draft("Review locally", in: app)
        button("workspace-browser", app).click()
        checkSheet(app)
        let address = element("companion.browser.address", app)
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        address.click()
        address.typeText(url)
        address.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        try browserLink("Next page", in: app, timeout: 10).click()
        let blocked = try browserLink("Blocked link", in: app)
        expect(address, NSPredicate(format: "value == %@", url + "two"), timeout: 5)
        blocked.click()
        XCTAssertTrue(element("companion.browser.error", app).waitForExistence(timeout: 5))
        XCTAssertTrue(blocked.exists)
        XCTAssertEqual(address.value as? String, url + "two")
        button("companion.browser.back", app).click()
        _ = try browserLink("Next page", in: app)
        expect(address, NSPredicate(format: "value == %@", url), timeout: 5)
        button("companion.browser.new", app).click()
        XCTAssertEqual(address.value as? String, "")
        button("companion.browser.tab.0", app).click()
        _ = try browserLink("Next page", in: app)
        closeSheet(app, "companion.hide")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Review locally")
        button("workspace-browser", app).click()
        _ = try browserLink("Next page", in: app)
        XCTAssertTrue(button("companion.browser.tab.1", app).exists)
        button("companion.browser.draft", app).click()
        transcript(app, recipient: "Orchestrator")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Review locally\n" + url)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        closeSheet(app)
        button("workspace-setup", app).click()
        button("settings-github", app).click()
        XCTAssertTrue(button("github-sign-in", app).isEnabled)
        let registration = element("github-client-id", app)
        XCTAssertFalse(registration.exists)
        button("github-advanced", app).click()
        XCTAssertTrue(registration.existsOrWait(timeout: 5))
        button("github-advanced", app).click()
        XCTAssertTrue(registration.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Merge"].exists)
        try await observed([])
    }

    @MainActor @objc
    func testPersonalTerminalIsSeparateAndDoesNotReceiveTheAgentDraft() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        draft("keep agent draft", in: app)
        noAgentTerminal(app)
        closeSheet(app)
        XCTAssertFalse(element("terminal-view", app).exists)
        let window = app.windows["Multplx"]
        let initialWidth = window.frame.width
        button("workspace-terminal", app).click()
        let terminal = element("terminal-view", app)
        guard terminal.existsOrWait(timeout: 5) else { return XCTFail("Missing personal terminal") }
        XCTAssertEqual(terminal.label, "Shell 1")
        checkSheet(app)
        XCTAssertFalse(element("chat-composer", app).exists)
        closeSheet(app, "companion.hide")
        XCTAssertEqual(element("chat-composer", app).value as? String, "keep agent draft")
        button("workspace-terminal", app).click()
        XCTAssertTrue(button("Shell 1", app).isSelected)
        XCTAssertFalse(app.buttons["Shell 2"].exists)
        let create = button("terminal-new", app)
        expect(create, NSPredicate(format: "hittable == true"), timeout: 5)
        XCTAssertEqual(window.frame.width, initialWidth, accuracy: 1)
        let sheet = window.sheets.firstMatch
        guard window.frame.contains(create.frame), sheet.frame.contains(create.frame), create.isHittable else {
            return XCTFail("New Terminal is outside the visible Tools sheet")
        }
        create.click()
        for index in [2, 1] {
            let name = "Shell \(index)"
            XCTAssertTrue(button(name, app).isSelected)
            guard terminal.label == name, terminal.isHittable else {
                return XCTFail("\(name) is not interactive")
            }
            terminal.click()
            terminal.typeText("exit")
            terminal.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
            XCTAssertTrue(app.buttons[name + " · Exited"].existsOrWait(timeout: 5))
            button("terminal-close", app).click()
        }
        XCTAssertTrue(app.windows["Multplx"].sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element("chat-composer", app).value as? String, "keep agent draft")
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        try await peer("finish-wait")
        try received("wait", in: app)
        try await observed(["wait"])
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testPrivateDraftAndHeldEditSurviveRelaunchWithoutReplay() async throws {
        let app = try await launch(connectedChat: true)
        mode("queue", in: app)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        send("original", in: app, as: "Queue")
        draft("underlying draft", in: app)
        button("queue-toggle", app).click()
        button("queue-edit-1", app).click()
        XCTAssertTrue(button("queue-cancel", app).isEnabled)
        draft("not committed", in: app)
        try await peer("finish-wait")
        try received("wait", in: app)
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 8))
        app.terminate()
        app.launch()
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "underlying draft"))
        XCTAssertFalse(app.buttons["queue-toggle"].exists)
        primary(app)
        let editor = element("chat-composer", app)
        expect(editor, NSPredicate(format: "value == %@", "not committed"))
        XCTAssertTrue(button("queue-toggle", app).label.contains("held"))
        try await observed(["wait"])
        button("queue-cancel", app).click()
        expect(editor, NSPredicate(format: "value == %@", "underlying draft"))
        XCTAssertFalse(message("Received: not committed", in: app).exists)
    }

    @MainActor @objc
    func testNestedEvidenceStaysWithTheReportingWorker() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        selectWorker("leaf", in: app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        try await peer("finish-leaf")
        try received("investigate", in: app)
        XCTAssertFalse(app.buttons["agent-tab-browser"].exists)
        for (id, label) in [("timeline", "Timeline"), ("activity", "Activity"),
                            ("files", "Files and evidence"), ("results", "Results")] {
            let tab = button("agent-tab-" + id, app)
            tab.click()
            XCTAssertTrue(tab.isSelected)
            XCTAssertTrue(app.staticTexts[label].existsOrWait(timeout: 5))
            expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To leaf"))
            XCTAssertFalse(element("worker-composer", app).exists)
        }
        XCTAssertTrue(element("orbit-inbox-result", app).existsOrWait(timeout: 8))
        XCTAssertTrue(app.staticTexts["No acceptance recorded"].exists)
        XCTAssertTrue(app.staticTexts["Verified"].firstMatch.exists)
        inspectTask(app)
        let tasks = app.windows["Multplx"].sheets.firstMatch
        let detail = tasks.scrollViews.containing(.button, identifier: "task-view-agent").element
        try requireSetup(detail.staticTexts["leaf"].existsOrWait(timeout: 5), "Missing leaf task details")
        let rows = tasks.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "task-row-"))
        let selected = try XCTUnwrap(rows.allElementsBoundByIndex.first { $0.isSelected }, "No selected leaf task")
        let rowID = selected.identifier
        let key = rowID.dropFirst("task-row-".count)
        // Bind the detail pane before its lazy header scrolls out of the AX tree.
        // The artifact ID embeds the exact task key, including the worker's home.
        let viewport = detail.frame
        let pane = try XCTUnwrap(tasks.scrollViews.allElementsBoundByIndex.first { $0.frame == viewport })
        let artifact = pane.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "task-artifact-\(key)#"
        )).element
        // A narrow pane wraps the lifecycle controls. SwiftUI can expose the
        // artifact to accessibility while the button is still below the fold.
        for _ in 0..<8 {
            let bounds = pane.frame
            let row = artifact.exists ? artifact.frame : .null
            if !row.isEmpty && bounds.contains(row) { break }
            let upward = !row.isEmpty && row.midY < bounds.midY
            pane.scroll(byDeltaX: 0, deltaY: bounds.height * (upward ? 0.5 : -0.5))
        }
        try requireSetup(artifact.waitForExistence(timeout: 8), "Missing artifact for the selected leaf task")
        try requireSetup(selected.isSelected && selected.identifier == rowID && selected.label.hasPrefix("leaf,"),
                         "The selected task is no longer the reporting worker")
        try requireSetup(artifact.isEnabled && artifact.label == "Research complete, Evidence",
                         "The selected worker's verified report is unavailable")
        // XCTest can reject a scrolled SwiftUI row as non-hittable even
        // when fully visible. Click its title through the enclosing pane.
        let bounds = pane.frame
        let row = artifact.frame
        try requireSetup(!row.isEmpty && bounds.contains(row) && tasks.frame.contains(row) && ownsForeground(app),
                         "Leaf report is outside the active task detail pane")
        pane.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: row.minX - bounds.minX + min(row.width / 2, row.height * 2), dy: row.midY - bounds.minY
        )).click()
        let reader = tasks.sheets.containing(.button, identifier: "Close preview").element
        let report = NSPredicate(format: "value CONTAINS %@", "Verified leaf report")
        try requireSetup(reader.staticTexts.matching(report).firstMatch.waitForExistence(timeout: 8),
                         "Missing verified leaf report in preview")
        reader.buttons["Done"].click()
        try requireSetup(reader.waitForNonExistence(timeout: 5), "Leaf preview remained open")
        XCTAssertTrue(app.staticTexts.matching(report).firstMatch.waitForNonExistence(timeout: 5))
        closeSheet(app, "Close tasks")
        openInbox(app, summary: "1 unread result")
        inboxRow("result", from: "leaf", in: app).click()
        let result = inboxDetail(app)
        XCTAssertTrue(result.descendants(matching: .any)["orbit-inbox-result"].existsOrWait(timeout: 5))
        XCTAssertTrue(app.staticTexts["No acceptance recorded"].exists)
        expect(button("orbit-inbox-artifact", app), NSPredicate(format: "enabled == true"))
        let acknowledge = button("orbit-inbox-acknowledge", app)
        expect(acknowledge, NSPredicate(format: "enabled == true"))
        acknowledge.click()
        XCTAssertTrue(app.buttons["orbit-inbox-acknowledge"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["No acceptance recorded"].exists)
        result.buttons["orbit-inbox-detail-close"].click()
        returnedToInbox(app, category: "All")
        closeSheet(app, "orbit-inbox-close")
        expect(button("orbit-inbox-button", app), NSPredicate(format: "value CONTAINS %@", "0 unread results"))
        selectWorker("scope", in: app)
        let toggle = button("queue-toggle", app)
        XCTAssertEqual(toggle.label, "Queued · 1")
        toggle.click()
        // A worker report routes to the parent's queue. Verify it separately from the transcript.
        let queue = app.scrollViews.containing(NSPredicate(
            format: "elementType == %d AND value == %@", XCUIElement.ElementType.staticText.rawValue, "Routed"
        )).element
        XCTAssertTrue(queue.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@", "Research complete"
        )).element.waitForExistence(timeout: 5))
        XCTAssertFalse(queue.buttons["queue-edit-1"].exists)
        XCTAssertFalse(queue.buttons["queue-delete-1"].exists)
        try await observed(["delegate", "coordinate", "investigate"])
    }

    @MainActor @objc
    func testArchiveAndRestoreNeverStartAnotherWorkerTurn() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        selectWorker("leaf", in: app)
        try await peer("finish-leaf")
        try received("investigate", in: app)
        inspectTask(app)
        button("task-view-agent", app).click()
        let agent = app.windows["Multplx"].sheets.firstMatch
        let recipient = element("graph-message-recipient", app)
        expect(recipient, NSPredicate(format: "value == %@", "To leaf"))
        button("agent-tab-results", app).click()
        try requireSetup(agent.staticTexts["No acceptance recorded"].existsOrWait(timeout: 8)
                         && agent.staticTexts["Verified"].firstMatch.exists,
                         "Expected the leaf's verified result awaiting acceptance")
        button("agent-tab-details", app).click()

        func review(_ action: String, goBack: Bool = false) throws {
            let control = agent.buttons["agent-action-" + action]
            try requireSetup(control.existsOrWait(timeout: 8) && control.wait(for: \.isEnabled, toEqual: true, timeout: 5),
                             "Missing available leaf action " + action)
            try requireSetup(recipient.value as? String == "To leaf" && ownsForeground(app),
                             "The selected worker changed before " + action)
            control.click()
            let confirm = agent.sheets.buttons["agent-confirm-action"]
            try requireSetup(confirm.existsOrWait(timeout: 5) && confirm.isEnabled,
                             "Missing confirmation for " + action)
            if goBack { agent.sheets.buttons["Go back"].click() }
            else { confirm.click() }
            try requireSetup(confirm.waitForNonExistence(timeout: 5), "Confirmation remained open for " + action)
        }

        // Finishing the turn records the worker's report. It must be
        // reviewed and accepted before the reporting route can be archived.
        try requireSetup(agent.buttons["agent-action-complete"].existsOrWait(timeout: 8),
                         "Missing acceptance action for the verified result")
        XCTAssertFalse(agent.buttons["agent-action-archive"].exists)
        try review("complete")
        try review("archive", goBack: true)
        XCTAssertFalse(agent.buttons["agent-action-open"].exists)
        try review("archive")
        try review("open")
        let restored = agent.buttons["agent-action-archive"]
        try requireSetup(restored.existsOrWait(timeout: 8) && restored.wait(for: \.isEnabled, toEqual: true, timeout: 5),
                         "The restored assignment should be archivable again")
        XCTAssertFalse(agent.buttons["agent-action-complete"].exists)
        button("agent-tab-results", app).click()
        XCTAssertTrue(agent.staticTexts["Accepted by you"].existsOrWait(timeout: 8))
        XCTAssertTrue(agent.staticTexts["Verified"].firstMatch.exists)
        expect(recipient, NSPredicate(format: "value == %@", "To leaf"))
        try await observed(["delegate", "coordinate", "investigate"])
    }

    @MainActor @objc
    func testNoAckRestartExposesUnconfirmedDeliveryAndNeverResubmits() async throws {
        let app = try await launch(connectedChat: true)
        mode("queue", in: app)
        send("no-ack", in: app)
        try await waitForEvent("input")
        send("keep me", in: app, as: "Queue")
        try await observed(["no-ack"])
        app.terminate()
        app.launch()
        button("chat-review-session", app).click()
        transcript(app, recipient: "Orchestrator")
        try requireUnconfirmedTurn(in: app)
        func checkSavedQueue() throws {
            let queued = button("queue-toggle", app)
            try requireSetup(queued.label == "Queued · 1", "Missing queued follow-up")
            XCTAssertEqual(queued.value as? String, "Collapsed")
            queued.click()
            try requireSetup(queuedText("keep me", in: app).existsOrWait(timeout: 5), "Queued follow-up changed")
            queued.click()
        }
        try checkSavedQueue()
        draft("draft after interruption", in: app)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        button("chat-check-delivery", app).click()
        try requireUnconfirmedTurn(in: app)
        XCTAssertEqual(element("chat-composer", app).value as? String, "draft after interruption")
        let recover = button("chat-recover", app)
        recover.click()
        let confirm = try sheetButton("Verify and recover", app)
        try sheetButton("Cancel", app).click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["chat-resume"].exists)
        try await observed(["no-ack"])
        recover.click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        button("Open recovered conversation", app).click()
        let resumed = button("chat-resume", app)
        XCTAssertTrue(resumed.isEnabled)
        XCTAssertEqual(resumed.label, "Resume queue")
        try checkSavedQueue()
        XCTAssertFalse(app.buttons["chat-recover"].exists)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertEqual(element("chat-composer", app).value as? String, "draft after interruption")
        XCTAssertTrue(app.staticTexts["Previous session closed. Review pending messages before resuming."].exists)
        let events = try await observed(["no-ack"])
        XCTAssertEqual(events.filter { $0.name == "turn/start" }.count, 1)
        XCTAssertFalse(events.contains { $0.name == "terminal" || $0.name == "thread/resume" })
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testReviewedTeamStopCancelsOnlyTheTwoListedDescendantTurns() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        let initial = try await observed(["delegate", "coordinate", "investigate"])
        let turns = initial.filter { $0.name == "input" }.map(\.turn)
        selectWorker("scope", in: app)
        inspectTask(app)
        button("task-view-agent", app).click()
        button("agent-tab-details", app).click()
        let review = button("agent-review-team-stop", app)
        review.click()
        let confirm = button("agent-confirm-team-stop", app)
        let sheet = app.windows["Multplx"].sheets.containing(.button, identifier: "agent-confirm-team-stop").firstMatch
        XCTAssertTrue(confirm.isEnabled)
        for turn in turns.dropFirst() { XCTAssertTrue(sheet.staticTexts[turn].exists) }
        XCTAssertFalse(sheet.staticTexts[turns[0]].exists)
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let cancelled = try await peer()
        XCTAssertFalse(cancelled.contains { $0.name == "turn/interrupt" })
        review.click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        try await waitForEvent("terminal", count: 2)
        let events = try await observed(["delegate", "coordinate", "investigate"])
        let stops = events.filter { $0.name == "turn/interrupt" }
        XCTAssertEqual(stops.count, 2)
        XCTAssertEqual(Set(stops.map(\.turn)), Set(turns.dropFirst()))
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.text), ["interrupted", "interrupted"])
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        button("Close details", app).click()
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        try await peer("finish-main")
        try received("delegate", in: app)
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testTransferRequiresResolvedDraftAndInvalidatesAnOlderAgentSheet() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("coordinate a review", name: "Lead", in: app, role: "Coordinator")
        try await waitForEvent("terminal")
        try createTask("review the document", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received("review the document", in: app)
        draft("for the original attempt", in: app, worker: true)
        inspectTask(app)
        button("task-view-agent", app).click()

        func review() -> XCUIElement {
            button("agent-tab-details", app).click()
            let transfer = element("agent-transfer", app)
            XCTAssertTrue(transfer.waitForExistence(timeout: 5))
            transfer.click()
            let lead = app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", "Lead · ")).firstMatch
            XCTAssertTrue(lead.waitForExistence(timeout: 5))
            lead.click()
            return button("agent-confirm-transfer", app)
        }

        XCTAssertFalse(review().isEnabled)
        XCTAssertTrue(app.staticTexts["Review the existing draft in Chat. Drafts stay with the previous attempt."].exists)
        app.windows["Multplx"].sheets.buttons["Cancel"].click()
        button("agent-tab-chat", app).click()
        let writer = element("worker-composer", app)
        expect(writer, NSPredicate(format: "value == %@", "for the original attempt"))
        writer.click()
        writer.typeKey("a", modifierFlags: .command)
        writer.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        expect(writer, NSPredicate(format: "value == %@", ""))
        let confirm = review()
        XCTAssertTrue(confirm.isEnabled)
        confirm.click()
        let stale = app.staticTexts["The assignment or owner changed. Reopen this agent to see its current conversation."]
        XCTAssertTrue(stale.waitForExistence(timeout: 8))
        XCTAssertFalse(button("Center this agent", app).isEnabled)
        button("agent-tab-chat", app).click()
        XCTAssertFalse(writer.exists)
        XCTAssertTrue(stale.exists)
        XCTAssertFalse(element("chat-composer", app).exists)
        XCTAssertFalse(app.buttons["chat-resume"].exists)
        try await observed(["coordinate a review", "review the document"])
        button("Close details", app).click()
        selectWorker("Writer", in: app)
        try received("review the document", in: app)
        send("continue under Lead", in: app, worker: true)
        try received("continue under Lead", in: app)
        let events = try await observed(["coordinate a review", "review the document", "continue under Lead"])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 3)
    }

    @MainActor @objc
    func testEndSessionRequiresExplicitResumeBeforeAnotherWorkerMessage() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("original", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received("original", in: app)
        inspectTask(app)
        button("task-view-agent", app).click()
        button("agent-tab-details", app).click()
        button("agent-action-end_session", app).click()
        button("agent-confirm-action", app).click()
        let resume = button("agent-action-resume", app)
        XCTAssertTrue(resume.isEnabled)
        XCTAssertFalse(app.buttons["agent-action-end_session"].exists)
        try await observed(["original"])
        button("agent-tab-chat", app).click()
        draft("next instruction", in: app, worker: true)
        let send = button("worker-composer-send", app)
        XCTAssertFalse(send.isEnabled)
        button("chat-resume", app).click()
        expect(send, NSPredicate(format: "enabled == true"))
        try await observed(["original"])
        send.click()
        try received("next instruction", in: app)
        let events = try await observed(["original", "next instruction"])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 1)
        XCTAssertEqual(events.filter { $0.name == "thread/resume" }.count, 1)
    }
}
