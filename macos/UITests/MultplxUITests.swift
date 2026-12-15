import AppKit
import Foundation
import XCTest

final class MultplxUITests: WorkspaceUITestCase {
    private let checkoutTitle = "Add invoice payment to checkout"
    private let checkoutQuestion = "Should customers need approval for invoices over $5,000, or should all invoice payments use the same approval policy?"

    @MainActor
    func testZoomAndToggleGraphBranch() async throws {
        let app = try await launch(demo: true)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 10))

        let zoom = app.staticTexts["graph-zoom-level"]
        XCTAssertTrue(zoom.waitForExistence(timeout: 5))
        let fittedZoom = try XCTUnwrap(zoom.value as? String)
        app.buttons["Zoom in"].click()
        let increased = try XCTUnwrap(zoom.value as? String)
        XCTAssertNotEqual(increased, fittedZoom)
        app.buttons["Zoom out"].click()
        XCTAssertNotEqual(try XCTUnwrap(zoom.value as? String), increased)
        app.buttons["Zoom in"].click()
        app.buttons["Fit hierarchy"].click()
        XCTAssertEqual(zoom.value as? String, fittedZoom)

        let checkout = checkoutNode(in: app)
        let branchID = "agent-branch-/sample/Multplx#task:commerce"
        let branch = app.buttons[branchID]
        XCTAssertTrue(checkout.isHittable)
        XCTAssertTrue(branch.isHittable)
        XCTAssertTrue(branch.label.hasPrefix("Collapse branch"))
        let branchFrame = branch.frame
        branch.click()
        XCTAssertFalse(checkout.exists)

        let expand = app.buttons.matching(identifier: branchID)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Expand branch (2 hidden)")).firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        XCTAssertEqual(expand.frame.midX, branchFrame.midX, accuracy: 1)
        XCTAssertEqual(expand.frame.midY, branchFrame.midY, accuracy: 1)
        expand.click()
        let collapse = app.buttons.matching(identifier: branchID)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Collapse branch")).firstMatch
        XCTAssertTrue(collapse.waitForExistence(timeout: 5))
        XCTAssertTrue(checkout.waitForExistence(timeout: 5))
    }

    @MainActor
    func testGraphOrbitKeepsTaskSelectionAndReturnsToFlat() async throws {
        let app = try await launch(demo: true)
        let checkout = checkoutNode(in: app)
        XCTAssertTrue(checkout.waitForExistence(timeout: 10))
        checkout.click()
        XCTAssertTrue(app.buttons["agent-tab-chat"].waitForExistence(timeout: 5))
        app.buttons["Center this agent"].click()
        XCTAssertTrue(app.buttons["Close details"].waitForNonExistence(timeout: 5))
        let toggle = app.buttons["graph-orbit-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        let unavailable = app.staticTexts["3D view unavailable"]
        if unavailable.waitForExistence(timeout: 2) {
            app.windows["Multplx"].sheets.buttons["OK"].click()
            XCTAssertTrue(checkout.waitForExistence(timeout: 5))
        } else {
            let reset = app.buttons["Reset orbit"]
            XCTAssertTrue(reset.waitForExistence(timeout: 5))
            app.buttons["Zoom in"].click()
            reset.click()
            app.typeKey("1", modifierFlags: .command)
            XCTAssertTrue(toggle.waitForNonExistence(timeout: 5))
            app.typeKey("2", modifierFlags: .command)
            XCTAssertTrue(reset.waitForExistence(timeout: 5))
            toggle.click()
            XCTAssertTrue(checkout.waitForExistence(timeout: 5))
        }
        XCTAssertTrue(checkout.isSelected)
        checkout.click()
        app.buttons["agent-tab-tasks"].click()
        XCTAssertTrue(app.buttons["Open task details"].exists)
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
    }

    @MainActor
    func testOpenTaskDetailsFromGraph() async throws {
        let app = try await launch(demo: true)
        let checkout = checkoutNode(in: app)
        XCTAssertTrue(checkout.waitForExistence(timeout: 5))
        assertCenteredNavigation(in: app)
        checkout.click()

        let details = app.buttons["agent-tab-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.click()
        for label in ["Copy project path", "Copy workspace path"] {
            let copy = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
            XCTAssertTrue(copy.waitForExistence(timeout: 3))
        }
        XCTAssertFalse(app.staticTexts["/sample/Projects/Commerce"].exists)
        XCTAssertFalse(app.staticTexts["/sample/Multplx"].exists)
        let taskTab = app.buttons["agent-tab-tasks"]
        XCTAssertTrue(taskTab.waitForExistence(timeout: 5))
        taskTab.click()
        let openDetails = app.buttons["Open task details"]
        XCTAssertTrue(openDetails.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        app.buttons["Close details"].click()
        XCTAssertTrue(openDetails.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts[checkoutQuestion].exists)
        checkout.click()
        XCTAssertTrue(taskTab.waitForExistence(timeout: 5))
        taskTab.click()
        XCTAssertTrue(openDetails.waitForExistence(timeout: 5))
        openDetails.click()
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        assertCenteredNavigation(in: app)
        XCTAssertTrue(app.staticTexts[checkoutTitle].exists)
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        XCTAssertFalse(app.staticTexts["Agent hierarchy"].exists)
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
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let checkout = app.buttons["task-row-/sample/Commerce#task:checkout"]
        let unrelated = app.buttons["task-row-/sample/Multplx#task:library"]
        XCTAssertTrue(unrelated.exists)
        search.click()
        search.typeText("Accepted brief")
        XCTAssertTrue(checkout.exists)
        XCTAssertFalse(unrelated.exists)
        XCTAssertTrue(app.staticTexts[checkoutTitle].exists)
        app.buttons["Clear search"].click()
        XCTAssertTrue(unrelated.waitForExistence(timeout: 5))

        app.buttons["Browse artifacts"].click()
        let brief = app.buttons["artifact-result-/artifact/data/checkout/brief.md"]
        XCTAssertTrue(brief.waitForExistence(timeout: 5))
        brief.click()
        let contents = app.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@", "Keep the current purchase flow usable while introducing explicit invoice payment."
        )).firstMatch
        XCTAssertTrue(contents.waitForExistence(timeout: 5))
        let workspace = app.windows["Multplx"]
        let reader = workspace.sheets.firstMatch
        XCTAssertTrue((0.70...0.90).contains(reader.frame.width / workspace.frame.width))
        XCTAssertTrue((0.70...0.90).contains(reader.frame.height / workspace.frame.height))
        let previewSize = reader.frame.size
        app.buttons["View source"].click()
        let raw = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "# Checkout task")).firstMatch
        XCTAssertTrue(raw.waitForExistence(timeout: 4))
        XCTAssertEqual(reader.frame.size, previewSize)
        XCTAssertTrue(reader.buttons["Done"].isHittable)
        app.buttons["Done"].click()
        XCTAssertFalse(contents.exists)

        app.buttons["task-project-picker"].click()
        let studio = app.buttons["task-project-studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 5))
        studio.click()
        XCTAssertTrue(unrelated.exists)
        XCTAssertFalse(checkout.exists)
        let archived = app.buttons["task-row-/sample/Multplx#task:docs"]
        XCTAssertFalse(archived.exists)
        let heading = app.descendants(matching: .any).matching(identifier: "task-history-heading").firstMatch
        XCTAssertTrue(heading.exists)
        heading.click()
        XCTAssertTrue(archived.waitForExistence(timeout: 5))
        archived.click()
        XCTAssertTrue(app.staticTexts["Document local setup"].exists)
    }

    @MainActor
    func testActivityOpensAnArchivedTaskOutsideTheSelectedProjectAndSearch() async throws {
        let app = try await launch(demo: true)
        let window = app.windows["Multplx"]
        window.buttons["workspace-tab-tasks"].click()
        let picker = window.buttons["task-project-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.click()
        let project = app.buttons["task-project-ops"]
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        project.click()
        let deploy = window.buttons["task-row-/sample/Multplx#task:deploy"]
        XCTAssertTrue(deploy.waitForExistence(timeout: 5))

        // The artifact catalog obeys project scope, even though another project has two files.
        window.buttons["Browse artifacts"].click()
        let searchArtifacts = app.textFields["artifact-search"]
        XCTAssertTrue(searchArtifacts.waitForExistence(timeout: 5))
        searchArtifacts.click()
        searchArtifacts.typeText("brief")
        let emptyCatalog = app.descendants(matching: .any).matching(identifier: "artifact-list-empty").firstMatch
        XCTAssertTrue(emptyCatalog.waitForExistence(timeout: 5))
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

        window.buttons["workspace-activity"].click()
        let activity = window.sheets.firstMatch
        XCTAssertTrue(activity.buttons["status-tab-completed"].waitForExistence(timeout: 5))
        activity.buttons["status-tab-completed"].click()
        let document = activity.buttons["status-task-/sample/Multplx#task:docs"]
        XCTAssertTrue(document.waitForExistence(timeout: 5))
        document.click()
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
        XCTAssertTrue(archived.waitForExistence(timeout: 5))
        XCTAssertTrue(archived.isSelected)
        XCTAssertTrue(window.buttons["task-row-/sample/Commerce#task:checkout"].exists)
        XCTAssertFalse(window.buttons["task-message-agent"].isEnabled)
        let history = window.descendants(matching: .any).matching(identifier: "task-history-heading").firstMatch
        history.click()
        XCTAssertTrue(archived.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.buttons["task-row-/sample/Commerce#task:checkout"].isSelected)
    }

    @MainActor
    func testSampleChatAndNotificationSettings() async throws {
        let app = try await launch(demo: true)
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Open Multplx normally to connect your conversation."].waitForExistence(timeout: 5))

        app.typeKey(",", modifierFlags: .command)
        let preferences = app.buttons["settings-bell"]
        XCTAssertTrue(preferences.waitForExistence(timeout: 5))
        preferences.click()
        let notifications = app.descendants(matching: .any).matching(identifier: "notification-preference").firstMatch
        XCTAssertTrue(notifications.waitForExistence(timeout: 5))
        XCTAssertTrue(notifications.isEnabled)
    }

    @MainActor
    func testSettingsSectionsKeepTheConversationDraftAndDiscardUnsubmittedChanges() async throws {
        let app = try await launch(profile: "settings")
        let window = app.windows["Multplx"]
        let composer = window.textViews["chat-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 20))
        composer.click()
        composer.typeText("Keep this draft")
        XCTAssertEqual(composer.value as? String, "Keep this draft")
        app.typeKey(",", modifierFlags: .command)
        let sheet = window.sheets.firstMatch
        let models = sheet.buttons["settings-models"]
        XCTAssertTrue(models.waitForExistence(timeout: 5))
        models.click()
        for role in ["worker", "researcher"] {
            let edit = sheet.buttons["models-edit-" + role]
            XCTAssertTrue(edit.waitForExistence(timeout: 10))
            let previous = try XCTUnwrap(edit.value as? String)
            edit.click()
            let cancel = app.buttons["models-cancel"]
            XCTAssertTrue(cancel.waitForExistence(timeout: 5))
            cancel.click()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
            XCTAssertEqual(edit.value as? String, previous)
        }

        app.typeKey("4", modifierFlags: [.option, .command])
        let week = sheet.buttons["usage-period-7"]
        XCTAssertTrue(week.waitForExistence(timeout: 10))
        week.click()
        XCTAssertTrue(sheet.staticTexts["No activity recorded in the last 7 days."].waitForExistence(timeout: 5))

        sheet.buttons["settings-mcp"].click()
        let add = sheet.buttons["mcp-add"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.click()
        let name = sheet.textFields["mcp-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("sample-server")
        XCTAssertEqual(name.value as? String, "sample-server")
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(name.waitForNonExistence(timeout: 5))
        add.click()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertNotEqual(name.value as? String, "sample-server")
        sheet.buttons["Cancel"].click()

        sheet.buttons["settings-skills"].click()
        XCTAssertTrue(sheet.buttons["skills-add"].waitForExistence(timeout: 10))
        XCTAssertTrue(sheet.textFields["skills-search"].waitForExistence(timeout: 10))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Keep this draft")
    }

    @MainActor
    func testSendMessageAndReadStreamedReply() async throws {
        let app = try await launch(demo: false, connectedChat: true)
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 20))
        app.typeKey("1", modifierFlags: .command)
        assertCenteredNavigation(in: app)
        let composer = app.textViews["chat-composer"]
        let send = app.windows["Multplx"].buttons["Send"]
        XCTAssertTrue(composer.exists)
        XCTAssertTrue(send.exists)
        XCTAssertFalse(send.isEnabled)

        let request = "Send from the Mac app"
        composer.click()
        composer.typeText(request)
        XCTAssertTrue(send.isEnabled)
        send.click()

        let reply = app.staticTexts["Received: " + request]
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        let expand = button("chat-message-expand", app)
        XCTAssertEqual(expand.value as? String, "Collapsed")
        XCTAssertEqual(expand.label, "Expand prompt, " + request)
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
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", checkoutTitle + ",")).firstMatch
    }
}

// Shared launch and composer checks often find the control on the first
// snapshot. XCTest's waitForExistence otherwise waits before its first probe.
private extension XCUIElement {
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
        let chat = app.buttons["workspace-tab-chat"]
        let agents = app.buttons["workspace-tab-agents"]
        let tasks = app.buttons["workspace-tab-tasks"]
        XCTAssertTrue(chat.exists && agents.exists && tasks.exists)

        // During startup and full-screen transitions AppKit can move the toolbar
        // between the two AX frame reads. Require it to settle at the window center.
        let window = app.windows["Multplx"]
        if abs(agents.frame.midX - window.frame.midX) > 2 {
            let centered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                abs(agents.frame.midX - window.frame.midX) <= 2
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [centered], timeout: 5), .completed)
        }
        let tabFrames = chat.frame.union(tasks.frame)
        XCTAssertEqual(tabFrames.midX, window.frame.midX, accuracy: 2)
        XCTAssertEqual(agents.frame.midX, tabFrames.midX, accuracy: 1)
        for side in [chat.frame, tasks.frame] {
            XCTAssertEqual(side.width, agents.frame.width, accuracy: 1)
            XCTAssertEqual(side.midY, agents.frame.midY, accuracy: 1)
        }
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
    private func requireSetup(_ predicate: @autoclosure () -> Bool, _ description: String,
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
        app.typeText(directory)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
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
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]]).map(Event.init)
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
                extraArguments: [String] = [], dark: Bool? = nil) async throws -> XCUIApplication {
        continueAfterFailure = false
        try await peer(profile)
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
                    let hierarchy = XCTAttachment(string: app.debugDescription)
                    hierarchy.name = "Multplx accessibility hierarchy at failure"
                    hierarchy.lifetime = .keepAlways
                    self.add(hierarchy)
                }
                app.terminate()
            }
        }
        app.launch()
        try requireSetup(app.windows["Multplx"].existsOrWait(timeout: 10), "Missing workspace window")
        if connectedChat { try await connect(app) }
        return app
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
        let ready = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: timeout), .completed,
                       predicate.predicateFormat, file: file, line: line)
    }

    @MainActor
    func chooseExistingCodex(_ app: XCUIApplication) throws {
        let connect = app.windows["Multplx"].buttons["chat-connect"]
        try requireSetup(connect.existsOrWait(timeout: 18), "Missing Connect button")
        try requireSetup(connect.isEnabled, "Connect button disabled")
        connect.click()
        try sheetButton("Choose Existing…", app).click()
        try chooseSettingsItem("codex", in: settingsRoot() + "/.host-e2e", app: app)
    }

    @MainActor
    func connect(_ app: XCUIApplication) async throws {
        try await observed([])
        try chooseExistingCodex(app)
        try await chooseCurrentModel(app)
    }

    @MainActor
    func chooseCurrentModel(_ app: XCUIApplication) async throws {
        let window = app.windows["Multplx"]
        try requireSetup(window.buttons["Cancel sign-in"].waitForNonExistence(timeout: 12), "Sign-in is pending")
        let settings = window.buttons["chat-model-settings"]
        try requireSetup(settings.existsOrWait(timeout: 8), "Missing model settings")
        settings.click()
        let sheet = window.sheets.firstMatch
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
    func mode(_ mode: String, in app: XCUIApplication) {
        app.typeKey(",", modifierFlags: .command)
        button("settings-panels-top-left", app).click()
        let choice = button("settings-busy-" + mode, app)
        choice.click()
        XCTAssertTrue(choice.isSelected)
        app.windows["Multplx"].sheets.firstMatch.buttons["Done"].click()
        XCTAssertTrue(app.windows["Multplx"].sheets.firstMatch.waitForNonExistence(timeout: 5))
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
    func received(_ text: String, in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["Received: " + text].existsOrWait(timeout: 12), text)
    }

    @MainActor
    func selectWorker(_ name: String, in app: XCUIApplication) {
        let row = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "worker-chat-", name
        )).firstMatch
        XCTAssertTrue(row.existsOrWait(timeout: 12), name)
        row.click()
        XCTAssertTrue(element("worker-composer", app).existsOrWait(timeout: 5))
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
