import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testUsageFiltersDaysRefreshesAndRecoversFromInvalidCursorExport() async throws {
        let exports = try settingsRoot() + "/exports"
        let app = try await launch(profile: "settings")
        app.typeKey(",", modifierFlags: .command)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let usage = sheet.buttons["settings-usage"]
        XCTAssertTrue(usage.waitForExistence(timeout: 8))
        usage.click()

        func reveal(_ control: XCUIElement) {
            revealSettingsControl(control, in: sheet, paneAnchor: "usage-period-7")
        }
        func expectTokens(_ count: Int) {
            let total = sheet.buttons.matching(NSPredicate(
                format: "label == %@ AND value == %@", "Tokens", count.formatted()
            )).firstMatch
            XCTAssertTrue(total.waitForExistence(timeout: 10), "Expected a total of \(count) tokens")
        }
        XCTAssertTrue(sheet.staticTexts["No activity recorded in the last 30 days."].waitForExistence(timeout: 8))
        sheet.buttons["usage-period-7"].click()
        XCTAssertTrue(sheet.staticTexts["No activity recorded in the last 7 days."].waitForExistence(timeout: 5))
        sheet.buttons["Refresh usage"].click()
        sheet.buttons["usage-period-90"].click()
        sheet.popUpButtons["usage-provider"].click()
        let cursor = app.menuItems["Cursor"]
        XCTAssertTrue(cursor.waitForExistence(timeout: 5))
        cursor.click()
        let empty = sheet.staticTexts["No activity recorded in the last 90 days."]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))

        let choose = sheet.buttons["usage-cursor-import"]
        reveal(choose)
        choose.click()
        try chooseSettingsItem("mismatch.csv", in: exports, app: app)
        let error = sheet.staticTexts["Couldn’t import Cursor usage. Choose a dashboard CSV with activity in the last 90 days."]
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertTrue(empty.exists)
        reveal(choose)
        choose.click()
        try chooseSettingsItem("dashboard.csv", in: exports, app: app)
        expectTokens(72_000)
        XCTAssertEqual(sheet.buttons["Reported cost"].value as? String, "$0.70")
        sheet.buttons["Tokens"].click()
        let day = sheet.staticTexts[36_000.formatted() + " tokens"]
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        button("Previous day", app).click()
        XCTAssertTrue(sheet.staticTexts["No recorded activity"].waitForExistence(timeout: 5))
        button("Next day", app).click()
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        sheet.buttons["usage-period-7"].click()
        expectTokens(36_000)
        XCTAssertFalse(error.exists)
        XCTAssertEqual(sheet.buttons["Reported cost"].value as? String, "$0.35")
        XCTAssertFalse(sheet.buttons["Tool calls"].isEnabled)
        sheet.buttons["usage-period-90"].click()
        expectTokens(72_000)
        let clear = sheet.buttons["Clear import"]
        reveal(clear)
        clear.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(clear.exists)
    }
}
