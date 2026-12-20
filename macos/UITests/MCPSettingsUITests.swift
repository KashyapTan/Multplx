import CoreGraphics
import Foundation
import XCTest

extension MultplxUITests {
    @MainActor
    private func openMCP(in app: XCUIApplication) {
        let sheet = app.windows["Multplx"].sheets.firstMatch
        app.typeKey(",", modifierFlags: .command)
        let tab = sheet.buttons["settings-mcp"]
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        tab.click()
        let addServer = sheet.buttons["mcp-add"]
        XCTAssertTrue(addServer.waitForExistence(timeout: 10))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: addServer)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
    }

    @MainActor @objc
    func testMCPSettingsPersistOnlyTheReviewedProviderAndConfirmRemoval() async throws {
        let app = try await launch(profile: "settings")
        let window = app.windows["Multplx"]
        let sheet = window.sheets.firstMatch
        let submit = sheet.buttons["mcp-submit"]
        let archive = sheet.buttons["mcp-server-archive"]
        let retire = sheet.buttons["mcp-server-retire"]

        openMCP(in: app)
        for server in ["manual", "retire"] {
            button("mcp-add", app).click()
            let item = sheet.textFields["mcp-name"]
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.click()
            item.typeText(server)
            sheet.textFields["mcp-url"].click()
            sheet.textFields["mcp-url"].typeText("https://archive.invalid/mcp")
            for provider in ["Codex", "Claude"] { sheet.checkBoxes[provider].click() }
            submit.click()
            XCTAssertTrue(sheet.staticTexts["Add to Cursor for this workspace?"].waitForExistence(timeout: 5))
            submit.click()
            XCTAssertTrue(sheet.staticTexts["Added " + server + "."].waitForExistence(timeout: 8))
        }
        XCTAssertTrue(retire.waitForExistence(timeout: 5))
        XCTAssertFalse(archive.exists)
        sheet.buttons["mcp-add"].click()
        let name = sheet.textFields["mcp-name"]
        let url = sheet.textFields["mcp-url"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("manual")
        url.click()
        url.typeText("https://archive.invalid/mcp")
        for provider in ["Codex", "Claude", "Cursor"] {
            let box = sheet.checkBoxes[provider]
            XCTAssertTrue(box.waitForExistence(timeout: 5))
            XCTAssertTrue((box.value as? NSNumber)?.boolValue == true || box.value as? String == "1")
            if provider != "Cursor" { box.click() }
        }

        // The existing workspace entry must survive a duplicate-name attempt.
        submit.click()
        XCTAssertTrue(sheet.staticTexts["A server already uses this name. Choose a different one."]
            .waitForExistence(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("archive")
        submit.click()
        XCTAssertTrue(sheet.staticTexts["Add to Cursor for this workspace?"].waitForExistence(timeout: 5))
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
        openMCP(in: app)
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        XCTAssertEqual(archive.value as? String, "Collapsed")
        archive.click()
        XCTAssertTrue(sheet.staticTexts["Cursor · Configured"].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Saved configuration only. No verified runtime connection is available."].exists)
        for provider in ["Codex", "Claude"] {
            let prefix = provider + " · "
            let other = NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)
            XCTAssertFalse(sheet.staticTexts.matching(other).firstMatch.exists, provider)
        }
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

    @MainActor @objc
    func testMCPSettingsSaveLocalServerWhileArgumentReviewIsExpanded() async throws {
        let root = try settingsRoot()
        let app = try await launch(profile: "settings")
        let sheet = app.windows["Multplx"].sheets.firstMatch
        openMCP(in: app)
        sheet.buttons["mcp-add"].click()
        let name = sheet.textFields["mcp-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("local-proof")
        sheet.buttons["Local command"].click()
        let profiles = sheet.buttons["Private profiles"]
        try requireSetup(profiles.existsOrWait(timeout: 5), "Missing private profile destination")
        profiles.click()
        try requireSetup(sheet.checkBoxes["mcp-autostart"].waitForNonExistence(timeout: 5),
                         "Private profile writes must not opt into workspace startup")
        let command = sheet.textFields["mcp-command"]
        XCTAssertTrue(command.waitForExistence(timeout: 5))
        command.click()
        command.typeText("/usr/bin/false")
        sheet.buttons["Add argument"].click()
        sheet.buttons["Choose…"].click()
        try chooseSettingsItem("inert-server", in: root + "/commands", app: app)
        let first = sheet.textFields["mcp-argument-1"]
        first.click()
        first.typeText("--verbose")
        sheet.buttons["Add argument"].click()
        let second = sheet.textFields["mcp-argument-2"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        sheet.buttons["Remove argument 2"].click()
        XCTAssertTrue(second.waitForNonExistence(timeout: 5))
        XCTAssertEqual(first.value as? String, "--verbose")

        let submit = sheet.buttons["mcp-submit"]
        submit.click()
        // The form can still be focused in the full path editor after choosing a file.
        // Check the reviewed executable independently from the persisted provider files.
        XCTAssertTrue(sheet.staticTexts["inert-server · Local command"].waitForExistence(timeout: 5))
        try requirePathControl("Copy executable path", in: sheet)
        assertDetailsHidden(["/commands/", "--verbose"], in: sheet)
        let title = "Review command and arguments"
        let disclosure = sheet.disclosureTriangles[title]
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
        // AppKit reports a frame that includes the title and extends outside the
        // scroll view. Only the chevron at the visible leading edge toggles it.
        let review = sheet.scrollViews.containing(.button, identifier: "copy-path").firstMatch
        let visible = review.frame.intersection(disclosure.frame)
        XCTAssertFalse(visible.isEmpty)
        review.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: visible.minX - review.frame.minX + 5, dy: visible.midY - review.frame.minY
        )).click()
        XCTAssertTrue(sheet.staticTexts["Argument 1"].waitForExistence(timeout: 5))
        XCTAssertFalse(sheet.staticTexts["Argument 2"].exists)
        assertDetailsHidden(["/commands/"], in: sheet)
        // Saving used to clear the array while SwiftUI was still rendering these rows.
        submit.click()
        XCTAssertTrue(sheet.staticTexts["Added local-proof."].waitForExistence(timeout: 10))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        openMCP(in: app)
        let servers = sheet.buttons.matching(identifier: "mcp-server-local-proof")
        XCTAssertEqual(servers.count, 1)
        servers.firstMatch.click()
        for provider in ["Codex", "Claude", "Cursor"] {
            XCTAssertTrue(sheet.staticTexts[provider + " · Configured"].waitForExistence(timeout: 5), provider)
        }
    }
}
