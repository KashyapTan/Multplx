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
    func testApplicationApprovalsSurviveRelaunchAndUpdateOnlyTheApprovedServer() async throws {
        let app = try await launch(connectedChat: true)
        let prompt = "Review two servers."
        send(prompt, in: app)
        try received("Requested two servers", in: app)
        try await waitForEvent("terminal")
        let badge = button("orbit-inbox-button", app)
        expect(badge, NSPredicate(format: "value CONTAINS %@", "2 approvals"))
        app.terminate()
        app.launch()
        let link = app.buttons["chat-inbox-requests"]
        try requireSetup(link.existsOrWait(timeout: 18), "Pending changes missing from conversation")
        expect(link, NSPredicate(format: "label == %@", "Review 2 requests in Inbox"))
        expect(badge, NSPredicate(format: "value CONTAINS %@", "2 approvals"))
        let sheet = app.windows["Multplx"].sheets.firstMatch
        app.typeKey(",", modifierFlags: .command)
        button("settings-user-preferences", app).click()
        XCTAssertTrue(element("settings-worker-access", app).existsOrWait(timeout: 8))
        XCTAssertFalse(sheet.buttons["Allow once"].exists)
        XCTAssertFalse(sheet.buttons["Decline"].exists)
        closeSheet(app, "Done")

        link.click()
        let category = element("orbit-inbox-category", app)
        try requireSetup(category.existsOrWait(timeout: 5), "Conversation did not open Inbox")
        category.click()
        app.menuItems["Approvals"].click()
        let search = sheet.textFields["orbit-inbox-search"]
        try requireSetup(search.existsOrWait(timeout: 5), "Inbox search missing")
        search.click()
        search.typeText("ledger")
        let east = inboxRow("permission", from: "ledger-east", in: app)
        let west = inboxRow("permission", from: "ledger-west", in: app)
        let eastID = east.identifier
        let westID = west.identifier
        XCTAssertNotEqual(eastID, westID)
        east.click()
        inboxDetail(app)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        returnedToInbox(app, category: "Approvals")
        XCTAssertEqual(search.value as? String, "ledger")
        XCTAssertTrue(east.label.contains("Pending"))
        XCTAssertTrue(west.label.contains("Pending"))

        for (row, name, action, status) in [(west, "ledger-west", "deny", "Denied"),
                                            (east, "ledger-east", "allow", "Applied")] {
            row.click()
            let child = inboxDetail(app)
            try requireSetup(child.staticTexts["Target · " + name].existsOrWait(timeout: 5), "Wrong proposal")
            let id = "orbit-inbox-" + action + "-change"
            let decision = child.buttons[id]
            try requireSetup(decision.existsOrWait(timeout: 8) && decision.wait(for: \.isEnabled, toEqual: true, timeout: 8),
                             "Missing application decision")
            revealSettingsControl(decision, in: child, paneAnchor: id)
            try requireSetup(ownsForeground(app), "Lost focus before deciding")
            decision.click()
            returnedToInbox(app, category: "Approvals")
            XCTAssertEqual(search.value as? String, "ledger")
            expect(row, NSPredicate(format: "label CONTAINS %@", status))
            XCTAssertEqual(east.identifier, eastID)
            XCTAssertEqual(west.identifier, westID)
        }
        closeSheet(app, "orbit-inbox-close")
        expect(badge, NSPredicate(format: "value CONTAINS %@", "0 approvals"))
        XCTAssertTrue(link.waitForNonExistence(timeout: 8))
        openMCP(in: app)
        let query = sheet.textFields["mcp-search"]
        query.click()
        query.typeText("ledger")
        let saved = sheet.buttons.matching(identifier: "mcp-server-ledger-east")
        XCTAssertTrue(saved.firstMatch.existsOrWait(timeout: 8))
        XCTAssertEqual(saved.count, 1)
        XCTAssertFalse(sheet.buttons["mcp-server-ledger-west"].exists)
        saved.element.click()
        XCTAssertTrue(sheet.staticTexts["Codex · Configured"].existsOrWait(timeout: 5))
        XCTAssertTrue(sheet.buttons["Remove ledger-east"].exists)
        XCTAssertFalse(sheet.buttons["Remove ledger-west"].exists)

        // The same settings inventory includes native tools without import.
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeText("lookup")
        let native = sheet.buttons["mcp-server-docs"]
        try requireSetup(native.existsOrWait(timeout: 12), "Cannot find a native server by tool")
        native.click()
        XCTAssertTrue(sheet.staticTexts["lookup"].existsOrWait(timeout: 8))
        XCTAssertTrue(sheet.buttons["mcp-library-docs"].existsOrWait(timeout: 8))
        XCTAssertFalse(sheet.buttons["Remove docs"].exists)
        XCTAssertFalse(sheet.buttons["mcp-change-codex-docs"].exists)
        for (name, source) in [("Google Drive", "Application connector"), ("handbook", "Provider plugin")] {
            query.click()
            query.typeKey("a", modifierFlags: .command)
            query.typeText(name)
            let row = sheet.buttons["mcp-server-" + name]
            try requireSetup(row.existsOrWait(timeout: 8), "Missing installed " + name)
            expect(row, NSPredicate(format: "label CONTAINS %@", source + " · Codex"))
            row.click()
            XCTAssertTrue(sheet.buttons["mcp-library-" + name].existsOrWait(timeout: 8))
            XCTAssertFalse(sheet.buttons["Remove " + name].exists)
        }
        let events = try await observed([prompt])
        XCTAssertFalse(events.contains { $0.name == "app/list" || $0.name == "account/login/start" })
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
        let profiles = sheet.buttons["Workspace settings"]
        try requireSetup(profiles.existsOrWait(timeout: 5), "Missing workspace destination")
        profiles.click()
        try requireSetup(sheet.checkBoxes["mcp-autostart"].waitForNonExistence(timeout: 5),
                         "Workspace settings must not opt into workspace startup")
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
