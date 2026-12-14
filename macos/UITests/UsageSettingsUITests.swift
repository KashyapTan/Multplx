import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testUsageFiltersDaysRefreshesAndRecoversFromInvalidCursorExport() throws {
        let exports = try settingsRoot("usage") + "/exports"
        let app = try launchSettings("usage")
        app.typeKey(",", modifierFlags: .command)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let usage = sheet.buttons["settings-usage"]
        XCTAssertTrue(usage.waitForExistence(timeout: 8))
        usage.click()

        func expectTokens(_ count: Int) {
            let total = sheet.buttons.matching(NSPredicate(
                format: "label == %@ AND value == %@", "Tokens", count.formatted()
            )).firstMatch
            XCTAssertTrue(total.waitForExistence(timeout: 10), "Expected a total of \(count) tokens")
        }
        func expectDay(_ count: Int, _ tools: String) {
            let summary = sheet.staticTexts.matching(NSPredicate(
                format: "value CONTAINS %@ AND value CONTAINS %@", count.formatted() + " tokens", tools
            )).firstMatch
            XCTAssertTrue(summary.waitForExistence(timeout: 5))
        }

        expectTokens(112_000)
        sheet.buttons["usage-period-7"].click()
        expectTokens(96_000)
        expectDay(64_000, "1 tool call")
        sheet.buttons["Previous day"].click()
        expectDay(32_000, "2 tool calls")
        sheet.buttons["Next day"].click()
        expectDay(64_000, "1 tool call")
        let calls = sheet.buttons["Tool calls"]
        calls.click()
        XCTAssertTrue(calls.isSelected)
        XCTAssertEqual(calls.value as? String, "3")

        sheet.buttons["usage-period-90"].click()
        expectTokens(120_000)
        sheet.buttons["Refresh usage"].click()
        let localOnly = sheet.staticTexts["Live Codex limits unavailable. Only local records are shown."]
        XCTAssertTrue(localOnly.waitForExistence(timeout: 8))
        expectTokens(120_000)
        sheet.popUpButtons["usage-provider"].click()
        let cursor = app.menuItems["Cursor"]
        XCTAssertTrue(cursor.waitForExistence(timeout: 5))
        cursor.click()
        let empty = sheet.staticTexts["No activity recorded in the last 90 days."]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))

        let choose = sheet.buttons["usage-cursor-import"]
        choose.click()
        chooseUsageCSV("mismatch.csv", in: exports, app: app)
        let error = sheet.staticTexts["Couldn’t import Cursor usage. Choose a dashboard CSV with activity in the last 90 days."]
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertTrue(empty.exists)
        choose.click()
        chooseUsageCSV("dashboard.csv", in: exports, app: app)
        expectTokens(36_000)
        XCTAssertFalse(error.exists)
        XCTAssertEqual(sheet.buttons["Reported cost"].value as? String, "$0.35")
        XCTAssertFalse(sheet.buttons["Tool calls"].isEnabled)
        let clear = sheet.buttons["Clear import"]
        if !clear.isHittable { sheet.buttons["Tokens"].scroll(byDeltaX: 0, deltaY: -800) }
        clear.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(clear.exists)
    }

    @MainActor
    private func chooseUsageCSV(_ name: String, in directory: String, app: XCUIApplication) {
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
}
