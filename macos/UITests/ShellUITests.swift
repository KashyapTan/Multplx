import AppKit
import Foundation
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testMenuBarActivityAndReopenWorkspace() async throws {
        // Keep the test item on the visible side of the camera housing even on a busy menu bar.
        let app = try await launch(demo: true, extraArguments: ["-NSStatusItem Preferred Position Multplx.status", "350"])
        let workspace = app.windows["Multplx"]
        let identifiedItem = app.descendants(matching: .any).matching(identifier: "multplx-status-item").firstMatch
        let statusItem = identifiedItem.exists ? identifiedItem : app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(statusItem.existsOrWait(timeout: 5))
        XCTAssertTrue(statusItem.wait(for: \.isHittable, toEqual: true, timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))

        let helper = try launchOtherApp(windowed: true)
        XCTAssertTrue(helper.windows["Windowed fixture ready"].existsOrWait(timeout: 8))
        XCTAssertTrue(statusItem.wait(for: \.isHittable, toEqual: true, timeout: 5))
        statusItem.click()
        let open = app.buttons["Open workspace"]
        XCTAssertTrue(open.existsOrWait(timeout: 5))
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
        XCTAssertTrue(app.buttons["status-task-/sample/Multplx#task:commerce"].existsOrWait(timeout: 5))
        app.buttons["status-tab-completed"].click()
        let completed = app.buttons["status-task-/sample/Multplx#task:docs"]
        XCTAssertTrue(completed.existsOrWait(timeout: 5))
        capture(popup.screenshot(), named: "Multplx menu bar · completed work")
        completed.click()
        XCTAssertTrue(workspace.existsOrWait(timeout: 5))
        let completedRow = app.buttons["task-row-/sample/Multplx#task:docs"]
        XCTAssertTrue(completedRow.existsOrWait(timeout: 5))
        XCTAssertTrue(completedRow.isSelected)
        XCTAssertTrue(completedRow.label.hasPrefix("Document local setup"))
        let openChat = try taskChatButton(for: completedRow, model: "Provider unknown, Model not reported", in: app)
        XCTAssertTrue(workspace.sheets.buttons["Close tasks"].isHittable)
        checkSheet(app)
        capture(workspace.screenshot(), named: "Workspace navigation after reopening from the menu bar")

        openChat.click()
        XCTAssertTrue(workspace.sheets.firstMatch.waitForNonExistence(timeout: 5))
        let agent = agentWindow(app)
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To Document local setup"))
        XCTAssertTrue(agent.buttons["agent-tab-chat"].isSelected)
        selectAgentSection("tasks", in: app)
        XCTAssertTrue(agent.staticTexts["Document local setup"].existsOrWait(timeout: 5))
        XCTAssertTrue(agent.staticTexts["Studio"].exists)
        button("Open in Tasks", app).click()
        try requireSetup(completedRow.existsOrWait(timeout: 5) && completedRow.isSelected,
                         "The completed agent returned to a different task")
        closeSheet(app, "Close tasks")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        statusItem.click()
        XCTAssertTrue(open.existsOrWait(timeout: 5))
        open.click()
        XCTAssertTrue(workspace.existsOrWait(timeout: 5))
        XCTAssertEqual(app.windows.matching(identifier: "Multplx").count, 1)

        app.typeKey("m", modifierFlags: [.command, .shift])
        button("status-tab-active", app).click()
        XCTAssertTrue(button("status-task-/sample/Multplx#task:commerce", app).isHittable)
        statusItem.click()
        XCTAssertTrue(open.waitForNonExistence(timeout: 5))
    }

    @MainActor @objc
    func testMenuBarActivityStaysInTheOtherAppsFullscreenSpace() async throws {
        // Keep the test item on the visible side of the camera housing even on a busy menu bar.
        let app = try await launch(demo: true, extraArguments: ["-NSStatusItem Preferred Position Multplx.status", "350"])
        let statusItem = app.statusItems["Multplx"].firstMatch
        XCTAssertTrue(statusItem.existsOrWait(timeout: 5))
        let menuX = statusItem.frame.midX
        let helper = try launchOtherApp(windowed: false)
        let fullscreen = helper.windows["Fullscreen fixture ready"]
        XCTAssertTrue(fullscreen.existsOrWait(timeout: 12))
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
        // A fullscreen window can start below the camera housing. Reveal
        // the menu at the display edge, in the same coordinates as XCTest.
        let screen = try displayFrame(containing: fullscreenFrame)
        fullscreenOrigin.withOffset(CGVector(dx: menuX - fullscreenFrame.minX,
                                             dy: screen.minY - fullscreenFrame.minY)).hover()
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: statusItem)
        XCTAssertEqual(XCTWaiter.wait(for: [hittable], timeout: 5), .completed)
        click(at: statusItem)
        let open = app.buttons["Open workspace"]
        XCTAssertTrue(open.existsOrWait(timeout: 5))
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
        XCTAssertTrue(app.buttons["status-task-/sample/Multplx#task:docs"].existsOrWait(timeout: 5))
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
    func displayFrame(containing frame: CGRect) throws -> CGRect {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        try requireSetup(CGGetDisplaysWithPoint(center, 1, &display, &count) == .success && count == 1,
                         "Could not locate the test window's display")
        return CGDisplayBounds(display)
    }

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
        let tolerance: CGFloat = 6
        // A long live resize can stop short. Measure the actual frame after
        // dragging the right edge and correct any remaining error from the left.
        func drag(rightEdge: Bool, by delta: CGFloat) {
            let direction: CGFloat = rightEdge ? 1 : -1
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: rightEdge ? 1 : 0, dy: 0.65))
                .withOffset(CGVector(dx: -direction, dy: 0))
            // AppKit can consume the first few points before the edge moves.
            // Allow for that travel without changing the width assertion.
            let travel = delta + copysign(tolerance / 2, delta)
            let destination = edge.withOffset(CGVector(dx: direction * travel, dy: 0))
            edge.click(forDuration: 0.2, thenDragTo: destination,
                       withVelocity: XCUIGestureVelocity(rawValue: 75), thenHoldForDuration: 0.2)
        }
        let delta = width - window.frame.width
        if abs(delta) >= tolerance {
            drag(rightEdge: true, by: delta)
            let remaining = width - window.frame.width
            if abs(remaining) >= tolerance && abs(remaining) < abs(delta) {
                drag(rightEdge: false, by: remaining)
            }
        }
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(window.frame.width - width) < tolerance
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 5), .completed,
                       "Requested width \(width), measured \(window.frame.width)")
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
        noAgentTerminal(app)
        let actions = [
            ("workspace-new-session", "New session"), ("workspace-new-thread", "New Thread"),
            ("workspace-find-agent", "Search agents"), ("workspace-history", "Chat history"),
            ("workspace-setup", "Workspace settings")
        ]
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
            XCTAssertEqual(control.frame.midX, settings.frame.midX - CGFloat(actions.count - 1 - index) * 36, accuracy: 2)
            XCTAssertGreaterThan(control.frame.minX, window.buttons["orbit-inbox-button"].frame.maxX)
        }
        XCTAssertFalse(element("workspace-agent-menu", app).exists)
        XCTAssertFalse(window.buttons["workspace-freshness"].exists)
        XCTAssertFalse(window.buttons["workspace-github"].exists)
        XCTAssertFalse(window.buttons["tools-button"].exists)
        XCTAssertFalse(window.buttons["chat-history"].exists)
        XCTAssertFalse(window.buttons["chat-model-settings"].exists)
        XCTAssertFalse(window.buttons["queue-toggle"].exists)
        XCTAssertEqual(window.buttons["orbit-inbox-button"].frame.midY, settings.frame.midY, accuracy: 1)
    }

    @MainActor
    func checkNavigationMenu(in app: XCUIApplication) throws {
        let menu = app.menuBars.menuBarItems["Navigate"]
        try requireSetup(menu.existsOrWait(timeout: 5) && ownsForeground(app), "Missing navigation menu")
        menu.click()
        try requireSetup(menu.menuItems["Tasks"].existsOrWait(timeout: 5), "Navigation menu did not open")
        for available in ["Orchestrator", "Search agents", "Recenter", "Chat history"] {
            XCTAssertTrue(menu.menuItems[available].exists, available)
        }
        for removed in ["Terminal", "Browser", "Imported chats", "Conversations"] {
            XCTAssertFalse(menu.menuItems[removed].exists, removed)
        }
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
    }

    // Resolve the covered control's frame before presentation. Clicking the
    // element itself could activate it through accessibility instead of testing
    // the shielding and dismissal path for a real pointer event.
    @MainActor
    func clickOutside(_ dialog: XCUIElement, over frame: CGRect, in app: XCUIApplication) throws {
        let window = app.windows["Multplx"]
        let bounds = window.frame
        let point = CGPoint(x: frame.midX, y: frame.midY)
        try requireSetup(dialog.existsOrWait(timeout: 5), "Missing dialog")
        try requireSetup(!frame.isEmpty && bounds.contains(point) && !dialog.frame.contains(point),
                         "Outside point must be in the test window and outside the presented dialog")
        try requireSetup(ownsForeground(app), "Lost foreground before outside click")
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - bounds.minX, dy: point.y - bounds.minY)).click()
        try requireSetup(dialog.waitForNonExistence(timeout: 5), "Outside click left the top dialog open")
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testOutsideClickRestoresDraftAndNeverActivatesCoveredSettings() async throws {
        let app = try await launch()
        let window = app.windows["Multplx"]
        let editor = window.textViews["chat-composer"]
        draft("Preserve this draft", in: app)
        let settings = button("workspace-setup", app)
        let covered = settings.frame
        func checkHome() throws {
            try requireSetup(settings.wait(for: \.isHittable, toEqual: true, timeout: 5), "Home remained covered")
            XCTAssertFalse(element("settings-window", app).exists)
            XCTAssertFalse(element("agent-window", app).exists)
            XCTAssertFalse(window.sheets.firstMatch.exists)
            XCTAssertEqual(editor.value as? String, "Preserve this draft")
        }

        find(app, name: "Orchestrator")
        try clickOutside(element("orbit-agent-finder", app), over: covered, in: app)
        try checkHome()

        func returnFromChat(over target: CGRect, usingEscape: Bool) throws -> CGPoint {
            primary(app)
            let chat = agentWindow(app)
            app.typeKey(",", modifierFlags: .command)
            checkSettingsWindow(app)
            XCTAssertFalse(chat.exists)
            XCTAssertFalse(editor.exists)
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            transcript(app, recipient: "Orchestrator")
            XCTAssertEqual(editor.value as? String, "Preserve this draft")
            checkSheet(app)
            let bounds = window.frame
            let close = chat.buttons["Close conversation"]
            // Chat controls can overlap the wordmark or Settings on Home.
            // Choose a point still inside the Home target, clear of every chat
            // button. Use one snapshot so all frames describe the same layout.
            func buttonFrames(_ node: any XCUIElementSnapshot) -> [CGRect] {
                if node.elementType == .button { return [node.frame.insetBy(dx: -2, dy: -2)] }
                return node.children.flatMap(buttonFrames)
            }
            let occupied = buttonFrames(try chat.snapshot())
            let candidates = stride(from: target.minX + 3, through: target.maxX - 3, by: 1)
                .map { CGPoint(x: $0, y: target.midY) }
            let point = try XCTUnwrap(candidates.first { probe in !occupied.contains { $0.contains(probe) } },
                                      "No clear header point over the Home control")
            try requireSetup(target.contains(point) && chat.frame.contains(point) && !close.frame.contains(point)
                             && ownsForeground(app), "Expected an unoccupied part of the conversation header")
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - bounds.minX, dy: point.y - bounds.minY)).click()
            XCTAssertTrue(close.isHittable)
            XCTAssertFalse(element("settings-window", app).exists)
            if usingEscape { app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: []) }
            else { close.click() }
            try checkHome()
            return point
        }
        _ = try returnFromChat(over: covered, usingEscape: false)

        // A tap over the covered wordmark must preserve the zoom.
        // The same point on Home must actually reset it.
        let graph = element("orbit-graph", app)
        let recenter = button("workspace-recenter", app)
        try requireSetup(graph.value as? String == "100%" && ownsForeground(app), "Graph is not ready for zoom")
        graph.scroll(byDeltaX: 0, deltaY: graph.frame.height)
        expect(graph, NSPredicate(format: "value != %@", "100%"))
        let zoomed = try XCTUnwrap(graph.value as? String)
        try requireSetup(zoomed != "100%", "Graph did not zoom")
        let point = try returnFromChat(over: recenter.frame, usingEscape: true)
        XCTAssertEqual(graph.value as? String, zoomed)
        try requireSetup(recenter.isHittable && recenter.frame.contains(point) && ownsForeground(app),
                         "Recenter moved or the test window lost focus")
        let bounds = window.frame
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - bounds.minX, dy: point.y - bounds.minY)).click()
        expect(graph, NSPredicate(format: "value == %@", "100%"))
        try checkHome()

        clickToolbarButton(window.buttons["workspace-new-session"])
        try requireSetup(window.sheets.buttons["workspace-session-create"].existsOrWait(timeout: 5),
                         "New session confirmation did not open")
        try clickOutside(window.sheets.firstMatch, over: covered, in: app)
        try checkHome()
        clickToolbarButton(window.buttons["workspace-history"])
        try requireSetup(window.sheets.buttons["history-row-main"].existsOrWait(timeout: 5), "No original session")
        XCTAssertEqual(window.sheets.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history-row-")).count, 1)
        closeSheet(app, "workspace-session-close")
        try checkHome()
        try await observed([])
    }

    @MainActor @objc
    func testFreshSessionIsolatesGraphAndDraftWhileEarlierWorkContinues() async throws {
        let app = try await launch(connectedChat: true)
        let window = app.windows["Multplx"]
        let sheet = window.sheets.firstMatch
        let editor = window.textViews["chat-composer"]
        let nodes = window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "orbit-node-"))
        try createTask("original", name: "Writer", in: app)
        try await waitForEvent("terminal", count: 2)
        tasks(app)
        let writer = sheet.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "task-row-", "Writer")).element
        try requireSetup(writer.existsOrWait(timeout: 5), "Missing delegated task in original session")
        let originalTask = writer.identifier
        closeSheet(app, "Close tasks")
        send("wait", in: app)
        try await waitForEvent("input", count: 3)
        // The peer can receive input before the graph has an interruptible turn ID.
        // Stop is visible but disabled during that transition.
        let activeStop = window.buttons.matching(NSPredicate(
            format: "identifier == %@ AND enabled == true", "chat-stop")).element
        try requireSetup(activeStop.existsOrWait(timeout: 8), "Earlier work must be active")
        let before = try await observed([assignment("original", name: "Writer"), "original", "wait"])
        let active = try XCTUnwrap(before.last { $0.name == "input" })
        // Sending “wait” continues the orchestrator's thread after delegation.
        // This resume must belong to the running turn before any session change.
        let first = try XCTUnwrap(before.first { $0.name == "input" })
        XCTAssertEqual(active.session, first.session)
        XCTAssertNotEqual(active.turn, first.turn)
        let resumes = before.filter { $0.name == "thread/resume" }
        XCTAssertEqual(resumes.map(\.session), [active.session])
        XCTAssertEqual(resumes.map(\.turn), [active.turn])

        let oldGraph = Set(nodes.allElementsBoundByIndex.map(\.identifier))
        XCTAssertGreaterThan(oldGraph.count, 1)
        draft("Earlier session draft", in: app)

        clickToolbarButton(window.buttons["workspace-new-session"])
        let create = sheet.buttons["workspace-session-create"]
        try requireSetup(create.existsOrWait(timeout: 5) && create.isEnabled, "Cannot start a new session")
        create.click()
        try requireSetup(sheet.waitForNonExistence(timeout: 10), "New session was not selected")
        expect(editor, NSPredicate(format: "value == %@", ""))
        XCTAssertEqual(nodes.count, 1)
        XCTAssertTrue(window.buttons["orbit-node-graph:orchestrator"].exists)
        XCTAssertFalse(window.buttons["chat-stop"].exists)
        XCTAssertFalse(message("wait", in: app).exists)
        reviewWindow(app, named: "P43 Fresh workspace")
        primary(app)
        XCTAssertEqual(window.descendants(matching: .any).matching(identifier: "chat-message-details").count, 0)
        button("agent-tab-timeline", app).click()
        XCTAssertTrue(window.staticTexts["No timed events recorded."].existsOrWait(timeout: 8))
        XCTAssertFalse(window.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "agent-timeline-row-")).firstMatch.exists)
        closeSheet(app)
        tasks(app)
        XCTAssertTrue(sheet.staticTexts["No active tasks"].existsOrWait(timeout: 5))
        XCTAssertFalse(writer.exists)
        closeSheet(app, "Close tasks")
        draft("New session draft", in: app)

        clickToolbarButton(window.buttons["workspace-history"])
        let rows = sheet.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history-row-"))
        let older = sheet.buttons["history-row-main"]
        try requireSetup(older.existsOrWait(timeout: 5) && rows.count == 2, "Missing session history")
        XCTAssertTrue(rows.firstMatch.isSelected)
        XCTAssertFalse(older.isSelected)
        let newerID = rows.firstMatch.identifier
        XCTAssertNotEqual(newerID, older.identifier)
        reviewWindow(app, named: "P44 Chat history with earlier work active")
        older.click()
        try requireSetup(sheet.waitForNonExistence(timeout: 10), "Earlier session was not restored")
        expect(editor, NSPredicate(format: "value == %@", "Earlier session draft"))
        XCTAssertTrue(Set(nodes.allElementsBoundByIndex.map(\.identifier)) == oldGraph, "Earlier graph changed")
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        tasks(app)
        try requireSetup(writer.existsOrWait(timeout: 5) && writer.identifier == originalTask,
                         "The original session did not restore its worker")
        closeSheet(app, "Close tasks")
        primary(app)
        XCTAssertTrue(message("wait", in: app).existsOrWait(timeout: 5))
        let held = try await peer()
        XCTAssertFalse(held.contains { $0.name == "terminal" && $0.turn == active.turn })
        try await peer("finish-wait")
        try received("wait", in: app)
        closeSheet(app)
        clickToolbarButton(window.buttons["workspace-history"])
        let newer = sheet.buttons[newerID]
        try requireSetup(newer.existsOrWait(timeout: 5) && older.isSelected, "History lost the newer session")
        newer.click()
        try requireSetup(sheet.waitForNonExistence(timeout: 10), "Newer session was not restored")
        expect(editor, NSPredicate(format: "value == %@", "New session draft"))
        XCTAssertFalse(message("Received: wait", in: app).exists)
        let after = try await observed([assignment("original", name: "Writer"), "original", "wait"])
        XCTAssertEqual(after.filter { $0.name == "terminal" && $0.turn == active.turn }.map(\.text), ["completed"])
        XCTAssertFalse(after.contains { $0.name == "turn/interrupt" })
        let launches = ["thread/start", "thread/resume", "turn/start"]
        XCTAssertEqual(after.filter { launches.contains($0.name) }, before.filter { launches.contains($0.name) },
                       "Switching workspace sessions must not start or resume provider work")
    }

    @MainActor @objc
    func testThreadReferencesDistinguishSameNamedChatsAndSendOnlyOnRequest() async throws {
        let app = try await launch(connectedChat: true)
        // Give an earlier orchestrator the same visible title as a later worker.
        // The controlled peer makes their different senders observable.
        let opening = "Review the Writer"
        let title = "Writer review"
        send(opening, in: app)
        try received(opening, in: app)
        let window = app.windows["Multplx"]
        clickToolbarButton(window.buttons["workspace-new-session"])
        button("workspace-session-create", app).click()
        try requireSetup(window.sheets.firstMatch.waitForNonExistence(timeout: 10), "New session did not open")
        let editor = window.textViews["chat-composer"]
        expect(editor, NSPredicate(format: "value == %@", ""))
        XCTAssertFalse(message("Received: " + opening, in: app).exists)
        let suggestions = element("composer-suggestions", app)
        let writers = app.buttons.matching(identifier: "composer-chat-" + title)
        let earlier = writers.matching(NSPredicate(format: "label CONTAINS %@", "Earlier")).element
        let current = writers.matching(NSPredicate(format: "label CONTAINS %@", "Current")).element
        let chip = element("chat-reference", app)
        let remove = app.buttons["chat-reference-remove"]
        func press(_ key: XCUIKeyboardKey) throws {
            try requireSetup(ownsForeground(app) && suggestions.exists, "Chat picker lost focus")
            app.typeKey(key.rawValue, modifierFlags: [])
        }

        draft("@Writer", in: app)
        try requireSetup(earlier.existsOrWait(timeout: 8) && earlier.isHittable, "Missing older chat on Home")
        XCTAssertEqual(writers.count, 1)
        try press(.tab)
        try requireSetup(remove.existsOrWait(timeout: 5) && chip.exists, "Tab did not attach the chat")
        XCTAssertEqual(editor.value as? String, "")
        remove.click()
        try requireSetup(chip.waitForNonExistence(timeout: 5), "Removing a reference left its chip")
        try await observed([opening])

        try createTask("private note", name: title, in: app)
        try await waitForEvent("terminal", count: 3)
        let original = [opening, assignment("private note", name: title), "private note"]
        let before = try await observed(original)
        primary(app)

        // The @ button must give its picker keyboard focus on its own. Send
        // keys to the app so targeting the search field cannot mask a focus bug.
        let reference = button("chat-composer-reference", app)
        try requireSetup(reference.isHittable && reference.isEnabled && ownsForeground(app)
                         && editor.value as? String == "", "Cannot open references on an empty draft")
        reference.click()
        try requireSetup(current.existsOrWait(timeout: 8) && earlier.exists && writers.count == 2
                         && current.isSelected && !earlier.isSelected, "Expected Current then Earlier in the picker")
        try press(.downArrow)
        try requireSetup(earlier.wait(for: \.isSelected, toEqual: true, timeout: 5) && !current.isSelected,
                         "The picker did not receive Down immediately after opening")
        try press(.return)
        try requireSetup(remove.existsOrWait(timeout: 5) && suggestions.waitForNonExistence(timeout: 5),
                         "Return did not attach the highlighted chat and dismiss the picker")
        expect(chip, NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Earlier", "Earlier"))
        XCTAssertEqual(editor.value as? String, "")
        remove.click()
        try requireSetup(chip.waitForNonExistence(timeout: 5), "Picker reference was not removed")
        try await observed(original)

        draft("Keep @Writer", in: app)
        try requireSetup(current.existsOrWait(timeout: 8) && earlier.exists, "Missing one of the same-named chats")
        XCTAssertEqual(writers.count, 2)
        // Extend a matching query into a miss. A late answer for the shorter
        // token must not be available for selection or consume the draft.
        editor.typeText("xyz")
        // AppKit can merge this text into the Chats heading. Match the
        // visible message within the picker in either accessibility layout.
        let noMatches = "No matching chats."
        let empty = suggestions.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", noMatches, noMatches)).firstMatch
        try requireSetup(empty.existsOrWait(timeout: 8), "Missing empty state")
        XCTAssertEqual(writers.count, 0)
        try press(.escape)
        try requireSetup(suggestions.waitForNonExistence(timeout: 5), "Escape left suggestions open")
        transcript(app, recipient: "Orchestrator")
        XCTAssertEqual(editor.value as? String, "Keep @Writerxyz")
        XCTAssertFalse(chip.exists)

        // Status has no tree indentation. Drag the current worker's avatar,
        // leaving both the selected recipient and the unsent text alone.
        let status = button("agent-threads-status", app)
        status.click()
        let head = button("agent-thread-graph:orchestrator", app)
        let worker = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "agent-thread-", title)).element
        try requireSetup(status.isSelected && head.isSelected && worker.existsOrWait(timeout: 5)
                         && worker.isHittable && editor.isHittable && ownsForeground(app), "Cannot drag a chat")
        let avatar = worker.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: worker.frame.height * 0.44, dy: 0))
        let dropPoint = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        avatar.click(forDuration: 0.3, thenDragTo: dropPoint,
                     withVelocity: XCUIGestureVelocity(rawValue: 550), thenHoldForDuration: 0.3)
        let attached = remove.existsOrWait(timeout: 4) && chip.exists
        let dragProof = XCTAttachment(screenshot: window.screenshot())
        dragProof.name = "Thread reference after drop"
        dragProof.lifetime = .keepAlways
        add(dragProof)
        try requireSetup(attached, "Avatar drag did not attach the chat")
        XCTAssertTrue(head.isSelected && !worker.isSelected)
        expect(chip, NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Current", "Current"))
        XCTAssertEqual(editor.value as? String, "Keep @Writerxyz")
        remove.click()
        try requireSetup(chip.waitForNonExistence(timeout: 5), "Dropped chat was not removed")

        draft("Compare @Writer", in: app)
        try requireSetup(current.existsOrWait(timeout: 8) && earlier.exists, "Missing chat matches")
        XCTAssertTrue(current.isSelected)
        try press(.downArrow)
        XCTAssertTrue(earlier.isSelected && !current.isSelected)
        try press(.upArrow)
        XCTAssertTrue(current.isSelected && !earlier.isSelected)
        try press(.downArrow)
        try press(.return)
        try requireSetup(remove.existsOrWait(timeout: 5) && chip.exists, "Return did not attach the earlier chat")
        XCTAssertEqual(editor.value as? String, "Compare ")
        expect(chip, NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Earlier", "Earlier"))
        XCTAssertFalse(suggestions.exists)
        // Check both rows before typing or changing modes. Rebuilding the list
        // can conceal a stale selection even when the composer already switched.
        try requireSetup(worker.existsOrWait(timeout: 5) && worker.isHittable, "Missing current Writer")
        expect(worker, NSPredicate(format: "value CONTAINS %@", "Waiting"))
        try requireSetup(status.isSelected && head.isSelected && !worker.isSelected, "Expected Orchestrator in Status")
        avatar.click()
        transcript(app, recipient: title)
        try requireSetup(worker.wait(for: \.isSelected, toEqual: true, timeout: 5)
                         && head.exists && !head.isSelected && status.isSelected, "Status did not switch to Writer")
        XCTAssertFalse(remove.exists || chip.exists)
        draft("Worker @Writer", in: app, worker: true)
        try requireSetup(earlier.existsOrWait(timeout: 8), "Missing earlier chat in the worker composer")
        XCTAssertFalse(current.exists, "The worker cannot reference itself")
        try press(.escape)
        transcript(app, recipient: title)
        head.click()
        transcript(app, recipient: "Orchestrator")
        try requireSetup(head.wait(for: \.isSelected, toEqual: true, timeout: 5)
                         && worker.exists && !worker.isSelected && status.isSelected, "Status did not return to Orchestrator")
        expect(editor, NSPredicate(format: "value == %@", "Compare "))
        XCTAssertTrue(remove.exists && chip.exists)
        let ready = try await observed(original)
        XCTAssertEqual(ready.filter { $0.name == "turn/start" }, before.filter { $0.name == "turn/start" })

        let submit = button("chat-composer-send", app)
        try requireSetup(submit.isEnabled && submit.isHittable && ownsForeground(app), "Cannot submit reference")
        submit.click()
        try await waitForEvent("terminal", count: 4)
        let sent = try await peer().filter { $0.name == "input" }
        XCTAssertEqual(sent.count, original.count + 1)
        XCTAssertEqual(sent.dropLast().compactMap(\.text), original)
        let tagged = try XCTUnwrap(sent.last)
        let destination = try XCTUnwrap(before.first { $0.name == "input" && $0.text == original[1] })
        XCTAssertEqual(tagged.session, destination.session)
        let prompt = try XCTUnwrap(tagged.text)
        XCTAssertTrue(prompt.hasPrefix("Compare") && prompt.contains("User-shared live chats"))
        // The earlier conversation's sender is the Orchestrator.
        // Referencing the current worker would grant access to a different chat.
        XCTAssertTrue(prompt.contains("read_chat_reference"))
        XCTAssertNotNil(prompt.range(of: #""agent"\s*:\s*"Orchestrator""#, options: .regularExpression))
        XCTAssertNil(prompt.range(of: #""agent"\s*:\s*"Writer review""#, options: .regularExpression))
        XCTAssertFalse(prompt.contains("Received: " + opening) || prompt.contains("private note") || prompt.contains("@Writer"))
        try requireSetup(remove.waitForNonExistence(timeout: 5), "Submission retained a draft reference")
        XCTAssertTrue(chip.existsOrWait(timeout: 5), "Missing submitted chat reference")
        XCTAssertEqual(editor.value as? String, "")
    }

    @MainActor @objc
    func testEverythingOpensAnEarlierWorkerReplyWithoutSendingOrMovingDrafts() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("private note", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received("private note", in: app)
        send("Next paragraph", in: app, worker: true)
        try received("Next paragraph", in: app)
        draft("Writer draft", in: app, worker: true)
        closeSheet(app)
        draft("Original main draft", in: app)
        let inputs = [assignment("private note", name: "Writer"), "private note", "Next paragraph"]
        let before = try await observed(inputs)

        let window = app.windows["Multplx"]
        let editor = window.textViews["chat-composer"]
        clickToolbarButton(window.buttons["workspace-new-session"])
        button("workspace-session-create", app).click()
        try requireSetup(window.sheets.firstMatch.waitForNonExistence(timeout: 10), "Missing fresh session")
        expect(editor, NSPredicate(format: "value == %@", ""))
        draft("New main draft", in: app)

        // Include the controlled reply's prefix so the request and later reply cannot satisfy the match.
        let reply = "Received: private note"
        find(app, name: reply)
        XCTAssertTrue(button("orbit-search-agents", app).isSelected)
        XCTAssertTrue(app.staticTexts["No matching agents"].existsOrWait(timeout: 5))
        let everything = button("orbit-search-everything", app)
        everything.click()
        XCTAssertTrue(everything.isSelected)
        let search = app.textFields["orbit-agent-search"]
        XCTAssertEqual(search.value as? String, reply)
        let hit = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "orbit-search-hit-", reply)).element
        try requireSetup(hit.existsOrWait(timeout: 10) && hit.isHittable, "Missing earlier reply")
        XCTAssertTrue((hit.value as? String)?.contains("Writer") == true)
        reviewWindow(app, named: "Everything finds a reply from another session")
        hit.click()
        try requireSetup(search.waitForNonExistence(timeout: 10), "Search did not open the result")
        transcript(app, recipient: "Writer")
        XCTAssertTrue(message(reply, in: app).wait(for: \.isHittable, toEqual: true, timeout: 8))
        expect(element("worker-composer", app), NSPredicate(format: "value == %@", "Writer draft"))
        closeSheet(app)
        expect(editor, NSPredicate(format: "value == %@", "Original main draft"))

        clickToolbarButton(window.buttons["workspace-history"])
        let original = button("history-row-main", app)
        XCTAssertTrue(original.isSelected)
        let newer = window.sheets.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier != %@", "history-row-", original.identifier)).element
        newer.click()
        try requireSetup(original.waitForNonExistence(timeout: 10), "New session did not reopen")
        expect(editor, NSPredicate(format: "value == %@", "New main draft"))
        let after = try await observed(inputs)
        let operations = ["thread/start", "thread/resume", "turn/start", "turn/interrupt"]
        XCTAssertEqual(after.filter { operations.contains($0.name) }, before.filter { operations.contains($0.name) })
    }

    @MainActor @objc
    func testHandoffCancelsThenReplacesOnlyTheWorkingChildAndInformsMain() async throws {
        let app = try await launch(connectedChat: true, profile: "preferences")
        primary(app)
        let handoff = app.buttons["agent-handoff"]
        XCTAssertFalse(handoff.exists)
        closeSheet(app)
        try createTask("wait", name: "Writer", in: app)
        try await waitForEvent("input", count: 2)
        let inputs = [assignment("wait", name: "Writer"), "wait"]
        let before = try await observed(inputs)
        let main = try XCTUnwrap(before.first { $0.name == "input" })
        let worker = try XCTUnwrap(before.last { $0.name == "input" })
        XCTAssertNotEqual(main.session, worker.session)
        draft("Keep main draft", in: app)
        let node = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@", "orbit-node-", "Writer,")).element
        expect(node, NSPredicate(format: "label CONTAINS %@", "Working"))
        reviewWindow(app, named: "Working child in the graph")
        node.hover()
        node.click()
        transcript(app, recipient: "Writer")
        let close = button("Close conversation", app)
        try requireSetup(handoff.existsOrWait(timeout: 8) && handoff.isHittable, "Missing Handoff")
        XCTAssertLessThanOrEqual(handoff.frame.maxX, close.frame.minX)
        XCTAssertEqual(handoff.frame.midY, close.frame.midY, accuracy: 2)
        handoff.click()
        let confirm = button("handoff-confirm", app)
        XCTAssertFalse(confirm.isEnabled)
        XCTAssertFalse(app.buttons["models-choice-codex-fixture"].exists)
        button("models-choice-codex-compact", app).click()
        button("handoff-cancel", app).click()
        try requireSetup(confirm.waitForNonExistence(timeout: 5), "Handoff remained open after Cancel")
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        let model = button("worker-composer-model", app)
        XCTAssertEqual(model.value as? String, "fixture")
        let cancelled = try await observed(inputs)
        XCTAssertFalse(cancelled.contains {
            $0.name == "turn/interrupt" || ($0.name == "terminal" && $0.turn == worker.turn)
        })

        handoff.click()
        button("models-choice-codex-compact", app).click()
        button("models-effort", app).click()
        button("models-effort-low", app).click()
        let direction = "Review the invoice first."
        let note = element("handoff-note", app)
        try requireSetup(note.wait(for: \.isHittable, toEqual: true, timeout: 5) && ownsForeground(app), "Missing note")
        note.click()
        try requireSetup(ownsForeground(app), "Lost foreground before entering the note")
        note.typeText(direction)
        expect(note, NSPredicate(format: "value == %@", direction))
        try requireSetup(confirm.isHittable && confirm.isEnabled && ownsForeground(app), "Cannot confirm Handoff")
        reviewWindow(app, named: "Handoff with a model, effort and direction")
        confirm.click()
        try requireSetup(confirm.waitForNonExistence(timeout: 12), "Handoff did not finish")
        expect(model, NSPredicate(format: "value == %@", "compact"))
        expect(button("worker-composer-effort", app), NSPredicate(format: "value == %@", "Low"))
        closeSheet(app)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Keep main draft"))

        // Two original turns, then one continuation and one notification, in either delivery order.
        try await waitForEvent("terminal", count: 4)
        let events = try await peer()
        XCTAssertFalse(events.contains { $0.name == "turn/steer" })
        XCTAssertEqual(events.filter { $0.name == "turn/interrupt" }.map(\.turn), [worker.turn])
        let stopped = try XCTUnwrap(events.firstIndex { $0.name == "terminal" && $0.turn == worker.turn })
        XCTAssertEqual(events[stopped].text, "interrupted")
        let next = events.filter { $0.name == "input" }.dropFirst(2)
        XCTAssertEqual(next.count, 2)
        let report = try XCTUnwrap(next.first { $0.session == main.session })
        XCTAssertTrue(report.text?.contains("compact") == true)
        let continuation = try XCTUnwrap(next.first { $0.session != main.session })
        XCTAssertNotEqual(continuation.session, worker.session)
        XCTAssertTrue(continuation.text?.contains(direction) == true)
        let start = try XCTUnwrap(events.firstIndex { $0.name == "thread/start" && $0.session == continuation.session })
        XCTAssertGreaterThan(start, stopped)
        let log = try await fixtureRequest("events")
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: log) as? [[String: Any]])
        let choices = records.filter {
            $0["event"] as? String == "selection" && $0["session"] as? String == continuation.session
        }
        XCTAssertEqual(choices.count, 1)
        let selection = try XCTUnwrap(choices.first?["data"] as? [Any])
        XCTAssertEqual(selection.prefix(2).compactMap { $0 as? String }, ["compact", "low"])
    }

    @MainActor @objc
    func testLegacyShortcutDefaultsCannotRestoreRemovedWorkspaceTools() async throws {
        let app = try await launch(extraArguments: ["-showTerminalShortcut", "YES", "-showBrowserShortcut", "YES"])
        assertWorkspaceActions(in: app)
        try checkNavigationMenu(in: app)
        draft("Keep the workspace draft", in: app)
        clickToolbarButton(app.windows["Multplx"].buttons["workspace-setup"])
        checkSettingsWindow(app)
        selectSettings("settings-chat", in: app)
        noAgentTerminal(app)
        XCTAssertFalse(settingsWindow(app).staticTexts["Workspace shortcuts"].exists)
        closeSheet(app, "Done")
        assertWorkspaceActions(in: app)
        reviewWindow(app, named: "P31 Workspace actions after shortcut removal")
        app.terminate()
        app.launch()
        let composer = element("chat-composer", app)
        expect(composer, NSPredicate(format: "value == %@", "Keep the workspace draft"))
        assertWorkspaceActions(in: app)
        try checkNavigationMenu(in: app)
        XCTAssertEqual(composer.value as? String, "Keep the workspace draft")
        try await observed([])
    }

    @MainActor @objc
    func testNarrowTitleBarButtonsRemainClickableAfterClosingSheets() async throws {
        let app = try await launch(demo: false, connectedChat: true)
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        try received("Previous request", in: app, timeout: 20)
        resizeWorkspace(window: window, toWidth: 850)
        assertCenteredNavigation(in: app)
        assertWorkspaceActions(in: app)
        let sheet = window.sheets.firstMatch
        for (id, dismiss) in [("workspace-setup", "Done"), ("orbit-inbox-button", "orbit-inbox-close"),
                              ("workspace-setup", "Done")] {
            clickToolbarButton(window.buttons[id])
            if id == "workspace-setup" { checkSettingsWindow(app) }
            else {
                try requireSetup(sheet.existsOrWait(timeout: 5), "Missing workspace dialog")
                checkSheet(app)
            }
            closeSheet(app, dismiss)
        }
        clickToolbarButton(window.buttons["workspace-history"])
        try requireSetup(element("workspace-session-history", app).existsOrWait(timeout: 5), "Missing history")
        XCTAssertTrue(sheet.buttons["history-row-main"].exists)
        XCTAssertFalse(element("history-browse", app).exists)
        closeSheet(app, "workspace-session-close")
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
        let projects = element("task-project-picker", app)
        let search = sheet.textFields["task-search"]
        XCTAssertFalse(sheet.buttons["task-sidebar-toggle"].exists)
        for control in [projects, search] {
            XCTAssertEqual(close.frame.midY, control.frame.midY, accuracy: 2)
            XCTAssertLessThan(control.frame.maxX, close.frame.minX)
            XCTAssertTrue(control.isHittable)
        }
        XCTAssertFalse(projects.frame.intersects(search.frame))
        XCTAssertTrue(close.isHittable)
        capture(window.screenshot(), named: "Tasks · narrow board controls")
        closeSheet(app, "Close tasks")

        // The minimum window has room for the thread list. Tasks and Git
        // open on demand without obscuring the composer after dismissal.
        primary(app)
        try checkChatColumns(app)
        let openRail = button("agent-rail-open", app)
        openRail.click()
        let rail = element("agent-thread-rail", app)
        try requireSetup(rail.existsOrWait(timeout: 5), "Missing compact Tasks and Git")
        // Check the accessibility hit, then click the center of the control
        // well inside the drawer and away from the backdrop.
        let dismiss = rail.buttons["agent-rail-close"]
        try requireSetup(dismiss.existsOrWait(timeout: 5) && dismiss.isEnabled, "Missing enabled drawer dismissal")
        try requireSetup(dismiss.wait(for: \.isHittable, toEqual: true, timeout: 5),
                         "Cannot reach Close in the compact panel")
        let target = dismiss.frame
        try requireSetup(!target.isEmpty && rail.frame.insetBy(dx: 2, dy: 2).contains(target)
                         && window.frame.contains(target) && ownsForeground(app),
                         "Drawer dismissal is clipped or outside the test window")
        clickWorkerControl(dismiss, in: app)
        try requireSetup(rail.waitForNonExistence(timeout: 5), "Clicking Close left the compact panel open")
        try requireSetup(openRail.wait(for: \.isHittable, toEqual: true, timeout: 5), "Chat was not restored")
        openRail.click()
        try requireSetup(rail.existsOrWait(timeout: 5) && dismiss.exists, "Compact panel did not reopen")
        try requireSetup(ownsForeground(app), "Lost focus before closing the compact panel")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(rail.waitForNonExistence(timeout: 5), "Escape left the compact panel open")
        transcript(app, recipient: "Orchestrator")
        checkSheet(app)
        try await observed(["Previous request"])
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
        primary(app)
        try checkChatColumns(app, scale: 1.2)
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        closeSheet(app)
        clickToolbarButton(window.buttons["workspace-setup"])
        checkSettingsWindow(app)
        closeSheet(app, "Done")
        tab.click()
        XCTAssertTrue(element("orbit-inbox", app).existsOrWait(timeout: 5))
        closeSheet(app, "orbit-inbox-close")
        app.typeKey("-", modifierFlags: .command)
        XCTAssertEqual(tab.frame.width, originalTabWidth * 1.1, accuracy: 2)
        tasks(app)
        closeSheet(app, "Close tasks")
        app.typeKey("0", modifierFlags: .command)
        XCTAssertEqual(tab.frame.width, originalTabWidth, accuracy: 2)
        XCTAssertTrue(response.existsOrWait(timeout: 5))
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
        try requireMissingCLI("Codex", in: window)
        let check = window.buttons["provider-check-again"]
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
        XCTAssertFalse(button("workspace-recenter", app).isEnabled)
        XCTAssertFalse(button("workspace-new-thread", app).isEnabled)
        let initial = try await peer()
        XCTAssertTrue(initial.isEmpty, "Detection must not start the provider")
        try requireForeground()
        capture(window.screenshot(), named: "First launch · no installation detected")
        try requireForeground()
        try setUpLater(app)
        let connect = try homeProviderAction(app)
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
        XCTAssertTrue(editor.existsOrWait(timeout: 5))
        try requireForeground()
        capture(window.screenshot(), named: "Chat · first launch in an isolated workspace")
        // Set up later gives the empty editor keyboard focus. Typing
        // directly verifies that behavior without scrolling a clipped view.
        try requireForeground()
        editor.typeText("Keep this as a draft")
        XCTAssertEqual(editor.value as? String, "Keep this as a draft")
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        try openHomeProviderReview(app)
        let review = element("home-provider-review", app)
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
        try requireSetup(review.existsOrWait(timeout: 5), "Cancelling CLI selection dismissed provider review")
        XCTAssertTrue(try codexOptions(app).isEnabled)
        XCTAssertFalse(window.buttons["provider-open-login"].exists)
        try setUpLater(app)
        XCTAssertTrue(connect.existsOrWait(timeout: 5))
        XCTAssertFalse(welcome.exists)
        XCTAssertFalse(window.buttons["provider-open-login"].exists)
        XCTAssertEqual(editor.value as? String, "Keep this as a draft")
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        let settings = button("workspace-setup", app)
        try requireForeground()
        settings.click()
        try requireForeground()
        checkSettingsWindow(app)
        selectSettings("settings-rotate-cw", in: app)
        XCTAssertTrue(app.staticTexts["Workspace connected · foreground"].existsOrWait(timeout: 5))
        XCTAssertFalse(app.buttons["Copy launcher path"].exists)
        XCTAssertFalse(app.buttons["Install Multplx"].exists)
        try requireForeground()
        selectSettings("settings-user-preferences", in: app)
        XCTAssertTrue(app.staticTexts["Keep active work running after Quit"].existsOrWait(timeout: 5))
        XCTAssertFalse(app.buttons["Copy launcher path"].exists)
        XCTAssertFalse(app.buttons["Install Multplx"].exists)
        try requireForeground()
        closeSheet(app, "Done")
        try requireForeground()
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["No active tasks"].existsOrWait(timeout: 5))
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
        let sheet = settingsWindow(app)
        selectSettings("settings-rotate-cw", in: app)
        try requireSetup(sheet.staticTexts["Workspace offline"].existsOrWait(timeout: 8), "Missing offline status")
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        XCTAssertFalse(app.buttons["provider-open-login"].exists)
        selectSettings("settings-models", in: app)
        let check = sheet.buttons["provider-check-again"]
        try requireSetup(check.existsOrWait(timeout: 8), "Missing provider recovery action")
        XCTAssertEqual(check.label.isEmpty ? check.title : check.label, "Check again")
        XCTAssertFalse(app.buttons["provider-open-login"].exists)
        XCTAssertFalse(element("provider-choose-cli", app).exists)
        XCTAssertFalse(app.buttons["models-provider-codex"].exists && app.buttons["models-provider-codex"].isEnabled)
        closeSheet(app, "Done")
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
        XCTAssertTrue(item.existsOrWait(timeout: 5))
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

    @MainActor
    private func openTaskActions(in app: XCUIApplication) {
        selectAgentSection("tasks", in: app)
        let disclosure = button("Task actions", app)
        if disclosure.value as? String != "Expanded" { disclosure.click() }
        expect(disclosure, NSPredicate(format: "value == %@", "Expanded"))
        XCTAssertTrue(button("agent-check-delivery", app).exists)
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
        openTaskActions(in: app)
        noAgentTerminal(app)
        button("agent-action-stop", app).click()
        let confirm = button("agent-confirm-action", app)
        XCTAssertTrue(confirm.isEnabled)
        try await peer("finish-wait")
        try await waitForEvent("terminal", count: 2)
        try await waitForEvent("input", count: 3)
        expect(confirm, NSPredicate(format: "enabled == false"))
        button("Go back", app).click()
        button("agent-check-delivery", app).click()
        let events = try await observed([assignment("wait", name: "Writer"), "wait", "ignore-stop"])
        let starts = events.filter { $0.name == "input" }.dropFirst()
        XCTAssertEqual(starts.first?.session, starts.last?.session)
        XCTAssertNotEqual(starts.first?.turn, starts.last?.turn)
        XCTAssertFalse(events.contains { $0.name == "turn/interrupt" })
    }

    @MainActor
    private func verifyInboxExpansion(from height: CGFloat, showing control: XCUIElement, in app: XCUIApplication) throws {
        let window = app.windows["Multplx"]
        let sheet = window.sheets.firstMatch
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard sheet.exists, control.exists else { return false }
            let bounds = sheet.frame
            return bounds.height > height + 1 && bounds.height <= window.frame.height * 0.92 + 3
                && bounds.contains(control.frame) && control.isHittable
        }, object: nil)
        try requireSetup(XCTWaiter.wait(for: [resized], timeout: 5) == .completed,
                         "The native Inbox did not grow to reveal the expanded row")
        checkSheet(app)
    }

    @MainActor @objc
    func testQuestionSurvivesRelaunchAndAnswerTargetsOnlyOriginalConversation() async throws {
        let app = try await launch(connectedChat: true)
        let started = Date()
        try createTask("progress-then-question", name: "Researcher", in: app)
        selectWorker("Researcher", in: app)
        XCTAssertTrue(element("chat-prompt", app).existsOrWait(timeout: 10))
        XCTAssertTrue(app.staticTexts["Choose the release date"].exists)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        selectAgentSection("tasks", in: app)
        XCTAssertTrue(app.staticTexts["Your answer is needed"].existsOrWait(timeout: 5))
        XCTAssertTrue(button("chat-choice-1", app).isEnabled)
        try await waitForEvent("terminal", count: 2)
        app.terminate()
        app.launch()
        for (shortcut, filter) in [("orbit-inbox-approvals", "Approvals"), ("orbit-inbox-questions", "Questions")] {
            let control = button(shortcut, app)
            expect(control, NSPredicate(format: "value CONTAINS %@", "1 open question"), timeout: 12)
            control.click()
            returnedToInbox(app, category: filter)
            if filter == "Questions" {
                XCTAssertTrue(inboxRow("question", from: "Researcher", in: app).label.contains("Choose the release date"))
            }
            closeSheet(app, "orbit-inbox-close")
        }
        openInbox(app, summary: "1 open question, 0 approvals")
        let row = inboxRow("question", from: "Researcher", in: app)
        XCTAssertTrue(row.label.contains("Choose the release date"))
        reviewWindow(app, named: "P32 All Inbox events")
        let category = element("orbit-inbox-category", app)
        let search = element("orbit-inbox-search", app)
        try requireSetup(search.isHittable && ownsForeground(app), "Inbox search unavailable")
        search.click()
        app.typeText("unmatched-inbox-filter")
        let empty = element("orbit-inbox-empty", app)
        try requireSetup(empty.existsOrWait(timeout: 5), "Missing filtered empty state")
        category.click()
        let updates = app.buttons["inbox-filter-update"]
        try requireSetup(updates.existsOrWait(timeout: 5), "Missing Inbox update filter")
        reviewWindow(app, named: "P26 Inbox filters")
        updates.click()
        expect(category, NSPredicate(format: "value == %@", "Updates"))
        expect(search, NSPredicate(format: "value == %@", "unmatched-inbox-filter"))
        XCTAssertTrue(empty.existsOrWait(timeout: 5))
        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        expect(search, NSPredicate(format: "value == %@", ""))
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        func update(_ text: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@ AND label CONTAINS %@",
                "orbit-inbox-row-update-", "Researcher,", text)).element
        }
        let newer = update("Checked release calendar")
        let older = update("Checked dependencies")
        try requireSetup(newer.existsOrWait(timeout: 5), "Missing latest Researcher update")
        try requireSetup(older.existsOrWait(timeout: 5), "Earlier update missing from the chronological list")
        XCTAssertLessThan(newer.frame.midY, older.frame.midY)
        newer.click()
        inboxDetail(app)
        older.click()
        inboxDetail(app)
        XCTAssertFalse(element("chat-answer-field", app).exists)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        let acknowledge = element("orbit-inbox-acknowledge", app)
        expect(acknowledge, NSPredicate(format: "enabled == true"))
        XCTAssertEqual(acknowledge.label, "Acknowledge update")
        acknowledge.click()
        expect(older, NSPredicate(format: "label CONTAINS %@", "Acknowledged"))
        expect(acknowledge, NSPredicate(format: "enabled == false"))
        XCTAssertTrue(try XCTUnwrap(acknowledge.value as? NSNumber).boolValue)
        try await observed([assignment("progress-then-question", name: "Researcher"), "progress-then-question"])
        older.click()
        XCTAssertTrue(acknowledge.waitForNonExistence(timeout: 5))
        returnedToInbox(app, category: "Updates")
        expect(older, NSPredicate(format: "label CONTAINS %@", "Acknowledged"))
        XCTAssertFalse(newer.label.contains("Acknowledged"))
        category.click()
        let questions = app.buttons["inbox-filter-question"]
        try requireSetup(questions.existsOrWait(timeout: 5), "Missing Inbox question filter")
        // From Updates, skip Approvals to choose Questions using the keyboard.
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        XCTAssertTrue(questions.waitForNonExistence(timeout: 5))
        expect(category, NSPredicate(format: "value == %@", "Questions"))
        try requireSetup(row.existsOrWait(timeout: 5), "Question disappeared after acknowledging progress")
        XCTAssertTrue(row.label.contains("Choose the release date"))
        let questionHeight = app.windows["Multplx"].sheets.firstMatch.frame.height
        row.click()
        inboxDetail(app)
        XCTAssertTrue(element("orbit-inbox-answer", app).existsOrWait(timeout: 8))
        XCTAssertFalse(element("orbit-inbox-permission", app).exists)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        XCTAssertFalse(app.buttons["chat-decline"].exists)
        XCTAssertFalse(button("chat-answer", app).isEnabled)
        let reply = element("chat-answer-field", app)
        let option = button("chat-choice-1", app)
        try verifyInboxExpansion(from: questionHeight, showing: option, in: app)
        expect(option, NSPredicate(format: "enabled == true"))

        // Search writes its value back when focus moves to the reply. Send
        // keystrokes through the app so XCTest cannot refocus a replaced field.
        let questionID = row.identifier
        try requireSetup(search.isHittable && ownsForeground(app), "Inbox search unavailable")
        search.click()
        try requireSetup(ownsForeground(app), "Lost foreground before searching Inbox")
        app.typeText("release")
        expect(search, NSPredicate(format: "value == %@", "release"))
        try requireSetup(row.exists && row.identifier == questionID && row.value as? String == "Expanded",
                         "A matching search collapsed the Researcher question")
        try requireSetup(reply.isHittable && ownsForeground(app), "Inbox reply unavailable after searching")
        reply.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        try requireSetup(reply.exists && row.exists && row.value as? String == "Expanded" && ownsForeground(app),
                         "Moving focus out of Search dismissed the reply")
        app.typeText("Check calendar")
        expect(reply, NSPredicate(format: "value == %@", "Check calendar"))
        for dismissWithEscape in [true, false] {
            category.click()
            try requireSetup(updates.existsOrWait(timeout: 5), "Missing filters over a pending reply")
            app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
            if dismissWithEscape {
                app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            } else {
                // A click outside the list must not activate the covered close button.
                app.buttons["orbit-inbox-close"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            }
            XCTAssertTrue(updates.waitForNonExistence(timeout: 5))
            expect(category, NSPredicate(format: "value == %@", "Questions"))
            expect(reply, NSPredicate(format: "value == %@", "Check calendar"))
            XCTAssertEqual(search.value as? String, "release")
        }
        XCTAssertEqual(search.value as? String, "release")
        XCTAssertEqual(row.identifier, questionID)
        XCTAssertEqual(row.value as? String, "Expanded")
        XCTAssertTrue(row.label.contains("Choose the release date"))
        inboxDetail(app)
        expect(button("chat-answer", app), NSPredicate(format: "enabled == true"))
        try await observed([assignment("progress-then-question", name: "Researcher"), "progress-then-question"])
        option.click()
        expect(reply, NSPredicate(format: "value == %@", "Tuesday"))
        reviewWindow(app, named: "P35 Reply to an Inbox question")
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
        try await observed([assignment("progress-then-question", name: "Researcher"), "progress-then-question"])
        let answer = button("chat-answer", app)
        expect(answer, NSPredicate(format: "enabled == true"))
        try requireSetup(answer.isHittable, "Researcher answer is unavailable")
        // Preserve the exact prompt and localized event time. Ignore the
        // composer, including its Monday choice and its unsent draft.
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        func questionText(_ detail: XCUIElement) throws -> [(id: String, text: String)] {
            func collect(_ node: any XCUIElementSnapshot) -> [(id: String, text: String)] {
                guard node.identifier != "orbit-inbox-answer", node.elementType != .button else { return [] }
                if node.elementType != .staticText { return node.children.flatMap(collect) }
                let text = node.value as? String ?? node.label
                return [(node.identifier, normalized(text))]
            }
            return collect(try detail.snapshot())
        }
        let prompt = try questionText(inboxDetail(app)).map(\.text).joined(separator: " ")
        let question = "Choose the release date"
        try requireSetup(prompt == question || prompt.hasPrefix(question + " "), "Missing Researcher prompt")
        answer.click()
        try await waitForEvent("terminal", count: 3)
        returnedToInbox(app, category: "All events")
        XCTAssertTrue(reply.waitForNonExistence(timeout: 8))
        expect(row, NSPredicate(format: "identifier == %@ AND value == %@ AND label BEGINSWITH %@",
                                questionID, "Expanded", "Researcher, " + question + ", Question · Answer acknowledged"))
        let history = try questionText(inboxDetail(app))
        let spoken = history.map(\.text).joined(separator: " ")
        let response = " Monday Answer acknowledged"
        var expected = prompt + response
        // The question keeps its original time. At midnight InboxTime can
        // add the date. Accept only the same minute in both renderings.
        let midnight = Calendar.current.startOfDay(for: Date())
        if spoken != expected, started < midnight {
            let first = floor(started.timeIntervalSince1970 / 60) * 60
            for second in stride(from: first, to: midnight.timeIntervalSince1970, by: 60) {
                let date = Date(timeIntervalSince1970: second)
                let time = normalized(date.formatted(date: .omitted, time: .shortened))
                if prompt == question + " " + time {
                    let full = normalized(date.formatted(date: .abbreviated, time: .shortened))
                    expected = question + " " + full + response
                    break
                }
            }
        }
        XCTAssertEqual(spoken, expected)
        // AppKit may coalesce consecutive static text into a single node,
        // dropping the answer ID. Only accept the complete joined response.
        let replies = history.filter { $0.id == "orbit-inbox-reply-history" }
        if replies.isEmpty {
            XCTAssertTrue(history.count == 1 && history.first?.text == expected, "Missing grouped answer")
        } else {
            XCTAssertEqual(replies.count, 1)
            XCTAssertTrue(["Monday", "Monday Answer acknowledged", expected].contains(replies[0].text))
        }
        XCTAssertFalse(answer.exists)
        closeSheet(app, "orbit-inbox-close")
        selectWorker("Researcher", in: app)
        XCTAssertFalse(reply.exists)
        let events = try await peer()
        XCTAssertFalse(events.contains { $0.name == "permission" || $0.name == "turn/steer" })
        let allInputs = events.filter { $0.name == "input" }
        XCTAssertEqual(allInputs.first?.text, assignment("progress-then-question", name: "Researcher"))
        let inputs = allInputs.dropFirst()
        XCTAssertEqual(inputs.count, 2)
        XCTAssertNotEqual(allInputs.first?.session, inputs.first?.session)
        XCTAssertEqual(inputs.first?.text, "progress-then-question")
        XCTAssertTrue(inputs.last?.text?.hasSuffix("Monday") == true)
        XCTAssertEqual(inputs.first?.session, inputs.last?.session)
        XCTAssertNotEqual(inputs.first?.turn, inputs.last?.turn)
    }

    @MainActor @objc
    func testDisconnectedGitHubKeepsTheMainDraftPrivate() async throws {
        let app = try await launch()
        draft("Review locally", in: app)
        noAgentTerminal(app)
        button("workspace-setup", app).click()
        selectSettings("settings-github", in: app)
        let installer = element("github-install-cli", app)
        XCTAssertTrue(installer.existsOrWait(timeout: 5) && installer.isEnabled)
        XCTAssertFalse(element("github-sign-in", app).exists)
        let registration = element("github-client-id", app)
        XCTAssertFalse(registration.exists)
        button("github-advanced", app).click()
        XCTAssertTrue(registration.existsOrWait(timeout: 5))
        registration.click()
        registration.typeText("Iv1.fixture")
        XCTAssertTrue(button("github-sign-in", app).isEnabled)
        button("github-advanced", app).click()
        XCTAssertTrue(registration.waitForNonExistence(timeout: 5))
        XCTAssertFalse(element("github-sign-in", app).exists)
        XCTAssertFalse(app.buttons["Merge"].exists)
        closeSheet(app, "Done")
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Review locally"))
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        noAgentTerminal(app)
        try await observed([])
    }

    @MainActor @objc
    func testActiveChatKeepsDraftWhenSwitchingBetweenTimelineAndHistory() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        draft("keep agent draft", in: app)
        button("agent-tab-timeline", app).click()
        XCTAssertTrue(button("agent-tab-timeline", app).isSelected)
        checkSheet(app)
        XCTAssertFalse(element("chat-composer", app).exists)
        noAgentTerminal(app)
        button("agent-tab-chat", app).click()
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "keep agent draft"))
        closeSheet(app)
        let window = app.windows["Multplx"]
        let initialWidth = window.frame.width
        app.typeKey("h", modifierFlags: [.command, .shift])
        let current = window.sheets.buttons["history-row-main"]
        try requireSetup(current.existsOrWait(timeout: 5) && current.isSelected, "Missing active session")
        XCTAssertEqual(window.sheets.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history-row-")).count, 1)
        XCTAssertEqual(window.frame.width, initialWidth, accuracy: 1)
        XCTAssertFalse(window.sheets.textFields["Search conversations"].exists)
        XCTAssertFalse(window.sheets.buttons["Open conversation"].exists)
        noAgentTerminal(app)
        closeSheet(app, "workspace-session-close")
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "keep agent draft"))
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        try await observed(["wait"])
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

    @MainActor
    private func verifyResult(in detail: XCUIElement, acknowledged: Bool) throws {
        // Timeline and Task own verification and acceptance. The Inbox
        // checkbox only tracks a personal acknowledgement of this result.
        let controls = detail.descendants(matching: .any)
        let receipt = controls["orbit-inbox-acknowledge"]
        XCTAssertTrue(receipt.existsOrWait(timeout: 5))
        XCTAssertEqual(receipt.label, "Acknowledge result")
        expect(receipt, NSPredicate(format: "enabled == %@", NSNumber(value: !acknowledged)))
        XCTAssertEqual(try XCTUnwrap(receipt.value as? NSNumber).boolValue, acknowledged)
        XCTAssertTrue(controls["orbit-inbox-open-agent"].existsOrWait(timeout: 5))
        XCTAssertFalse(controls["orbit-inbox-verification"].exists)
        XCTAssertFalse(controls["orbit-inbox-acceptance"].exists)
        for text in ["Verified", "Unverified", "No acceptance recorded", "Accepted by parent", "Accepted by you"] {
            XCTAssertFalse(detail.staticTexts[text].exists)
        }
    }

    @MainActor @objc
    func testNestedEvidenceStaysWithTheReportingWorker() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        selectWorker("leaf", in: app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        button("agent-threads-status", app).click()
        let leaf = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "agent-thread-", "leaf")).element
        XCTAssertTrue(leaf.isSelected)
        XCTAssertTrue(button("agent-threads-group-working", app).exists)
        XCTAssertFalse(app.buttons["agent-threads-group-done"].exists)
        try await peer("finish-leaf")
        try received("investigate", in: app)
        let done = button("agent-threads-group-done", app)
        expect(done, NSPredicate(format: "value == %@", "1, Expanded"))
        XCTAssertTrue(leaf.isSelected)
        XCTAssertGreaterThan(leaf.frame.midY, done.frame.maxY)
        button("agent-threads-tree", app).click()
        let timeline = button("agent-tab-timeline", app)
        timeline.click()
        XCTAssertTrue(timeline.isSelected)
        let events = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "agent-timeline-row-"))
        XCTAssertTrue(events.firstMatch.existsOrWait(timeout: 8))
        XCTAssertFalse(element("worker-composer", app).exists)
        reviewWindow(app, named: "P42 Reporting worker timeline")
        let verified = events.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "Result verified", "Result verified"))
        try requireSetup(verified.firstMatch.existsOrWait(timeout: 8), "Verified result missing from Timeline")
        XCTAssertFalse(app.buttons["agent-tab-files"].exists)
        selectAgentSection("files", in: app)
        XCTAssertTrue(app.staticTexts["Files and evidence"].existsOrWait(timeout: 5))
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To leaf"))
        XCTAssertFalse(element("worker-composer", app).exists)
        button("graph-message-recipient", app).click()
        noAgentTerminal(app)
        XCTAssertTrue(button("agent-tab-files", app).isSelected)
        XCTAssertTrue(button("agent-tab-tasks", app).isEnabled)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(app.popovers.firstMatch.waitForNonExistence(timeout: 5), "Agent menu remained open")
        inspectTask(app)
        let tasks = app.windows["Multplx"].sheets.firstMatch
        let rows = tasks.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "task-row-"))
        let open = tasks.buttons["task-view-agent"]
        try requireSetup(open.existsOrWait(timeout: 5), "Selected task did not expand")
        let selected = try XCTUnwrap(rows.allElementsBoundByIndex.first { $0.isSelected }, "No selected leaf task")
        let rowID = selected.identifier
        let key = rowID.dropFirst("task-row-".count)
        try requireSetup(selected.label == "leaf", "Selected task is not the reporting worker")
        try taskChatButton(for: selected, model: "Codex, fixture", in: app).click()
        try requireSetup(tasks.waitForNonExistence(timeout: 5), "Tasks remained open over the conversation")
        transcript(app, recipient: "leaf")
        selectAgentSection("files", in: app)
        let panel = agentWindow(app)
        // Bind the file to the exact task key, including the worker's home.
        let artifact = panel.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "agent-file-\(key)#"
        )).element
        try requireSetup(artifact.existsOrWait(timeout: 8), "Missing artifact for the selected leaf task")
        try requireSetup(artifact.isEnabled && artifact.label == "Research complete, Evidence",
                         "The selected worker's verified report is unavailable")
        try requireSetup(artifact.isHittable && panel.frame.contains(artifact.frame) && ownsForeground(app),
                         "Leaf report is outside the active files pane")
        artifact.click()
        let reader = try filePreview(in: app)
        try await requirePreviewText("Verified leaf report", in: reader)
        reader.buttons["file-preview-close"].click()
        try requireSetup(reader.waitForNonExistence(timeout: 5), "Leaf preview remained open")
        let report = NSPredicate(format: "value CONTAINS %@", "Verified leaf report")
        XCTAssertTrue(app.staticTexts.matching(report).firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(artifact.existsOrWait(timeout: 5))
        inspectTask(app)
        try requireSetup(open.existsOrWait(timeout: 5) && selected.isSelected && selected.identifier == rowID
                         && selected.label == "leaf", "The selected task is no longer the reporting worker")
        closeSheet(app, "Close tasks")
        openInbox(app, summary: "1 unread result")
        let resultRow = inboxRow("result", from: "leaf", in: app)
        let resultHeight = app.windows["Multplx"].sheets.firstMatch.frame.height
        resultRow.click()
        let result = inboxDetail(app)
        XCTAssertTrue(result.descendants(matching: .any)["orbit-inbox-result"].existsOrWait(timeout: 5))
        try verifyResult(in: result, acknowledged: false)
        XCTAssertFalse(result.buttons["orbit-inbox-artifact"].exists)
        let acknowledge = element("orbit-inbox-acknowledge", app)
        expect(acknowledge, NSPredicate(format: "enabled == true"))
        try verifyInboxExpansion(from: resultHeight, showing: acknowledge, in: app)
        XCTAssertEqual(acknowledge.label, "Acknowledge result")
        acknowledge.click()
        expect(resultRow, NSPredicate(format: "label CONTAINS %@", "Acknowledged"))
        resultRow.click()
        XCTAssertTrue(result.waitForNonExistence(timeout: 5))
        returnedToInbox(app, category: "All events")
        resultRow.click()
        inboxDetail(app)
        XCTAssertTrue(try XCTUnwrap(acknowledge.value as? NSNumber).boolValue)
        XCTAssertFalse(acknowledge.isEnabled)
        try verifyResult(in: result, acknowledged: true)
        reviewWindow(app, named: "P36 Acknowledged result")
        button("orbit-inbox-open-agent", app).click()
        transcript(app, recipient: "leaf")
        try received("investigate", in: app)
        selectAgentSection("files", in: app)
        XCTAssertTrue(button("Research complete, Evidence", app).isEnabled)
        closeSheet(app)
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
        )).element.existsOrWait(timeout: 5))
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
        let agent = agentWindow(app)
        let recipient = element("graph-message-recipient", app)
        expect(recipient, NSPredicate(format: "value == %@", "To leaf"))
        openTaskActions(in: app)
        try requireSetup(agent.staticTexts["Verified"].firstMatch.existsOrWait(timeout: 8),
                         "Expected the leaf's verified result awaiting acceptance")

        func review(_ action: String, goBack: Bool = false) throws {
            let control = agent.buttons["agent-action-" + action]
            try requireSetup(control.existsOrWait(timeout: 8) && control.wait(for: \.isEnabled, toEqual: true, timeout: 5),
                             "Missing available leaf action " + action)
            try requireSetup(recipient.value as? String == "To leaf" && ownsForeground(app),
                             "The selected worker changed before " + action)
            revealSettingsControl(control, in: agent, paneAnchor: "agent-check-delivery")
            control.click()
            let confirmation = app.windows["Multplx"].sheets.firstMatch
            let confirm = confirmation.buttons["agent-confirm-action"]
            try requireSetup(confirm.existsOrWait(timeout: 5) && confirm.isEnabled,
                             "Missing confirmation for " + action)
            if goBack { confirmation.buttons["Go back"].click() }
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
        XCTAssertTrue(agent.staticTexts["Delivered"].firstMatch.existsOrWait(timeout: 8))
        expect(recipient, NSPredicate(format: "value == %@", "To leaf"))
        closeSheet(app)
        button("orbit-inbox-button", app).click()
        inboxRow("result", from: "leaf", in: app).click()
        let result = inboxDetail(app)
        XCTAssertTrue(result.descendants(matching: .any)["orbit-inbox-result"].existsOrWait(timeout: 5))
        try verifyResult(in: result, acknowledged: false)
        closeSheet(app, "orbit-inbox-close")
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
        XCTAssertTrue(confirm.existsOrWait(timeout: 5))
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
        openTaskActions(in: app)
        let review = button("agent-review-team-stop", app)
        revealSettingsControl(review, in: agentWindow(app), paneAnchor: "agent-check-delivery")
        review.click()
        let confirm = button("agent-confirm-team-stop", app)
        let sheet = app.windows["Multplx"].sheets.containing(.button, identifier: "agent-confirm-team-stop").firstMatch
        XCTAssertTrue(confirm.isEnabled)
        for turn in turns.dropFirst() { XCTAssertTrue(sheet.staticTexts[turn].exists) }
        XCTAssertFalse(sheet.staticTexts[turns[0]].exists)
        // Clicking outside the nested confirmation must not dismiss the
        // underlying agent, or interrupt either reviewed turn.
        try clickOutside(sheet, over: CGRect(x: app.windows["Multplx"].frame.minX + 8,
                                           y: app.windows["Multplx"].frame.midY, width: 8, height: 8), in: app)
        try requireSetup(review.wait(for: \.isHittable, toEqual: true, timeout: 5), "Task actions did not return")
        XCTAssertTrue(agentWindow(app).exists)
        let dismissed = try await observed(["delegate", "coordinate", "investigate"])
        XCTAssertFalse(dismissed.contains { $0.name == "turn/interrupt" })
        review.click()
        try requireSetup(confirm.existsOrWait(timeout: 5), "Team stop review did not reopen")
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let cancelled = try await peer()
        XCTAssertFalse(cancelled.contains { $0.name == "turn/interrupt" })
        review.click()
        XCTAssertTrue(confirm.existsOrWait(timeout: 5))
        confirm.click()
        try await waitForEvent("terminal", count: 2)
        let events = try await observed(["delegate", "coordinate", "investigate"])
        let stops = events.filter { $0.name == "turn/interrupt" }
        XCTAssertEqual(stops.count, 2)
        XCTAssertEqual(Set(stops.map(\.turn)), Set(turns.dropFirst()))
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.text), ["interrupted", "interrupted"])
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
        closeSheet(app)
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
        try await waitForEvent("terminal", count: 2)
        try createTask("review the document", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received("review the document", in: app)
        draft("for the original attempt", in: app, worker: true)
        inspectTask(app)
        button("task-view-agent", app).click()

        func review() -> XCUIElement {
            openTaskActions(in: app)
            let transfer = app.buttons["agent-transfer"]
            XCTAssertTrue(transfer.existsOrWait(timeout: 5))
            revealSettingsControl(transfer, in: agentWindow(app), paneAnchor: "agent-check-delivery")
            transfer.click()
            let lead = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label BEGINSWITH %@",
                                                        "agent-transfer-to-", "Lead · ")).element
            XCTAssertTrue(lead.existsOrWait(timeout: 5))
            XCTAssertTrue(lead.isEnabled && lead.wait(for: \.isHittable, toEqual: true, timeout: 5))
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
        XCTAssertTrue(stale.existsOrWait(timeout: 8))
        button("graph-message-recipient", app).click()
        XCTAssertFalse(button("Center this agent", app).isEnabled)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 5))
        button("agent-tab-chat", app).click()
        XCTAssertFalse(writer.exists)
        XCTAssertTrue(stale.exists)
        XCTAssertFalse(element("chat-composer", app).exists)
        XCTAssertFalse(app.buttons["chat-resume"].exists)
        let beforeTransfer = [assignment("coordinate a review", name: "Lead"), "coordinate a review",
                              assignment("review the document", name: "Writer"), "review the document"]
        try await observed(beforeTransfer)
        closeSheet(app)
        selectWorker("Writer", in: app)
        try received("review the document", in: app)
        send("continue under Lead", in: app, worker: true)
        try received("continue under Lead", in: app)
        let events = try await observed(beforeTransfer + ["continue under Lead"])
        let sessions = events.filter { $0.name == "input" }.map(\.session)
        XCTAssertEqual(Set(sessions).count, 4)
        XCTAssertEqual(sessions.first, sessions.dropFirst(2).first)
    }

    @MainActor @objc
    func testEndSessionRequiresExplicitResumeBeforeAnotherWorkerMessage() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("original", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received("original", in: app)
        try await waitForEvent("thread/sample")
        inspectTask(app)
        button("task-view-agent", app).click()
        openTaskActions(in: app)
        button("agent-action-end_session", app).click()
        button("agent-confirm-action", app).click()
        let resume = button("agent-action-resume", app)
        XCTAssertTrue(resume.isEnabled)
        XCTAssertFalse(app.buttons["agent-action-end_session"].exists)
        try await observed([assignment("original", name: "Writer"), "original"])
        button("agent-tab-chat", app).click()
        draft("next instruction", in: app, worker: true)
        let send = button("worker-composer-send", app)
        XCTAssertFalse(send.isEnabled)
        button("chat-resume", app).click()
        expect(send, NSPredicate(format: "enabled == true"))
        try await observed([assignment("original", name: "Writer"), "original"])
        send.click()
        try received("next instruction", in: app)
        try await waitForEvent("thread/sample", count: 2)
        let events = try await observed([assignment("original", name: "Writer"), "original", "next instruction"])
        let starts = events.filter { $0.name == "input" }
        XCTAssertEqual(Set(starts.dropFirst().map(\.session)).count, 1)
        XCTAssertNotEqual(starts.first?.session, starts.last?.session)
        let sent = try XCTUnwrap(starts.last)
        let resumed = events.filter { $0.name == "thread/resume" && $0.turn == sent.turn }
        XCTAssertEqual(resumed.map(\.session), [sent.session])
        // One prediction per completed worker turn, separated by the explicit send.
        let index = try XCTUnwrap(events.firstIndex(of: sent))
        assertPredictionLoad(events[..<index].filter { $0.turn != sent.turn }, worker: sent.session)
        assertPredictionLoad(Array(events[index...]), worker: sent.session)
        XCTAssertEqual(events.filter { $0.name == "turn/start" }.count, starts.count)
        XCTAssertFalse(events.contains { $0.name == "turn/interrupt" })
    }
}
