import AppKit
import XCTest

extension MultplxUITests {
    @MainActor
    private func launchLibrary(reviewSetup: Bool = false) async throws -> XCUIApplication {
        let app = try await launch(profile: "library", reviewFirstSetup: true)
        try requireSetup(ownsForeground(app), "The signed test bundle is not in front")
        if !reviewSetup { try setUpLater(app) }
        return app
    }

    @MainActor
    private func libraryClick(_ id: String, in app: XCUIApplication,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let control = element(id, app)
        try requireSetup(control.existsOrWait(timeout: 10), "Missing " + id, file: file, line: line)
        try requireSetup(control.wait(for: \.isEnabled, toEqual: true, timeout: 8),
                         "Disabled " + id, file: file, line: line)
        // A clipped checkbox can report hittable beneath the fixed footer.
        let pane = app.windows["Multplx"].sheets.scrollViews.containing(control.elementType, identifier: id).firstMatch
        if pane.exists {
            for _ in 0..<6 where !pane.frame.contains(control.frame) {
                pane.scroll(byDeltaX: 0, deltaY: control.frame.midY < pane.frame.midY ? 160 : -160)
            }
            try requireSetup(pane.frame.contains(control.frame), "Clipped " + id, file: file, line: line)
        }
        try requireSetup(ownsForeground(app) && control.wait(for: \.isHittable, toEqual: true, timeout: 5),
                         "Cannot click " + id, file: file, line: line)
        control.click()
    }

    @MainActor
    private func libraryOption(_ title: String, from picker: String, in app: XCUIApplication) throws {
        try libraryClick(picker, in: app)
        let option = app.menuItems[title]
        try requireSetup(option.existsOrWait(timeout: 5) && option.isEnabled, "Missing option " + title)
        option.click()
    }

    @MainActor
    private func librarySearch(_ text: String, in app: XCUIApplication) throws {
        try libraryClick("library-search", in: app)
        let search = app.textFields["library-search"]
        search.typeKey("a", modifierFlags: .command)
        search.typeText(text)
        try requireSetup(search.value as? String == text, "Unexpected search query")
    }

    @MainActor
    private func libraryStatus(_ name: String, _ status: String, in app: XCUIApplication,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let row = app.staticTexts.matching(identifier: "library-status-" + name)
            .matching(NSPredicate(format: "label == %@ OR value == %@", status, status)).firstMatch
        try requireSetup(row.existsOrWait(timeout: 10), name + " should be " + status, file: file, line: line)
    }

    @MainActor
    private func openLibrary(in app: XCUIApplication) throws {
        try requireSetup(ownsForeground(app), "Lost foreground before opening Settings")
        app.typeKey(",", modifierFlags: .command)
        try libraryClick("settings-library", in: app)
        try requireSetup(app.textFields["library-search"].existsOrWait(timeout: 8), "Missing Library search")
    }

    @MainActor @objc
    func testLibrarySkipKeepsPrivateChatAndReturningUserCanFindTools() async throws {
        let app = try await launchLibrary(reviewSetup: true)
        let invite = app.buttons["library-invite"]
        XCTAssertFalse(invite.exists)
        try await connect(app)
        try requireSetup(invite.existsOrWait(timeout: 8), "Missing invitation after account verification")
        XCTAssertFalse(app.windows["Multplx"].sheets.firstMatch.exists)
        draft("Private draft", in: app)
        try libraryClick("library-skip", in: app)
        XCTAssertTrue(invite.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Private draft")
        send("Private chat", in: app)
        try received("Private chat", in: app)
        try requireSetup(ownsForeground(app), "Lost the controlled chat before relaunch")
        app.terminate()
        app.launch()
        try received("Private chat", in: app, timeout: 18)
        XCTAssertFalse(invite.exists)
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        try openLibrary(in: app)
        try librarySearch("annual-report", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        XCTAssertFalse(app.buttons["library-remove-annual-report"].exists)
        XCTAssertFalse(app.buttons["library-review"].isEnabled)
        try await observed(["Private chat"])
    }

    @MainActor @objc
    func testLibraryInviteRequiresFreshReviewAfterTheSkillChanges() async throws {
        let app = try await launchLibrary(reviewSetup: true)
        try await connect(app)
        try libraryClick("library-invite", in: app)
        try librarySearch("annual-report", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        try libraryClick("library-select-annual-report", in: app)
        try libraryClick("library-review", in: app)
        try libraryClick("library-cancel", in: app)
        XCTAssertFalse(app.buttons["library-apply"].exists)
        try libraryClick("library-review", in: app)
        try await peer("revise-skill")
        try libraryClick("library-apply", in: app)
        let error = element("library-error", app)
        try requireSetup(error.existsOrWait(timeout: 10), "Changed source must invalidate the review")
        XCTAssertFalse(app.buttons["library-apply"].exists)
        try libraryClick("library-scan", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        XCTAssertFalse(error.exists)
        XCTAssertFalse(app.buttons["library-review"].isEnabled)
        try libraryClick("library-select-all", in: app)
        try libraryClick("library-review", in: app)
        XCTAssertTrue(app.staticTexts["For Codex, Claude Code, Cursor Agent"].existsOrWait(timeout: 5))
        try libraryClick("library-apply", in: app)
        try libraryStatus("annual-report", "Enabled", in: app)
        try librarySearch("format-notes", in: app)
        try libraryStatus("format-notes", "Available", in: app)
        try librarySearch("annual-report", in: app)
        let use = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "library-skill-use-")).firstMatch
        try requireSetup(use.existsOrWait(timeout: 5), "Missing eligible chat for approved skill")
        try libraryOption("Main chat", from: use.identifier, in: app)
        transcript(app, recipient: "Orchestrator")
        let remove = app.buttons["chat-skill-remove"]
        try requireSetup(remove.existsOrWait(timeout: 5), "Skill did not reach the draft")
        XCTAssertEqual(remove.label, "Remove skill annual-report")
        remove.click()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        try await observed([])
    }

    @MainActor @objc
    func testServerSelectionPreservesDestinationsAndRequiresReviewToReenable() async throws {
        let app = try await launchLibrary()
        try openLibrary(in: app)
        try libraryOption("Cursor Agent", from: "library-source", in: app)
        for (name, status) in [("legacy", "Unsupported"), ("disabled", "Disabled at source")] {
            try librarySearch(name, in: app)
            try libraryStatus(name, status, in: app)
            let box = app.checkBoxes["library-select-" + name]
            XCTAssertTrue(box.exists)
            XCTAssertFalse(box.isEnabled)
            XCTAssertFalse(app.buttons["library-select-all"].isEnabled)
        }
        try librarySearch("archive", in: app)
        try libraryStatus("archive", "Available", in: app)
        let details = app.buttons["library-details-archive"]
        let command = app.staticTexts["Local command"]
        XCTAssertEqual(details.value as? String, "Collapsed")
        XCTAssertFalse(command.exists)
        try libraryClick("library-details-archive", in: app)
        XCTAssertTrue(command.existsOrWait(timeout: 5))
        XCTAssertEqual(details.value as? String, "Expanded")
        try libraryClick("library-details-archive", in: app)
        XCTAssertTrue(command.waitForNonExistence(timeout: 5))
        XCTAssertEqual(details.value as? String, "Collapsed")
        try libraryClick("library-select-archive", in: app)
        try libraryOption("Claude Code", from: "library-destinations", in: app)
        try libraryOption("Reviewer", from: "library-roles", in: app)
        try libraryClick("library-review", in: app)
        XCTAssertTrue(app.staticTexts["For Codex, Cursor Agent"].existsOrWait(timeout: 5))
        XCTAssertTrue(app.staticTexts["Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer"].exists)
        let preview = XCTAttachment(screenshot: app.windows["Multplx"].screenshot())
        preview.name = "Cursor server with selected destinations and roles"
        preview.lifetime = .keepAlways
        add(preview)
        try libraryClick("library-apply", in: app)
        try libraryStatus("archive", "Enabled", in: app)
        try libraryClick("library-toggle-archive", in: app)
        try libraryStatus("archive", "Off", in: app)
        closeSheet(app, "Done")

        try openLibrary(in: app)
        try librarySearch("archive", in: app)
        try libraryStatus("archive", "Off", in: app)
        try libraryClick("library-toggle-archive", in: app)
        XCTAssertTrue(app.staticTexts["For Codex, Cursor Agent"].existsOrWait(timeout: 5))
        try libraryClick("library-apply", in: app)
        try libraryStatus("archive", "Enabled", in: app)
        XCTAssertTrue(app.staticTexts["For Codex, Cursor Agent"].exists)
        try libraryClick("library-remove-archive", in: app)
        try libraryClick("library-cancel", in: app)
        try libraryStatus("archive", "Enabled", in: app)
        try libraryClick("library-remove-archive", in: app)
        try libraryClick("library-confirm-remove", in: app)
        try libraryStatus("archive", "Available", in: app)
        XCTAssertFalse(app.buttons["library-toggle-archive"].exists)
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }

    @MainActor @objc
    func testProjectToolsStayWithTheRegisteredCheckout() async throws {
        let app = try await launchLibrary()
        let sheet = app.windows["Multplx"].sheets.firstMatch
        app.typeKey(",", modifierFlags: .command)
        try libraryClick("settings-folders", in: app)
        try requireSetup(sheet.staticTexts["Add a local Git repository to get started."].existsOrWait(timeout: 10),
                         "Expected a workspace without projects")
        sheet.buttons["Add project"].click()
        let path = try settingsRoot() + "/Local Checkouts/store-api"
        try libraryClick("projects-input", in: app)
        let input = sheet.textFields["projects-input"]
        input.typeText(path)
        try requireSetup(input.value as? String == path, "Wrong fixture checkout")
        sheet.buttons["Register"].click()
        try requireSetup(sheet.staticTexts["1 registered"].existsOrWait(timeout: 10), "Project registration failed")
        try libraryClick("settings-library", in: app)
        try librarySearch("project-api", in: app)
        XCTAssertTrue(sheet.staticTexts["No matching tools"].existsOrWait(timeout: 5))
        try libraryOption("store-api", from: "library-project", in: app)
        try librarySearch("project-api", in: app)
        try libraryStatus("project-api", "Available", in: app)
        try libraryClick("library-select-project-api", in: app)
        try libraryClick("library-review", in: app)
        XCTAssertTrue(sheet.staticTexts["Shared · store-api only · Enable"].existsOrWait(timeout: 5))
        try libraryClick("library-apply", in: app)
        try libraryStatus("project-api", "Enabled", in: app)
        try libraryOption("Workspace", from: "library-project", in: app)
        try librarySearch("project-api", in: app)
        XCTAssertTrue(sheet.staticTexts["No matching tools"].existsOrWait(timeout: 5))
        XCTAssertFalse(sheet.buttons["library-remove-project-api"].exists)
        try libraryOption("store-api", from: "library-project", in: app)
        try librarySearch("project-api", in: app)
        try libraryStatus("project-api", "Enabled", in: app)
    }

    @MainActor @objc
    func testServerVariableConsentIsLimitedToOneReview() async throws {
        let app = try await launchLibrary()
        try openLibrary(in: app)
        try librarySearch("receipts", in: app)
        try libraryStatus("receipts", "Available", in: app)
        try libraryClick("library-select-receipts", in: app)
        let apply = app.buttons["library-apply"]
        for review in 1...2 {
            try libraryClick("library-review", in: app)
            try requireSetup(app.checkBoxes["library-environment-receipts"].existsOrWait(timeout: 5),
                             "Missing review of service variable")
            XCTAssertFalse(apply.isEnabled)
            try libraryClick("library-environment-receipts", in: app)
            XCTAssertTrue(apply.isEnabled)
            try libraryClick(review == 1 ? "library-cancel" : "library-apply", in: app)
        }
        try libraryStatus("receipts", "Needs sign-in", in: app)
        try libraryClick("library-toggle-receipts", in: app)
        try libraryStatus("receipts", "Off", in: app)
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }

    @MainActor @objc
    func testImportedChatIsOptInSearchableAndSeparateFromTheDraft() async throws {
        let app = try await launchLibrary()
        draft("Keep my draft", in: app)
        try openLibrary(in: app)
        try libraryClick("history-import-open", in: app)
        let empty = app.staticTexts["Choose files to review your first chat."]
        let answer = app.staticTexts["Invoice total is 42."]
        try requireSetup(empty.existsOrWait(timeout: 8), "Scanning tools should not import chats")
        XCTAssertFalse(answer.exists)
        try libraryClick("history-choose", in: app)
        try chooseSettingsItem("Invoice.jsonl", in: settingsRoot() + "/user/.codex/sessions", app: app)
        try requireSetup(answer.existsOrWait(timeout: 8), "Missing reply preview")
        XCTAssertFalse(app.buttons["history-save"].isEnabled)
        try libraryClick("history-select-0", in: app)
        try libraryClick("history-save", in: app)
        try requireSetup(app.buttons["history-remove"].existsOrWait(timeout: 8), "No saved chat")
        try libraryClick("history-done", in: app)
        XCTAssertTrue(answer.waitForNonExistence(timeout: 5))
        try libraryClick("history-import-open", in: app)
        try requireSetup(answer.existsOrWait(timeout: 8), "Missing saved chat on reopen")
        let search = app.textFields["history-search"]
        for term in ["missing", "invoice"] {
            try libraryClick("history-search", in: app)
            search.typeKey("a", modifierFlags: .command)
            search.typeText(term)
            search.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
            let result = term == "missing" ? app.staticTexts["No matching chats."] : answer
            XCTAssertTrue(result.existsOrWait(timeout: 8))
        }
        try libraryClick("history-remove", in: app)
        try sheetButton("Remove copy", app).click()
        XCTAssertTrue(app.staticTexts["No matching chats."].existsOrWait(timeout: 8))
        try libraryClick("history-done", in: app)
        try requireSetup(search.waitForNonExistence(timeout: 5), "Archive remained open")
        closeSheet(app, "Done")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep my draft")
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }
}
