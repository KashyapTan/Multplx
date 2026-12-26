import AppKit
import Foundation
import XCTest

final class MultplxUITests: WorkspaceUITestCase {
    private let checkoutTitle = "Add invoice payment to checkout"
    private let checkoutQuestion = "Should customers need approval for invoices over $5,000, or should all invoice payments use the same approval policy?"

    @MainActor
    func testZoomAndToggleGraphBranch() async throws {
        let app = try await launch(demo: true)
        let graph = element("orbit-graph", app)
        XCTAssertTrue(graph.existsOrWait(timeout: 10))
        let zoom = try XCTUnwrap(graph.value as? String)
        XCTAssertEqual(zoom, "100%")
        let root = graph.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        root.hover()
        root.click(forDuration: 0.15, thenDragTo: root.withOffset(CGVector(dx: 30, dy: 12)))
        XCTAssertFalse(app.sheets.firstMatch.exists)
        app.typeKey("=", modifierFlags: [])
        expect(graph, NSPredicate(format: "value != %@", zoom))
        let enlarged = try XCTUnwrap(graph.value as? String)
        XCTAssertEqual(enlarged, "117%")
        app.typeKey("-", modifierFlags: [])
        expect(graph, NSPredicate(format: "value == %@", zoom))
        app.typeKey("=", modifierFlags: [])
        expect(graph, NSPredicate(format: "value == %@", enlarged))
        button("workspace-recenter", app).click()
        expect(graph, NSPredicate(format: "value == %@", zoom))

        let checkout = checkoutNode(in: app)
        XCTAssertEqual(graph.label, "Agent hierarchy")
        XCTAssertTrue(graph.frame.contains(checkout.frame))
        let branchID = "agent-branch-/sample/Multplx#task:commerce"
        let branch = app.buttons[branchID]
        let bodies = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "orbit-node-"))
        let count = bodies.count
        XCTAssertTrue(checkout.exists)
        find(app, name: "Commerce rollout")
        XCTAssertTrue(branch.isHittable)
        XCTAssertEqual(branch.label, "Collapse branch")
        let branchFrame = branch.frame
        branch.click()
        expect(branch, NSPredicate(format: "label == %@", "Expand branch"))
        XCTAssertEqual(branch.frame.midX, branchFrame.midX, accuracy: 1)
        XCTAssertEqual(branch.frame.midY, branchFrame.midY, accuracy: 1)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(checkout.waitForNonExistence(timeout: 5))
        XCTAssertEqual(bodies.count, count - 2)
        find(app, name: "Commerce rollout")
        branch.click()
        expect(branch, NSPredicate(format: "label == %@", "Collapse branch"))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(checkout.existsOrWait(timeout: 5))
        XCTAssertEqual(bodies.count, count)
    }

    @MainActor
    func testOrbitFocusCentersTheSelectedTaskAndRecenterRestoresTheGraph() async throws {
        let app = try await launch(demo: true)
        let checkout = checkoutNode(in: app)
        XCTAssertTrue(checkout.existsOrWait(timeout: 10))
        find(app, name: "Commerce rollout")
        button("orbit-scope-/sample/Multplx#task:commerce", app).click()
        XCTAssertTrue(button("Show full graph", app).isHittable)
        XCTAssertFalse(app.buttons["orbit-node-/sample/Multplx#task:library"].exists)
        XCTAssertTrue(checkout.exists)
        find(app, name: "invoice payment")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To " + checkoutTitle))
        closeSheet(app, "Center this agent")
        let center = element("orbit-graph", app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.hover()
        center.click()
        button("agent-tab-tasks", app).click()
        XCTAssertTrue(button("Open task details", app).exists)
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        closeSheet(app)
        app.typeKey("0", modifierFlags: [.option, .command])
        XCTAssertTrue(app.buttons["Show full graph"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(button("orbit-node-/sample/Multplx#task:library", app).exists)
        center.click()
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To Orchestrator"))
    }

    @MainActor
    func testOpenTaskDetailsFromGraph() async throws {
        let app = try await launch(demo: true)
        let checkout = checkoutNode(in: app)
        XCTAssertTrue(checkout.existsOrWait(timeout: 5))
        assertCenteredNavigation(in: app)
        find(app, name: "invoice payment")
        button("orbit-open-/sample/Commerce#task:checkout", app).click()

        let details = app.buttons["agent-tab-details"]
        XCTAssertTrue(details.existsOrWait(timeout: 5))
        details.click()
        for label in ["Copy project path", "Copy workspace path"] {
            let copy = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
            XCTAssertTrue(copy.existsOrWait(timeout: 3))
        }
        XCTAssertFalse(app.staticTexts["/sample/Projects/Commerce"].exists)
        XCTAssertFalse(app.staticTexts["/sample/Multplx"].exists)
        let taskTab = app.buttons["agent-tab-tasks"]
        XCTAssertTrue(taskTab.existsOrWait(timeout: 5))
        taskTab.click()
        let openDetails = app.buttons["Open task details"]
        XCTAssertTrue(openDetails.existsOrWait(timeout: 5))
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        app.buttons["Close details"].click()
        XCTAssertTrue(openDetails.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts[checkoutQuestion].exists)
        find(app, name: "invoice payment")
        button("orbit-open-/sample/Commerce#task:checkout", app).click()
        XCTAssertTrue(taskTab.existsOrWait(timeout: 5))
        taskTab.click()
        XCTAssertTrue(openDetails.existsOrWait(timeout: 5))
        openDetails.click()
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.existsOrWait(timeout: 5))
        checkSheet(app)
        XCTAssertTrue(app.staticTexts[checkoutTitle].exists)
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        XCTAssertFalse(element("orbit-graph", app).exists)
        let answer = app.buttons["Answer in conversation"]
        XCTAssertTrue(answer.exists)
        XCTAssertFalse(answer.isEnabled)
        XCTAssertFalse(app.buttons["task-message-agent"].isEnabled)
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
        XCTAssertTrue(unrelated.exists)
        search.click()
        search.typeText("Accepted brief")
        XCTAssertTrue(checkout.exists)
        XCTAssertFalse(unrelated.exists)
        XCTAssertTrue(app.staticTexts[checkoutTitle].exists)
        app.buttons["Clear search"].click()
        XCTAssertTrue(unrelated.existsOrWait(timeout: 5))

        app.buttons["Browse artifacts"].click()
        let brief = app.buttons["artifact-result-/artifact/data/checkout/brief.md"]
        XCTAssertTrue(brief.existsOrWait(timeout: 5))
        brief.click()
        let contents = app.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@", "Keep the current purchase flow usable while introducing explicit invoice payment."
        )).firstMatch
        XCTAssertTrue(contents.existsOrWait(timeout: 5))
        let workspace = app.windows["Multplx"]
        // The parent Tasks sheet also contains the preview's controls. Scope
        // to its nested reader and keep the query valid in both viewing modes.
        let tasks = workspace.sheets.firstMatch
        let reader = tasks.sheets.containing(.button, identifier: "Close preview").element
        try requireSetup(reader.existsOrWait(timeout: 5), "Missing artifact preview")
        try requirePathControl("Copy artifact path", in: reader)
        assertDetailsHidden(["/sample/Commerce/", "/artifact/data/"], in: reader)
        let previewSize = reader.frame.size
        let bounds = workspace.frame.size
        XCTAssertTrue((0.70...0.90).contains(previewSize.width / bounds.width))
        XCTAssertTrue((0.70...0.90).contains(previewSize.height / bounds.height))
        reader.buttons["View source"].click()
        let raw = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "# Checkout task")).firstMatch
        XCTAssertTrue(raw.existsOrWait(timeout: 4))
        XCTAssertEqual(reader.frame.size, previewSize)
        XCTAssertTrue(reader.buttons["Done"].isHittable)
        reader.buttons["Done"].click()
        try requireSetup(reader.waitForNonExistence(timeout: 5), "Preview remained open")
        XCTAssertTrue(tasks.exists)
        XCTAssertFalse(contents.exists)

        app.buttons["task-project-picker"].click()
        let studio = app.buttons["task-project-studio"]
        XCTAssertTrue(studio.existsOrWait(timeout: 5))
        studio.click()
        XCTAssertTrue(unrelated.exists)
        XCTAssertFalse(checkout.exists)
        let archived = app.buttons["task-row-/sample/Multplx#task:docs"]
        XCTAssertFalse(archived.exists)
        let heading = app.descendants(matching: .any).matching(identifier: "task-history-heading").firstMatch
        XCTAssertTrue(heading.exists)
        heading.click()
        XCTAssertTrue(archived.existsOrWait(timeout: 5))
        archived.click()
        XCTAssertTrue(app.staticTexts["Document local setup"].exists)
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
        XCTAssertFalse(window.buttons["task-message-agent"].isEnabled)
        let history = window.descendants(matching: .any).matching(identifier: "task-history-heading").firstMatch
        history.click()
        XCTAssertTrue(archived.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.buttons["task-row-/sample/Commerce#task:checkout"].isSelected)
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
        XCTAssertLessThan(tile.frame.maxX, editor.frame.minX)
        XCTAssertGreaterThan(tile.frame.midY, app.windows["Multplx"].frame.midY)
        for (left, top) in [(true, true), (false, true), (true, false), (false, false)] {
            let start = tile.frame
            let corner = tile.coordinate(withNormalizedOffset: CGVector(dx: left ? 0 : 1, dy: top ? 0 : 1))
                .withOffset(CGVector(dx: left ? 6 : -6, dy: top ? 6 : -6))
            let end = corner.withOffset(CGVector(dx: left ? 12 : -12, dy: top ? 12 : -12))
            corner.click(forDuration: 0.2, thenDragTo: end)
            let next = tile.frame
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
        XCTAssertTrue(element("provider-setup-status", app).existsOrWait(timeout: 8))
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        XCTAssertFalse(app.buttons["provider-setup-later"].exists)
        try inspectCodexOptions(app)
        let afterRestart = try await peer()
        XCTAssertTrue(afterRestart.isEmpty)
        draft("Keep this draft", in: app)
        app.typeKey(",", modifierFlags: .command)
        button("settings-graph", app).click()
        let pause = element("settings-graph-pause", app)
        XCTAssertTrue(pause.existsOrWait(timeout: 5))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertFalse(pause.isEnabled)
        } else {
            let initial = try XCTUnwrap(pause.value as? NSNumber)
            pause.click()
            XCTAssertNotEqual(pause.value as? NSNumber, initial)
            pause.click()
            XCTAssertEqual(pause.value as? NSNumber, initial)
        }
        button("settings-graph-reset", app).click()
        let sheet = app.windows["Multplx"].sheets.firstMatch
        button("settings-widgets", app).click()
        for (id, expected) in [("tasks", true), ("dependencies", false)] {
            let toggle = element("widget-enable-" + id, app)
            XCTAssertTrue(toggle.existsOrWait(timeout: 5))
            XCTAssertEqual(try XCTUnwrap(toggle.value as? NSNumber, id).boolValue, expected, id)
        }
        let preferences = sheet.buttons["settings-bell"]
        revealSettingsControl(preferences, in: sheet, paneAnchor: "settings-widgets")
        preferences.click()
        let notifications = app.descendants(matching: .any).matching(identifier: "notification-preference").firstMatch
        XCTAssertTrue(notifications.existsOrWait(timeout: 5))
        XCTAssertTrue(notifications.isEnabled)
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
        let sheet = window.sheets.firstMatch
        let models = sheet.buttons["settings-models"]
        XCTAssertTrue(models.existsOrWait(timeout: 5))
        models.click()
        for role in ["worker", "researcher"] {
            let edit = sheet.buttons["models-edit-" + role]
            XCTAssertTrue(edit.existsOrWait(timeout: 10))
            let previous = try XCTUnwrap(edit.value as? String)
            edit.click()
            let cancel = app.buttons["models-cancel"]
            XCTAssertTrue(cancel.existsOrWait(timeout: 5))
            cancel.click()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
            XCTAssertEqual(edit.value as? String, previous)
        }

        app.typeKey("2", modifierFlags: [.option, .command])
        XCTAssertTrue(app.staticTexts["Keep active work running after Quit"].existsOrWait(timeout: 5))
        button("settings-usage", app).click()
        let week = sheet.buttons["usage-period-7"]
        XCTAssertTrue(week.existsOrWait(timeout: 10))
        week.click()
        XCTAssertTrue(sheet.staticTexts["No activity recorded in the last 7 days."].existsOrWait(timeout: 5))

        sheet.buttons["settings-mcp"].click()
        let add = sheet.buttons["mcp-add"]
        XCTAssertTrue(add.existsOrWait(timeout: 5))
        add.click()
        let name = sheet.textFields["mcp-name"]
        XCTAssertTrue(name.existsOrWait(timeout: 5))
        name.click()
        name.typeText("sample-server")
        XCTAssertEqual(name.value as? String, "sample-server")
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(name.waitForNonExistence(timeout: 5))
        add.click()
        XCTAssertTrue(name.existsOrWait(timeout: 5))
        XCTAssertNotEqual(name.value as? String, "sample-server")
        sheet.buttons["Cancel"].click()

        sheet.buttons["settings-skills"].click()
        XCTAssertTrue(sheet.buttons["skills-add"].existsOrWait(timeout: 10))
        XCTAssertTrue(sheet.textFields["skills-search"].existsOrWait(timeout: 10))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Keep this draft")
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
        XCTAssertTrue(accepted.existsOrWait(timeout: 5))
        XCTAssertTrue(message(request, in: app).exists)
        XCTAssertEqual(composer.value as? String, "")
        try await observed([])
        try await peer("release-ready")

        let reply = message("Received: " + request, in: app)
        try requireSetup(reply.existsOrWait(timeout: 10), "Missing streamed reply")
        XCTAssertTrue(accepted.waitForNonExistence(timeout: 5))
        try await observed([request])
        let expand = button("chat-message-expand", app)
        XCTAssertEqual(expand.value as? String, "Collapsed")
        XCTAssertEqual(expand.label, "Expand prompt")
        XCTAssertEqual(message(request, in: app).value as? String, "Collapsed")
        expand.click()
        XCTAssertEqual(element("chat-message-full", app).value as? String, request)
        expand.click()
        XCTAssertFalse(element("chat-message-full", app).exists)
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
        let finder = button("workspace-find-agent", app)
        let centered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(inbox.frame.midX - window.frame.midX) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [centered], timeout: 5), .completed)
        XCTAssertEqual(window.buttons.matching(identifier: "orbit-inbox-button").count, 1)
        XCTAssertEqual(inbox.label, "Inbox")
        XCTAssertTrue(inbox.isHittable)
        XCTAssertEqual(finder.frame.midY, inbox.frame.midY, accuracy: 2)
        XCTAssertLessThan(finder.frame.maxX, inbox.frame.minX)
        XCTAssertGreaterThan(button("workspace-recenter", app).frame.minX, inbox.frame.maxX)
        XCTAssertFalse(window.buttons["workspace-tab-chat"].exists)
        XCTAssertFalse(window.buttons["workspace-activity"].exists)
    }

    @MainActor
    func checkSheet(_ app: XCUIApplication) {
        let window = app.windows["Multplx"]
        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.existsOrWait(timeout: 5))
        XCTAssertEqual(sheet.frame.midX, window.frame.midX, accuracy: 3)
        XCTAssertEqual(sheet.frame.width / window.frame.width, 0.92, accuracy: 0.025)
        XCTAssertEqual(sheet.frame.height / window.frame.height, 0.92, accuracy: 0.065)
        XCTAssertFalse(window.buttons["workspace-setup"].exists)
    }

    @MainActor
    func browserLink(_ name: String, in app: XCUIApplication, timeout: TimeInterval = 5) throws -> XCUIElement {
        // WebKit can expose an anchor's name on its child text. Require
        // a link in the current browser sheet in either representation.
        let links = app.windows["Multplx"].sheets.firstMatch.links
        let text = NSPredicate(format: "identifier == %@ OR label == %@ OR title == %@ OR value == %@",
                               name, name, name, name)
        let named = links.matching(text).firstMatch
        let containing = links.containing(text).firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            named.exists || containing.exists
        }, object: nil)
        let found = XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
        return try XCTUnwrap(found ? (named.exists ? named : containing) : nil, "Missing browser link \(name)")
    }

    @MainActor
    func closeSheet(_ app: XCUIApplication, _ action: String = "Close details") {
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let close = sheet.buttons[action]
        XCTAssertTrue(close.existsOrWait(timeout: 5), action)
        close.click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func transcript(_ app: XCUIApplication, recipient: String) {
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
    func inspectTask(_ app: XCUIApplication) {
        button("agent-tab-tasks", app).click()
        button("Open task details", app).click()
        XCTAssertTrue(app.textFields["task-search"].existsOrWait(timeout: 5))
    }

    @MainActor
    func models(_ app: XCUIApplication) {
        button("workspace-setup", app).click()
        button("settings-models", app).click()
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
        XCTAssertTrue(category.value as? String == "All" || category.title == "All")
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
    func inboxDetail(_ app: XCUIApplication, control: String = "orbit-inbox-detail-close",
                     file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let list = app.windows["Multplx"].sheets.firstMatch
        let child = list.sheets.containing(.button, identifier: control).element
        XCTAssertTrue(child.existsOrWait(timeout: 8), "Expected a second Inbox sheet", file: file, line: line)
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
        XCTAssertTrue(picker.value as? String == category || picker.title == category, file: file, line: line)
    }

    // Settings uses a separate scroll view for navigation. Scroll only the pane
    // containing this control, and check the actual hit target on a compact display.
    @MainActor
    func revealSettingsControl(_ button: XCUIElement, in sheet: XCUIElement, paneAnchor: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(button.existsOrWait(timeout: 5), file: file, line: line)
        // A clipped button under a fixed header can still report isHittable.
        // Never click it through a different control in that header.
        let pane = sheet.scrollViews.containing(.button, identifier: paneAnchor).firstMatch
        XCTAssertTrue(pane.exists, file: file, line: line)
        for _ in 0..<6 where !pane.frame.contains(button.frame) {
            pane.scroll(byDeltaX: 0, deltaY: button.frame.midY < pane.frame.midY ? 170 : -170)
        }
        XCTAssertTrue(pane.frame.contains(button.frame), file: file, line: line)
        XCTAssertTrue(button.isHittable, file: file, line: line)
    }

    private enum SetupFailure: Error { case unmetPrerequisite }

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
    func requirePathControl(_ label: String, in container: XCUIElement,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let copy = container.buttons.matching(identifier: "copy-path")
            .matching(NSPredicate(format: "label == %@", label)).firstMatch
        try requireSetup(copy.existsOrWait(timeout: 5) && copy.isEnabled, "Missing " + label, file: file, line: line)
    }

    @MainActor
    func assertDetailsHidden(_ fragments: [String], in container: XCUIElement,
                             file: StaticString = #filePath, line: UInt = #line) {
        // Match the unique directory component even if the system resolves /tmp
        // to /private/tmp. Identifiers may contain routes and are not UI text.
        let hidden = NSCompoundPredicate(orPredicateWithSubpredicates: ([caseDirectory] + fragments).map {
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR title CONTAINS %@", $0, $0, $0)
        })
        XCTAssertFalse(container.staticTexts.matching(hidden).firstMatch.exists,
                       "Unexpected details in text", file: file, line: line)
        XCTAssertFalse(container.buttons.matching(hidden).firstMatch.exists,
                       "Unexpected details in a control", file: file, line: line)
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
        let data = try await fixtureRequest(command)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]]).map(Event.init)
    }

    func fixtureRequest(_ command: String) async throws -> Data {
        var url = URLComponents()
        url.scheme = "http"
        url.host = "127.0.0.1"
        url.port = try XCTUnwrap(Int(fixtureValue("FixturePort")))
        url.path = try "/" + fixtureValue("FixtureToken") + "/" + caseDirectory + "/" + command
        var request = URLRequest(url: try XCTUnwrap(url.url), timeoutInterval: 10)
        request.httpMethod = "POST"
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
            "LLVM_PROFILE_FILE": fixture + "/profiles/app-%p-%c.profraw"
        ]
        if let dark { app.launchEnvironment["MX_UI_TEST_APPEARANCE"] = dark ? "dark" : "light" }
        addTeardownBlock { @MainActor in
            if app.state != .notRunning {
                let window = app.windows["Multplx"]
                if (self.testRun?.failureCount ?? 0) > 0, window.exists {
                    if self.ownsForeground(app) {
                        let screenshot = XCTAttachment(screenshot: window.screenshot())
                        screenshot.name = "Multplx window at failure"
                        screenshot.lifetime = .keepAlways
                        self.add(screenshot)
                    }
                    let snapshot = app.debugDescription
                    let events = try? await self.peer()
                    print(Self.failureSummary(snapshot, events: events?.map(\.name)))
                    let hierarchy = XCTAttachment(string: snapshot)
                    hierarchy.name = "Multplx accessibility hierarchy at failure"
                    hierarchy.lifetime = .keepAlways
                    self.add(hierarchy)
                }
                app.terminate()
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
        let controls = ["provider-setup", "provider-open-login", "chat-review-session",
                        "chat-check-delivery", "chat-resume", "chat-stop", "chat-prompt",
                        "taskCreation.open", "taskCreation.submit", "taskCreation.receipt"]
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
        later.click()
        try requireSetup(element("chat-composer", app).existsOrWait(timeout: 8), "Missing editor after Set up later")
        try requireSetup(!element("workspace-first-setup", app).exists, "First-use setup remained open")
    }

    @MainActor
    func codexOptions(_ app: XCUIApplication) throws -> XCUIElement {
        // The signed host-fixtures build cannot inspect a user's installation.
        // Wait for the passive no-match state. Never open an external installer.
        let window = app.windows["Multplx"]
        let primary = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", "Installation instructions", "Installation instructions"))
        try requireSetup(primary.firstMatch.existsOrWait(timeout: 18), "Expected no detected installation")
        try requireSetup(primary.element.isEnabled, "Connect button disabled")
        XCTAssertFalse(window.buttons["provider-private-sign-in"].exists)
        let inlinePicker = window.descendants(matching: .any).matching(identifier: "provider-choose-cli")
        try requireSetup(!inlinePicker.firstMatch.exists, "Picker must be inside More options")
        let check = window.links["provider-check-again"]
        try requireSetup(check.existsOrWait(timeout: 8) && check.isEnabled, "Missing installation rescan")
        XCTAssertEqual(check.label.isEmpty ? check.title : check.label, "Check again")
        let menu = window.menuButtons["provider-more-options"]
        try requireSetup(menu.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing More options")
        XCTAssertTrue(menu.isEnabled)
        XCTAssertEqual(menu.label.isEmpty ? menu.title : menu.label, "More options")
        return menu
    }

    @MainActor
    func existingCodexAction(_ app: XCUIApplication) throws -> XCUIElement {
        let options = try codexOptions(app)
        try requireSetup(ownsForeground(app), "Setup lost foreground access")
        options.click()
        let choose = app.menuItems.matching(NSPredicate(
            format: "identifier == %@ OR label == %@ OR title == %@",
            "provider-choose-cli", "Choose CLI…", "Choose CLI…")).firstMatch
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
        let connect = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", action, action)).element
        try requireSetup(connect.existsOrWait(timeout: 18), "Missing reviewed account action " + action)
        try requireSetup(connect.isEnabled && connect.isHittable, "Account action is unavailable")
        let terms = window.staticTexts.matching(identifier: "provider-setup-detail")
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                  "existing billing settings", "existing billing settings")).firstMatch
        try requireSetup(terms.exists, "Missing CLI and billing consent")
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
        let setup = element("provider-setup-status", app)
        try requireSetup(!setup.exists || setup.waitForNonExistence(timeout: 12), "Provider setup is still pending")
        try requireSetup(!window.buttons["provider-cancel"].exists, "Sign-in is pending")
        try requireSetup(element("chat-composer", app).existsOrWait(timeout: 8), "Missing editor after connection")
        try requireSetup(!element("workspace-first-setup", app).exists, "Connected workspace still shows setup")
        let settings = window.buttons["workspace-setup"]
        try requireSetup(settings.existsOrWait(timeout: 8), "Missing model settings")
        settings.click()
        let sheet = window.sheets.firstMatch
        let models = sheet.buttons["settings-models"]
        try requireSetup(models.existsOrWait(timeout: 8), "Missing model settings pane")
        models.click()
        let verified = sheet.buttons.matching(identifier: "models-provider-codex")
            .matching(NSPredicate(format: "label == %@", "Verify Codex")).firstMatch
        try requireSetup(verified.existsOrWait(timeout: 12), "Controlled account not connected")
        let row = sheet.buttons["models-edit-current"]
        try requireSetup(row.existsOrWait(timeout: 8), "Missing current model")
        row.click()
        let menu = element("models-provider", app)
        try requireSetup(menu.existsOrWait(timeout: 5), "Missing provider menu")
        menu.click()
        try requireSetup(app.menuItems["Codex"].existsOrWait(timeout: 5), "Missing Codex option")
        try requireSetup(app.menuItems["Codex"].isEnabled, "Codex option unavailable")
        try requireSetup(app.menuItems["Claude"].exists && !app.menuItems["Claude"].isEnabled, "Check Claude availability")
        try requireSetup(app.menuItems["Cursor"].exists && !app.menuItems["Cursor"].isEnabled, "Check Cursor availability")
        app.menuItems["Codex"].click()
        let model = element("models-model", app)
        try requireSetup(model.existsOrWait(timeout: 5), "Missing model menu")
        model.click()
        try requireSetup(app.menuItems["fixture"].existsOrWait(timeout: 5), "Missing fixture model")
        app.menuItems["fixture"].click()
        let save = window.buttons["models-save"]
        try requireSetup(save.existsOrWait(timeout: 8), "Missing model save button")
        save.click()
        try requireSetup(save.waitForNonExistence(timeout: 8), "Model editor remained open")
        try requireSetup(row.existsOrWait(timeout: 8), "Current model row disappeared")
        try requireSetup((row.value as? String)?.contains("fixture") == true, "Fixture model was not saved")
        sheet.buttons["Done"].click()
        try requireSetup(sheet.waitForNonExistence(timeout: 5), "Model settings remained open")
        try await observed([])
    }

    @MainActor
    func mode(_ mode: String, in app: XCUIApplication, recipient: String? = nil) {
        if let recipient {
            button("Agent settings", app).click()
            button("settings-chat", app).click()
            XCTAssertTrue(app.windows["Multplx"].sheets.staticTexts[recipient].existsOrWait(timeout: 5))
        } else {
            app.typeKey(",", modifierFlags: .command)
        }
        let choice = button("settings-busy-" + mode, app)
        choice.click()
        XCTAssertTrue(choice.isSelected)
        closeSheet(app, "Done")
        if let recipient {
            if recipient == "Orchestrator" { primary(app) }
            else { selectWorker(recipient, in: app) }
        }
    }

    @MainActor
    func draft(_ text: String, in app: XCUIApplication, worker: Bool = false) {
        let editor = element(worker ? "worker-composer" : "chat-composer", app)
        XCTAssertTrue(editor.existsOrWait(timeout: 8))
        XCTAssertTrue(ownsForeground(app), "The test app lost foreground access before editing")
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
        if app.windows["Multplx"].sheets.buttons["Close details"].exists { closeSheet(app) }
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
        for id in ["chat-console", "worker-console", "agent-tab-console", "console-terminal", "slash-command-menu"] {
            XCTAssertFalse(element(id, app).exists, id)
        }
        XCTAssertFalse(app.buttons.matching(NSPredicate(
            format: "label MATCHES[c] %@", ".*(agent terminal|provider console|terminal for|open console).*"
        )).firstMatch.exists)
    }
}

extension WorkspaceUITestCase {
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
