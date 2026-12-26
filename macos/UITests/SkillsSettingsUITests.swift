import AppKit
import XCTest

extension MultplxUITests {
    @MainActor
    func checkFilterDismissal(_ pane: String, query: String, in app: XCUIApplication) throws {
        let settings = settingsWindow(app)
        let search = settings.textFields[pane + "-search"]
        let filters = settings.buttons[pane + "-filters"]
        let clear = app.buttons["Clear all"]
        // Leave focus in Settings. Escape and the first click over the
        // close control must each dismiss just the filter popover.
        for useEscape in [true, false] {
            try requireSetup(ownsForeground(app) && filters.isHittable, "Filters unavailable")
            filters.click()
            try requireSetup(clear.existsOrWait(timeout: 5) && clear.isEnabled, "Missing applied filters")
            try requireSetup(ownsForeground(app), "Lost foreground with filters open")
            if useEscape {
                app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            } else {
                let close = settings.buttons["settings-close"]
                try requireSetup(close.exists && !close.frame.isEmpty, "Missing Settings close control")
                close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            }
            XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
            XCTAssertTrue(search.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(search.value as? String, query)
            XCTAssertEqual(filters.value as? String, "1 active")
        }
    }

    @MainActor @objc
    func testSkillsFilterPersistChoicesAndImportWithoutOverwriting() async throws {
        let root = try settingsRoot()
        let app = try await launch(profile: "settings")
        let window = app.windows["Multplx"]
        let settings = element("settings-window", app)
        let viewer = window.sheets.firstMatch
        let search = settings.textFields["skills-search"]
        let empty = settings.buttons["Clear filters"]

        func openSkills() {
            app.typeKey(",", modifierFlags: .command)
            selectSettings("settings-skills", in: app)
            XCTAssertTrue(search.waitForExistence(timeout: 10))
        }

        func find(_ text: String) {
            search.click()
            search.typeKey("a", modifierFlags: .command)
            search.typeText(text)
            XCTAssertEqual(search.value as? String, text)
        }

        func filter(by title: String) {
            let filters = settings.buttons["skills-filters"]
            filters.click()
            let option = button(title, app)
            option.click()
            XCTAssertTrue(option.isSelected)
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            XCTAssertTrue(option.waitForNonExistence(timeout: 5))
            XCTAssertEqual(filters.value as? String, "1 active")
        }

        func matching(_ prefix: String) -> XCUIElementQuery {
            settings.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        }

        XCTAssertTrue(window.waitForExistence(timeout: 20))
        openSkills()
        let add = settings.buttons["skills-add"]
        try requireSetup(add.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Cannot import skills")
        add.click()
        try chooseSettingsItem("Original", in: root + "/imports", app: app)
        find("aaa-invoice")
        let row = matching("skills-row-custom-aaa-invoice-").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        reviewWindow(app, named: "P15 Skills")
        row.click()
        let content = element("skill-viewer-content", app)
        expect(content, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "aaa-invoice", "aaa-invoice"))
        XCTAssertTrue(viewer.buttons["skill-viewer-close"].exists)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "aaa-invoice")
        filter(by: "Enabled")
        try checkFilterDismissal("skills", query: "aaa-invoice", in: app)
        let toggle = matching("skills-toggle-custom-aaa-invoice-").firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        XCTAssertFalse(viewer.exists, "Toggling a skill must not open its details")

        // Reopen a fresh model so only a persisted preference can satisfy the filter.
        closeSheet(app, "Done")
        openSkills()
        find("aaa-invoice")
        filter(by: "Disabled")
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        XCTAssertFalse(viewer.exists, "Toggling a skill must not open its details")
        filter(by: "Enabled")
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        let importedID = row.identifier
        try requireSetup(add.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Cannot import skills")
        add.click()
        try chooseSettingsItem("Conflict", in: root + "/imports", app: app)
        let error = settings.descendants(matching: .any).matching(identifier: "skills-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertFalse(error.label.isEmpty)
        // A failed write invalidates the catalog. Read back the saved copy before trusting it.
        XCTAssertFalse(settings.buttons["skills-add"].isEnabled)
        settings.buttons["skills-retry"].click()
        let imported = settings.descendants(matching: .any).matching(identifier: importedID).firstMatch
        XCTAssertTrue(imported.waitForExistence(timeout: 8))
        XCTAssertFalse(error.exists)
        XCTAssertEqual(matching("skills-row-custom-aaa-invoice-").count, 1)
        XCTAssertTrue(imported.label.contains("Enabled."))
        imported.click()
        expect(content, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@",
                                    "Record the invoice.", "Record the invoice."))
        let text = (content.value as? String ?? "") + content.label
        XCTAssertFalse(text.contains("Replace the invoice."))
        closeSheet(app, "skill-viewer-close")
        closeSheet(app, "Done")
    }
}
