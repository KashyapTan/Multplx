import AppKit
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testProjectsRegisterCheckoutsAndManageServiceGroup() throws {
        let root = try settingsRoot("projects") + "/Local Checkouts"
        let app = try launchSettings("projects")
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let input = sheet.textFields["projects-input"]
        let error = sheet.descendants(matching: .any).matching(identifier: "projects-error").firstMatch
        prepareClipboard()

        func click(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = sheet.buttons[name]
            XCTAssertTrue(button.waitForExistence(timeout: 10), name, file: file, line: line)
            if !button.isEnabled {
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: button)
                XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, name, file: file, line: line)
            }
            button.click()
        }

        func openProjects() {
            app.typeKey(",", modifierFlags: .command)
            click("settings-folders")
            XCTAssertTrue(sheet.textFields["projects-search"].waitForExistence(timeout: 10))
        }

        func replaceInput(_ text: String) {
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            input.click()
            app.typeKey("a", modifierFlags: .command)
            input.typeText(text)
            XCTAssertEqual(input.value as? String, text)
        }

        openProjects()
        XCTAssertTrue(sheet.staticTexts["Add a local Git repository to get started."].exists)
        click("Add project")
        replaceInput("store-web")
        click("Register")
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "store-web")
        let path = root + "/store-web"
        replaceInput(path)
        click("Register")
        XCTAssertTrue(sheet.staticTexts["1 registered"].waitForExistence(timeout: 10))
        XCTAssertFalse(error.exists)
        XCTAssertFalse(sheet.staticTexts[path].exists)
        let copy = sheet.buttons.matching(NSPredicate(format: "label == %@", "Copy store-web path")).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), path)

        click("Add project")
        click("Browse…")
        chooseProjectDirectory("store-api", under: root, in: app)
        XCTAssertEqual(input.value as? String, root + "/store-api")
        click("Register")
        XCTAssertTrue(sheet.staticTexts["2 registered"].waitForExistence(timeout: 10))
        let search = sheet.textFields["projects-search"]
        search.click()
        search.typeText("STORE-WEB")
        XCTAssertTrue(sheet.staticTexts["store-web"].exists)
        XCTAssertFalse(sheet.staticTexts["store-api"].exists)
        search.typeText("missing")
        XCTAssertTrue(sheet.staticTexts["No matching projects."].waitForExistence(timeout: 5))
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        XCTAssertTrue(sheet.staticTexts["store-api"].waitForExistence(timeout: 5))

        // The registry rejects invalid group names. Correct the draft without leaving the editor.
        click("New group")
        replaceInput("Bad/name")
        click("Create")
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, "Bad/name")
        replaceInput("Store")
        click("Create")
        click("Add store-web to Store")
        XCTAssertTrue(sheet.buttons["Remove store-web from Store"].waitForExistence(timeout: 10))
        click("Add store-api to Store")
        XCTAssertTrue(sheet.buttons["Remove store-api from Store"].waitForExistence(timeout: 10))
        click("Rename")
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Store")
        replaceInput("Checkout")
        click("Rename")
        XCTAssertTrue(sheet.buttons["Remove store-web from Checkout"].waitForExistence(timeout: 10))
        click("Done")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        // Reopening the sheet creates a fresh model backed by the same workspace registry.
        openProjects()
        XCTAssertFalse(sheet.buttons["projects-group-Store"].exists)
        click("projects-group-Checkout")
        XCTAssertTrue(sheet.buttons["Remove store-web from Checkout"].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.buttons["Remove store-api from Checkout"].exists)
        let capture = XCTAttachment(screenshot: sheet.screenshot())
        capture.name = "Projects · Saved checkout memberships"
        capture.lifetime = .keepAlways
        add(capture)
        click("All projects")
        XCTAssertFalse(sheet.buttons["Rename"].exists)
        click("projects-group-Checkout")
        click("Remove store-api from Checkout")
        XCTAssertTrue(sheet.staticTexts["Remove store-api from Checkout?"].waitForExistence(timeout: 5))
        click("Remove from group")
        XCTAssertTrue(sheet.buttons["Add store-api to Checkout"].waitForExistence(timeout: 10))
        click("Refresh projects")
        click("Delete")
        click("Cancel")
        XCTAssertTrue(sheet.buttons["Remove store-web from Checkout"].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.buttons["Add store-api to Checkout"].exists)
        click("Delete")
        click("Delete group")
        XCTAssertTrue(sheet.buttons["Delete group"].waitForNonExistence(timeout: 10))
        XCTAssertFalse(sheet.buttons["projects-group-Checkout"].exists)
        XCTAssertTrue(sheet.staticTexts["2 registered"].exists)
        click("Done")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func chooseProjectDirectory(_ name: String, under root: String, in app: XCUIApplication) {
        // runModal() presents the open panel as its own window above the settings sheet.
        let open = app.buttons["OKButton"]
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        // Go to Folder can leave the target off screen in column view.
        let viewOptions = app.descendants(matching: .any).matching(identifier: "View Options").firstMatch
        if viewOptions.exists, viewOptions.label.localizedCaseInsensitiveContains("column") {
            viewOptions.click()
            let list = viewOptions.descendants(matching: .menuItem).matching(
                NSPredicate(format: "identifier == %@ OR title == %@", "cmdViewAsList:", "List")
            ).firstMatch
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            list.click()
        }
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(root)
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        let folder = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@", name, name)
        ).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.click()
        open.click()
        XCTAssertTrue(open.waitForNonExistence(timeout: 8))
    }
}
