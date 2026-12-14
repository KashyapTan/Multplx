import AppKit
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testSkillsFilterPersistChoicesAndImportWithoutOverwriting() throws {
        let root = try settingsRoot("skills")
        let app = try launchSettings("skills")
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
        find("qa-shared")
        let row = matching("skills-row-global-qa-shared-").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        XCTAssertEqual(row.value as? String, "Expanded")
        XCTAssertTrue(sheet.staticTexts["Discovered in ~/.agents/skills."].waitForExistence(timeout: 5))
        filter("skills-availability", by: "Enabled")
        let toggle = matching("skills-toggle-global-qa-shared-").firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 8))

        // Reopen a fresh model so only a persisted preference can satisfy the filter.
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        openSkills()
        find("qa-shared")
        filter("skills-availability", by: "Disabled")
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        filter("skills-availability", by: "Enabled")
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        find("qa-receipts")
        filter("skills-source", by: "Project")
        let namesakes = matching("skills-row-project-qa-receipts-")
        let both = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: namesakes)
        XCTAssertEqual(XCTWaiter.wait(for: [both], timeout: 5), .completed)
        let labels = namesakes.allElementsBoundByIndex.map(\.label)
        XCTAssertEqual(Set(labels).count, 2)
        XCTAssertTrue(labels.allSatisfy { $0.contains("Storefront · ") && !$0.contains(root) })

        find("qaeast")
        let east = namesakes.firstMatch
        XCTAssertTrue(east.waitForExistence(timeout: 5))
        let eastLabel = east.label
        east.click()
        prepareClipboard()
        let copy = sheet.buttons.matching(NSPredicate(format: "label ENDSWITH %@", " checkout path")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), root + "/qaeast/Storefront")
        matching("skills-toggle-project-qa-receipts-").firstMatch.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 8))
        find("qa-receipts")
        XCTAssertTrue(namesakes.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(namesakes.count, 1)
        XCTAssertNotEqual(namesakes.firstMatch.label, eastLabel)

        importSkillFolder("Original", from: root, in: app)
        let imported = matching("skills-row-custom-aaa-invoice-").firstMatch
        XCTAssertTrue(imported.waitForExistence(timeout: 10))
        importSkillFolder("Conflict", from: root, in: app)
        let error = sheet.descendants(matching: .any).matching(identifier: "skills-error").firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertTrue(error.label.contains("without overwriting an existing skill"))
        XCTAssertTrue(imported.exists)
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func importSkillFolder(_ folder: String, from root: String, in app: XCUIApplication) {
        app.buttons["skills-add"].click()
        let confirm = app.buttons["OKButton"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(root + "/imports")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        let selection = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@", folder, folder)
        ).firstMatch
        XCTAssertTrue(selection.waitForExistence(timeout: 8))
        selection.click()
        confirm.click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 8))
    }
}
