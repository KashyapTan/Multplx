import CoreGraphics
import Foundation
import XCTest

extension MultplxUITests {
    @MainActor
    private func openMCP(in app: XCUIApplication) {
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-mcp", in: app)
        let settings = settingsWindow(app)
        let addServer = settings.buttons["mcp-add"]
        XCTAssertTrue(addServer.existsOrWait(timeout: 10))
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
        selectSettings("settings-instructions", in: app)
        let editor = element("instructions-editor", app)
        try requireSetup(editor.wait(for: \.isHittable, toEqual: true, timeout: 10), "Missing instructions editor")
        let note = "Keep this local draft"
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(note)
        XCTAssertEqual(editor.value as? String, note)
        selectSettings("settings-user-preferences", in: app)
        let settings = settingsWindow(app)
        XCTAssertTrue(element("settings-worker-access", app).existsOrWait(timeout: 8))
        XCTAssertFalse(settings.buttons["Allow once"].exists)
        XCTAssertFalse(settings.buttons["Decline"].exists)
        button("settings-open-inbox", app).click()
        XCTAssertTrue(sheet.textFields["orbit-inbox-search"].existsOrWait(timeout: 5))
        closeSheet(app, "orbit-inbox-close")
        XCTAssertTrue(settings.buttons["settings-open-inbox"].existsOrWait(timeout: 5))
        settings.buttons["settings-close"].click()
        try sheetButton("Keep editing", app).click()
        XCTAssertTrue(editor.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(editor.value as? String, note)
        settings.buttons["settings-close"].click()
        try sheetButton("Discard changes", app).click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        expect(badge, NSPredicate(format: "value CONTAINS %@", "2 approvals"))

        link.click()
        let category = element("orbit-inbox-category", app)
        try requireSetup(category.existsOrWait(timeout: 5), "Conversation did not open Inbox")
        category.click()
        let approvals = app.buttons["inbox-filter-permission"]
        try requireSetup(approvals.existsOrWait(timeout: 5), "Missing Inbox approval filter")
        approvals.click()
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
        east.click()
        XCTAssertTrue(element("orbit-inbox-detail", app).waitForNonExistence(timeout: 5))
        returnedToInbox(app, category: "Approvals")
        XCTAssertEqual(search.value as? String, "ledger")
        XCTAssertTrue(east.label.contains("Pending"))
        XCTAssertTrue(west.label.contains("Pending"))

        for (row, name, action, status) in [(west, "ledger-west", "deny", "Declined"),
                                            (east, "ledger-east", "allow", "Allowed")] {
            row.click()
            let child = inboxDetail(app)
            try requireSetup(child.staticTexts["Target · " + name].existsOrWait(timeout: 5), "Wrong proposal")
            let id = "orbit-inbox-" + action + "-change"
            let decision = child.buttons[id]
            try requireSetup(decision.existsOrWait(timeout: 8) && decision.wait(for: \.isEnabled, toEqual: true, timeout: 8),
                             "Missing application decision")
            revealSettingsControl(decision, in: sheet, paneAnchor: id)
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
        let query = settings.textFields["mcp-search"]
        query.click()
        query.typeText("ledger")
        let saved = settings.buttons.matching(identifier: "mcp-server-ledger-east")
        XCTAssertTrue(saved.firstMatch.existsOrWait(timeout: 8))
        XCTAssertEqual(saved.count, 1)
        XCTAssertFalse(settings.buttons["mcp-server-ledger-west"].exists)
        saved.element.click()
        XCTAssertTrue(sheet.staticTexts["Codex · Configured"].existsOrWait(timeout: 5))
        XCTAssertTrue(sheet.buttons["Remove ledger-east"].exists)
        XCTAssertFalse(sheet.buttons["Remove ledger-west"].exists)

        closeSheet(app, "mcp-preview-done")
        XCTAssertEqual(query.value as? String, "ledger")

        // The same settings inventory includes native tools without import.
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeText("lookup")
        let native = settings.buttons["mcp-server-docs"]
        try requireSetup(native.existsOrWait(timeout: 12), "Cannot find a native server by tool")
        native.click()
        XCTAssertTrue(sheet.staticTexts["lookup"].existsOrWait(timeout: 8))
        XCTAssertTrue(sheet.buttons["mcp-library-docs"].existsOrWait(timeout: 8))
        XCTAssertFalse(sheet.buttons["Remove docs"].exists)
        XCTAssertFalse(sheet.buttons["mcp-change-codex-docs"].exists)
        let origin = sheet.staticTexts["mcp-preview-origin"]
        expect(origin, NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Read-only", "Read-only"))
        XCTAssertTrue(sheet.staticTexts["mcp-preview-config"].exists)
        XCTAssertFalse(sheet.buttons["mcp-edit-docs"].exists)
        closeSheet(app, "mcp-preview-close")
        for (name, source) in [("Google Drive", "Application connector"), ("handbook", "Provider plugin")] {
            query.click()
            query.typeKey("a", modifierFlags: .command)
            query.typeText(name)
            let row = settings.buttons["mcp-server-" + name]
            try requireSetup(row.existsOrWait(timeout: 8), "Missing installed " + name)
            expect(row, NSPredicate(format: "label CONTAINS %@", source + " · Codex"))
            row.click()
            XCTAssertTrue(sheet.buttons["mcp-library-" + name].existsOrWait(timeout: 8))
            XCTAssertFalse(sheet.buttons["Remove " + name].exists)
            XCTAssertFalse(sheet.buttons["mcp-edit-" + name].exists)
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
            XCTAssertEqual(query.value as? String, name)
        }
        let events = try await observed([prompt])
        XCTAssertFalse(events.contains { $0.name == "app/list" || $0.name == "account/login/start" })
    }

    @MainActor @objc
    func testMCPSettingsPersistOnlyTheReviewedProviderAndConfirmRemoval() async throws {
        let app = try await launch(profile: "settings")
        let window = app.windows["Multplx"]
        let settings = element("settings-window", app)
        let sheet = window.sheets.firstMatch
        let submit = settings.buttons["mcp-submit"]
        let archive = settings.buttons["mcp-server-archive"]
        let retire = settings.buttons["mcp-server-retire"]

        openMCP(in: app)
        for server in ["manual", "retire"] {
            button("mcp-add", app).click()
            let item = settings.textFields["mcp-name"]
            XCTAssertTrue(item.existsOrWait(timeout: 5))
            item.click()
            item.typeText(server)
            settings.textFields["mcp-url"].click()
            settings.textFields["mcp-url"].typeText("https://archive.invalid/mcp")
            for provider in ["Codex", "Claude"] { settings.checkBoxes[provider].click() }
            submit.click()
            XCTAssertTrue(settings.staticTexts["Add to Cursor for this workspace?"].existsOrWait(timeout: 5))
            submit.click()
            XCTAssertTrue(settings.staticTexts["Added " + server + "."].existsOrWait(timeout: 8))
        }
        XCTAssertTrue(retire.existsOrWait(timeout: 5))
        XCTAssertFalse(archive.exists)
        settings.buttons["mcp-add"].click()
        let name = settings.textFields["mcp-name"]
        let url = settings.textFields["mcp-url"]
        XCTAssertTrue(name.existsOrWait(timeout: 5))
        name.click()
        name.typeText("manual")
        url.click()
        url.typeText("https://archive.invalid/mcp")
        for provider in ["Codex", "Claude", "Cursor"] {
            let box = settings.checkBoxes[provider]
            XCTAssertTrue(box.existsOrWait(timeout: 5))
            XCTAssertTrue((box.value as? NSNumber)?.boolValue == true || box.value as? String == "1")
            if provider != "Cursor" { box.click() }
        }

        // The existing workspace entry must survive a duplicate-name attempt.
        submit.click()
        XCTAssertTrue(settings.staticTexts["A server already uses this name. Choose a different one."]
            .existsOrWait(timeout: 5))
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("archive")
        submit.click()
        XCTAssertTrue(settings.staticTexts["Add to Cursor for this workspace?"].existsOrWait(timeout: 5))
        XCTAssertTrue(settings.staticTexts["archive.invalid"].exists)
        XCTAssertFalse(url.exists)
        let preview = XCTAttachment(screenshot: window.screenshot())
        preview.name = "MCP server and provider scope before saving"
        preview.lifetime = .keepAlways
        add(preview)
        submit.click()
        XCTAssertTrue(settings.staticTexts["Added archive."].existsOrWait(timeout: 10))
        XCTAssertTrue(archive.existsOrWait(timeout: 5))
        XCTAssertFalse(sheet.exists)
        closeSheet(app, "Done")

        // Recreate the pane and read the saved inventory before removing a different managed server.
        openMCP(in: app)
        XCTAssertTrue(archive.existsOrWait(timeout: 5))
        reviewWindow(app, named: "P17 MCPs and integrations")
        XCTAssertFalse(sheet.exists)
        archive.click()
        XCTAssertTrue(sheet.staticTexts["Cursor · Configured"].existsOrWait(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Saved configuration only. No verified runtime connection is available."].exists)
        for provider in ["Codex", "Claude"] {
            let prefix = provider + " · "
            let other = NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", prefix, prefix)
            XCTAssertFalse(sheet.staticTexts.matching(other).firstMatch.exists, provider)
        }
        XCTAssertTrue(sheet.buttons["Remove archive"].exists)
        let config = sheet.staticTexts["mcp-preview-config"]
        expect(config, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "https://••", "https://••"))
        let origin = sheet.staticTexts["mcp-preview-origin"]
        expect(origin, NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Editable", "Editable"))
        XCTAssertTrue(sheet.buttons["mcp-edit-archive"].existsOrWait(timeout: 5))
        XCTAssertTrue(sheet.buttons["mcp-edit-archive"].isEnabled)
        assertDetailsHidden(["archive.invalid"], in: sheet)
        reviewWindow(app, named: "P18 Configuration preview")
        closeSheet(app, "mcp-preview-close")

        // Load the saved definition, then leave the editor without submitting a review.
        try requireSetup(archive.wait(for: \.isHittable, toEqual: true, timeout: 5) && ownsForeground(app),
                         "Cannot reopen the saved server")
        archive.click()
        let edit = sheet.buttons["mcp-edit-archive"]
        revealSettingsControl(edit, in: sheet)
        try requireSetup(edit.isEnabled && ownsForeground(app), "Edit unavailable")
        edit.click()
        try requireSetup(sheet.waitForNonExistence(timeout: 5) && url.existsOrWait(timeout: 10),
                         "Missing server editor")
        try requireSetup(name.exists && !name.isEnabled && name.value as? String == "archive",
                         "Expected the saved server with a fixed name")
        try requireSetup(url.value as? String == "https://archive.invalid/mcp", "Wrong saved URL")
        let cancel = settings.buttons["Cancel"]
        try requireSetup(cancel.wait(for: \.isEnabled, toEqual: true, timeout: 5)
                         && cancel.isHittable && ownsForeground(app), "Cannot cancel the server edit")
        cancel.click()
        try requireSetup(url.waitForNonExistence(timeout: 5) && archive.existsOrWait(timeout: 5)
                         && !sheet.exists && ownsForeground(app), "Cancel did not restore the saved inventory")

        let search = settings.textFields["mcp-search"]
        search.click()
        search.typeText("retire")
        XCTAssertTrue(archive.waitForNonExistence(timeout: 5))
        settings.buttons["mcp-filters"].click()
        let cursor = button("Cursor Agent", app)
        cursor.click()
        XCTAssertTrue(cursor.isSelected)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(cursor.waitForNonExistence(timeout: 5))
        try checkFilterDismissal("mcp", query: "retire", in: app)
        XCTAssertTrue(retire.isHittable)
        retire.click()
        let remove = sheet.buttons["Remove retire"]
        XCTAssertTrue(remove.existsOrWait(timeout: 5))
        revealSettingsControl(remove, in: sheet, paneAnchor: "mcp-edit-retire")
        remove.click()
        let confirmation = settings.staticTexts["Remove retire from Cursor?"]
        XCTAssertTrue(confirmation.existsOrWait(timeout: 5))
        settings.buttons["Cancel"].click()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(retire.exists)
        retire.click()
        XCTAssertTrue(remove.existsOrWait(timeout: 5))
        revealSettingsControl(remove, in: sheet, paneAnchor: "mcp-edit-retire")
        remove.click()
        XCTAssertTrue(confirmation.existsOrWait(timeout: 5))
        submit.click()
        XCTAssertTrue(settings.staticTexts["Removed retire."].existsOrWait(timeout: 10))
        XCTAssertTrue(retire.waitForNonExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "retire")
        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        XCTAssertTrue(archive.existsOrWait(timeout: 5))
        XCTAssertFalse(retire.exists)
        XCTAssertTrue(settings.buttons["mcp-server-manual"].exists)
    }

    @MainActor @objc
    func testMCPSettingsSaveLocalServerWhileArgumentReviewIsExpanded() async throws {
        let root = try settingsRoot()
        let app = try await launch(profile: "settings")
        let settings = element("settings-window", app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        openMCP(in: app)
        settings.buttons["mcp-add"].click()
        let name = settings.textFields["mcp-name"]
        XCTAssertTrue(name.existsOrWait(timeout: 5))
        name.click()
        name.typeText("local-proof")
        settings.buttons["Local command"].click()
        let profiles = settings.buttons["Workspace settings"]
        try requireSetup(profiles.existsOrWait(timeout: 5), "Missing workspace destination")
        profiles.click()
        try requireSetup(settings.checkBoxes["mcp-autostart"].waitForNonExistence(timeout: 5),
                         "Workspace settings must not opt into workspace startup")
        let command = settings.textFields["mcp-command"]
        XCTAssertTrue(command.existsOrWait(timeout: 5))
        command.click()
        command.typeText("/usr/bin/false")
        settings.buttons["Add argument"].click()
        settings.buttons["Choose…"].click()
        try chooseSettingsItem("inert-server", in: root + "/commands", app: app)
        let first = settings.textFields["mcp-argument-1"]
        first.click()
        first.typeText("--verbose")
        settings.buttons["Add argument"].click()
        let second = settings.textFields["mcp-argument-2"]
        XCTAssertTrue(second.existsOrWait(timeout: 5))
        settings.buttons["Remove argument 2"].click()
        XCTAssertTrue(second.waitForNonExistence(timeout: 5))
        XCTAssertEqual(first.value as? String, "--verbose")

        let submit = settings.buttons["mcp-submit"]
        submit.click()
        // The form can still be focused in the full path editor after choosing a file.
        // Check the reviewed executable independently from the persisted provider files.
        XCTAssertTrue(settings.staticTexts["inert-server · Local command"].existsOrWait(timeout: 5))
        try requirePathControl("Copy executable path", in: settings)
        assertDetailsHidden(["/commands/", "--verbose"], in: settings)
        let title = "Review command and arguments"
        let disclosure = settings.disclosureTriangles[title]
        XCTAssertTrue(disclosure.existsOrWait(timeout: 5))
        // AppKit reports a frame that includes the title and extends outside the
        // scroll view. Only the chevron at the visible leading edge toggles it.
        let review = settings.scrollViews.containing(.button, identifier: "copy-path").firstMatch
        let visible = review.frame.intersection(disclosure.frame)
        XCTAssertFalse(visible.isEmpty)
        review.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: visible.minX - review.frame.minX + 5, dy: visible.midY - review.frame.minY
        )).click()
        XCTAssertTrue(settings.staticTexts["Argument 1"].existsOrWait(timeout: 5))
        XCTAssertFalse(settings.staticTexts["Argument 2"].exists)
        assertDetailsHidden(["/commands/"], in: settings)
        // Saving used to clear the array while SwiftUI was still rendering these rows.
        submit.click()
        XCTAssertTrue(settings.staticTexts["Added local-proof."].existsOrWait(timeout: 10))
        closeSheet(app, "Done")
        openMCP(in: app)
        let servers = settings.buttons.matching(identifier: "mcp-server-local-proof")
        XCTAssertTrue(servers.firstMatch.existsOrWait(timeout: 8))
        XCTAssertEqual(servers.count, 1)
        servers.firstMatch.click()
        let config = sheet.staticTexts["mcp-preview-config"]
        expect(config, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "argument_count", "argument_count"))
        assertDetailsHidden(["--verbose", "inert-server", "/commands/"], in: sheet)
        for provider in ["Codex", "Claude", "Cursor"] {
            XCTAssertTrue(sheet.staticTexts[provider + " · Configured"].existsOrWait(timeout: 5), provider)
        }
    }
}
