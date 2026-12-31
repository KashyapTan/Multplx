import AppKit
import Foundation
import os
import XCTest

final class MultplxUITests: WorkspaceUITestCase {
    private let checkoutTitle = "Add invoice payment to checkout"
    private let checkoutQuestion = "Should customers need approval for invoices over $5,000, or should all invoice payments use the same approval policy?"

    @MainActor
    func testZoomAndOpenGraphBranchFromSearch() async throws {
        let app = try await launch(demo: true)
        let graph = element("orbit-graph", app)
        XCTAssertTrue(graph.existsOrWait(timeout: 10))
        let zoom = try XCTUnwrap(graph.value as? String)
        XCTAssertEqual(zoom, "100%")
        let root = graph.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        root.hover()
        root.click(forDuration: 0.15, thenDragTo: root.withOffset(CGVector(dx: 30, dy: 12)))
        XCTAssertFalse(app.sheets.firstMatch.exists)
        XCTAssertFalse(element("agent-window", app).exists)
        app.typeKey("=", modifierFlags: [])
        expect(graph, NSPredicate(format: "value != %@", zoom))
        let enlarged = try XCTUnwrap(graph.value as? String)
        XCTAssertEqual(enlarged, "117%")
        app.typeKey("-", modifierFlags: [])
        expect(graph, NSPredicate(format: "value == %@", zoom))
        app.typeKey("=", modifierFlags: [])
        expect(graph, NSPredicate(format: "value == %@", enlarged))
        // Drag left the graph as first responder. Select the root without
        // hovering a node and open the same conversation with the keyboard.
        let recenter = button("workspace-recenter", app)
        recenter.hover()
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: [])
        reviewWindow(app, named: "P26 Graph with keyboard focus on the orchestrator")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To Orchestrator"))
        closeSheet(app)
        recenter.click()
        expect(graph, NSPredicate(format: "value == %@", zoom))

        let checkout = checkoutNode(in: app)
        XCTAssertEqual(graph.label, "Agent hierarchy")
        XCTAssertTrue(graph.frame.contains(checkout.frame))
        reviewWindow(app, named: "P37 Task widget with sample tasks")
        let bodies = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "orbit-node-"))
        let count = bodies.count
        XCTAssertTrue(checkout.exists)
        let accessibleName = checkout.label
        XCTAssertTrue(accessibleName.hasPrefix(checkoutTitle))
        checkout.hover()
        XCTAssertEqual(checkout.label, accessibleName)
        recenter.hover()
        XCTAssertEqual(checkout.label, accessibleName)
        // Browse without a query so any global graph controls would be visible.
        find(app, name: "invoice payment")
        let panel = element("orbit-agent-finder", app)
        let result = app.buttons["orbit-open-/sample/Multplx#task:commerce"]
        XCTAssertTrue(result.waitForNonExistence(timeout: 5))
        button("Clear search", app).click()
        XCTAssertFalse(panel.buttons["Clear search"].exists)
        let row = button("orbit-open-/sample/Multplx#task:commerce", app)
        XCTAssertEqual(row.label, "Commerce rollout")
        XCTAssertFalse(panel.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ OR identifier BEGINSWITH %@", "agent-branch-", "orbit-scope-"
        )).firstMatch.exists)
        let graphActions = ["Show history on graph", "Expand all", "Collapse branch",
                            "Expand branch", "Focus branch", "Recenter"]
        for label in graphActions {
            let action = NSPredicate(format: "identifier == %@ OR label == %@ OR title == %@", label, label, label)
            XCTAssertFalse(panel.descendants(matching: .any).matching(action).firstMatch.exists, label)
        }
        // The trailing edge used to contain separate branch actions. It now
        // opens the same Chat as clicking the title.
        XCTAssertGreaterThanOrEqual(row.frame.width, panel.frame.width - 50)
        XCTAssertTrue(row.isHittable)
        reviewWindow(app, named: "P30 Search agents with full-width rows")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).click()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To Commerce rollout"))
        XCTAssertTrue(button("agent-tab-chat", app).isSelected)
        closeSheet(app)
        XCTAssertTrue(checkout.existsOrWait(timeout: 5))
        XCTAssertEqual(bodies.count, count)
        XCTAssertEqual(checkout.label, accessibleName)
    }

    @MainActor
    func testOrbitFocusCentersTheSelectedTaskAndRecenterRestoresTheGraph() async throws {
        let app = try await launch(demo: true)
        let checkout = checkoutNode(in: app)
        XCTAssertTrue(checkout.existsOrWait(timeout: 10))
        find(app, name: "invoice payment")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To " + checkoutTitle))
        XCTAssertTrue(button("agent-tab-chat", app).isSelected)
        closeSheet(app, "Center this agent")
        XCTAssertTrue(button("orbit-node-/sample/Multplx#task:library", app).exists)
        let center = element("orbit-graph", app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.hover()
        center.click()
        selectAgentSection("tasks", in: app)
        XCTAssertTrue(button("Open in Tasks", app).exists)
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        closeSheet(app)
        app.typeKey("0", modifierFlags: [.option, .command])
        XCTAssertTrue(app.buttons["Show full graph"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(button("orbit-node-/sample/Multplx#task:library", app).exists)
        center.click()
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To Orchestrator"))
    }

    @MainActor
    func testOpenTaskBoardFromGraph() async throws {
        let app = try await launch(demo: true)
        let checkout = checkoutNode(in: app)
        XCTAssertTrue(checkout.existsOrWait(timeout: 5))
        assertCenteredNavigation(in: app)
        find(app, name: "invoice payment")
        button("orbit-open-/sample/Commerce#task:checkout", app).click()

        let agent = agentWindow(app)
        XCTAssertTrue(agent.buttons["agent-tab-chat"].isSelected)
        XCTAssertTrue(agent.buttons["agent-tab-timeline"].exists)
        XCTAssertFalse(agent.buttons["agent-tab-details"].exists)
        XCTAssertFalse(agent.buttons["agent-tab-tasks"].exists)
        button("graph-message-recipient", app).click()
        let taskTab = button("agent-tab-tasks", app)
        XCTAssertFalse(app.buttons["agent-tab-details"].exists)
        XCTAssertFalse(app.buttons["agent-tab-activity"].exists)
        XCTAssertFalse(app.buttons["agent-tab-results"].exists)
        XCTAssertFalse(app.buttons["agent-tab-browser"].exists)
        taskTab.click()
        XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 5))
        for label in ["Copy project path", "Copy workspace path"] {
            let copy = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
            XCTAssertTrue(copy.existsOrWait(timeout: 3))
        }
        XCTAssertFalse(app.staticTexts["/sample/Projects/Commerce"].exists)
        XCTAssertFalse(app.staticTexts["/sample/Multplx"].exists)
        let openBoard = app.buttons["Open in Tasks"]
        XCTAssertTrue(openBoard.existsOrWait(timeout: 5))
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        closeSheet(app)
        XCTAssertFalse(openBoard.exists)
        XCTAssertFalse(app.staticTexts[checkoutQuestion].exists)
        find(app, name: "invoice payment")
        button("orbit-open-/sample/Commerce#task:checkout", app).click()
        selectAgentSection("tasks", in: app)
        XCTAssertTrue(openBoard.existsOrWait(timeout: 5))
        openBoard.click()
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.existsOrWait(timeout: 5))
        checkSheet(app)
        let card = button("task-row-/sample/Commerce#task:checkout", app)
        XCTAssertTrue(card.isSelected)
        XCTAssertEqual(card.label, checkoutTitle)
        XCTAssertTrue(element("task-lane-needsAnswer", app).exists)
        XCTAssertFalse(app.buttons["task-sidebar-toggle"].exists)
        XCTAssertFalse(app.staticTexts[checkoutQuestion].exists)
        let open = try taskChatButton(for: card, model: "Codex, Model not reported", in: app)
        reviewWindow(app, named: "P39 Task board and selected card")
        open.click()
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To " + checkoutTitle))
        XCTAssertTrue(button("agent-tab-chat", app).isSelected)
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Sample workspace · Read only"].existsOrWait(timeout: 5))
        XCTAssertFalse(element("worker-composer", app).exists)
        selectAgentSection("tasks", in: app)
        XCTAssertTrue(app.staticTexts[checkoutQuestion].existsOrWait(timeout: 5))
        XCTAssertTrue(app.staticTexts[checkoutTitle].exists)
        XCTAssertFalse(app.buttons["chat-answer"].exists)
        let answer = app.buttons["Send answer"]
        XCTAssertFalse(answer.exists && answer.isEnabled)
        let capture = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        capture.name = "Tasks · Open decision"
        capture.lifetime = .keepAlways
        add(capture)
    }

    @MainActor
    func testSearchForTaskByArtifactAndReadPreview() async throws {
        let app = try await launch(demo: true)
        app.typeKey("3", modifierFlags: .command)
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.existsOrWait(timeout: 5))
        let checkout = app.buttons["task-row-/sample/Commerce#task:checkout"]
        let unrelated = app.buttons["task-row-/sample/Multplx#task:library"]
        XCTAssertTrue(unrelated.existsOrWait(timeout: 5))
        XCTAssertFalse(checkout.isSelected)
        XCTAssertEqual(checkout.label, checkoutTitle)
        XCTAssertFalse(app.buttons["task-view-agent"].exists)
        XCTAssertFalse(element("task-model-/sample/Commerce#task:checkout", app).exists)
        search.click()
        search.typeText("Accepted brief")
        XCTAssertTrue(unrelated.waitForNonExistence(timeout: 5))
        XCTAssertTrue(checkout.existsOrWait(timeout: 5))
        XCTAssertTrue(checkout.label.contains(checkoutTitle))
        app.buttons["Browse artifacts"].click()
        let brief = app.buttons["artifact-result-/artifact/data/checkout/brief.md"]
        XCTAssertTrue(brief.existsOrWait(timeout: 5))
        brief.click()
        let reader = try filePreview(in: app)
        let contents = reader.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@", "Keep the current purchase flow usable while introducing explicit invoice payment."
        )).firstMatch
        XCTAssertTrue(contents.existsOrWait(timeout: 5))
        try requirePathControl("Copy artifact path", in: reader)
        assertDetailsHidden(["/sample/Commerce/", "/artifact/data/"], in: reader)
        let frame = reader.frame
        reader.buttons["file-preview-source"].click()
        expect(element("file-preview-text", app), NSPredicate(format: "value CONTAINS %@", "# Checkout task"))
        XCTAssertEqual(reader.frame, frame)
        reader.buttons["file-preview-close"].click()
        try requireSetup(reader.waitForNonExistence(timeout: 5), "Preview remained open")
        expect(search, NSPredicate(format: "value == %@", "Accepted brief"))
        XCTAssertTrue(checkout.existsOrWait(timeout: 5))
        XCTAssertFalse(unrelated.exists)
        XCTAssertFalse(contents.exists)
        app.buttons["Clear search"].click()
        XCTAssertTrue(unrelated.existsOrWait(timeout: 5))

        app.buttons["task-project-picker"].click()
        let studio = app.buttons["task-project-studio"]
        XCTAssertTrue(studio.existsOrWait(timeout: 5))
        studio.click()
        XCTAssertTrue(checkout.waitForNonExistence(timeout: 5))
        XCTAssertTrue(unrelated.existsOrWait(timeout: 5))
        let archived = button("task-row-/sample/Multplx#task:docs", app)
        XCTAssertFalse(archived.isSelected)
        XCTAssertFalse(app.buttons["task-history-heading"].exists)
        XCTAssertEqual(archived.label, "Document local setup")
        archived.click()
        XCTAssertTrue(archived.isSelected)
        let chat = try taskChatButton(for: archived, model: "Provider unknown, Model not reported", in: app)
        chat.click()
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To Document local setup"))
        XCTAssertTrue(button("agent-tab-chat", app).isSelected)
        XCTAssertTrue(app.staticTexts["Sample workspace · Read only"].existsOrWait(timeout: 5))
        XCTAssertFalse(element("worker-composer", app).exists)
        closeSheet(app)
        self.tasks(app)
        XCTAssertTrue(archived.existsOrWait(timeout: 5) && archived.isSelected)
        XCTAssertFalse(checkout.exists)
    }

    @MainActor
    func testActivityOpensAnArchivedTaskOutsideTheSelectedProjectAndSearch() async throws {
        let app = try await launch(demo: true)
        let window = app.windows["Multplx"]
        button("Open all tasks", app).click()
        let picker = window.buttons["task-project-picker"]
        XCTAssertTrue(picker.existsOrWait(timeout: 5))
        picker.click()
        let project = app.buttons["task-project-ops"]
        XCTAssertTrue(project.existsOrWait(timeout: 5))
        project.click()
        let deploy = window.buttons["task-row-/sample/Multplx#task:deploy"]
        XCTAssertTrue(deploy.existsOrWait(timeout: 5))

        // The artifact catalog obeys project scope, even though another project has two files.
        window.buttons["Browse artifacts"].click()
        let searchArtifacts = app.textFields["artifact-search"]
        XCTAssertTrue(searchArtifacts.existsOrWait(timeout: 5))
        searchArtifacts.click()
        searchArtifacts.typeText("brief")
        let emptyCatalog = app.descendants(matching: .any).matching(identifier: "artifact-list-empty").firstMatch
        XCTAssertTrue(emptyCatalog.existsOrWait(timeout: 5))
        XCTAssertTrue(emptyCatalog.label == "No artifacts yet" || emptyCatalog.value as? String == "No artifacts yet")
        XCTAssertFalse(app.buttons["artifact-result-/artifact/data/checkout/brief.md"].exists)
        app.buttons["Close artifacts"].click()
        XCTAssertTrue(searchArtifacts.waitForNonExistence(timeout: 5))
        let search = window.textFields["task-search"]
        search.click()
        search.typeText("rollback")
        XCTAssertTrue(deploy.existsOrWait(timeout: 5))
        XCTAssertFalse(deploy.isSelected)
        deploy.click()
        XCTAssertTrue(deploy.isSelected)
        let archived = window.buttons["task-row-/sample/Multplx#task:docs"]
        XCTAssertFalse(archived.exists)

        closeSheet(app, "Close tasks")
        app.typeKey("m", modifierFlags: [.shift, .command])
        button("status-tab-completed", app).click()
        let document = button("status-task-/sample/Multplx#task:docs", app)
        document.click()
        XCTAssertTrue(document.waitForNonExistence(timeout: 5))
        XCTAssertTrue(archived.existsOrWait(timeout: 5))
        XCTAssertTrue(archived.isSelected)
        XCTAssertTrue(window.buttons["task-row-/sample/Commerce#task:checkout"].exists)
        let openChat = try taskChatButton(for: archived, model: "Provider unknown, Model not reported", in: app)
        openChat.click()
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To Document local setup"))
        XCTAssertTrue(button("agent-tab-chat", app).isSelected)
        inspectTask(app)
        try requireSetup(archived.existsOrWait(timeout: 5) && archived.isSelected
                         && archived.wait(for: \.isHittable, toEqual: true, timeout: 5),
                         "Returning from Chat did not reveal the completed task")
        archived.click()
        XCTAssertFalse(archived.isSelected)
        XCTAssertFalse(window.buttons["task-view-agent"].exists)
        XCTAssertFalse(element("task-model-/sample/Multplx#task:docs", app).exists)
        let checkout = window.buttons["task-row-/sample/Commerce#task:checkout"]
        checkout.click()
        XCTAssertTrue(checkout.isSelected)
        XCTAssertFalse(archived.isSelected)
        _ = try taskChatButton(for: checkout, model: "Codex, Model not reported", in: app)
    }

    @MainActor
    func testSampleChatReadOnlyAndToolsUnavailable() async throws {
        let app = try await launch(demo: true)
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Conversation unavailable"].existsOrWait(timeout: 5))
        XCTAssertTrue(app.staticTexts["Sample workspace · Read only"].exists)
        XCTAssertFalse(element("chat-composer", app).exists)
        closeSheet(app)
        XCTAssertFalse(app.buttons["workspace-setup"].exists)
        XCTAssertFalse(app.buttons["workspace-terminal"].exists)
        XCTAssertFalse(app.buttons["workspace-browser"].exists)
    }

    @MainActor
    func testTaskTileCornersResizeFromOppositeEdgesAndStayClearOfTheDraft() async throws {
        let app = try await launch()
        draft("Track this draft", in: app)
        let editor = element("chat-composer-container", app)
        let tile = element("orbit.tasks", app)
        XCTAssertTrue(tile.existsOrWait(timeout: 5))
        let size = element("widget-resize-size", app)
        XCTAssertFalse(size.exists)
        XCTAssertLessThan(tile.frame.maxX, editor.frame.minX)
        XCTAssertGreaterThan(tile.frame.midY, app.windows["Multplx"].frame.midY)
        for (left, top) in [(true, true), (false, true), (true, false), (false, false)] {
            let start = tile.frame
            let corner = tile.coordinate(withNormalizedOffset: CGVector(dx: left ? 0 : 1, dy: top ? 0 : 1))
                .withOffset(CGVector(dx: left ? 6 : -6, dy: top ? 6 : -6))
            let end = corner.withOffset(CGVector(dx: left ? 12 : -12, dy: top ? 12 : -12))
            corner.click(forDuration: 0.2, thenDragTo: end)
            let next = tile.frame
            XCTAssertFalse(size.exists)
            XCTAssertEqual(next.width, start.width - 12, accuracy: 2)
            XCTAssertEqual(next.height, start.height - 12, accuracy: 2)
            XCTAssertEqual(left ? next.maxX : next.minX, left ? start.maxX : start.minX, accuracy: 1)
            XCTAssertEqual(top ? next.maxY : next.minY, top ? start.maxY : start.minY, accuracy: 1)
            XCTAssertFalse(next.intersects(editor.frame))
        }
        let previous = tile.frame
        let title = tile.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 50, dy: 24))
        title.click(forDuration: 0.2, thenDragTo: title.withOffset(CGVector(dx: 0, dy: -24)))
        XCTAssertEqual(tile.frame.minY, previous.minY - 24, accuracy: 2)
        XCTAssertEqual(tile.frame.size, previous.size)
        reviewWindow(app, named: "P38 Resized task widget after release")
        tile.buttons["Open all tasks"].click()
        checkSheet(app)
        closeSheet(app, "Close tasks")
        XCTAssertEqual(tile.frame.minY, previous.minY - 24, accuracy: 2)
        XCTAssertEqual(element("chat-composer", app).value as? String, "Track this draft")
        try await observed([])
    }

    @MainActor
    func testNotificationAndGraphPreferencesAreIndependentOfTheConversation() async throws {
        let app = try await launch()
        // No activity, saved draft or adopted provider can explain the
        // transition. Only the explicit choice to defer setup should persist.
        app.terminate()
        app.launch()
        XCTAssertTrue(element("chat-composer", app).existsOrWait(timeout: 18))
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        XCTAssertFalse(app.buttons["provider-setup-later"].exists)
        let afterRestart = try await peer()
        XCTAssertTrue(afterRestart.isEmpty)
        draft("Keep this draft", in: app)
        try openHomeProviderReview(app)
        try inspectCodexOptions(app)
        try requireMissingCLI("Codex", in: app.windows["Multplx"])
        reviewWindow(app, named: "Deferred provider review after relaunch")
        try setUpLater(app)
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep this draft")
        try await observed([])
        app.typeKey(",", modifierFlags: .command)
        let settings = settingsWindow(app)
        selectSettings("settings-rotate-cw", in: app)
        let pause = element("settings-graph-pause", app)
        XCTAssertTrue(pause.existsOrWait(timeout: 5))
        reviewWindow(app, named: "P23 Updates and recovery")
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertFalse(pause.isEnabled)
        } else {
            revealSettingsControl(pause, in: settings)
            let initial = try XCTUnwrap(pause.value as? NSNumber)
            pause.click()
            XCTAssertNotEqual(pause.value as? NSNumber, initial)
            pause.click()
            XCTAssertEqual(pause.value as? NSNumber, initial)
        }
        let reset = button("settings-graph-reset", app)
        revealSettingsControl(reset, in: settings)
        reset.click()
        selectSettings("settings-widgets", in: app)
        for (id, expected) in [("tasks", true), ("dependencies", false)] {
            let toggle = element("widget-enable-" + id, app)
            XCTAssertTrue(toggle.existsOrWait(timeout: 5))
            XCTAssertEqual(try XCTUnwrap(toggle.value as? NSNumber, id).boolValue, expected, id)
        }
        reviewWindow(app, named: "P06 Widgets")
        selectSettings("settings-user-preferences", in: app)
        let notifications = app.descendants(matching: .any).matching(identifier: "notification-preference").firstMatch
        XCTAssertTrue(notifications.existsOrWait(timeout: 5))
        revealSettingsControl(notifications, in: settings)
        XCTAssertTrue(notifications.isEnabled)
        XCTAssertTrue(element("settings-menu-attention", app).exists)
        XCTAssertFalse(element("settings-private-chat-links", app).exists)
        XCTAssertFalse(element("settings-browser", app).exists)
        XCTAssertFalse(element("settings-terminal", app).exists)
        closeSheet(app, "Done")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep this draft")
        try await observed([])
    }

    @MainActor
    func testSettingsSectionsKeepTheConversationDraftAndDiscardUnsubmittedChanges() async throws {
        let app = try await launch(profile: "settings")
        let window = app.windows["Multplx"]
        let composer = window.textViews["chat-composer"]
        XCTAssertTrue(composer.existsOrWait(timeout: 20))
        composer.click()
        composer.typeText("Keep this draft")
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        app.typeKey(",", modifierFlags: .command)
        let settings = settingsWindow(app)
        checkSettingsWindow(app)
        selectSettings("settings-models", in: app)
        for role in ["worker", "researcher"] {
            let edit = settings.buttons["models-edit-" + role]
            XCTAssertTrue(edit.existsOrWait(timeout: 10))
            XCTAssertTrue(edit.wait(for: \.isEnabled, toEqual: true, timeout: 8))
            let previous = try XCTUnwrap(edit.value as? String)
            revealSettingsControl(edit, in: settings)
            edit.click()
            let cancel = app.buttons["models-cancel"]
            XCTAssertTrue(cancel.existsOrWait(timeout: 5))
            cancel.click()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
            XCTAssertEqual(edit.value as? String, previous)
        }

        app.typeKey("2", modifierFlags: [.option, .command])
        XCTAssertTrue(app.staticTexts["Keep active work running after Quit"].existsOrWait(timeout: 5))
        selectSettings("settings-usage", in: app)
        let week = settings.buttons["usage-period-7"]
        XCTAssertTrue(week.existsOrWait(timeout: 10))
        week.click()
        XCTAssertTrue(settings.staticTexts["No activity recorded in the last 7 days."].existsOrWait(timeout: 5))

        selectSettings("settings-mcp", in: app)
        let add = settings.buttons["mcp-add"]
        XCTAssertTrue(add.existsOrWait(timeout: 5))
        XCTAssertTrue(add.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        add.click()
        let name = settings.textFields["mcp-name"]
        XCTAssertTrue(name.existsOrWait(timeout: 5))
        name.click()
        name.typeText("sample-server")
        XCTAssertEqual(name.value as? String, "sample-server")
        settings.buttons["Cancel"].click()
        XCTAssertTrue(name.waitForNonExistence(timeout: 5))
        add.click()
        XCTAssertTrue(name.existsOrWait(timeout: 5))
        XCTAssertNotEqual(name.value as? String, "sample-server")
        settings.buttons["Cancel"].click()

        selectSettings("settings-skills", in: app)
        XCTAssertTrue(settings.buttons["skills-add"].existsOrWait(timeout: 10))
        XCTAssertTrue(settings.textFields["skills-search"].existsOrWait(timeout: 10))
        closeSheet(app, "Done")
        XCTAssertEqual(composer.value as? String, "Keep this draft")
    }

    @MainActor
    func testSettingsSearchKeepsInstructionDraftAndLocalSearchIndependent() async throws {
        let app = try await launch(connectedChat: true)
        draft("Back to this message", in: app)
        app.typeKey(",", modifierFlags: .command)
        let settings = settingsWindow(app)
        let search = element("settings-search", app)
        let editor = element("instructions-editor", app)
        let note = "KeepResponsesConcise"
        selectSettings("settings-instructions", in: app)
        try requireSetup(editor.existsOrWait(timeout: 10) && editor.isEnabled, "Missing editable instructions")
        let original = try XCTUnwrap(editor.value as? String)
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(note)
        XCTAssertEqual(editor.value as? String, note)
        reviewWindow(app, named: "P05 Personal instructions")

        func query(_ text: String) throws {
            try requireSetup(ownsForeground(app) && search.isHittable, "Settings search unavailable")
            app.typeKey("k", modifierFlags: .command)
            app.typeText(text)
            try requireSetup(search.value as? String == text, "Search did not receive keyboard focus")
        }

        // Neither the private draft nor retired commands should be indexed.
        for term in [note, "browser", "terminal", "imported chats", "browse conversations", "agent results"] {
            try query(term)
            XCTAssertTrue(element("settings-search-empty", app).existsOrWait(timeout: 5), term)
            XCTAssertEqual(settings.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "settings-result-")).count, 0, term)
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            try requireSetup(settings.buttons["settings-chat"].existsOrWait(timeout: 5), "Search did not dismiss")
            XCTAssertEqual(editor.value as? String, note)
        }
        try query("tool discovery")
        XCTAssertTrue(settings.buttons["settings-result-library.info"].existsOrWait(timeout: 5))
        settings.buttons["settings-search-clear"].click()
        try query("history")
        XCTAssertTrue(settings.buttons["settings-result-usage.refresh"].existsOrWait(timeout: 5))
        XCTAssertFalse(settings.buttons["settings-result-library.info"].exists)
        settings.buttons["settings-search-clear"].click()
        try query("permissions")
        let current = settings.buttons["settings-result-chat.permissions"]
        let defaults = settings.buttons["settings-result-chat.defaults"]
        XCTAssertTrue(current.existsOrWait(timeout: 5))
        XCTAssertTrue(defaults.exists)
        XCTAssertLessThan(current.frame.minY, defaults.frame.minY)
        reviewWindow(app, named: "P02 Search settings")
        XCTAssertTrue(editor.isHittable)
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(defaults.wait(for: \.isSelected, toEqual: true, timeout: 5))
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        let permissions = element("settings-default-permissions", app)
        XCTAssertTrue(permissions.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(permissions.value as? String, "Full access")
        permissions.click()
        let readOnly = button("settings-default-read_only", app)
        XCTAssertTrue(button("settings-default-workspace_edit", app).isEnabled)
        XCTAssertTrue(button("settings-default-full_access", app).isSelected)
        readOnly.click()
        expect(permissions, NSPredicate(format: "value == %@", "Proposed · Read only"))
        XCTAssertEqual(button("chat-setting-permissions", app).value as? String, "Full access")
        let cancelDefault = button("settings-cancel-permissions", app)
        revealSettingsControl(cancelDefault, in: settings)
        cancelDefault.click()
        expect(permissions, NSPredicate(format: "value == %@", "Full access"))
        XCTAssertFalse(app.buttons["settings-save-permissions"].exists)
        XCTAssertFalse(element("settings-shortcut-terminal", app).exists)
        XCTAssertFalse(element("settings-shortcut-browser", app).exists)

        selectSettings("settings-skills", in: app)
        let local = settings.textFields["skills-search"]
        try requireSetup(local.existsOrWait(timeout: 10), "Missing local search")
        local.click()
        local.typeText("invoice")
        try query("steer")
        XCTAssertTrue(settings.buttons["settings-result-chat.busy"].existsOrWait(timeout: 5))
        settings.buttons["settings-search-clear"].click()
        XCTAssertEqual(local.value as? String, "invoice")
        try query("parallel")
        button("settings-result-preferences.concurrent", app).click()
        let limit = settings.textFields["settings-concurrency"]
        expect(limit, NSPredicate(format: "value == %@", "8"))
        XCTAssertTrue(limit.isHittable)
        selectSettings("settings-skills", in: app)
        XCTAssertEqual(local.value as? String, "invoice")
        selectSettings("settings-instructions", in: app)
        XCTAssertEqual(editor.value as? String, note)
        button("instructions-revert", app).click()
        expect(editor, NSPredicate(format: "value == %@", original))
        closeSheet(app, "Done")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Back to this message")
        try await observed([])
    }

    @MainActor
    func testConcurrentAgentsAcceptsLargePastesAndPersistsAcrossRelaunch() async throws {
        let app = try await launch(profile: "settings")
        func openPreferences() -> XCUIElement {
            app.typeKey(",", modifierFlags: .command)
            selectSettings("settings-user-preferences", in: app)
            let field = settingsWindow(app).textFields["settings-concurrency"]
            XCTAssertTrue(field.existsOrWait(timeout: 10))
            XCTAssertTrue(field.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            return field
        }
        let field = openPreferences()
        XCTAssertEqual(field.value as? String, "8")
        let save = app.buttons["settings-save-concurrency"]
        let workers = element("settings-worker-access", app)
        let proposals = element("settings-worker-mcp-proposals", app)
        let cli = element("settings-cli-access", app)
        try requireSetup(workers.existsOrWait(timeout: 8) && proposals.exists && cli.exists, "Access controls unavailable")
        XCTAssertTrue(try XCTUnwrap(workers.value as? NSNumber).boolValue)
        XCTAssertFalse(try XCTUnwrap(cli.value as? NSNumber).boolValue)
        reviewWindow(app, named: "P20 Preferences")
        let validation = settingsWindow(app).staticTexts["settings-concurrency-detail"]
        let overflow = "18446744073709551616"
        for invalid in ["", "0", "-1", "1.5", overflow] {
            try requireSetup(ownsForeground(app) && field.isHittable, "Concurrent agents unavailable")
            field.click()
            field.typeKey("a", modifierFlags: .command)
            if invalid.isEmpty { field.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: []) }
            else { field.typeText(invalid) }
            let reason = invalid == overflow ? "This number is too large for this Mac. Enter a smaller number."
                : "Enter a whole number greater than zero."
            expect(validation, NSPredicate(format: "label == %@ OR value == %@", reason, reason))
            XCTAssertFalse(save.exists)
        }
        prepareClipboard()
        for value in ["1", "20", "100", "101", "500"] {
            try requireSetup(ownsForeground(app) && field.isHittable, "Concurrent agents unavailable")
            field.click()
            field.typeKey("a", modifierFlags: .command)
            if value == "500" {
                NSPasteboard.general.clearContents()
                XCTAssertTrue(NSPasteboard.general.setString(value, forType: .string))
                field.typeKey("v", modifierFlags: .command)
            } else {
                field.typeText(value)
            }
            try requireSetup(field.value as? String == value && save.existsOrWait(timeout: 5) && save.isEnabled,
                             "Cannot submit \(value) concurrent agents")
            if value == "1" { field.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: []) }
            else { save.click() }
            XCTAssertTrue(save.waitForNonExistence(timeout: 8))
            XCTAssertTrue(field.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            XCTAssertEqual(field.value as? String, value)
            XCTAssertTrue(validation.waitForNonExistence(timeout: 5))
            if value == "100" { reviewWindow(app, named: "P21 Concurrent agents") }
        }
        closeSheet(app, "Done")
        app.terminate()
        app.launch()
        try requireSetup(element("chat-composer", app).existsOrWait(timeout: 18), "Workspace did not reopen")
        XCTAssertEqual(openPreferences().value as? String, "500")
        try await observed([])
    }

    @MainActor
    func testSendMessageAndReadStreamedReply() async throws {
        let app = try await launch(demo: false, connectedChat: true)
        app.typeKey("2", modifierFlags: .command)
        let graph = element("orbit-graph", app)
        XCTAssertTrue(graph.existsOrWait(timeout: 20))
        assertCenteredNavigation(in: app)
        graph.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        transcript(app, recipient: "Orchestrator")
        checkSheet(app)
        let composer = app.textViews["chat-composer"]
        let send = app.windows["Multplx"].buttons["chat-composer-send"]
        XCTAssertTrue(composer.exists)
        XCTAssertTrue(send.exists)
        XCTAssertFalse(send.isEnabled)

        let request = "Send from the Mac app"
        composer.click()
        composer.typeText(request)
        XCTAssertTrue(send.isEnabled)
        try await peer("hold-ready")
        send.click()
        try await waitForEvent("ready-held")
        let accepted = app.staticTexts.matching(identifier: "chat-message-status")
            .matching(NSPredicate(format: "label == %@ OR value == %@", "Accepted", "Accepted")).firstMatch
        // The host accepted the prompt while the controlled provider is
        // held. Keep its single echo visible without a redundant status.
        let echoes = app.windows["Multplx"].descendants(matching: .any).matching(identifier: "chat-message-details")
            .matching(NSPredicate(format: "label == %@", request))
        XCTAssertTrue(echoes.firstMatch.existsOrWait(timeout: 5))
        XCTAssertEqual(echoes.count, 1)
        XCTAssertFalse(accepted.exists)
        XCTAssertFalse(message("Received: " + request, in: app).exists)
        XCTAssertEqual(composer.value as? String, "")
        try await observed([])
        try await peer("release-ready")

        let reply = message("Received: " + request, in: app)
        try requireSetup(reply.existsOrWait(timeout: 10), "Missing streamed reply")
        XCTAssertTrue(accepted.waitForNonExistence(timeout: 5))
        XCTAssertEqual(echoes.count, 1)
        try await observed([request])
        reviewWindow(app, named: "P40 Orchestrator chat")
        let expand = button("chat-message-expand", app)
        XCTAssertEqual(expand.value as? String, "Collapsed")
        XCTAssertEqual(expand.label, "Expand prompt")
        XCTAssertEqual(message(request, in: app).value as? String, "Collapsed")
        expand.click()
        XCTAssertEqual(element("chat-message-full", app).value as? String, request)
        expand.click()
        XCTAssertFalse(element("chat-message-full", app).exists)
        XCTAssertTrue(send.existsOrWait(timeout: 5))
        XCTAssertFalse(send.isEnabled)
        let internalOutput = app.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@ OR value CONTAINS %@",
            "Fixture internal operational message", "Fixture internal tool command"
        ))
        XCTAssertEqual(internalOutput.count, 0)
    }

    @MainActor
    private func checkoutNode(in app: XCUIApplication) -> XCUIElement {
        app.buttons["orbit-node-/sample/Commerce#task:checkout"]
    }
}

// Shared launch and composer checks often find the control on the first
// snapshot. XCTest's waitForExistence otherwise waits before its first probe.
extension XCUIElement {
    @MainActor
    func existsOrWait(timeout: TimeInterval) -> Bool {
        exists || waitForExistence(timeout: timeout)
    }
}

class WorkspaceUITestCase: XCTestCase {
    // Opt-in comparisons use only the foreground, signed fixture window.
    // Never capture the screen, reactivate an app, or save outside XCTest.
    @MainActor
    func reviewWindow(_ app: XCUIApplication, named name: String) {
        guard Bundle(for: MultplxUITests.self).object(forInfoDictionaryKey: "MultplxUIReview") as? String == "1",
              (testRun?.failureCount ?? 0) == 0,
              let root = try? settingsRoot(),
              app.launchEnvironment["MX_UI_TEST_HOME"] == root + "/Workspace",
              ownsForeground(app) else { return }
        let window = app.windows["Multplx"]
        guard window.exists, ownsForeground(app) else { return }
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func prepareClipboard() {
        let board = NSPasteboard.general
        let original = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type.rawValue, $0) } }
        }
        addTeardownBlock { @MainActor in
            board.clearContents()
            board.writeObjects(original.map { representations in
                let item = NSPasteboardItem()
                for (type, data) in representations { item.setData(data, forType: .init(type)) }
                return item
            })
        }
    }

    @MainActor
    func assertCenteredNavigation(in app: XCUIApplication) {
        let window = app.windows["Multplx"]
        let inbox = button("orbit-inbox-button", app)
        let questions = button("orbit-inbox-questions", app)
        let approvals = button("orbit-inbox-approvals", app)
        let finder = button("workspace-find-agent", app)
        let centered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(approvals.frame.midX - window.frame.midX) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [centered], timeout: 5), .completed)
        XCTAssertEqual(window.buttons.matching(identifier: "orbit-inbox-button").count, 1)
        XCTAssertEqual(questions.label, "Questions")
        XCTAssertEqual(approvals.label, "Approvals")
        XCTAssertEqual(inbox.label, "Inbox")
        XCTAssertTrue(questions.isHittable && approvals.isHittable && inbox.isHittable)
        XCTAssertLessThanOrEqual(questions.frame.maxX, approvals.frame.minX)
        XCTAssertLessThanOrEqual(approvals.frame.maxX, inbox.frame.minX)
        XCTAssertEqual(approvals.frame.midX - questions.frame.midX, inbox.frame.midX - approvals.frame.midX, accuracy: 2)
        XCTAssertEqual(finder.frame.midY, inbox.frame.midY, accuracy: 2)
        XCTAssertGreaterThan(finder.frame.minX, inbox.frame.maxX)
        let wordmark = button("workspace-recenter", app)
        XCTAssertEqual(window.buttons.matching(identifier: "workspace-recenter").count, 1)
        XCTAssertEqual(wordmark.label, "Recenter")
        XCTAssertEqual(wordmark.value as? String, "Multplx")
        XCTAssertTrue(wordmark.isHittable)
        XCTAssertLessThan(wordmark.frame.maxX, questions.frame.minX)
        XCTAssertEqual(wordmark.frame.midY, inbox.frame.midY, accuracy: 2)
        XCTAssertFalse(element("workspace-agent-menu", app).exists)
        XCTAssertFalse(window.buttons["workspace-tab-chat"].exists)
        XCTAssertFalse(window.buttons["workspace-activity"].exists)
    }

    @MainActor
    func settingsWindow(_ app: XCUIApplication) -> XCUIElement {
        let settings = element("settings-window", app)
        XCTAssertTrue(settings.existsOrWait(timeout: 5))
        return settings
    }

    @MainActor
    func selectSettings(_ id: String, in app: XCUIApplication) {
        let settings = settingsWindow(app)
        let destination = settings.buttons[id]
        revealSettingsControl(destination, in: settings, paneAnchor: "settings-chat")
        destination.click()
    }

    @MainActor
    func agentWindow(_ app: XCUIApplication) -> XCUIElement {
        let agent = element("agent-window", app)
        XCTAssertTrue(agent.existsOrWait(timeout: 5))
        return agent
    }

    @MainActor
    func checkSettingsWindow(_ app: XCUIApplication) {
        let window = app.windows["Multplx"]
        let settings = settingsWindow(app)
        XCTAssertFalse(window.sheets.firstMatch.exists)
        XCTAssertFalse(window.buttons["workspace-setup"].exists)
        XCTAssertEqual(settings.frame.width, window.frame.width, accuracy: 3)
        XCTAssertEqual(settings.frame.midX, window.frame.midX, accuracy: 3)
        XCTAssertEqual(settings.frame.maxY, window.frame.maxY, accuracy: 3)
        // The native title bar can reserve part of the content viewport.
        XCTAssertEqual(settings.frame.minY, window.frame.minY, accuracy: 38)
        XCTAssertTrue(settings.buttons["settings-close"].isHittable)
        XCTAssertTrue(settings.buttons["settings-chat"].exists)
    }

    @MainActor
    func checkSheet(_ app: XCUIApplication) {
        let window = app.windows["Multplx"]
        let agent = element("agent-window", app)
        if agent.exists {
            XCTAssertFalse(window.sheets.firstMatch.exists)
            XCTAssertEqual(agent.frame.minX, window.frame.minX, accuracy: 3)
            XCTAssertEqual(agent.frame.maxX, window.frame.maxX, accuracy: 3)
            XCTAssertEqual(agent.frame.maxY, window.frame.maxY, accuracy: 3)
            // Chat fills the usable content while AppKit owns the title bar.
            XCTAssertEqual(agent.frame.minY, window.frame.minY, accuracy: 38)
            XCTAssertTrue(agent.buttons["Close conversation"].isHittable)
            XCTAssertTrue(agent.buttons["graph-message-recipient"].isHittable)
            XCTAssertFalse(window.buttons["workspace-setup"].exists)
            return
        }
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.existsOrWait(timeout: 5))
        XCTAssertEqual(sheet.frame.midX, window.frame.midX, accuracy: 3)
        if element("orbit-inbox", app).exists {
            // The Inbox fits its content and scrolls only at its height cap.
            XCTAssertEqual(sheet.frame.width, min(700, window.frame.width * 0.92), accuracy: 3)
            XCTAssertTrue(sheet.frame.contains(sheet.buttons["orbit-inbox-close"].frame))
            XCTAssertLessThanOrEqual(sheet.frame.height, window.frame.height * 0.92 + 3)
        } else {
            XCTAssertEqual(sheet.frame.width / window.frame.width, 0.92, accuracy: 0.025)
            XCTAssertEqual(sheet.frame.height / window.frame.height, 0.92, accuracy: 0.065)
        }
        XCTAssertFalse(window.buttons["workspace-setup"].exists)
    }

    // The transcript owns the area between the visible panels. The usable
    // reading width must survive the compact layout as well as workspace zoom.
    @MainActor
    func checkChatColumns(_ app: XCUIApplication, scale: CGFloat = 1, readingWidth: CGFloat = 740) throws {
        let modal = agentWindow(app).frame
        let left = element("agent-threads", app)
        let right = element("agent-thread-rail", app)
        let composer = element("chat-composer-container", app)
        try requireSetup(left.existsOrWait(timeout: 5) && composer.exists, "Missing threads or composer")
        XCTAssertTrue(app.buttons["agent-threads-tree"].isSelected)
        XCTAssertEqual(left.frame.minX, modal.minX, accuracy: 2)
        XCTAssertGreaterThan(left.frame.width, 150 * scale)
        let trailing: CGFloat
        if modal.width / scale >= 1075 {
            try requireSetup(right.existsOrWait(timeout: 5), "Missing Tasks and Git in wide chat")
            XCTAssertEqual(right.frame.maxX, modal.maxX, accuracy: 2)
            XCTAssertGreaterThan(right.frame.width, 160 * scale)
            trailing = right.frame.minX
        } else {
            XCTAssertFalse(right.exists)
            XCTAssertTrue(button("agent-rail-open", app).isHittable)
            trailing = modal.maxX
        }
        let width = trailing - left.frame.maxX
        XCTAssertGreaterThanOrEqual(width / scale, 500)
        XCTAssertEqual(composer.frame.width, min(width - 48 * scale, readingWidth * scale), accuracy: 4)
        XCTAssertEqual(composer.frame.midX, left.frame.maxX + width / 2, accuracy: 3)
        for control in [app.textViews["chat-composer"], app.buttons["agent-tab-timeline"],
                        app.buttons["graph-message-recipient"], app.buttons["chat-composer-send"]] {
            XCTAssertTrue(control.exists && modal.contains(control.frame))
            if control.isEnabled { XCTAssertTrue(control.isHittable) }
            XCTAssertGreaterThanOrEqual(control.frame.minX, left.frame.maxX)
            XCTAssertLessThanOrEqual(control.frame.maxX, trailing)
        }
    }

    @MainActor
    func closeSheet(_ app: XCUIApplication, _ action: String = "Close conversation") {
        let sheet: XCUIElement
        switch action {
        case "Done": sheet = settingsWindow(app)
        case "Center this agent":
            let agent = agentWindow(app)
            button("graph-message-recipient", app).click()
            button(action, app).click()
            XCTAssertTrue(agent.waitForNonExistence(timeout: 5))
            return
        case "Close conversation": sheet = agentWindow(app)
        default: sheet = app.windows["Multplx"].sheets.firstMatch
        }
        let close = sheet.buttons[action == "Done" ? "settings-close" : action]
        XCTAssertTrue(close.existsOrWait(timeout: 5), action)
        close.click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func transcript(_ app: XCUIApplication, recipient: String) {
        _ = agentWindow(app)
        let address = element("graph-message-recipient", app)
        expect(address, NSPredicate(format: "value == %@", "To " + recipient))
        XCTAssertTrue(button("agent-tab-chat", app).isSelected)
        let editor = recipient == "Orchestrator" ? "chat-composer" : "worker-composer"
        XCTAssertTrue(element(editor, app).existsOrWait(timeout: 5))
        XCTAssertFalse(element(editor == "chat-composer" ? "worker-composer" : "chat-composer", app).exists)
    }

    @MainActor
    func primary(_ app: XCUIApplication) {
        XCTAssertTrue(element("orbit-home-chat", app).existsOrWait(timeout: 12))
        app.typeKey("1", modifierFlags: .command)
        transcript(app, recipient: "Orchestrator")
    }

    @MainActor
    func tasks(_ app: XCUIApplication) {
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.textFields["task-search"].existsOrWait(timeout: 5))
    }

    @MainActor
    func selectAgentSection(_ id: String, in app: XCUIApplication) {
        button("graph-message-recipient", app).click()
        button("agent-tab-" + id, app).click()
        XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func taskChatButton(for card: XCUIElement, model: String, in app: XCUIApplication) throws -> XCUIElement {
        let board = app.windows["Multplx"].sheets.firstMatch
        try requireSetup(card.existsOrWait(timeout: 5) && card.isSelected, "Missing expanded task")
        let key = String(card.identifier.dropFirst("task-row-".count))
        // Native task keys can exceed XCTest’s identifier subscript limit.
        let metadata = board.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@", "task-model-" + key)).element
        try requireSetup(metadata.existsOrWait(timeout: 5), "Expanded card has no model information")
        XCTAssertTrue(metadata.label == model || metadata.value as? String == model, "Expected " + model)
        let arrows = board.buttons.matching(identifier: "task-view-agent")
        try requireSetup(arrows.count == 1, "Expected exactly one Chat action on the board")
        let arrow = arrows.element
        try requireSetup(arrow.isEnabled && arrow.wait(for: \.isHittable, toEqual: true, timeout: 5),
                         "The selected task's Chat action is not usable")
        XCTAssertTrue(board.frame.contains(arrow.frame), "Chat action is clipped by the board")
        XCTAssertEqual(arrow.label, "Open chat")
        XCTAssertLessThanOrEqual(metadata.frame.maxX, arrow.frame.minX)
        XCTAssertEqual(metadata.frame.midY, arrow.frame.midY, accuracy: 3)
        XCTAssertGreaterThan(arrow.frame.midY, card.frame.maxY)
        XCTAssertFalse(board.sheets.firstMatch.exists)
        for id in ["task-details", "task-message-agent", "agent-toolbar-visibility", "task-retire"] {
            XCTAssertFalse(board.buttons[id].exists, id)
        }
        return arrow
    }

    @MainActor
    func inspectTask(_ app: XCUIApplication) {
        selectAgentSection("tasks", in: app)
        button("Open in Tasks", app).click()
        XCTAssertTrue(app.textFields["task-search"].existsOrWait(timeout: 5))
    }

    @MainActor
    func models(_ app: XCUIApplication) {
        button("workspace-setup", app).click()
        selectSettings("settings-models", in: app)
    }

    @MainActor
    func find(_ app: XCUIApplication, name: String = "") {
        button("workspace-find-agent", app).click()
        let search = app.textFields["orbit-agent-search"]
        XCTAssertTrue(search.existsOrWait(timeout: 5))
        if !name.isEmpty {
            search.click()
            search.typeText(name)
            XCTAssertEqual(search.value as? String, name)
        }
    }

    @MainActor
    func message(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.windows["Multplx"].descendants(matching: .any).matching(identifier: "chat-message-details")
            .matching(NSPredicate(format: "label == %@", text)).firstMatch
    }

    // Queued text also appears in the transcript. Verify the editable queue
    // independently so a prompt bubble cannot satisfy a queue assertion.
    @MainActor
    func queuedText(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.scrollViews.containing(.button, identifier: "queue-delete-1").element.staticTexts[text]
    }

    @MainActor
    func openInbox(_ app: XCUIApplication, summary: String) {
        let inbox = button("orbit-inbox-button", app)
        expect(inbox, NSPredicate(format: "value CONTAINS %@", summary), timeout: 12)
        inbox.click()
        XCTAssertTrue(element("orbit-inbox", app).existsOrWait(timeout: 5))
        let category = element("orbit-inbox-category", app)
        XCTAssertTrue(category.existsOrWait(timeout: 5))
        XCTAssertTrue(category.value as? String == "All events" || category.title == "All events")
        checkSheet(app)
    }

    @MainActor
    func inboxRow(_ category: String, from source: String, in app: XCUIApplication) -> XCUIElement {
        let rows = app.windows["Multplx"].sheets.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "orbit-inbox-row-" + category + "-", source))
        XCTAssertTrue(rows.firstMatch.existsOrWait(timeout: 12))
        XCTAssertEqual(rows.count, 1)
        return rows.element
    }

    @MainActor @discardableResult
    func inboxDetail(_ app: XCUIApplication, control: String = "orbit-inbox-detail",
                     file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let list = app.windows["Multplx"].sheets.firstMatch
        let child: XCUIElement
        if control == "orbit-inbox-detail" {
            let expanded = list.descendants(matching: .any).matching(identifier: control)
            XCTAssertTrue(expanded.firstMatch.existsOrWait(timeout: 8), file: file, line: line)
            XCTAssertEqual(expanded.count, 1, "Only one row can expand", file: file, line: line)
            XCTAssertFalse(list.sheets.firstMatch.exists, file: file, line: line)
            child = expanded.element
        } else {
            child = list.sheets.containing(.button, identifier: control).element
            XCTAssertTrue(child.existsOrWait(timeout: 8), "Missing Inbox dialog", file: file, line: line)
        }
        XCTAssertTrue(list.buttons["orbit-inbox-close"].exists, file: file, line: line)
        return child
    }

    @MainActor
    func returnedToInbox(_ app: XCUIApplication, category: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        let list = app.windows["Multplx"].sheets.firstMatch
        XCTAssertTrue(list.sheets.firstMatch.waitForNonExistence(timeout: 8), file: file, line: line)
        XCTAssertTrue(list.buttons["orbit-inbox-close"].wait(for: \.isHittable, toEqual: true, timeout: 5),
                      "Inbox should remain usable", file: file, line: line)
        let picker = element("orbit-inbox-category", app)
        let expected = category == "All" ? "All events" : category
        XCTAssertTrue(picker.value as? String == expected || picker.title == expected, file: file, line: line)
    }

    // Settings uses a separate scroll view for navigation. Scroll only the pane
    // containing this control, and check the actual hit target on a compact display.
    @MainActor
    func revealSettingsControl(_ button: XCUIElement, in sheet: XCUIElement, paneAnchor: String? = nil,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard button.existsOrWait(timeout: 5) else {
            return XCTFail("Missing control", file: file, line: line)
        }
        // A clipped button under a fixed header can still report isHittable.
        // Never click it through a different control in that header.
        let pane = sheet.scrollViews.containing(paneAnchor == nil ? button.elementType : .button,
                                                identifier: paneAnchor ?? button.identifier).firstMatch
        guard pane.exists else {
            // Pinned page actions do not scroll with the body.
            XCTAssertNil(paneAnchor, "Missing scroll view", file: file, line: line)
            XCTAssertTrue(sheet.frame.contains(button.frame) && button.isHittable, file: file, line: line)
            return
        }
        for _ in 0..<6 where !pane.frame.contains(button.frame) {
            pane.scroll(byDeltaX: 0, deltaY: button.frame.midY < pane.frame.midY ? 170 : -170)
        }
        XCTAssertTrue(pane.frame.contains(button.frame), file: file, line: line)
        XCTAssertTrue(button.isHittable, file: file, line: line)
    }

    private enum SetupFailure: String, LocalizedError {
        case unmetPrerequisite = "A test prerequisite failed."
        case lostForegroundOpeningModels = "The fixture lost the foreground while opening model settings."
        case missingSettingsWindow = "The Settings window did not appear after clicking Workspace settings."

        var errorDescription: String? { rawValue }
    }

    // Async XCTest can keep running after a failed click even when
    // continueAfterFailure is false. Never type or confirm in the wrong panel.
    @MainActor
    func requireSetup(_ predicate: @autoclosure () -> Bool, _ description: String,
                      file: StaticString = #filePath, line: UInt = #line) throws {
        guard (testRun?.failureCount ?? 0) == 0 else { throw SetupFailure.unmetPrerequisite }
        guard predicate() else {
            XCTFail(description, file: file, line: line)
            throw SetupFailure.unmetPrerequisite
        }
    }

    @MainActor
    func sheetButton(_ title: String, _ app: XCUIApplication) throws -> XCUIElement {
        try alertButton(title, in: app.windows["Multplx"].sheets.buttons)
    }

    @MainActor
    func alertButton(_ title: String, in buttons: XCUIElementQuery) throws -> XCUIElement {
        // AppKit alerts expose titles, SwiftUI alerts expose labels. Both can
        // mirror their actions in the Touch Bar outside the alert hierarchy.
        let matches = buttons.matching(NSPredicate(format: "title == %@ OR label == %@", title, title))
        try requireSetup(matches.firstMatch.existsOrWait(timeout: 8), "Missing alert action: " + title)
        try requireSetup(matches.count == 1, "Expected one alert action: " + title)
        try requireSetup(matches.element.isEnabled, "Disabled alert action: " + title)
        return matches.element
    }

    @MainActor
    func chooseSettingsItem(_ name: String, in directory: String, app: XCUIApplication) throws {
        // runModal() may expose a top-level AXDialog. Modeless panels
        // and attached sheets are under AXWindow. The Touch Bar mirror
        // repeats the action title, without AppKit's OKButton identifier.
        let controls = app.buttons.matching(identifier: "OKButton")
        try requireSetup(controls.firstMatch.existsOrWait(timeout: 8), "Missing file chooser")
        try requireSetup(controls.count == 1, "Expected one file chooser")
        let panel = app.windows.buttons["OKButton"].exists ? app.windows : app.dialogs
        let open = panel.buttons["OKButton"]
        try requireSetup(open.exists, "File chooser must be a window, sheet or modal dialog")
        let options = panel.descendants(matching: .any).matching(identifier: "View Options").firstMatch
        if options.exists, options.label.localizedCaseInsensitiveContains("column") {
            options.click()
            let list = options.descendants(matching: .menuItem).matching(
                NSPredicate(format: "identifier == %@ OR title == %@", "cmdViewAsList:", "List")
            ).firstMatch
            try requireSetup(list.existsOrWait(timeout: 5), "Missing list view")
            list.click()
        }
        try requireSetup(open.exists, "File chooser closed before navigation")
        app.typeKey("g", modifierFlags: [.command, .shift])
        // Go to Folder can restore the previous path over early keystrokes.
        // A matching filename behind this sheet is not yet selectable.
        let goTo = app.sheets["GoToWindow"]
        let path = goTo.textFields["PathTextField"]
        try requireSetup(path.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing Go to Folder field")
        try requireSetup(ownsForeground(app), "File chooser lost foreground access")
        path.typeKey("a", modifierFlags: .command)
        path.typeText(directory)
        let entered = goTo.textFields.matching(identifier: "PathTextField")
            .matching(NSPredicate(format: "value == %@", directory)).firstMatch
        try requireSetup(entered.existsOrWait(timeout: 5), "Go to Folder did not receive the fixture directory")
        try requireSetup(ownsForeground(app), "File chooser lost foreground access")
        path.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        try requireSetup(goTo.waitForNonExistence(timeout: 8), "Go to Folder remained open")
        let file = panel.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@", name, name)
        ).firstMatch
        try requireSetup(file.existsOrWait(timeout: 8), "Missing fixture: " + name)
        file.click()
        try requireSetup(open.isEnabled, "File chooser did not select " + name)
        open.click()
        try requireSetup(open.waitForNonExistence(timeout: 8), "File chooser remained open")
    }

    private let caseDirectory = "mx-ui-" + UUID().uuidString

    @MainActor
    func filePreview(in app: XCUIApplication, attachment: Bool = false) throws -> XCUIElement {
        let window = app.windows["Multplx"]
        let reader = element("file-preview", app)
        let close = reader.buttons[attachment ? "attachment-preview-close" : "file-preview-close"]
        try requireSetup(close.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing full-window reader")
        let panel = reader.frame
        // The content reaches all four edges except the native title bar.
        XCTAssertEqual(panel.minX, window.frame.minX, accuracy: 3)
        XCTAssertEqual(panel.maxX, window.frame.maxX, accuracy: 3)
        XCTAssertEqual(panel.maxY, window.frame.maxY, accuracy: 3)
        XCTAssertEqual(panel.minY, window.frame.minY, accuracy: 42)
        XCTAssertTrue(panel.contains(close.frame))
        XCTAssertTrue(ownsForeground(app))
        return reader
    }

    @MainActor
    func requirePathControl(_ label: String, in container: XCUIElement,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let copy = container.buttons.matching(identifier: "copy-path")
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
        try requireSetup(copy.existsOrWait(timeout: 5) && copy.isEnabled, "Missing " + label, file: file, line: line)
    }

    @MainActor
    func requirePreviewText(_ text: String, in container: XCUIElement, exact: Bool = false,
                            timeout: Duration = .seconds(8),
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        // A mixed accessibility tree includes numeric scroll indicators.
        // Asking XCTest to evaluate 'value CONTAINS' on them can time out
        // inside the automation service, even when the text is on screen.
        func containsText(_ node: any XCUIElementSnapshot) -> Bool {
            let fields = [node.label, node.title, node.value as? String].compactMap { $0 }
            return fields.contains { exact ? $0 == text : $0.contains(text) }
                || node.children.contains(where: containsText)
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        repeat {
            if container.exists, containsText(try container.snapshot()) { return }
            try await Task.sleep(for: .milliseconds(150))
        } while ContinuousClock.now < deadline
        try requireSetup(false, "Missing preview text: " + text, file: file, line: line)
    }

    @MainActor
    func assertDetailsHidden(_ fragments: [String], in container: XCUIElement,
                             file: StaticString = #filePath, line: UInt = #line) {
        // Match the unique directory component even if the system resolves /tmp
        // to /private/tmp. Identifiers may contain routes and are not UI text.
        // AppKit can group text under a parent and expose non-string
        // checkbox values. Check labels and string values locally for
        // every role without including sensitive content in failures.
        let hidden = [caseDirectory] + fragments
        func exposesDetails(_ node: any XCUIElementSnapshot) -> Bool {
            let fields = [node.label, node.title, node.value as? String].compactMap { $0 }
            return fields.contains { text in hidden.contains { text.contains($0) } }
                || node.children.contains(where: exposesDetails)
        }
        guard let snapshot = try? container.snapshot() else {
            return XCTFail("Could not inspect accessibility details", file: file, line: line)
        }
        XCTAssertFalse(exposesDetails(snapshot), "Unexpected details in the interface", file: file, line: line)
    }

    func fixtureValue(_ key: String) throws -> String {
        try XCTUnwrap(Bundle(for: MultplxUITests.self).object(forInfoDictionaryKey: "Multplx" + key) as? String)
    }

    func settingsRoot() throws -> String {
        try fixtureValue("FixturePath") + "/" + caseDirectory
    }

    struct Event: Equatable {
        let name, session, turn: String
        let text: String?

        init(_ item: [String: Any]) throws {
            name = try XCTUnwrap(item["event"] as? String)
            session = try XCTUnwrap(item["session"] as? String)
            turn = try XCTUnwrap(item["turn"] as? String)
            text = item["data"] as? String
        }
    }

    @discardableResult
    func peer(_ command: String = "events") async throws -> [Event] {
        try await Self.readEvents(fixturePost(command))
    }

    private static func readEvents(_ request: URLRequest) async throws -> [Event] {
        let data = try await fixtureData(request)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]]).map(Event.init)
    }

    func fixtureRequest(_ command: String) async throws -> Data {
        try await Self.fixtureData(fixturePost(command))
    }

    private func fixturePost(_ command: String) throws -> URLRequest {
        var url = URLComponents()
        url.scheme = "http"
        url.host = "127.0.0.1"
        url.port = try XCTUnwrap(Int(fixtureValue("FixturePort")))
        url.path = try "/" + fixtureValue("FixtureToken") + "/" + caseDirectory + "/" + command
        var request = URLRequest(url: try XCTUnwrap(url.url), timeoutInterval: 10)
        request.httpMethod = "POST"
        return request
    }

    private static func fixtureData(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    @discardableResult
    func observed(_ inputs: [String], file: StaticString = #filePath, line: UInt = #line) async throws -> [Event] {
        let events = try await peer()
        XCTAssertEqual(events.filter { $0.name == "input" }.map(\.text), inputs, file: file, line: line)
        XCTAssertFalse(events.contains { $0.name == "turn/steer" }, file: file, line: line)
        return events
    }

    // XCTest interrupts an assertion inline on the main actor. Waiting
    // there for an async main-actor teardown would deadlock. Register the
    // async peer read outside that actor. XCTest runs the blocks last
    // registered first, so capture the UI, count events, then terminate.
    private nonisolated func registerFailureSummary(_ request: URLRequest) -> OSAllocatedUnfairLock<String?> {
        let captured = OSAllocatedUnfairLock(initialState: nil as String?)
        addTeardownBlock {
            guard let snapshot = captured.withLock({ $0 }) else { return }
            let events = try? await Self.readEvents(request)
            print(Self.failureSummary(snapshot, events: events?.map(\.name)))
        }
        return captured
    }

    @MainActor
    func launch(demo: Bool = false, connectedChat: Bool = false, profile: String = "start",
                extraArguments: [String] = [], dark: Bool? = nil,
                reviewFirstSetup: Bool = false) async throws -> XCUIApplication {
        continueAfterFailure = false
        try await peer(profile)
        if connectedChat || profile == "signed-out" || profile == "enterprise" {
            try await peer("discover-codex")
        }
        let path = try fixtureValue("ApplicationPath")
        let fixture = try fixtureValue("FixturePath")
        let root = try settingsRoot()
        let app = XCUIApplication(url: URL(fileURLWithPath: path, isDirectory: true))
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-alertsEnabled", "NO"] + extraArguments
        if demo { app.launchArguments.append("--demo") }
        app.launchEnvironment = [
            "HOME": root + "/user", "CFFIXED_USER_HOME": root + "/user", "TMPDIR": fixture,
            "PATH": root + "/poison", "MX_UI_TEST_HOME": root + "/Workspace",
            "MX_UI_TEST_LINK_PORT": try fixtureValue("FixturePort"),
            "LLVM_PROFILE_FILE": fixture + "/profiles/app-%p-%c.profraw"
        ]
        if let dark { app.launchEnvironment["MX_UI_TEST_APPEARANCE"] = dark ? "dark" : "light" }
        addTeardownBlock { @MainActor in
            if app.state != .notRunning { app.terminate() }
        }
        let captured = registerFailureSummary(try fixturePost("events"))
        addTeardownBlock { @MainActor in
            if app.state != .notRunning {
                let window = app.windows["Multplx"]
                if (self.testRun?.totalFailureCount ?? 0) > 0, window.exists {
                    if self.ownsForeground(app) {
                        let screenshot = XCTAttachment(screenshot: window.screenshot())
                        screenshot.name = "Multplx window at failure"
                        screenshot.lifetime = .keepAlways
                        self.add(screenshot)
                    }
                    let snapshot = app.debugDescription
                    captured.withLock { $0 = snapshot }
                    let hierarchy = XCTAttachment(string: snapshot)
                    hierarchy.name = "Multplx accessibility hierarchy at failure"
                    hierarchy.lifetime = .keepAlways
                    self.add(hierarchy)
                }
            }
        }
        app.launch()
        try requireSetup(app.windows["Multplx"].existsOrWait(timeout: 10), "Missing workspace window")
        if !demo && profile != "conflict" {
            let welcome = element("workspace-first-setup", app)
            try requireSetup(welcome.existsOrWait(timeout: 18), "Missing first-use setup")
            if connectedChat {
                try await connect(app)
            } else if !reviewFirstSetup {
                try setUpLater(app)
            }
        }
        return app
    }

    // CI can terminate an unfinished result bundle. Keep a compact trace
    // in the job log without printing any value supplied by the app or peer.
    static func failureSummary(_ snapshot: String, events: [String]?) -> String {
        let controls = ["provider-setup", "home-provider-setup", "home-provider-review",
                        "provider-open-login", "chat-review-session",
                        "chat-check-delivery", "chat-resume", "chat-stop", "chat-prompt",
                        "task-search", "task-view-agent", "agent-tab-chat"]
        let visible = controls.filter { snapshot.contains("identifier: '\($0)'") }
        let allowed = ["initialize", "config/read", "account/read", "model/list", "thread/start",
                       "thread/resume", "turn/start", "input", "permission", "tool-result",
                       "turn/interrupt", "terminal"]
        let counts = events.map { names in
            allowed.map { key in "\(key)=\(names.count { $0 == key })" }.joined(separator: " ")
        }
        return "UI failure controls=[\(visible.joined(separator: ","))] peer=[\(counts ?? "unavailable")]"
    }

    @MainActor
    func ownsForeground(_ app: XCUIApplication) -> Bool {
        guard app.state == .runningForeground,
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == "com.kashyaptan.multplx.tests",
              let expected = try? fixtureValue("ApplicationPath") else { return false }
        return front.bundleURL?.resolvingSymlinksInPath().path
            == URL(filePath: expected).resolvingSymlinksInPath().path
    }

    @MainActor
    func button(_ id: String, _ app: XCUIApplication,
                file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let element = app.buttons[id]
        XCTAssertTrue(element.existsOrWait(timeout: id == "chat-connect" ? 18 : 8), id, file: file, line: line)
        return element
    }

    @MainActor
    func element(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        if id == "chat-composer" || id == "worker-composer" { return app.textViews[id] }
        return app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    func expect(_ element: XCUIElement, _ predicate: NSPredicate, timeout: TimeInterval = 8,
                file: StaticString = #filePath, line: UInt = #line) {
        // XCTest waits a second before its first predicate probe. Check
        // already mounted controls immediately, retaining the same predicate
        // and waiter for transitions and for controls still being created.
        func satisfied() -> Bool {
            if element.exists && predicate.evaluate(with: element) { return true }
            let ready = XCTNSPredicateExpectation(predicate: predicate, object: element)
            return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
        }
        XCTAssertTrue(satisfied(), predicate.predicateFormat, file: file, line: line)
    }

    @MainActor
    func setUpLater(_ app: XCUIApplication) throws {
        let later = app.windows["Multplx"].buttons["provider-setup-later"]
        try requireSetup(later.existsOrWait(timeout: 8), "Missing Set up later")
        try requireSetup(later.isEnabled && later.isHittable, "Set up later is unavailable")
        try requireSetup(ownsForeground(app), "Lost foreground before deferring setup")
        later.click()
        try requireSetup(later.waitForNonExistence(timeout: 8), "Setup did not dismiss")
        try requireSetup(element("chat-composer", app).existsOrWait(timeout: 8), "Missing editor after Set up later")
        try requireSetup(!element("workspace-first-setup", app).exists, "First-use setup remained open")
        try requireSetup(!element("home-provider-review", app).exists, "Deferred provider review remained open")
    }

    @MainActor
    func homeProviderAction(_ app: XCUIApplication) throws -> XCUIElement {
        let window = app.windows["Multplx"]
        let action = window.buttons["home-provider-setup"]
        try requireSetup(action.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing provider action on Home")
        let label = action.label.isEmpty ? action.title : action.label
        XCTAssertTrue(["Connect provider", "Review provider"].contains(label))
        let dock = element("orbit-home-chat", app)
        let frame = action.frame
        try requireSetup(action.isEnabled && !frame.isEmpty && window.frame.contains(frame) && dock.frame.contains(frame),
                         "Provider action clipped in the Home dock")
        XCTAssertLessThanOrEqual(frame.maxY, element("chat-composer", app).frame.minY)
        XCTAssertFalse(window.buttons["chat-connect"].exists)
        XCTAssertFalse(element("provider-setup-status", app).exists)
        XCTAssertFalse(element("provider-setup-detail", app).exists)
        XCTAssertFalse(element("provider-setup-diagnostics", app).exists)
        XCTAssertFalse(element("home-provider-review", app).exists)
        return action
    }

    @MainActor
    func openHomeProviderReview(_ app: XCUIApplication) throws {
        let action = try homeProviderAction(app)
        try requireSetup(ownsForeground(app), "Lost foreground before opening provider review")
        action.click()
        let review = element("home-provider-review", app)
        try requireSetup(review.existsOrWait(timeout: 8), "Missing provider review on Home")
        let window = app.windows["Multplx"]
        let later = window.buttons["provider-setup-later"]
        try requireSetup(later.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing review dismissal")
        XCTAssertTrue(window.frame.contains(review.frame))
        XCTAssertTrue(review.frame.contains(later.frame))
        XCTAssertFalse(action.exists)
        XCTAssertFalse(element("chat-composer", app).exists)
        XCTAssertFalse(element("chat-composer-send", app).exists)
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        XCTAssertFalse(window.sheets.firstMatch.exists)
    }

    @MainActor
    private func providerReview(_ app: XCUIApplication) throws -> XCUIElement {
        let welcome = element("workspace-first-setup", app)
        if welcome.exists { return welcome }
        let review = element("home-provider-review", app)
        if !review.exists { try openHomeProviderReview(app) }
        return review
    }

    @MainActor
    func codexOptions(_ app: XCUIApplication) throws -> XCUIElement {
        // The signed host-fixtures build cannot inspect a user's installation.
        // Wait for the passive no-match state. Never open an external installer.
        let window = app.windows["Multplx"]
        let panel = try providerReview(app)
        // AppKit can flatten a scroll view's accessibility children. Locate
        // controls in the window and verify each frame against the active card.
        let primary = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", "Installation instructions", "Installation instructions"))
        try requireSetup(primary.firstMatch.existsOrWait(timeout: 18), "Expected no detected installation")
        try requireSetup(primary.element.isEnabled, "Connect button disabled")
        XCTAssertFalse(window.buttons["provider-private-sign-in"].exists)
        let inlinePicker = window.descendants(matching: .any).matching(identifier: "provider-choose-cli")
        try requireSetup(!inlinePicker.firstMatch.exists, "Picker must be inside More options")
        let check = window.buttons["provider-check-again"]
        try requireSetup(check.existsOrWait(timeout: 8) && check.isEnabled, "Missing installation rescan")
        XCTAssertEqual(check.label.isEmpty ? check.title : check.label, "Check again")
        let menu = window.buttons["provider-more-options"]
        try requireSetup(menu.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing More options")
        for control in [primary.element, check, menu] {
            XCTAssertTrue(control.isHittable && panel.frame.contains(control.frame), "Clipped provider setup action")
        }
        XCTAssertTrue(menu.isEnabled)
        XCTAssertEqual(menu.label.isEmpty ? menu.title : menu.label, "More options")
        return menu
    }

    @MainActor
    func existingCodexAction(_ app: XCUIApplication) throws -> XCUIElement {
        let options = try codexOptions(app)
        try requireSetup(ownsForeground(app), "Setup lost foreground access")
        options.click()
        let choose = app.buttons["provider-choose-cli"]
        try requireSetup(choose.existsOrWait(timeout: 8), "Missing local CLI option")
        try requireSetup(choose.label == "Choose CLI…" || choose.title == "Choose CLI…",
                         "Unexpected CLI action")
        try requireSetup(choose.isEnabled && choose.isHittable, "Local CLI option unavailable")
        return choose
    }

    @MainActor
    func inspectCodexOptions(_ app: XCUIApplication) throws {
        let choose = try existingCodexAction(app)
        XCTAssertTrue(choose.isEnabled)
        try requireSetup(ownsForeground(app), "Setup menu lost foreground access")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(choose.waitForNonExistence(timeout: 5), "Menu remained open")
        XCTAssertFalse(app.windows["Multplx"].sheets.firstMatch.exists)
    }

    @MainActor
    func chooseExistingCodex(_ app: XCUIApplication) throws {
        try existingCodexAction(app).click()
        try chooseSettingsItem("codex", in: settingsRoot() + "/.host-e2e", app: app)
    }

    @MainActor
    func acceptCodex(_ app: XCUIApplication, action: String = "Connect Codex") async throws {
        // The action identifier is shared with installation help and rescans.
        // Do not follow a link or click through a changed account action.
        let window = app.windows["Multplx"]
        let panel = try providerReview(app)
        let connect = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", action, action)).element
        try requireSetup(connect.existsOrWait(timeout: 18), "Missing reviewed account action " + action)
        if !connect.isEnabled || !connect.isHittable {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true AND hittable == true"),
                                                  object: connect)
            try requireSetup(XCTWaiter.wait(for: [ready], timeout: 5) == .completed, "Account action is unavailable")
        }
        try requireSetup(connect.isEnabled && connect.isHittable, "Account action is unavailable")
        let terms = try providerNotice(in: window, above: connect, panel: panel)
        try requireSetup(terms.contains("CLI account, settings and integrations") &&
                         terms.contains("existing billing settings") && terms.contains("hooks can run commands"),
                         "Missing CLI, billing or hook consent")
        XCTAssertTrue(panel.frame.contains(connect.frame))
        XCTAssertFalse(window.buttons["provider-private-sign-in"].exists)
        XCTAssertFalse(window.buttons["provider-open-login"].exists)
        try await waitForEvent("account/read")
        let before = try await observed([])
        XCTAssertFalse(before.contains { ["account/login/start", "account/logout", "thread/start"].contains($0.name) })
        try requireSetup(ownsForeground(app), "Lost foreground before account consent")
        connect.click()
    }

    @MainActor
    func connect(_ app: XCUIApplication, chooseFile: Bool = false) async throws {
        if chooseFile { try chooseExistingCodex(app) }
        try await acceptCodex(app)
        try await chooseCurrentModel(app)
    }

    @MainActor
    func chooseCurrentModel(_ app: XCUIApplication) async throws {
        let window = app.windows["Multplx"]
        // Fresh verified previews deliberately omit the identity row.
        // The card itself must dismiss before checking transient status.
        let welcome = element("workspace-first-setup", app)
        try requireSetup(!welcome.exists || welcome.waitForNonExistence(timeout: 12), "First-use setup is still pending")
        let review = element("home-provider-review", app)
        try requireSetup(!review.exists || review.waitForNonExistence(timeout: 12), "Home provider review is still pending")
        let setup = element("provider-setup-status", app)
        try requireSetup(!setup.exists || setup.waitForNonExistence(timeout: 12), "Provider setup is still pending")
        try requireSetup(!window.buttons["provider-cancel"].exists, "Sign-in is pending")
        try requireSetup(element("chat-composer", app).existsOrWait(timeout: 8), "Missing editor after connection")
        try requireSetup(!element("workspace-first-setup", app).exists, "Connected workspace still shows setup")
        let settings = window.buttons["workspace-setup"]
        try requireSetup(settings.existsOrWait(timeout: 8), "Missing model settings")
        guard ownsForeground(app) else { throw SetupFailure.lostForegroundOpeningModels }
        settings.click()
        // A failed assertion can interrupt an async XCTest and resume it
        // after teardown. Unwind before trying any Settings navigation.
        guard element("settings-window", app).existsOrWait(timeout: 5) else {
            throw SetupFailure.missingSettingsWindow
        }
        guard ownsForeground(app) else { throw SetupFailure.lostForegroundOpeningModels }
        selectSettings("settings-models", in: app)
        let sheet = settingsWindow(app)
        let verified = sheet.buttons.matching(identifier: "models-details-codex")
            .matching(NSPredicate(format: "value CONTAINS %@", "Connected")).firstMatch
        try requireSetup(verified.existsOrWait(timeout: 12), "Controlled account not connected")
        let row = sheet.buttons["models-edit-current"]
        try requireSetup(row.existsOrWait(timeout: 8), "Missing current model")
        revealSettingsControl(row, in: sheet)
        try requireSetup(ownsForeground(app), "Lost foreground before choosing current model")
        row.click()
        let picker = window.sheets.firstMatch
        let model = picker.buttons["models-choice-codex-fixture"]
        try requireSetup(model.existsOrWait(timeout: 5) && model.isEnabled, "Missing available fixture model")
        for provider in ["claude", "cursor"] {
            try requireSetup(!picker.descendants(matching: .any)["models-unavailable-" + provider].exists,
                             "Disconnected provider should not appear in the model editor")
            let choices = picker.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND enabled == true",
                                                              "models-choice-" + provider + "-"))
            try requireSetup(choices.count == 0, "Unavailable provider offered selectable models")
        }
        model.click()
        let save = window.buttons["models-save"]
        try requireSetup(save.existsOrWait(timeout: 8), "Missing model save button")
        save.click()
        try requireSetup(save.waitForNonExistence(timeout: 8), "Model editor remained open")
        try requireSetup(row.existsOrWait(timeout: 8), "Current model row disappeared")
        // A different provider, an account review or a similarly named
        // model must not satisfy setup. An effort can follow the model.
        let saved = (row.value as? String)?.components(separatedBy: " · ") ?? []
        try requireSetup(saved.prefix(2).elementsEqual(["Codex", "fixture"]), "Codex fixture model was not saved")
        closeSheet(app, "Done")
        try requireSetup(window.textViews["chat-composer"].existsOrWait(timeout: 5), "Editor did not return")
        let composerModel = element("chat-composer-model", app)
        try requireSetup(composerModel.existsOrWait(timeout: 5) && composerModel.value as? String == "fixture",
                         "Home did not reflect the selected model")
        try await observed([])
    }

    @MainActor
    func mode(_ mode: String, in app: XCUIApplication, recipient: String? = nil) {
        if recipient != nil {
            button("graph-message-recipient", app).click()
            button("Agent settings", app).click()
        } else {
            app.typeKey(",", modifierFlags: .command)
        }
        selectSettings("settings-chat", in: app)
        let settings = settingsWindow(app)
        if recipient == "Orchestrator" {
            // The main transcript uses Current conversation. Only a worker has a named override.
            expect(settings.buttons["chat-setting-model"], NSPredicate(format: "value == %@", "Codex · fixture"))
            XCTAssertFalse(settings.descendants(matching: .any)["chat-setting-recipient"].exists)
        } else if let recipient {
            let name = settings.staticTexts["chat-setting-recipient"]
            XCTAssertTrue(name.existsOrWait(timeout: 5))
            XCTAssertTrue(name.label == recipient || name.value as? String == recipient)
        }
        let choice = button("settings-busy-" + mode, app)
        revealSettingsControl(choice, in: settings)
        choice.click()
        XCTAssertTrue(choice.isSelected)
        closeSheet(app, "Done")
        if let recipient { transcript(app, recipient: recipient) }
    }

    @MainActor
    func draft(_ text: String, in app: XCUIApplication, worker: Bool = false) {
        let editor = element(worker ? "worker-composer" : "chat-composer", app)
        XCTAssertTrue(editor.existsOrWait(timeout: 8))
        guard editor.isHittable || editor.wait(for: \.isHittable, toEqual: true, timeout: 8),
              ownsForeground(app) else {
            XCTFail("The composer did not become interactive in the foreground")
            return
        }
        editor.click()
        XCTAssertTrue(ownsForeground(app), "The test app lost foreground access before typing")
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(text)
        XCTAssertEqual(editor.value as? String, text)
    }

    @MainActor
    func send(_ text: String, in app: XCUIApplication, worker: Bool = false,
              as label: String = "Send", enter: Bool = false) {
        draft(text, in: app, worker: worker)
        let id = worker ? "worker-composer" : "chat-composer"
        let send = button(id + "-send", app)
        expect(send, NSPredicate(format: "enabled == true AND label == %@", label))
        if enter { element(id, app).typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: []) }
        else { send.click() }
        expect(element(id, app), NSPredicate(format: "value == %@", ""))
    }

    @MainActor
    func received(_ text: String, in app: XCUIApplication, timeout: TimeInterval = 12,
                  file: StaticString = #filePath, line: UInt = #line) throws {
        try requireSetup(message("Received: " + text, in: app).existsOrWait(timeout: timeout),
                         "Missing controlled reply", file: file, line: line)
    }

    @MainActor
    func selectWorker(_ name: String, in app: XCUIApplication) {
        if element("agent-window", app).exists { closeSheet(app) }
        find(app, name: name)
        let matches = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "orbit-open-", name))
        XCTAssertTrue(matches.firstMatch.existsOrWait(timeout: 12), name)
        XCTAssertEqual(matches.count, 1, name)
        matches.element.click()
        transcript(app, recipient: name)
    }

    @MainActor
    func noAgentTerminal(_ app: XCUIApplication) {
        let removed = ["chat-console", "worker-console", "agent-tab-console", "console-terminal",
                       "slash-command-menu", "agent-tab-browser", "agent-tab-results", "agent-tab-activity",
                       "agent-tab-details", "workspace-terminal", "workspace-browser", "terminal-view",
                       "companion.browser.address", "settings-shortcut-terminal", "settings-shortcut-browser",
                       "history-browse", "history-import-open"]
        let unexpected = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", removed as NSArray))
        XCTAssertFalse(unexpected.firstMatch.exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(
            format: "label MATCHES[c] %@", ".*(agent terminal|provider console|terminal for|open console).*"
        )).firstMatch.exists)
    }
}

extension WorkspaceUITestCase {
    // Codex requires a loaded source for thread/sample. In the fixture each
    // peer has a distinct turn key, including peers that only load a snapshot.
    func assertPredictionLoad(_ events: [Event], worker: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let loads = events.filter { $0.name == "thread/resume" }
        XCTAssertEqual(loads.map(\.session), [worker], file: file, line: line)
        guard let load = loads.first else { return }
        let peer = events.filter { $0.turn == load.turn }
        let actions = ["thread/resume", "thread/sample", "turn/start", "turn/interrupt", "input"]
        XCTAssertEqual(peer.filter { actions.contains($0.name) }.map(\.name),
                       ["thread/resume", "thread/sample"], file: file, line: line)
        XCTAssertEqual(peer.first { $0.name == "thread/sample" }?.session, worker, file: file, line: line)
    }

    func waitForEvent(_ name: String, count: Int = 1, file: StaticString = #filePath,
                      line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        repeat {
            if try await peer().filter({ $0.name == name }).count >= count { return }
            try await Task.sleep(for: .milliseconds(80))
        } while ContinuousClock.now < deadline
        XCTFail("Peer did not receive \(name) × \(count)", file: file, line: line)
        throw SetupFailure.unmetPrerequisite
    }
}
