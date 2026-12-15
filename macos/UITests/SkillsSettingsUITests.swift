import AppKit
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testSkillsFilterPersistChoicesAndImportWithoutOverwriting() async throws {
        let root = try settingsRoot()
        let app = try await launch(profile: "settings")
        let window = app.windows["Multplx"]
        let sheet = window.sheets.firstMatch
        let search = sheet.textFields["skills-search"]
        let empty = sheet.buttons["Clear filters"]

        func openSkills() {
            app.typeKey(",", modifierFlags: .command)
            let skills = sheet.buttons["settings-skills"]
            XCTAssertTrue(skills.waitForExistence(timeout: 8))
            skills.click()
            XCTAssertTrue(search.waitForExistence(timeout: 10))
        }

        func find(_ text: String) {
            search.click()
            search.typeKey("a", modifierFlags: .command)
            search.typeText(text)
            XCTAssertEqual(search.value as? String, text)
        }

        func filter(_ id: String, by title: String) {
            let picker = sheet.popUpButtons[id]
            picker.click()
            let option = app.menuItems[title]
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.click()
        }

        func matching(_ prefix: String) -> XCUIElementQuery {
            sheet.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
        }

        XCTAssertTrue(window.waitForExistence(timeout: 20))
        openSkills()
        app.buttons["skills-add"].click()
        try chooseSettingsItem("Original", in: root + "/imports", app: app)
        find("aaa-invoice")
        let row = matching("skills-row-custom-aaa-invoice-").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        XCTAssertEqual(row.value as? String, "Expanded")
        filter("skills-availability", by: "Enabled")
        let toggle = matching("skills-toggle-custom-aaa-invoice-").firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 8))

        // Reopen a fresh model so only a persisted preference can satisfy the filter.
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        openSkills()
        find("aaa-invoice")
        filter("skills-availability", by: "Disabled")
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        filter("skills-availability", by: "Enabled")
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        let importedID = row.identifier
        app.buttons["skills-add"].click()
        try chooseSettingsItem("Conflict", in: root + "/imports", app: app)
        let error = sheet.descendants(matching: .any).matching(identifier: "skills-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertFalse(error.label.isEmpty)
        // A failed write invalidates the catalog. Read back the saved copy before trusting it.
        XCTAssertFalse(sheet.buttons["skills-add"].isEnabled)
        sheet.buttons["skills-refresh"].click()
        let imported = sheet.descendants(matching: .any).matching(identifier: importedID).firstMatch
        XCTAssertTrue(imported.waitForExistence(timeout: 8))
        XCTAssertFalse(error.exists)
        XCTAssertEqual(matching("skills-row-custom-aaa-invoice-").count, 1)
        XCTAssertTrue(imported.label.contains("Enabled."))
        imported.click()
        XCTAssertEqual(imported.value as? String, "Expanded")
        func description(_ text: String) -> XCUIElement {
            let match = NSPredicate(format: "label == %@ OR value == %@", text, text)
            return sheet.descendants(matching: .any).matching(match).firstMatch
        }
        XCTAssertTrue(description("Record the invoice.").waitForExistence(timeout: 5))
        XCTAssertFalse(description("Replace the invoice.").exists)
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }
}
