import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testUsageFiltersDaysRefreshesAndRecoversFromInvalidCursorExport() async throws {
        let exports = try settingsRoot() + "/exports"
        let app = try await launch(profile: "settings")
        app.typeKey(",", modifierFlags: .command)
        let settings = settingsWindow(app)
        selectSettings("settings-usage", in: app)
        func expectTokens(_ count: Int) {
            let total = settings.buttons.matching(NSPredicate(
                format: "label == %@ AND value == %@", "Tokens", count.formatted()
            )).firstMatch
            XCTAssertTrue(total.waitForExistence(timeout: 10), "Expected a total of \(count) tokens")
        }
        XCTAssertTrue(settings.staticTexts["No activity recorded in the last 30 days."].waitForExistence(timeout: 8))
        settings.buttons["usage-period-7"].click()
        XCTAssertTrue(settings.staticTexts["No activity recorded in the last 7 days."].waitForExistence(timeout: 5))
        settings.buttons["Refresh local usage"].click()
        settings.buttons["usage-period-14"].click()
        XCTAssertTrue(settings.staticTexts["No activity recorded in the last 14 days."].waitForExistence(timeout: 5))
        XCTAssertFalse(settings.buttons["usage-period-90"].exists)
        XCTAssertFalse(settings.popUpButtons["usage-provider"].exists)
        settings.buttons["usage-period-30"].click()
        let empty = settings.staticTexts["No activity recorded in the last 30 days."]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))

        let choose = settings.buttons["usage-cursor-import"]
        XCTAssertTrue(choose.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        XCTAssertTrue(choose.isHittable)
        choose.click()
        try chooseSettingsItem("mismatch.csv", in: exports, app: app)
        let error = settings.staticTexts["Couldn’t import Cursor usage. Choose a dashboard CSV with activity in the last 90 days."]
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertTrue(empty.exists)
        XCTAssertTrue(choose.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        XCTAssertTrue(choose.isHittable)
        choose.click()
        try chooseSettingsItem("dashboard.csv", in: exports, app: app)
        expectTokens(72_000)
        XCTAssertTrue(settings.staticTexts["Reported cost · $0.70 USD"].existsOrWait(timeout: 5))
        XCTAssertTrue(element("usage-chart", app).exists)
        expect(settings.buttons["usage-cursor-details"], NSPredicate(format: "value == %@", "Unavailable"))
        reviewWindow(app, named: "P19 Usage")
        settings.buttons["Tokens"].click()
        let day = settings.staticTexts[36_000.formatted() + " tokens"]
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        let previous = button("Previous day", app)
        revealSettingsControl(previous, in: settings, paneAnchor: "usage-period-7")
        previous.click()
        XCTAssertTrue(settings.staticTexts["No recorded activity"].waitForExistence(timeout: 5))
        button("Next day", app).click()
        XCTAssertTrue(day.waitForExistence(timeout: 5))
        revealSettingsControl(settings.buttons["usage-period-7"], in: settings)
        settings.buttons["usage-period-7"].click()
        expectTokens(36_000)
        XCTAssertFalse(error.exists)
        XCTAssertTrue(settings.staticTexts["Reported cost · $0.35 USD"].existsOrWait(timeout: 5))
        XCTAssertFalse(settings.buttons["Tool calls"].exists)
        settings.buttons["usage-period-30"].click()
        expectTokens(72_000)
        let clear = settings.buttons["Clear import"]
        revealSettingsControl(clear, in: settings, paneAnchor: "usage-period-7")
        clear.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(clear.exists)
    }
}
