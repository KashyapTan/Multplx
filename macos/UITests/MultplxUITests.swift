import AppKit
import Foundation
import XCTest

final class MultplxUITests: WorkspaceUITestCase {
    private let checkoutTitle = "Add invoice payment to checkout"
    private let checkoutQuestion = "Should customers need approval for invoices over $5,000, or should all invoice payments use the same approval policy?"

    @MainActor
    func testZoomAndToggleGraphBranch() throws {
        let app = try launch(demo: true)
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
    func testGraphOrbitKeepsTaskSelectionAndReturnsToFlat() throws {
        let app = try launch(demo: true)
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
    func testOpenTaskDetailsFromGraph() throws {
        let app = try launch(demo: true)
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
    func testSearchForTaskByArtifactAndReadPreview() throws {
        let app = try launch(demo: true)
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
    func testActivityOpensAnArchivedTaskOutsideTheSelectedProjectAndSearch() throws {
        let app = try launch(demo: true)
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
    func testTaskSidebarAndAgentLinksPreserveTheSelectedTask() throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        app.typeKey("3", modifierFlags: .command)
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 20))
        search.click()
        search.typeText("Nested Fixture Worker")
        let title = app.staticTexts["Nested Fixture Worker"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let toggle = app.buttons["task-sidebar-toggle"]
        XCTAssertEqual(toggle.frame.width, 36, accuracy: 2)
        toggle.click()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        XCTAssertTrue(title.exists)
        toggle.click()
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "Nested Fixture Worker")
        app.buttons["task-message-agent"].click()
        XCTAssertTrue(app.staticTexts["graph-message-recipient"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["graph-message-recipient"].label.contains("Nested Fixture Worker")
            || (app.staticTexts["graph-message-recipient"].value as? String)?.contains("Nested Fixture Worker") == true)
        app.buttons["Cancel"].click()
        app.buttons["task-view-agent"].click()
        XCTAssertTrue(app.buttons["agent-tab-tasks"].waitForExistence(timeout: 5))
        app.buttons["agent-tab-tasks"].click()
        XCTAssertTrue(app.buttons["Open task details"].waitForExistence(timeout: 5))
        app.buttons["Open task details"].click()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertNotEqual(search.value as? String, "Nested Fixture Worker")
    }

    @MainActor
    func testSampleChatAndNotificationSettings() throws {
        let app = try launch(demo: true)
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
    func testPackagedRuntimeOpensChatAndWorkspace() throws {
        let app = try launch(demo: false)
        let chatTitle = app.staticTexts["Orchestrator"]
        XCTAssertTrue(chatTitle.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Resume Conversation"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["No agents are running"].exists)
        let send = app.windows["Multplx"].buttons["Send"]
        XCTAssertTrue(send.exists)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.exists)
        composer.click()
        composer.typeText("Keep this as a draft")
        XCTAssertEqual(composer.value as? String, "Keep this as a draft")
        XCTAssertFalse(send.isEnabled)

        app.buttons["Resume Conversation"].click()
        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Latest conversation")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Worker")).firstMatch.exists)
        saved.click()
        XCTAssertTrue(app.staticTexts["Saved request"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Saved answer"].waitForExistence(timeout: 5))
        app.buttons["Done"].click()
        XCTAssertTrue(saved.waitForNonExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "Keep this as a draft")

        XCTAssertTrue(app.windows["Multplx"].sheets.firstMatch.waitForNonExistence(timeout: 5))
        clickToolbarButton(app.toolbars.buttons["workspace-setup"])
        XCTAssertTrue(app.staticTexts["Multplx installed"].waitForExistence(timeout: 10))
        let testBundle = Bundle(for: MultplxUITests.self)
        let fixture = try XCTUnwrap(testBundle.object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        assertInstallerCopyAction(in: app, path: fixture + "/bin/multplx")
        app.buttons["Done"].click()

        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["No active tasks"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Select a task"].exists)
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(chatTitle.waitForExistence(timeout: 5))
    }

    @MainActor
    func testSettingsSectionsKeepTheConversationDraftAndDiscardUnsubmittedChanges() throws {
        let fixture = try XCTUnwrap(Bundle(for: MultplxUITests.self)
            .object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        let user = fixture + "/settings-user"
        // test-ui.sh owns the isolated profile and verifies it stays byte-for-byte unchanged.
        let app = try launch(demo: false, extraEnvironment: [
            "HOME": user, "CFFIXED_USER_HOME": user, "CODEX_HOME": user + "/.codex",
            "CURSOR_CONFIG_DIR": user + "/.cursor", "CLAUDE_CONFIG_DIR": user + "/.claude",
            "PI_CODING_AGENT_DIR": user + "/.pi/agent",
            "PATH": fixture + "/first-run/provider tools:" + fixture + "/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        ])
        let window = app.windows["Multplx"]
        let composer = window.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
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
        let documents = sheet.buttons["mcp-server-documents"]
        XCTAssertTrue(documents.waitForExistence(timeout: 10))
        documents.click()
        XCTAssertEqual(documents.value as? String, "Expanded")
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
    func testSendMessageAndReadStreamedReply() throws {
        let app = try launch(demo: false, connectedChat: true)
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 20))
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        assertCenteredNavigation(in: app)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let send = app.windows["Multplx"].buttons["Send"]
        XCTAssertTrue(composer.exists)
        XCTAssertTrue(send.exists)
        XCTAssertFalse(send.isEnabled)

        let request = "Send from the Mac app"
        composer.click()
        composer.typeText(request)
        XCTAssertTrue(send.isEnabled)
        send.click()

        let reply = app.staticTexts["Streamed reply from the fixture."]
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[request].exists)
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
    func assertInstallerCopyAction(in app: XCUIApplication, path: String) {
        prepareClipboard()
        let sheet = app.windows["Multplx"].sheets.firstMatch
        XCTAssertFalse(sheet.staticTexts[path].exists)
        let copy = sheet.buttons.matching(NSPredicate(format: "label == %@", "Copy launcher path")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertEqual(copy.identifier, "copy-path")
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), path)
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

    @MainActor
    func settingsRoot(_ pane: String) throws -> String {
        let fixture = try XCTUnwrap(Bundle(for: MultplxUITests.self)
            .object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        return fixture + "/settings-" + pane
    }

    @MainActor
    func launchSettings(_ pane: String) throws -> XCUIApplication {
        let root = try settingsRoot(pane)
        let user = root + "/user"
        let workspace = root + "/data/multplx/home"
        let app = try launch(demo: false, extraEnvironment: [
            "HOME": user, "CFFIXED_USER_HOME": user,
            "PATH": root + "/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "XDG_BIN_HOME": root + "/bin", "XDG_CONFIG_HOME": root + "/config",
            "XDG_DATA_HOME": root + "/data", "CODEX_HOME": user + "/.codex",
            "CURSOR_CONFIG_DIR": user + "/.cursor",
            "CLAUDE_CONFIG_DIR": user + "/.claude", "PI_CODING_AGENT_DIR": user + "/.pi/agent",
            "MX_MACOS_EXECUTABLE": root + "/bin/mx", "MX_HOME": workspace,
            "MX_TEST_CHAT_HOME": workspace, "MX_TEST_CHAT_ROOT": root
        ])
        let composer = app.windows["Multplx"].descendants(matching: .any)
            .matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 20))
        return app
    }

    // Settings uses a separate scroll view for navigation. Scroll only the pane
    // containing this control, and check the actual hit target on a compact display.
    @MainActor
    func revealSettingsControl(_ button: XCUIElement, in sheet: XCUIElement, paneAnchor: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(button.waitForExistence(timeout: 5), file: file, line: line)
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

    @MainActor
    func chooseSettingsItem(_ name: String, in directory: String, app: XCUIApplication) {
        let open = app.buttons.matching(identifier: "OKButton").firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        // As in the composer picker, make the target row visible even in column view.
        let options = app.descendants(matching: .any).matching(identifier: "View Options").firstMatch
        if options.exists, options.label.localizedCaseInsensitiveContains("column") {
            options.click()
            let list = options.descendants(matching: .menuItem).matching(
                NSPredicate(format: "identifier == %@ OR title == %@", "cmdViewAsList:", "List")
            ).firstMatch
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            list.click()
        }
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(directory)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        let file = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@", name, name)
        ).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 8))
        file.click()
        open.click()
        XCTAssertTrue(open.waitForNonExistence(timeout: 8))
    }

    @MainActor
    func launch(demo: Bool, connectedChat: Bool = false, composerGraph: Bool = false, freshWorkspace: Bool = false,
                managedChat: Bool = false, extraEnvironment: [String: String] = [:],
                extraArguments: [String] = [], alertsInitiallyEnabled: Bool = false) throws -> XCUIApplication {
        continueAfterFailure = false
        let testBundle = Bundle(for: MultplxUITests.self)
        let path = try XCTUnwrap(testBundle.object(forInfoDictionaryKey: "MultplxApplicationPath") as? String)
        let fixture = try XCTUnwrap(testBundle.object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        let app = XCUIApplication(url: URL(fileURLWithPath: path, isDirectory: true))
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-alertsEnabled",
                               alertsInitiallyEnabled ? "YES" : "NO"] + extraArguments
        if demo { app.launchArguments.append("--demo") }
        var environment = [
            "HOME": fixture + "/user",
            "CFFIXED_USER_HOME": fixture + "/user",
            "CODEX_HOME": fixture + "/codex",
            "XDG_BIN_HOME": fixture + "/bin",
            "XDG_CONFIG_HOME": fixture + "/config",
            "XDG_DATA_HOME": fixture + "/data",
            "MX_HOME": fixture + "/data/multplx/home",
            "MX_MACOS_EXECUTABLE": fixture + "/bin/mx",
            "MX_TEST_CHAT_HOME": fixture + "/data/multplx/home",
            "MX_TEST_CHAT_ROOT": fixture,
            "MX_VIZ_IDLE_SECS": "30",
            "PATH": fixture + "/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        ]
        if FileManager.default.fileExists(atPath: fixture + "/profiles") {
            // Darwin continuous mode writes counters even when XCTest terminates the app.
            environment["LLVM_PROFILE_FILE"] = fixture + "/profiles/app-%p-%c.profraw"
        }
        if connectedChat || managedChat {
            let root = fixture + (managedChat ? "/transition-chat" : "/chat")
            environment.merge([
                "CODEX_HOME": root + "/Codex Home",
                "MX_HOME": root + "/Workspace",
                "MX_MACOS_EXECUTABLE": root + "/mx",
                "MX_TEST_CHAT_HOME": root + "/Workspace",
                "MX_TEST_CHAT_ROOT": root,
                "MX_TEST_CHAT_VIZ_EXECUTABLE": fixture + "/bin/mx",
                "PATH": root + ":/usr/bin:/bin:/usr/sbin:/sbin"
            ]) { _, new in new }
        }
        if freshWorkspace {
            let fresh = URL(fileURLWithPath: fixture).appendingPathComponent("first-run")
            let user = fresh.appendingPathComponent("user")
            let tools = fresh.appendingPathComponent("provider tools")
            environment.removeValue(forKey: "MX_MACOS_EXECUTABLE")
            environment.removeValue(forKey: "MX_HOME")
            environment.merge([
                "HOME": user.path,
                "CFFIXED_USER_HOME": user.path,
                "CODEX_HOME": user.appendingPathComponent(".codex").path,
                "XDG_BIN_HOME": fresh.appendingPathComponent("bin").path,
                "XDG_CONFIG_HOME": fresh.appendingPathComponent("config").path,
                "XDG_DATA_HOME": fresh.appendingPathComponent("data").path,
                "PATH": tools.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
            ]) { _, new in new }
        }
        if composerGraph { environment["MX_TEST_COMPOSER_VIZ"] = "1" }
        app.launchEnvironment = environment.merging(extraEnvironment) { _, new in new }
        addTeardownBlock { @MainActor in
            if app.state != .notRunning {
                if (self.testRun?.failureCount ?? 0) > 0 {
                    let screenshot = XCTAttachment(screenshot: app.screenshot())
                    screenshot.name = "Multplx window at failure"
                    screenshot.lifetime = .keepAlways
                    self.add(screenshot)
                    let hierarchy = XCTAttachment(string: app.debugDescription)
                    hierarchy.name = "Multplx accessibility hierarchy at failure"
                    hierarchy.lifetime = .keepAlways
                    self.add(hierarchy)
                }
                app.terminate()
            }
        }
        app.launch()
        XCTAssertTrue(app.windows["Multplx"].waitForExistence(timeout: 10))
        return app
    }

    func fixtureResponse(_ name: String, method: String = "GET", query: [URLQueryItem] = []) async throws -> Data {
        let bundle = Bundle(for: MultplxUITests.self)
        let fixturePort = try XCTUnwrap(bundle.object(forInfoDictionaryKey: "MultplxFixturePort") as? String)
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = try XCTUnwrap(Int(fixturePort))
        components.path = "/test-fixture/" + name
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: try XCTUnwrap(components.url), timeoutInterval: 5)
        request.httpMethod = method
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
