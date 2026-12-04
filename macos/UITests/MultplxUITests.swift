import Foundation
import XCTest

final class MultplxUITests: XCTestCase {
    private let checkoutTitle = "Add invoice payment to checkout"
    private let checkoutQuestion = "Should customers need approval for invoices over $5,000, or should all invoice payments use the same approval policy?"

    @MainActor
    func testGraphControlsAndOpenTask() throws {
        let app = try launch(demo: true)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 10))

        let zoom = app.staticTexts["graph-zoom-level"]
        XCTAssertTrue(zoom.waitForExistence(timeout: 5))
        let fittedZoom = zoom.label
        app.buttons["Zoom in"].click()
        XCTAssertNotEqual(zoom.label, fittedZoom)
        app.buttons["Fit hierarchy"].click()
        XCTAssertEqual(zoom.label, fittedZoom)

        let checkout = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", checkoutTitle + ",")).firstMatch
        let branch = app.buttons["agent-branch-/sample/Multplx#task:commerce"]
        XCTAssertTrue(checkout.isHittable)
        XCTAssertTrue(branch.isHittable)
        branch.click()
        XCTAssertFalse(checkout.exists)
        branch.click()
        XCTAssertTrue(checkout.waitForExistence(timeout: 5))
        checkout.click()

        let openDetails = app.buttons["Open task details"]
        XCTAssertTrue(openDetails.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        openDetails.click()
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[checkoutTitle].exists)
        XCTAssertTrue(app.staticTexts[checkoutQuestion].exists)
        XCTAssertFalse(app.staticTexts["Agent hierarchy"].exists)
        XCTAssertFalse(app.buttons["Answer in conversation"].isEnabled)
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
        search.typeText("Checkout brief")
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
            format: "label CONTAINS %@", "Keep the current purchase flow usable while introducing explicit invoice payment."
        )).firstMatch
        XCTAssertTrue(contents.waitForExistence(timeout: 5))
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
        let history = app.descendants(matching: .any).matching(identifier: "task-history").firstMatch
        XCTAssertTrue(history.exists)
        history.click()
        XCTAssertTrue(archived.waitForExistence(timeout: 5))
        archived.click()
        XCTAssertTrue(app.staticTexts["Document local setup"].exists)

        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Open Multplx normally to connect your conversation."].waitForExistence(timeout: 5))

        app.typeKey(",", modifierFlags: .command)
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
        let send = app.buttons["Send"]
        XCTAssertTrue(send.exists)
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        XCTAssertTrue(composer.exists)
        composer.click()
        composer.typeText("Keep this as a draft")
        XCTAssertEqual(composer.value as? String, "Keep this as a draft")
        XCTAssertFalse(send.isEnabled)

        app.buttons["Resume Conversation"].click()
        let saved = app.staticTexts["Latest conversation"]
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Worker"].exists)
        saved.click()
        XCTAssertTrue(app.staticTexts["Saved request"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Saved answer"].waitForExistence(timeout: 5))
        app.buttons["Done"].click()

        app.toolbars.buttons["Workspace setup"].click()
        XCTAssertTrue(app.staticTexts["Multplx installed"].waitForExistence(timeout: 10))
        let testBundle = Bundle(for: MultplxUITests.self)
        let fixture = try XCTUnwrap(testBundle.object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        XCTAssertTrue(app.staticTexts[fixture + "/bin/multplx"].exists)
        app.buttons["Done"].click()

        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["No active tasks"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Select a task"].exists)
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(chatTitle.waitForExistence(timeout: 5))
    }

    @MainActor
    func testSendMessageAndReadStreamedReply() throws {
        let app = try launch(demo: false, connectedChat: true)
        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 20))
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        let composer = app.descendants(matching: .any).matching(identifier: "chat-composer").firstMatch
        let send = app.buttons["Send"]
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
            format: "label CONTAINS %@ OR label CONTAINS %@",
            "Fixture internal operational message", "Fixture internal tool command"
        ))
        XCTAssertEqual(internalOutput.count, 0)
    }

    @MainActor
    private func launch(demo: Bool, connectedChat: Bool = false) throws -> XCUIApplication {
        continueAfterFailure = false
        let testBundle = Bundle(for: MultplxUITests.self)
        let path = try XCTUnwrap(testBundle.object(forInfoDictionaryKey: "MultplxApplicationPath") as? String)
        let fixture = try XCTUnwrap(testBundle.object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        let app = XCUIApplication(url: URL(fileURLWithPath: path, isDirectory: true))
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-alertsEnabled", "NO"]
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
        if connectedChat {
            environment.merge(try prepareChatFixture(in: fixture)) { _, new in new }
        }
        app.launchEnvironment = environment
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

    private func prepareChatFixture(in fixture: String) throws -> [String: String] {
        let root = URL(fileURLWithPath: fixture, isDirectory: true).appendingPathComponent("chat", isDirectory: true)
        let home = root.appendingPathComponent("Workspace", isDirectory: true)
        let state = home.appendingPathComponent("state", isDirectory: true)
        let codex = root.appendingPathComponent("Codex Home", isDirectory: true)
        let control = codex.appendingPathComponent("app-server-control", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        try Data().write(to: control.appendingPathComponent("app-server-control.sock"))

        // Bind the fixture to this test process to exercise the application's owner verification.
        let pid = ProcessInfo.processInfo.processIdentifier
        let identity = Process()
        identity.executableURL = URL(fileURLWithPath: "/bin/ps")
        identity.arguments = ["-p", String(pid), "-o", "lstart=", "-o", "command="]
        identity.environment = ["LC_ALL": "C"]
        let output = Pipe()
        identity.standardOutput = output
        try identity.run()
        let description = output.fileHandleForReading.readDataToEndOfFile()
        identity.waitUntilExit()
        XCTAssertEqual(identity.terminationStatus, 0)
        let marker = String(decoding: description, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(marker.isEmpty)

        let binding: [String: Any] = [
            "thread": "7591f52a-4782-436e-b841-2c353913a0c3",
            "codex_home": codex.path,
            "executable": root.appendingPathComponent("codex").path,
            "owner": ["pid": pid, "marker": marker]
        ]
        try JSONSerialization.data(withJSONObject: binding).write(to: state.appendingPathComponent(".codex-idle-hook-ready.json"))
        try "\(pid)\n".write(to: state.appendingPathComponent(".lock"), atomically: true, encoding: .utf8)
        try Data().write(to: root.appendingPathComponent("live"))
        return [
            "CODEX_HOME": codex.path,
            "MX_HOME": home.path,
            "MX_MACOS_EXECUTABLE": root.appendingPathComponent("mx").path,
            "MX_TEST_CHAT_HOME": home.path,
            "MX_TEST_CHAT_ROOT": root.path,
            "MX_TEST_CHAT_VIZ_EXECUTABLE": fixture + "/bin/mx",
            "PATH": root.path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        ]
    }
}
