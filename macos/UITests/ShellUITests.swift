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

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        statusItem.click()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.click()
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertEqual(app.windows.matching(identifier: "Multplx").count, 1)
    }

    @MainActor @objc
    func testConsoleFillsSheetAndResizesProviderWithTextControls() throws {
        let fixture = try XCTUnwrap(Bundle(for: MultplxUITests.self)
            .object(forInfoDictionaryKey: "MultplxFixturePath") as? String)
        let root = URL(fileURLWithPath: fixture).appendingPathComponent("chat")
        let flag = root.appendingPathComponent("console-fixture")
        let trace = root.appendingPathComponent("console-size.txt")
        try Data().write(to: flag)
        try? FileManager.default.removeItem(at: trace)
        defer { try? FileManager.default.removeItem(at: flag) }

        let app = try launch(demo: false, connectedChat: true)
        XCTAssertTrue(app.staticTexts["Previous response"].waitForExistence(timeout: 20))
        let console = app.buttons["Console"]
        XCTAssertTrue(console.waitForExistence(timeout: 5))
        console.click()

        let title = app.staticTexts["Orchestrator CLI"]
        let close = app.buttons["Back to chat"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertTrue(close.isHittable)
        XCTAssertGreaterThan(close.frame.minX, title.frame.maxX)
        let reset = app.buttons["console-font-size"]
        XCTAssertTrue(reset.waitForExistence(timeout: 10))
        reset.click()
        let minimumCols = 80
        let initial = try readConsoleColumns(trace) { $0 >= minimumCols }
        capture(app.screenshot(), named: "Provider console · default text size")

        let increase = app.buttons["Increase console text size"]
        XCTAssertTrue(increase.isHittable)
        increase.click()
        _ = try readConsoleColumns(trace) { $0 < initial }
        XCTAssertTrue(close.isHittable)
        reset.click()
        _ = try readConsoleColumns(trace) { $0 == initial }
        close.click()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertTrue(console.waitForExistence(timeout: 5))
    }

    @MainActor
    private func readConsoleColumns(_ trace: URL, matching predicate: (Int) -> Bool) throws -> Int {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let text = (try? String(contentsOf: trace, encoding: .utf8)) ?? ""
            if let row = text.split(separator: "\n").last,
               let first = row.split(separator: " ").first, let columns = Int(first), predicate(columns) {
                return columns
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return try XCTUnwrap(nil as Int?, "The provider did not report the expected PTY size.")
    }

    @MainActor
    private func capture(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
