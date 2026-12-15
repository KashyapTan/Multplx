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
        let actions = [("tools-button", "Tools"), ("workspace-history", "Conversation history"),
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
            XCTAssertEqual(button.frame.midX, settings.frame.midX - CGFloat(3 - index) * 36, accuracy: 2)
        }
        XCTAssertFalse(app.toolbars.buttons["workspace-freshness"].exists)
        XCTAssertEqual(window.buttons["chat-history"].frame.midX, settings.frame.midX, accuracy: 2)
        XCTAssertEqual(window.buttons["chat-model-settings"].frame.midX, app.toolbars.buttons["workspace-activity"].frame.midX, accuracy: 2)
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testNarrowTitleBarButtonsRemainClickableAfterClosingSheets() async throws {
        let app = try await launch(demo: false, connectedChat: true)
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Received: Previous request"].waitForExistence(timeout: 20))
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
        // New Task sits beside the toggle in a writable workspace. The
        // resize handle stays centered on the actual divider in either layout.
        XCTAssertTrue(window.buttons["task-sidebar-toggle"].isHittable)
        let handle = window.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Task sidebar width")).element
        XCTAssertTrue(handle.exists)
        let split = handle.frame.midX
        XCTAssertEqual(split - window.frame.minX, 328, accuracy: 1)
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
    func testBlankTitleBarZoomAndRestore() async throws {
        let app = try await launch(demo: false, connectedChat: true,
                             extraArguments: ["-AppleActionOnDoubleClick", "Maximize"])
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Received: Previous request"].waitForExistence(timeout: 20))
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
    func testWorkspaceZoomResizesAllTabsAndKeepsDraft() async throws {
        let app = try await launch(demo: false, connectedChat: true)
        let window = app.windows["Multplx"]
        send("Previous request", in: app)
        let response = window.staticTexts["Received: Previous request"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        let composer = window.textViews["chat-composer"]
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
    func testPackagedRuntimeOpensChatAndWorkspace() async throws {
        let app = try await launch()
        let connect = button("chat-connect", app)
        XCTAssertTrue(connect.isEnabled)
        XCTAssertTrue(app.staticTexts["What would you like to work on?"].exists)
        noAgentTerminal(app)
        func requireForeground(file: StaticString = #filePath, line: UInt = #line) throws {
            guard ownsForeground(app) else {
                XCTFail("The test app lost foreground access. Stopping without activating it.", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
        }
        let window = app.windows["Multplx"]
        let editor = window.textViews["chat-composer"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        try requireForeground()
        capture(window.screenshot(), named: "Chat · first launch in an isolated workspace")
        // The app gives its empty editor keyboard focus on launch. Typing
        // directly verifies that behavior without scrolling a clipped view.
        try requireForeground()
        editor.typeText("Keep this as a draft")
        XCTAssertEqual(editor.value as? String, "Keep this as a draft")
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        try requireForeground()
        connect.click()
        let existing = try sheetButton("Choose Existing…", app)
        XCTAssertTrue(existing.isEnabled)
        try requireForeground()
        try sheetButton("Cancel", app).click()
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        let settings = button("workspace-setup", app)
        try requireForeground()
        settings.click()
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
        app.typeKey("1", modifierFlags: .command)
        expect(editor, NSPredicate(format: "value == %@", "Keep this as a draft"))
        let log = try await peer()
        XCTAssertTrue(log.isEmpty)
    }

    @MainActor @objc
    func testUnavailableWorkspaceRejectsSendAndExplainsRecovery() async throws {
        let app = try await launch(profile: "conflict")
        button("workspace-setup", app).click()
        XCTAssertTrue(app.staticTexts["Workspace offline"].waitForExistence(timeout: 8))
        button("settings-models", app).click()
        XCTAssertFalse(app.buttons["models-provider-codex"].exists && app.buttons["models-provider-codex"].isEnabled)
        app.windows["Multplx"].sheets.firstMatch.buttons["Done"].click()
        XCTAssertFalse(app.buttons["chat-composer-send"].exists && app.buttons["chat-composer-send"].isEnabled)
        noAgentTerminal(app)
        let log = try await peer()
        XCTAssertTrue(log.isEmpty)
    }

    @MainActor @objc
    func testWindowCloseKeepsOneForegroundOwnerAndOneTurn() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        let workspace = app.windows["Multplx"]
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        try await peer("finish-wait")
        try await waitForEvent("terminal")
        let item = app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
        button("Open workspace", app).click()
        received("wait", in: app)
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
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        send("later", in: app, as: "Queue")
        app.typeKey("q", modifierFlags: .command)
        let cancel = try alertButton("Cancel Quit", in: app.dialogs.buttons)
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        let live = try await observed(["wait"])
        XCTAssertFalse(live.contains { $0.name == "turn/interrupt" })
        app.typeKey("q", modifierFlags: .command)
        try alertButton("Quit & Stop", in: app.dialogs.buttons).click()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15))
        app.launch()
        let queue = button("queue-toggle", app)
        XCTAssertTrue(queue.label.contains("1"))
        queue.click()
        XCTAssertTrue(app.staticTexts["later"].waitForExistence(timeout: 5))
        let events = try await observed(["wait"])
        XCTAssertFalse(events.contains { $0.name == "thread/resume" })
    }

    @MainActor @objc
    func testStaleStopConfirmationDoesNotFollowTheNextTurn() async throws {
        let app = try await launch(connectedChat: true)
        createTask("wait", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        send("ignore-stop", in: app, worker: true, as: "Queue")
        button("Open task details", app).click()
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
        createTask("question", name: "Researcher", in: app)
        selectWorker("Researcher", in: app)
        XCTAssertTrue(element("chat-prompt", app).waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Choose the release name"].exists)
        try await waitForEvent("terminal")
        app.terminate()
        app.launch()
        selectWorker("Researcher", in: app)
        let reply = element("chat-answer-field", app)
        XCTAssertTrue(reply.waitForExistence(timeout: 8))
        reply.click()
        reply.typeText("Monday")
        button("chat-answer", app).click()
        try await waitForEvent("terminal", count: 2)
        XCTAssertTrue(reply.waitForNonExistence(timeout: 8))
        let events = try await peer()
        let inputs = events.filter { $0.name == "input" }
        XCTAssertEqual(inputs.count, 2)
        XCTAssertEqual(inputs.first?.text, "question")
        XCTAssertTrue(inputs.last?.text?.hasSuffix("Monday") == true)
        XCTAssertEqual(inputs.first?.session, inputs.last?.session)
        XCTAssertNotEqual(inputs.first?.turn, inputs.last?.turn)
    }

    @MainActor @objc
    func testBrowserBlocksControlLinksAndGitHubStartsDisconnected() async throws {
        let app = try await launch()
        let window = app.windows["Multplx"]
        // macOS WebKit can expose an anchor's name on the text inside the link.
        // Require a real link in both cases, including after Back.
        func link(_ name: String, timeout: TimeInterval = 5) throws -> XCUIElement {
            let text = NSPredicate(format: "identifier == %@ OR label == %@ OR title == %@ OR value == %@",
                                   name, name, name, name)
            let named = window.links.matching(text).firstMatch
            let containing = window.links.containing(text).firstMatch
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                named.exists || containing.exists
            }, object: nil)
            let found = XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
            let link = named.exists ? named : containing
            return try XCTUnwrap(found ? link : nil, "Missing browser link \(name)")
        }
        button("tools-button", app).click()
        let address = element("companion.browser.address", app)
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        address.click()
        let origin = "http://127.0.0.1:" + (try fixtureValue("FixturePort"))
        address.typeText(origin + "/")
        address.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        try link("Next page", timeout: 10).click()
        let blocked = try link("Blocked link")
        expect(address, NSPredicate(format: "value == %@", origin + "/two"), timeout: 5)
        blocked.click()
        XCTAssertTrue(element("companion.browser.error", app).waitForExistence(timeout: 5))
        XCTAssertTrue(blocked.exists)
        XCTAssertEqual(address.value as? String, origin + "/two")
        button("companion.browser.back", app).click()
        _ = try link("Next page")
        expect(address, NSPredicate(format: "value == %@", origin + "/"), timeout: 5)
        element("companion-tabs", app).radioButtons["GitHub"].click()
        XCTAssertFalse(button("github-sign-in", app).isEnabled)
        XCTAssertTrue(element("github-client-id", app).exists)
        XCTAssertFalse(app.buttons["Merge"].exists)
        try await observed([])
    }

    @MainActor @objc
    func testPersonalTerminalIsSeparateAndDoesNotReceiveTheAgentDraft() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        draft("keep agent draft", in: app)
        noAgentTerminal(app)
        let window = app.windows["Multplx"]
        let initialWidth = window.frame.width
        button("tools-button", app).click()
        element("companion-tabs", app).radioButtons["Terminal"].click()
        XCTAssertFalse(element("terminal-view", app).exists)
        let create = button("terminal-new", app)
        expect(create, NSPredicate(format: "hittable == true"), timeout: 5)
        XCTAssertEqual(window.frame.width, initialWidth, accuracy: 1)
        XCTAssertTrue(window.frame.contains(create.frame))
        guard create.isHittable else { return XCTFail("New Terminal outside the workspace") }
        create.click()
        let terminal = element("terminal-view", app)
        guard terminal.waitForExistence(timeout: 5) else { return XCTFail("Missing personal terminal") }
        guard terminal.label == "Shell 1", terminal.isHittable else { return XCTFail("Shell 1 is not interactive") }
        terminal.click()
        terminal.typeText("exit")
        terminal.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(app.buttons["Shell 1 · Ended"].waitForExistence(timeout: 5))
        button("terminal-close", app).click()
        button("Hide tools", app).click()
        XCTAssertEqual(element("chat-composer", app).value as? String, "keep agent draft")
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        try await peer("finish-wait")
        received("wait", in: app)
        try await observed(["wait"])
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testPrivateDraftAndHeldEditSurviveRelaunchWithoutReplay() async throws {
        let app = try await launch(connectedChat: true)
        mode("queue", in: app)
        send("wait", in: app)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        send("original", in: app, as: "Queue")
        draft("underlying draft", in: app)
        button("queue-toggle", app).click()
        button("queue-edit-1", app).click()
        XCTAssertTrue(button("queue-cancel", app).isEnabled)
        draft("not committed", in: app)
        try await peer("finish-wait")
        received("wait", in: app)
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 8))
        app.terminate()
        app.launch()
        let editor = element("chat-composer", app)
        expect(editor, NSPredicate(format: "value == %@", "not committed"))
        XCTAssertTrue(button("queue-toggle", app).label.contains("held"))
        try await observed(["wait"])
        button("queue-cancel", app).click()
        expect(editor, NSPredicate(format: "value == %@", "underlying draft"))
        XCTAssertFalse(app.staticTexts["Received: not committed"].exists)
    }

    @MainActor @objc
    func testNestedEvidenceStaysWithTheReportingWorker() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        selectWorker("leaf", in: app)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        try await peer("finish-leaf")
        received("investigate", in: app)
        button("Open task details", app).click()
        let artifact = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "task-artifact-")).firstMatch
        XCTAssertTrue(artifact.waitForExistence(timeout: 8))
        artifact.click()
        let report = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "Verified leaf report")).firstMatch
        XCTAssertTrue(report.waitForExistence(timeout: 8))
        app.sheets.firstMatch.buttons["Done"].click()
        XCTAssertTrue(report.waitForNonExistence(timeout: 5))
        button("workspace-tab-chat", app).click()
        selectWorker("scope", in: app)
        button("queue-toggle", app).click()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@", "Research complete"
        )).firstMatch.waitForExistence(timeout: 5))
        try await observed(["delegate", "coordinate", "investigate"])
    }

    @MainActor @objc
    func testArchiveAndRestoreNeverStartAnotherWorkerTurn() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        selectWorker("leaf", in: app)
        try await peer("finish-leaf")
        received("investigate", in: app)
        button("Open task details", app).click()
        button("task-view-agent", app).click()
        button("agent-tab-details", app).click()
        button("agent-action-archive", app).click()
        button("Go back", app).click()
        button("agent-action-archive", app).click()
        button("agent-confirm-action", app).click()
        button("agent-action-open", app).click()
        button("agent-confirm-action", app).click()
        XCTAssertTrue(button("agent-action-archive", app).isEnabled)
        try await observed(["delegate", "coordinate", "investigate"])
    }

    @MainActor @objc
    func testNoAckRestartExposesUnconfirmedDeliveryAndNeverResubmits() async throws {
        let app = try await launch(connectedChat: true)
        send("no-ack", in: app)
        try await waitForEvent("input")
        app.terminate()
        app.launch()
        let paused = app.staticTexts["Sending paused · Draft retained"]
        XCTAssertTrue(paused.waitForExistence(timeout: 10))
        draft("draft after interruption", in: app)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        button("chat-check-delivery", app).click()
        XCTAssertTrue(paused.exists)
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
        let resumed = button("chat-resume", app)
        XCTAssertTrue(resumed.isEnabled)
        XCTAssertTrue(paused.exists)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertEqual(element("chat-composer", app).value as? String, "draft after interruption")
        XCTAssertTrue(app.staticTexts["Previous session closed. Review pending messages before resuming."].exists)
        let events = try await observed(["no-ack"])
        XCTAssertFalse(events.contains { $0.name == "thread/resume" })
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
        button("Open task details", app).click()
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
        button("workspace-tab-chat", app).click()
        button("chat-orchestrator", app).click()
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        try await peer("finish-main")
        received("delegate", in: app)
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testTransferRequiresResolvedDraftAndInvalidatesAnOlderAgentSheet() async throws {
        let app = try await launch(connectedChat: true)
        createTask("coordinate a review", name: "Lead", in: app, role: "Coordinator")
        try await waitForEvent("terminal")
        createTask("review the document", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        received("review the document", in: app)
        draft("for the original attempt", in: app, worker: true)
        button("Open task details", app).click()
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
        button("Cancel", app).click()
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
        let stale = app.staticTexts["The assignment or owner changed. Reopen this agent to review its current conversation."]
        XCTAssertTrue(stale.waitForExistence(timeout: 8))
        XCTAssertFalse(button("Center this agent", app).isEnabled)
        button("agent-tab-chat", app).click()
        XCTAssertFalse(writer.exists)
        XCTAssertTrue(app.staticTexts["Conversation unavailable"].exists)
        try await observed(["coordinate a review", "review the document"])
        button("Close details", app).click()
        button("workspace-tab-chat", app).click()
        selectWorker("Writer", in: app)
        received("review the document", in: app)
        send("continue under Lead", in: app, worker: true)
        received("continue under Lead", in: app)
        let events = try await observed(["coordinate a review", "review the document", "continue under Lead"])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 3)
    }

    @MainActor @objc
    func testEndSessionRequiresExplicitResumeBeforeAnotherWorkerMessage() async throws {
        let app = try await launch(connectedChat: true)
        createTask("original", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        received("original", in: app)
        button("Open task details", app).click()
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
        received("next instruction", in: app)
        let events = try await observed(["original", "next instruction"])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 1)
        XCTAssertEqual(events.filter { $0.name == "thread/resume" }.count, 1)
    }
}
