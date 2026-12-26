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
    private func libraryClick(_ id: String, in app: XCUIApplication, button: XCUIElement? = nil,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let control = button ?? element(id, app)
        try requireSetup(control.existsOrWait(timeout: 10), "Missing " + id, file: file, line: line)
        try requireSetup(control.isEnabled || control.wait(for: \.isEnabled, toEqual: true, timeout: 8),
                         "Disabled " + id, file: file, line: line)
        let pane = app.windows["Multplx"].sheets.scrollViews.containing(control.elementType, identifier: id).firstMatch
        if pane.exists { try scrollIntoLibraryPane(control, id: id, pane: pane, file: file, line: line) }
        let hittable = control.isHittable || control.wait(for: \.isHittable, toEqual: true, timeout: 5)
        try requireSetup(hittable && ownsForeground(app),
                         "Cannot click " + id, file: file, line: line)
        control.click()
    }

    @MainActor
    private func scrollIntoLibraryPane(_ control: XCUIElement, id: String, pane: XCUIElement,
                                       file: StaticString = #filePath, line: UInt = #line) throws {
        // A clipped checkbox can report hittable beneath the fixed footer.
        for _ in 0..<6 where !pane.frame.contains(control.frame) {
            pane.scroll(byDeltaX: 0, deltaY: control.frame.midY < pane.frame.midY ? 160 : -160)
        }
        try requireSetup(pane.frame.contains(control.frame), "Clipped " + id, file: file, line: line)
    }

    @MainActor
    private func libraryOption(_ title: String, from picker: String, in app: XCUIApplication) throws {
        try libraryClick(picker, in: app)
        let option = app.menuItems[title]
        try requireSetup(option.existsOrWait(timeout: 5) && option.isEnabled, "Missing option " + title)
        option.click()
    }

    @MainActor
    private func librarySearch(_ text: String, in app: XCUIApplication,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        try libraryClick("library-search", in: app, file: file, line: line)
        let search = app.textFields["library-search"]
        search.typeKey("a", modifierFlags: .command)
        search.typeText(text)
        try requireSetup(search.value as? String == text, "Unexpected search query", file: file, line: line)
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

    @MainActor
    private func reopenLibrary(in app: XCUIApplication) throws {
        closeSheet(app, "Done")
        try requireSetup(ownsForeground(app), "Lost foreground before relaunch")
        app.terminate()
        app.launch()
        try requireSetup(element("chat-composer", app).existsOrWait(timeout: 18), "Missing workspace after relaunch")
        try openLibrary(in: app)
    }

    @MainActor
    private func reviewShows(_ text: String, in app: XCUIApplication,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let detail = app.windows["Multplx"].sheets.staticTexts.matching(
            NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", text, text)).firstMatch
        try requireSetup(detail.existsOrWait(timeout: 5), "Missing review detail " + text, file: file, line: line)
    }

    @MainActor
    private func expandReview(_ title: String, in app: XCUIApplication,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let disclosure = app.buttons[title]
        try requireSetup(disclosure.existsOrWait(timeout: 5), "Missing " + title, file: file, line: line)
        XCTAssertEqual(disclosure.value as? String, "Collapsed", file: file, line: line)
        try libraryClick(title, in: app, button: disclosure, file: file, line: line)
        XCTAssertEqual(disclosure.value as? String, "Expanded", file: file, line: line)
    }

    @MainActor
    private func checkAccess(_ summary: String, providers: String, roles: String? = nil,
                             in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) throws {
        let destinations = app.staticTexts[providers]
        try expandReview(summary, in: app, file: file, line: line)
        XCTAssertTrue(destinations.existsOrWait(timeout: 5), file: file, line: line)
        if let roles { XCTAssertTrue(app.staticTexts[roles].exists, file: file, line: line) }
        let disclosure = app.buttons[summary]
        try libraryClick(summary, in: app, button: disclosure, file: file, line: line)
        XCTAssertEqual(disclosure.value as? String, "Collapsed", file: file, line: line)
        XCTAssertTrue(destinations.waitForNonExistence(timeout: 5), file: file, line: line)
    }

    // Check the exact review targets without writing to the system clipboard.
    @MainActor
    private func inspectPaths(_ entries: [(label: String, path: String)], in app: XCUIApplication,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let buttons = app.windows["Multplx"].sheets.buttons.matching(identifier: "show-path")
        let details = app.staticTexts.matching(identifier: "path-details")
        let heading = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == 'Full path' OR title == 'Full path' OR identifier == 'Full path'")).firstMatch
        func checkValues(open: String? = nil) throws {
            for (label, path) in entries {
                let matches = buttons.matching(NSPredicate(format: "label == %@", label))
                try requireSetup(matches.count == 1, "Expected one " + label, file: file, line: line)
                XCTAssertEqual(matches.firstMatch.value as? String ?? "", open == label ? path : "",
                               label, file: file, line: line)
            }
        }
        for (label, path) in entries {
            try checkValues()
            let matchesPath = NSPredicate(format: "value == %@ OR label == %@", path, path)
            let text = app.staticTexts.matching(matchesPath).firstMatch
            XCTAssertFalse(details.firstMatch.exists || text.exists || heading.exists, file: file, line: line)
            let show = buttons.matching(NSPredicate(format: "label == %@", label))
            let revealed = show.matching(NSPredicate(format: "value == %@", path)).firstMatch
            try libraryClick("show-path", in: app, button: show.firstMatch, file: file, line: line)
            try requireSetup(revealed.existsOrWait(timeout: 5), "Missing exact " + label, file: file, line: line)
            try checkValues(open: label)
            // AppKit can omit the entire child window from a sheet’s accessibility tree.
            // Keep the exact button value mandatory and verify the popover text whenever exposed.
            if details.firstMatch.existsOrWait(timeout: 1) {
                let exact = details.matching(matchesPath).firstMatch
                try requireSetup(exact.existsOrWait(timeout: 5), "Missing exact path in review", file: file, line: line)
            } else if heading.exists {
                // Native selectable text sometimes omits the SwiftUI identifier.
                try requireSetup(text.existsOrWait(timeout: 5), "Missing path under Full path", file: file, line: line)
            }
            try requireSetup(ownsForeground(app), "Lost foreground during review", file: file, line: line)
            captureReview("Opened path details — " + label, in: app)
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            try requireSetup(revealed.waitForNonExistence(timeout: 5), "Path still announced", file: file, line: line)
            try requireSetup(details.firstMatch.waitForNonExistence(timeout: 5), "Path remained open", file: file, line: line)
            XCTAssertFalse(text.exists || heading.exists, file: file, line: line)
            try checkValues()
        }
    }

    @MainActor
    private func captureReview(_ name: String, in app: XCUIApplication) {
        let preview = XCTAttachment(screenshot: app.windows["Multplx"].screenshot())
        preview.name = name
        preview.lifetime = .keepAlways
        add(preview)
    }

    @MainActor
    private func waitForLedger(_ state: String, handshakes: Int,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        repeat {
            let lease = try await ledger()
            if lease.state == state && lease.handshakes == handshakes { return }
            try await Task.sleep(for: .milliseconds(80))
        } while ContinuousClock.now < deadline
        try requireSetup(false, "Expected \(state) server after \(handshakes) handshakes", file: file, line: line)
    }

    private struct Ledger: Decodable {
        let state: String
        let handshakes: Int
    }

    private func ledger() async throws -> Ledger {
        try JSONDecoder().decode(Ledger.self, from: await fixtureRequest("ledger"))
    }

    @MainActor
    private func enableServerStartup(in sheet: XCUIElement, app: XCUIApplication) throws {
        let id = "mcp-autostart"
        let pane = sheet.scrollViews.containing(.checkBox, identifier: id).element
        let start = pane.checkBoxes[id]
        try requireSetup(start.existsOrWait(timeout: 5), "Missing startup option")
        try scrollIntoLibraryPane(start, id: id, pane: pane)
        try requireSetup(start.label == "Start now and when Multplx opens" && start.isEnabled,
                         "Unexpected or disabled startup option")
        let before = start.value
        try requireSetup((before as? NSNumber)?.boolValue == false || before as? String == "0",
                         "Startup must be off by default")
        // AppKit reports the checkbox and its label as a single frame. After
        // scrolling, XCTest can reject the whole row. Click the visible square once.
        let bounds = pane.frame
        let box = start.frame
        try requireSetup(!box.isEmpty && box.width >= box.height && bounds.contains(box) && ownsForeground(app),
                         "Startup option is outside the active MCP form")
        pane.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: box.minX - bounds.minX + box.height / 2, dy: box.midY - bounds.minY
        )).click()
        let after = start.value
        try requireSetup((after as? NSNumber)?.boolValue == true || after as? String == "1",
                         "Clicking the startup checkbox did not enable it")
    }

    @MainActor @objc
    func testLocalServerStartsOnlyAfterAddAndRestartsOnceUntilDisabled() async throws {
        let app = try await launch(profile: "startup")
        let directory = try settingsRoot() + "/commands"
        let sheet = app.windows["Multplx"].sheets.firstMatch
        try requireSetup(ownsForeground(app), "Lost foreground before opening Settings")
        app.typeKey(",", modifierFlags: .command)
        try libraryClick("settings-mcp", in: app)
        try libraryClick("mcp-add", in: app)
        try libraryClick("mcp-name", in: app)
        sheet.textFields["mcp-name"].typeText("ledger")
        let local = sheet.buttons["Local command"]
        try requireSetup(local.isHittable && ownsForeground(app), "Missing command option")
        local.click()
        for (id, path) in [("mcp-command", directory + "/local-ledger"), ("mcp-cwd", directory)] {
            try libraryClick(id, in: app)
            let field = sheet.textFields[id]
            try requireSetup(ownsForeground(app), "Lost foreground before entering fixture path")
            field.typeText(path)
            try requireSetup(field.value as? String == path, "Unexpected fixture path")
        }
        try enableServerStartup(in: sheet, app: app)
        try libraryClick("mcp-submit", in: app)
        try reviewShows("Start now and when Multplx opens", in: app)
        try reviewShows("local-ledger", in: app)
        try requirePathControl("Copy executable path", in: sheet)
        try requirePathControl("Copy working directory path", in: sheet)
        assertDetailsHidden(["/commands/", "[]"], in: sheet)
        captureReview("Local server before starting with Multplx", in: app)
        let pending = try await ledger()
        XCTAssertEqual(pending.state, "new", "Review ran an unapproved command")
        XCTAssertEqual(pending.handshakes, 0)
        try libraryClick("mcp-submit", in: app)
        try reviewShows("Added ledger to Tool library.", in: app)
        try await waitForLedger("running", handshakes: 1)
        let registrations = sheet.buttons.matching(identifier: "mcp-server-ledger")
        XCTAssertTrue(registrations.firstMatch.existsOrWait(timeout: 8))
        XCTAssertEqual(registrations.count, 1)
        expect(registrations.element, NSPredicate(format: "value == %@", "Expanded"))
        XCTAssertFalse(sheet.buttons["Remove ledger"].exists)
        try libraryClick("mcp-library-ledger", in: app)
        try librarySearch("ledger", in: app)
        try libraryStatus("ledger", "Enabled", in: app)
        try reviewShows("Start with Multplx · Running", in: app)
        closeSheet(app, "Done")
        try requireSetup(ownsForeground(app), "Lost foreground before restarting local server")
        app.terminate()
        try await waitForLedger("stopped", handshakes: 1)
        app.launch()
        try requireSetup(element("chat-composer", app).existsOrWait(timeout: 18), "Missing workspace after relaunch")
        // Confirm startup without visiting Settings or starting a provider turn.
        try await waitForLedger("running", handshakes: 2)
        try openLibrary(in: app)
        try librarySearch("ledger", in: app)
        try libraryStatus("ledger", "Enabled", in: app)
        try reviewShows("Start with Multplx · Running", in: app)
        try libraryClick("library-toggle-ledger", in: app)
        try libraryStatus("ledger", "Off", in: app)
        try await waitForLedger("stopped", handshakes: 2)
        try reopenLibrary(in: app)
        try librarySearch("ledger", in: app)
        try libraryStatus("ledger", "Off", in: app)
        try await waitForLedger("stopped", handshakes: 2)
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }

    @MainActor @objc
    func testLibrarySelectsHelperBundleAndAddsNestedEndpointAcrossRelaunch() async throws {
        let app = try await launch(profile: "compatibility")
        try openLibrary(in: app)
        try librarySearch("monthly-sales", in: app)
        try libraryStatus("monthly-sales", "Available", in: app)
        try libraryClick("library-select-monthly-sales", in: app)
        try libraryClick("library-review", in: app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        try checkAccess("All 3 providers · All roles", providers: "For Codex, Claude Code, Cursor Agent", in: app)
        assertDetailsHidden(["run.sh", "select.sql", ".codex/skills/"], in: sheet)
        try expandReview("2 supporting files · 1 executable", in: app)
        try reviewShows("run.sh (executable)", in: app)
        try reviewShows("select.sql", in: app)
        try requirePathControl("Copy supporting file 1 path", in: sheet)
        try requirePathControl("Copy supporting file 2 path", in: sheet)
        assertDetailsHidden(["scripts/run.sh", "references/select.sql", ".codex/skills/"], in: sheet)
        try inspectPaths([("Show supporting file 1 path", "references/select.sql"),
                          ("Show supporting file 2 path", "scripts/run.sh")], in: app)
        try libraryClick("library-apply", in: app)
        try libraryStatus("monthly-sales", "Enabled", in: app)

        try librarySearch("invoices", in: app)
        try libraryStatus("invoices", "Available", in: app)
        XCTAssertTrue(app.checkBoxes["library-select-invoices"].isEnabled)
        try libraryClick("library-add-invoices", in: app)
        try requireSetup(sheet.buttons["127.0.0.1:31419"].existsOrWait(timeout: 5), "Missing endpoint host")
        assertDetailsHidden(["/v1/invoices/export"], in: sheet)
        try expandReview("127.0.0.1:31419", in: app)
        try reviewShows("127.0.0.1:31419/v1/invoices/export", in: app)
        XCTAssertFalse(app.checkBoxes["library-autostart-invoices"].exists)
        try libraryClick("library-cancel", in: app)
        try libraryStatus("invoices", "Available", in: app)
        XCTAssertFalse(app.buttons["library-remove-invoices"].exists)
        XCTAssertFalse(app.buttons["library-review"].isEnabled)
        try libraryClick("library-add-invoices", in: app)
        try libraryClick("library-apply", in: app)
        try libraryStatus("invoices", "Enabled", in: app)

        try reopenLibrary(in: app)
        for name in ["monthly-sales", "invoices"] {
            try librarySearch(name, in: app)
            try libraryStatus(name, "Enabled", in: app)
            XCTAssertEqual(app.buttons.matching(identifier: "library-remove-" + name).count, 1)
            XCTAssertFalse(app.buttons["library-add-" + name].exists)
        }
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }

    @MainActor @objc
    func testLibraryWrappedServerRequiresFreshEnvironmentConsent() async throws {
        let app = try await launch(profile: "compatibility")
        try openLibrary(in: app)
        try librarySearch("inventory", in: app)
        try libraryStatus("inventory", "Available", in: app)
        try libraryClick("library-select-inventory", in: app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        for review in 1...2 {
            try libraryClick("library-review", in: app)
            try reviewShows("inventory-wrapper", in: app)
            try requirePathControl("Copy executable path", in: sheet)
            try requirePathControl("Copy working directory path", in: sheet)
            assertDetailsHidden(["/commands/", "--offline", "[]"], in: sheet)
            if review == 1 { captureReview("Wrapped command before inspecting arguments", in: app) }
            try expandReview("1 argument", in: app)
            try reviewShows("--offline", in: app)
            assertDetailsHidden(["/commands/", #"["--offline"]"#], in: sheet)
            let approval = app.checkBoxes["library-environment-inventory"]
            try requireSetup(approval.existsOrWait(timeout: 5), "Missing environment approval")
            XCTAssertTrue((approval.label + approval.title).contains("LIBRARY_FIXTURE_MISSING_KEY"))
            XCTAssertFalse(app.buttons["library-apply"].isEnabled)
            try libraryClick("library-environment-inventory", in: app)
            XCTAssertTrue(app.buttons["library-apply"].isEnabled)
            try libraryClick(review == 1 ? "library-cancel" : "library-apply", in: app)
        }
        try libraryStatus("inventory", "Needs sign-in", in: app)
        try libraryClick("library-credentials-inventory", in: app)
        let session = app.buttons["library-session-inventory"]
        XCTAssertFalse(session.isEnabled)
        let input = "library-credential-LIBRARY_FIXTURE_MISSING_KEY"
        try libraryClick(input, in: app)
        try requireSetup(ownsForeground(app), "Lost foreground before entering fixture value")
        app.secureTextFields[input].typeText("fixture-only")
        try libraryClick("library-session-inventory", in: app)
        try libraryStatus("inventory", "Enabled", in: app)
        XCTAssertTrue(app.buttons["library-forget-inventory"].isEnabled)
        try reopenLibrary(in: app)
        try librarySearch("inventory", in: app)
        try libraryStatus("inventory", "Needs sign-in", in: app)
        XCTAssertTrue(app.buttons["library-credentials-inventory"].isEnabled)
        XCTAssertFalse(element("library-startup-inventory", app).exists)
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }

    @MainActor @objc
    func testLibrarySkipKeepsPrivateChatAndReturningUserCanFindTools() async throws {
        let app = try await launchLibrary(reviewSetup: true)
        let invite = app.buttons["library-invite"]
        XCTAssertFalse(invite.exists)
        try await connect(app, chooseFile: true)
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
    func testLibraryRefreshKeepsBulkChoicesAndIsolatesOneChangedSkill() async throws {
        let app = try await launch(profile: "bulk-skills")
        try openLibrary(in: app)
        // Each fixture summary is “Read the <name> guide.” Narrow the search
        // to the source that changes, even when it is outside the rendered rows.
        try librarySearch("annual-report guide", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        try librarySearch("annual-report", in: app)
        try requireSetup(app.staticTexts["Found locally · 32"].existsOrWait(timeout: 8),
                         "Expected all 32 local skills before selecting")
        try libraryClick("library-select-visible", in: app)
        XCTAssertTrue(app.staticTexts["32 selected"].existsOrWait(timeout: 5))
        try libraryOption("Claude Code", from: "library-destinations", in: app)
        try libraryOption("Reviewer", from: "library-roles", in: app)
        try librarySearch("annual-report-31", in: app)
        try libraryStatus("annual-report-31", "Available", in: app)
        try libraryClick("library-review", in: app)
        try await peer("revise-skill")
        try libraryClick("library-scan", in: app)
        let apply = button("library-apply", app)
        expect(apply, NSPredicate(format: "enabled == true AND (label == %@ OR title == %@)", "Apply 31", "Apply 31"))
        try reviewShows("1 set aside. Only reviewed tools will be saved.", in: app)
        try checkAccess("Codex, Cursor Agent · 5 roles", providers: "For Codex, Cursor Agent",
                        roles: "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer", in: app)
        try libraryClick("library-cancel", in: app)
        XCTAssertEqual(app.textFields["library-search"].value as? String, "annual-report-31")
        XCTAssertTrue(app.staticTexts["32 selected"].existsOrWait(timeout: 5))
        try expandReview("1 set aside · Review changes", in: app)
        try reviewShows("The tool configuration changed.", in: app)
        let renew = "Review latest version of annual-report"
        try libraryClick(renew, in: app, button: app.buttons[renew])
        XCTAssertTrue(element("library-held", app).waitForNonExistence(timeout: 5))
        try libraryClick("library-review", in: app)
        try checkAccess("Codex, Cursor Agent · 5 roles", providers: "For Codex, Cursor Agent",
                        roles: "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer", in: app)
        try libraryClick("library-apply", in: app)
        try reviewShows("Saved 32 items.", in: app)
        try libraryStatus("annual-report-31", "Enabled", in: app)
        try librarySearch("annual-report guide", in: app)
        try libraryStatus("annual-report", "Enabled", in: app)
        try await observed([])
    }

    @MainActor @objc
    func testLibraryInviteRequiresFreshReviewAfterTheSkillChanges() async throws {
        let app = try await launchLibrary(reviewSetup: true)
        try await connect(app, chooseFile: true)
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
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        XCTAssertTrue(element("library-held", app).existsOrWait(timeout: 5))
        XCTAssertFalse(app.buttons["library-review"].isEnabled)
        try libraryClick("library-select-all", in: app)
        try libraryClick("library-review", in: app)
        try checkAccess("All 3 providers · All roles", providers: "For Codex, Claude Code, Cursor Agent", in: app)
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
    func testLibraryBulkAssignmentAutocompleteAndRemovalLeaveSourcesAvailable() async throws {
        let app = try await launch(connectedChat: true, profile: "library")
        try await peer("hold-catalog")
        try openLibrary(in: app)
        let filterMenu = app.menuButtons["library-filters"]
        func expectFilters(_ name: String) {
            expect(filterMenu, NSPredicate(format: "label == %@ OR title == %@", name, name))
        }
        func showLocalSkills() throws {
            for (category, value) in [("Source", "Local files"), ("Type", "Skill")] {
                try libraryClick("library-filters", in: app)
                // Each inline picker repeats its title inside the submenu.
                // Hover the direct child, then choose from that submenu only.
                let filters = filterMenu.children(matching: .menu).element
                let submenu = filters.children(matching: .menuItem)[category]
                try requireSetup(submenu.existsOrWait(timeout: 5) && submenu.isHittable, "Missing library filter " + category)
                submenu.hover()
                let item = submenu.children(matching: .menu).element.children(matching: .menuItem)[value]
                try requireSetup(item.wait(for: \.isHittable, toEqual: true, timeout: 5) && item.isEnabled,
                                 "Missing filter option " + value)
                item.hover()
                try requireSetup(ownsForeground(app) && item.isHittable && (item.title == value || item.label == value),
                                 "Lost filter option " + value)
                if category == "Source" {
                    app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
                } else {
                    // Hittability does not establish which item Return
                    // will activate. Target the verified Type row directly.
                    item.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
                }
                try requireSetup(filters.waitForNonExistence(timeout: 5), "Filter menu did not dismiss")
                if category == "Source" { expectFilters("Local files") }
            }
        }
        func verifyLocalSkills(_ section: String) throws {
            expectFilters("Local files, Skill")
            try requireSetup(app.staticTexts[section + " · 2"].existsOrWait(timeout: 5),
                             "Expected two local skills under " + section)
        }
        try await waitForEvent("catalog-held")
        try librarySearch("annual-report", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        try libraryClick("library-select-annual-report", in: app)
        try await peer("release-catalog")
        try await waitForEvent("app/installed")
        let mode = element("library-catalog-mode", app)
        expect(mode, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@",
                                 "Installed and authorized tools", "Installed and authorized tools"))
        try librarySearch("Slack", in: app)
        XCTAssertTrue(element("library-status-Slack", app).existsOrWait(timeout: 10))
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        let installed = try await observed([])
        XCTAssertFalse(installed.contains { $0.name == "app/list" })
        try libraryClick("library-full-catalog", in: app)
        // The controlled directory has two pages. Only the explicit action
        // should request either page, even when searching the installed list.
        try await waitForEvent("app/list", count: 2)
        try await waitForEvent("app/installed", count: 2)
        expect(mode, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Full directory", "Full directory"))
        let complete = try await observed([])
        XCTAssertEqual(complete.filter { $0.name == "app/list" }.count, 2)
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        let query = app.textFields["library-search"]
        XCTAssertEqual(query.value as? String, "Slack")
        try requireSetup(ownsForeground(app), "Lost foreground before clearing library search")
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        try requireSetup(query.exists && ((query.value as? String) ?? "").isEmpty, "Library search did not clear")
        try showLocalSkills()
        try verifyLocalSkills("Found locally")
        try libraryStatus("annual-report", "Available", in: app)
        try libraryClick("library-select-visible", in: app)
        XCTAssertTrue(app.staticTexts["2 selected"].existsOrWait(timeout: 5))
        try libraryClick("library-review", in: app)
        try libraryClick("library-apply", in: app)
        for name in ["annual-report", "format-notes"] {
            try libraryStatus(name, "Enabled", in: app)
        }
        closeSheet(app, "Done")
        primary(app)
        let editor = element("chat-composer", app)
        let row = app.buttons["composer-tool-annual-report"]
        let remove = app.buttons["chat-skill-remove"]
        for prefix in ["/", "@"] {
            draft("Keep " + prefix + "annual", in: app)
            try requireSetup(row.existsOrWait(timeout: 8) && row.isEnabled, "Missing skill suggestion")
            if prefix == "/" {
                editor.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
            } else {
                row.click()
            }
            try requireSetup(remove.existsOrWait(timeout: 5), "Autocomplete did not attach a skill")
            XCTAssertEqual(remove.label, "Remove skill annual-report")
            XCTAssertEqual(editor.value as? String, "Keep ")
            remove.click()
            XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        }
        button("chat-composer-tools", app).click()
        let search = app.textFields["composer-tool-search"]
        try requireSetup(search.existsOrWait(timeout: 5) && ownsForeground(app), "Tool search unavailable")
        search.click()
        search.typeText("annual-report")
        try requireSetup(row.existsOrWait(timeout: 8), "Missing skill in tool picker")
        XCTAssertFalse(app.buttons["composer-tool-format-notes"].exists)
        row.click()
        try requireSetup(remove.existsOrWait(timeout: 5), "Picker did not attach a skill")
        remove.click()
        button("chat-composer-tools", app).click()
        button("composer-tool-history", app).click()
        XCTAssertTrue(element("composer-activity", app).existsOrWait(timeout: 5))
        button("Close skills and tools", app).click()
        try await observed([])
        closeSheet(app)
        try openLibrary(in: app)
        // Reopening the pane must preserve the applied filters.
        try verifyLocalSkills("In Multplx")
        try libraryClick("library-select-visible", in: app)
        XCTAssertTrue(app.staticTexts["2 selected"].existsOrWait(timeout: 5))
        try libraryClick("library-remove-selected", in: app)
        try reviewShows("Original files", in: app)
        try libraryClick("library-confirm-remove", in: app)
        for name in ["annual-report", "format-notes"] {
            try libraryStatus(name, "Available", in: app)
        }
        try await observed([])
    }

    @MainActor @objc
    func testServerSelectionPreservesDestinationsAndRequiresReviewToReenable() async throws {
        let app = try await launchLibrary()
        try openLibrary(in: app)
        try libraryOption("Cursor Agent", from: "library-source", in: app)
        for (name, status) in [("relocated", "Needs changes"), ("disabled", "Disabled at source")] {
            try librarySearch(name, in: app)
            try libraryStatus(name, status, in: app)
            let box = app.checkBoxes["library-select-" + name]
            XCTAssertTrue(box.exists)
            XCTAssertFalse(box.isEnabled)
            XCTAssertFalse(app.buttons["library-select-all"].isEnabled)
            XCTAssertFalse(app.buttons["library-add-" + name].exists)
            if name == "relocated" {
                try reviewShows("Set cwd to an existing working directory", in: app)
                try await peer("restore-directory")
                try libraryClick("library-recheck-relocated", in: app)
                try libraryStatus("relocated", "Available", in: app)
                XCTAssertTrue(box.isEnabled)
                XCTAssertTrue(app.buttons["library-add-relocated"].isEnabled)
            }
        }
        try librarySearch("legacy", in: app)
        try libraryStatus("legacy", "Available", in: app)
        XCTAssertTrue(app.checkBoxes["library-select-legacy"].isEnabled)
        try libraryClick("library-add-legacy", in: app)
        try expandReview("example.invalid", in: app)
        try reviewShows("example.invalid/mcp", in: app)
        try libraryClick("library-cancel", in: app)
        try librarySearch("archive", in: app)
        try libraryStatus("archive", "Available", in: app)
        let details = app.buttons["library-details-archive"]
        let command = app.staticTexts["Local command"]
        XCTAssertEqual(details.value as? String, "Collapsed")
        XCTAssertFalse(command.exists)
        try libraryClick("library-details-archive", in: app)
        XCTAssertTrue(command.existsOrWait(timeout: 5))
        let sheet = app.windows["Multplx"].sheets.firstMatch
        try reviewShows("inert-server", in: app)
        try requirePathControl("Copy executable path", in: sheet)
        assertDetailsHidden(["/commands/", "[]"], in: sheet)
        XCTAssertEqual(details.value as? String, "Expanded")
        try libraryClick("library-details-archive", in: app)
        XCTAssertTrue(command.waitForNonExistence(timeout: 5))
        XCTAssertEqual(details.value as? String, "Collapsed")
        try libraryClick("library-select-archive", in: app)
        try libraryOption("Claude Code", from: "library-destinations", in: app)
        try libraryOption("Reviewer", from: "library-roles", in: app)
        try libraryClick("library-review", in: app)
        try checkAccess("Codex, Cursor Agent · 5 roles", providers: "For Codex, Cursor Agent",
                        roles: "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer", in: app)
        try reviewShows("inert-server", in: app)
        try requirePathControl("Copy executable path", in: sheet)
        assertDetailsHidden(["/commands/", "[]"], in: sheet)
        captureReview("Cursor server with selected destinations and roles", in: app)

        try inspectPaths([("Show executable path", try settingsRoot() + "/commands/inert-server")], in: app)
        try libraryClick("library-apply", in: app)
        try libraryStatus("archive", "Enabled", in: app)
        try libraryClick("library-toggle-archive", in: app)
        try libraryStatus("archive", "Off", in: app)
        closeSheet(app, "Done")

        try openLibrary(in: app)
        try librarySearch("archive", in: app)
        try libraryStatus("archive", "Off", in: app)
        try libraryClick("library-toggle-archive", in: app)
        try checkAccess("Codex, Cursor Agent · 5 roles", providers: "For Codex, Cursor Agent",
                        roles: "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer", in: app)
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
        let window = app.windows["Multplx"]
        if window.frame.width > 865 { resizeWorkspace(window: window, toWidth: 860) }
        let sheet = window.sheets.firstMatch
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
        let scope = sheet.popUpButtons["library-project"]
        expect(scope, NSPredicate(format: "value == %@", "store-api"))
        // A longer query used to move these controls to a second row and
        // replace the field while typing. Send the last key without refocusing.
        let query = "project-api-missing-from-store-api"
        try librarySearch(query, in: app)
        try requireSetup(ownsForeground(app), "Lost foreground before continuing the search")
        app.typeKey("x", modifierFlags: [])
        try requireSetup(sheet.textFields["library-search"].value as? String == query + "x",
                         "Project search lost keyboard focus")
        XCTAssertTrue(sheet.staticTexts["No matching tools"].existsOrWait(timeout: 5))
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
        let sheet = app.windows["Multplx"].sheets.firstMatch
        try requirePathControl("Copy transcript folder path", in: sheet)
        assertDetailsHidden([".codex/sessions"], in: sheet)
        try libraryClick("history-choose", in: app)
        try chooseSettingsItem("Invoice.jsonl", in: settingsRoot() + "/user/.codex/sessions", app: app)
        try requireSetup(answer.existsOrWait(timeout: 8), "Missing reply preview")
        let source = NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@", "Invoice.jsonl", "Invoice.jsonl")
        XCTAssertTrue(sheet.buttons.matching(source).firstMatch.exists)
        try requirePathControl("Copy source file path", in: sheet)
        assertDetailsHidden([".codex/sessions", "/tmp/Acme"], in: sheet)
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
