import Foundation
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testMCPSettingsPersistOnlyTheReviewedProviderAndConfirmRemoval() throws {
        let app = try launchSettings("mcp")
        let window = app.windows["Multplx"]
        let sheet = window.sheets.firstMatch
        let addServer = sheet.buttons["mcp-add"]
        let submit = sheet.buttons["mcp-submit"]
        let archive = sheet.buttons["mcp-server-archive"]
        let retire = sheet.buttons["mcp-server-retire"]

        func openMCP() {
            app.typeKey(",", modifierFlags: .command)
            let tab = sheet.buttons["settings-mcp"]
            XCTAssertTrue(tab.waitForExistence(timeout: 5))
            tab.click()
            XCTAssertTrue(addServer.waitForExistence(timeout: 10))
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: addServer)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        }

        openMCP()
        XCTAssertTrue(retire.waitForExistence(timeout: 5))
        XCTAssertFalse(archive.exists)
        addServer.click()
        let name = sheet.textFields["mcp-name"]
        let url = sheet.textFields["mcp-url"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("manual")
        url.click()
        url.typeText("https://archive.invalid/mcp")
        for provider in ["Codex", "Claude", "Cursor", "Pi"] {
            let box = sheet.checkBoxes[provider]
            XCTAssertTrue(box.waitForExistence(timeout: 5))
            XCTAssertTrue((box.value as? NSNumber)?.boolValue == true || box.value as? String == "1")
            if provider != "Cursor" { box.click() }
        }

        // The existing provider-owned entry must survive a duplicate-name attempt.
        submit.click()
        XCTAssertTrue(sheet.staticTexts["A server already uses this name. Choose a different one."]
            .waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("archive")
        submit.click()
        XCTAssertTrue(sheet.staticTexts["Add to Cursor for your user account?"].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["archive.invalid"].exists)
        XCTAssertFalse(url.exists)
        let preview = XCTAttachment(screenshot: window.screenshot())
        preview.name = "MCP server and provider scope before saving"
        preview.lifetime = .keepAlways
        add(preview)
        submit.click()
        XCTAssertTrue(sheet.staticTexts["Added archive."].waitForExistence(timeout: 10))
        XCTAssertEqual(archive.value as? String, "Expanded")
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        // Recreate the pane and read the saved inventory before removing a different managed server.
        openMCP()
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        XCTAssertEqual(archive.value as? String, "Collapsed")
        archive.click()
        XCTAssertTrue(sheet.staticTexts["No tool names reported."].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Cursor"].exists)
        XCTAssertTrue(sheet.buttons["Remove archive"].exists)
        let search = sheet.textFields["mcp-search"]
        search.click()
        search.typeText("retire")
        XCTAssertTrue(archive.waitForNonExistence(timeout: 5))
        retire.click()
        let remove = sheet.buttons["Remove retire"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.click()
        let confirmation = sheet.staticTexts["Remove retire from Cursor?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        sheet.buttons["Cancel"].click()
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        XCTAssertTrue(retire.exists)
        remove.click()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        submit.click()
        XCTAssertTrue(sheet.staticTexts["Removed retire."].waitForExistence(timeout: 10))
        XCTAssertTrue(retire.waitForNonExistence(timeout: 5))
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.buttons["mcp-server-manual"].exists)
    }
}
