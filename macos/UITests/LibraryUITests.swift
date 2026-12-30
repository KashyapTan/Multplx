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
        let pane = app.scrollViews.containing(control.elementType, identifier: id).firstMatch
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
        let prefix: String
        switch picker {
        case "library-project": prefix = "library-scope-"
        case "library-destinations", "library-roles": prefix = picker + "-"
        default: prefix = "library-chat-target-"
        }
        let option = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label == %@ OR title == %@)", prefix, title, title)).element
        try requireSetup(option.existsOrWait(timeout: 5) && option.isEnabled && option.isHittable,
                         "Missing option " + title)
        option.click()
        XCTAssertTrue(option.waitForNonExistence(timeout: 5))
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
        let row = settingsWindow(app).buttons.matching(identifier: "library-details-" + name)
            .matching(NSPredicate(format: "value == %@", status)).firstMatch
        try requireSetup(row.existsOrWait(timeout: 10), name + " should be " + status, file: file, line: line)
    }

    @MainActor
    private func libraryDetailStatus(_ name: String, _ status: String, in app: XCUIApplication,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let value = sheet.staticTexts.matching(identifier: "library-status-" + name)
            .matching(NSPredicate(format: "label == %@ OR value == %@", status, status)).firstMatch
        try requireSetup(value.existsOrWait(timeout: 10), name + " should be " + status, file: file, line: line)
    }

    @MainActor
    private func libraryFilter(_ choices: [String], active: Int, in app: XCUIApplication) throws {
        try libraryClick("library-filters", in: app)
        for choice in choices {
            let chip = app.buttons[choice]
            try libraryClick(choice, in: app, button: chip)
            if choice != "Clear all" { XCTAssertTrue(chip.isSelected) }
        }
        if choices == ["Local files", "Skill"] && active == 2 { reviewWindow(app, named: "P12 Filters") }
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(app.buttons["Clear all"].waitForNonExistence(timeout: 5))
        let count = active == 0 ? "None" : "\(active) active"
        expect(button("library-filters", app), NSPredicate(format: "value == %@", count))
    }

    @MainActor
    private func libraryProject(_ title: String, in app: XCUIApplication) throws {
        try libraryClick("library-filters", in: app)
        let scope = app.buttons["library-project"]
        try libraryOption(title, from: "library-project", in: app)
        expect(scope, NSPredicate(format: "value == %@", title))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(scope.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func restoreHeldTool(_ name: String, reason: String, in app: XCUIApplication) throws {
        try libraryClick("library-held", in: app)
        try expandReview("1 set aside · Review changes", in: app)
        try reviewShows(reason, in: app)
        let renew = "Review latest version of " + name
        try libraryClick(renew, in: app, button: app.buttons[renew])
        XCTAssertTrue(element("library-held", app).waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func openLibrary(in app: XCUIApplication) throws {
        try requireSetup(ownsForeground(app), "Lost foreground before opening Settings")
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-library", in: app)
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
        let detail = app.staticTexts.matching(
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

    @MainActor
    private func checkCodexAndCursorAccessWithoutReviewer(in app: XCUIApplication,
                                                         file: StaticString = #filePath, line: UInt = #line) throws {
        expect(app.buttons["library-roles"], NSPredicate(format: "value == %@", "6 selected"), file: file, line: line)
        try checkAccess("Codex, Cursor Agent · 6 roles", providers: "For Codex, Cursor Agent",
                        roles: "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer, Individual threads",
                        in: app, file: file, line: line)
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
        try requireSetup(ownsForeground(app), "Lost foreground before opening Settings")
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-mcp", in: app)
        let settings = settingsWindow(app)
        try libraryClick("mcp-add", in: app)
        try libraryClick("mcp-name", in: app)
        settings.textFields["mcp-name"].typeText("ledger")
        let local = settings.buttons["Local command"]
        try requireSetup(local.isHittable && ownsForeground(app), "Missing command option")
        local.click()
        for (id, path) in [("mcp-command", directory + "/local-ledger"), ("mcp-cwd", directory)] {
            try libraryClick(id, in: app)
            let field = settings.textFields[id]
            try requireSetup(ownsForeground(app), "Lost foreground before entering fixture path")
            field.typeText(path)
            try requireSetup(field.value as? String == path, "Unexpected fixture path")
        }
        try enableServerStartup(in: settings, app: app)
        try libraryClick("mcp-submit", in: app)
        try reviewShows("Start now and when Multplx opens", in: app)
        try reviewShows("local-ledger", in: app)
        try requirePathControl("Copy executable path", in: settings)
        try requirePathControl("Copy working directory path", in: settings)
        assertDetailsHidden(["/commands/", "[]"], in: settings)
        captureReview("Local server before starting with Multplx", in: app)
        let pending = try await ledger()
        XCTAssertEqual(pending.state, "new", "Review ran an unapproved command")
        XCTAssertEqual(pending.handshakes, 0)
        try libraryClick("mcp-submit", in: app)
        try reviewShows("Added ledger to Tool library.", in: app)
        try await waitForLedger("running", handshakes: 1)
        let registrations = settings.buttons.matching(identifier: "mcp-server-ledger")
        XCTAssertTrue(registrations.firstMatch.existsOrWait(timeout: 8))
        XCTAssertEqual(registrations.count, 1)
        registrations.element.click()
        XCTAssertTrue(app.buttons["mcp-library-ledger"].existsOrWait(timeout: 8))
        XCTAssertFalse(app.buttons["Remove ledger"].exists)
        try libraryClick("mcp-library-ledger", in: app)
        try reviewShows("Start with Multplx · Running", in: app)
        closeSheet(app, "library-close")
        try librarySearch("ledger", in: app)
        try libraryStatus("ledger", "Enabled", in: app)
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
        try libraryClick("library-details-ledger", in: app)
        try reviewShows("Start with Multplx · Running", in: app)
        try libraryClick("library-toggle-ledger", in: app)
        try libraryDetailStatus("ledger", "Off", in: app)
        closeSheet(app, "library-close")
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
        try expandReview("Details", in: app)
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
        try libraryClick("library-select-invoices", in: app)
        try libraryClick("library-review", in: app)
        try expandReview("Details", in: app)
        try requireSetup(sheet.buttons["127.0.0.1:31419"].existsOrWait(timeout: 5), "Missing endpoint host")
        assertDetailsHidden(["/v1/invoices/export"], in: sheet)
        try expandReview("127.0.0.1:31419", in: app)
        try reviewShows("127.0.0.1:31419/v1/invoices/export", in: app)
        XCTAssertFalse(app.checkBoxes["library-autostart-invoices"].exists)
        try libraryClick("library-cancel", in: app)
        try libraryStatus("invoices", "Available", in: app)
        XCTAssertFalse(app.buttons["library-remove-invoices"].exists)
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        XCTAssertTrue(app.buttons["library-review"].isEnabled)
        try libraryClick("library-review", in: app)
        try libraryClick("library-apply", in: app)
        try libraryStatus("invoices", "Enabled", in: app)

        // Verify both management lists before relaunch can mask a stale projection.
        selectSettings("settings-skills", in: app)
        let skills = app.textFields["skills-search"]
        try requireSetup(skills.existsOrWait(timeout: 8) && skills.isHittable, "Missing Skills search")
        skills.click()
        skills.typeText("monthly-sales")
        let copies = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "skills-row-library-monthly-sales-"))
        XCTAssertTrue(copies.firstMatch.existsOrWait(timeout: 10))
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(copies.element.label.contains("Enabled."))
        selectSettings("settings-mcp", in: app)
        let servers = app.buttons.matching(identifier: "mcp-server-invoices")
        XCTAssertTrue(servers.firstMatch.existsOrWait(timeout: 10))
        XCTAssertEqual(servers.count, 1)
        selectSettings("settings-library", in: app)
        XCTAssertEqual(app.textFields["library-search"].value as? String, "invoices")

        try reopenLibrary(in: app)
        for name in ["monthly-sales", "invoices"] {
            try librarySearch(name, in: app)
            try libraryStatus(name, "Enabled", in: app)
            let library = settingsWindow(app)
            XCTAssertEqual(library.buttons.matching(identifier: "library-details-" + name).count, 1)
            XCTAssertEqual(library.staticTexts["library-range"].value as? String, "1 result")
            XCTAssertEqual(library.buttons.matching(identifier: "library-manage-" + name).count, 1)

            // This fixture defers account setup. Each saved assignment is enabled,
            // but the chat's access remains unverified until a provider is connected.
            let selectors = library.checkBoxes.matching(identifier: "library-select-" + name)
            XCTAssertEqual(selectors.count, 1)
            XCTAssertTrue(selectors.element.isEnabled)
            XCTAssertEqual(library.buttons["library-page-selection"].value as? String, "0 of 1 selected")
            XCTAssertFalse(library.buttons["library-available-" + name].exists)
            XCTAssertFalse(app.buttons["library-add-" + name].exists)
            try libraryClick("library-manage-" + name, in: app)
            try libraryDetailStatus(name, "Enabled", in: app)
            let management = app.windows["Multplx"].sheets.firstMatch
            let unverified = NSPredicate(format: "value == %@ OR label == %@", "Access unverified", "Access unverified")
            XCTAssertEqual(management.staticTexts.matching(unverified).count, 1)
            let removals = management.buttons.matching(identifier: "library-remove-" + name)
            XCTAssertTrue(removals.firstMatch.existsOrWait(timeout: 5))
            XCTAssertEqual(removals.count, 1)
            closeSheet(app, "library-close")
        }
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }

    @MainActor
    private func openInventoryCredentials(in sheet: XCUIElement, app: XCUIApplication) throws {
        let id = "library-credentials-inventory"
        let pane = sheet.scrollViews.containing(.button, identifier: id).element
        let entry = pane.buttons.matching(identifier: id).element
        try requireSetup(entry.existsOrWait(timeout: 10), "Missing inventory credential action")
        try requireSetup(entry.isEnabled || entry.wait(for: \.isEnabled, toEqual: true, timeout: 8),
                         "Disabled inventory credential action")
        try requireSetup(ownsForeground(app), "Lost foreground before revealing inventory credentials")
        try scrollIntoLibraryPane(entry, id: id, pane: pane)

        // After scrolling, XCTest can reject a fully visible button as unhittable.
        // Require the button to own its center, then send one physical click there.
        let bounds = pane.frame
        let frame = entry.frame
        let point = CGPoint(x: frame.midX, y: frame.midY)
        var hits: [String] = []
        @MainActor func collect(_ node: any XCUIElementSnapshot) {
            if node.children.isEmpty && node.frame.contains(point) { hits.append(node.identifier) }
            for child in node.children { collect(child) }
        }
        try collect(sheet.snapshot())
        try requireSetup(hits == [id] && !frame.isEmpty && bounds.contains(frame) && sheet.frame.contains(bounds),
                         "Inventory credential action clipped or covered")
        try requireSetup(app.windows["Multplx"].sheets.count == 1 && !app.popovers.firstMatch.exists &&
                         !app.alerts.firstMatch.exists && entry.label == "Enter credentials…" &&
                         entry.isEnabled && pane.frame == bounds && entry.frame == frame && ownsForeground(app),
                         "Inventory credential action unavailable in the active sheet")
        pane.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: point.x - bounds.minX, dy: point.y - bounds.minY
        )).click()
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
            try expandReview("Details", in: app)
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
        try libraryClick("library-details-inventory", in: app)
        try libraryDetailStatus("inventory", "Needs sign-in", in: app)
        let input = "library-credential-LIBRARY_FIXTURE_MISSING_KEY"
        let field = sheet.secureTextFields[input]
        let session = sheet.buttons["library-session-inventory"]
        try requireSetup(!field.exists && !session.exists, "Inventory credential form already open")
        try openInventoryCredentials(in: sheet, app: app)
        try requireSetup(field.existsOrWait(timeout: 10) && session.exists && !session.isEnabled &&
                         sheet.buttons["library-close"].value as? String == "Unsaved credentials",
                         "Expected protected inventory credentials with submission disabled")
        // The app must reveal the form itself. Do not use a helper that scrolls to the field.
        let pane = sheet.scrollViews.containing(.secureTextField, identifier: input).element
        let command = pane.staticTexts.matching(NSPredicate(
            format: "value == %@ OR label == %@", "inventory-wrapper", "inventory-wrapper"))
        let arguments = pane.buttons.matching(NSPredicate(format: "label == %@", "1 argument"))
        let trust = pane.staticTexts["library-credential-trust-inventory"]
        let cancel = pane.buttons["library-credential-cancel-inventory"]
        let controls = [command.firstMatch, arguments.firstMatch, trust, field, session, cancel]
        let revealed = NSPredicate { _, _ in
            guard pane.exists else { return false }
            let bounds = pane.frame
            return controls.allSatisfy { control in
                guard control.exists else { return false }
                let frame = control.frame
                return !frame.isEmpty && bounds.contains(frame)
            }
        }
        expect(pane, revealed, timeout: 5)
        try requireSetup(command.count == 1 && arguments.count == 1, "Expected one reviewed wrapper and argument list")
        try requireSetup(trust.frame.maxY <= field.frame.minY && cancel.isEnabled && field.isEnabled &&
                         field.isHittable && ownsForeground(app), "Credential form unavailable after opening")
        field.click()
        try requireSetup(ownsForeground(app), "Lost foreground before entering fixture value")
        field.typeText("fixture-only")
        try libraryClick("library-session-inventory", in: app)
        let forget = app.buttons["library-forget-inventory"]
        XCTAssertTrue(forget.existsOrWait(timeout: 8) && forget.isEnabled)
        closeSheet(app, "library-close")
        try libraryStatus("inventory", "Enabled", in: app)
        try reopenLibrary(in: app)
        try librarySearch("inventory", in: app)
        try libraryStatus("inventory", "Needs sign-in", in: app)
        try libraryClick("library-details-inventory", in: app)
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
    func testLibrarySkillViewerShowsSourceAndReferenceWithoutChangingSelection() async throws {
        let app = try await launchLibrary()
        try openLibrary(in: app)
        try librarySearch("annual-report", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        try libraryClick("library-details-annual-report", in: app)
        let content = element("skill-viewer-content", app)
        let guide = "See references/guide.md."
        expect(content, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", guide, guide))
        reviewWindow(app, named: "P16 Skill viewer")
        let references = sheet.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ OR title == %@", "References · 1", "References · 1")).firstMatch
        try requireSetup(references.existsOrWait(timeout: 5) && references.isHittable, "Missing References tab")
        references.click()
        let files = app.buttons["skill-viewer-files"]
        expect(files, NSPredicate(format: "value == %@", "references/guide.md"))
        files.click()
        let referenceOption = app.buttons["references/guide.md"]
        try requireSetup(referenceOption.existsOrWait(timeout: 5) && referenceOption.isSelected,
                         "Missing selected reference")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(referenceOption.waitForNonExistence(timeout: 5))
        XCTAssertTrue(files.isHittable)
        let reference = "Reference for annual-report."
        expect(content, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", reference, reference))
        closeSheet(app, "skill-viewer-close")
        XCTAssertEqual(app.textFields["library-search"].value as? String, "annual-report")
        XCTAssertFalse(button("library-review", app).isEnabled)
        try libraryClick("library-details-annual-report", in: app)
        try libraryClick("skill-viewer-select", in: app)
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        XCTAssertTrue(button("library-review", app).isEnabled)
        try await observed([])
    }

    @MainActor @objc
    func testLibraryRefreshKeepsBulkChoicesAndIsolatesOneChangedSkill() async throws {
        let app = try await launch(profile: "bulk-skills")
        try openLibrary(in: app)
        // An untouched popover can leave keyboard focus in Settings.
        // The same click that dismisses it must not close Settings too.
        let clear = app.buttons["Clear all"]
        for useEscape in [true, false] {
            try libraryClick("library-filters", in: app)
            try requireSetup(clear.existsOrWait(timeout: 5), "Filters did not open")
            try requireSetup(ownsForeground(app), "Lost foreground with Filters open")
            if useEscape {
                app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            } else {
                let close = settingsWindow(app).buttons["settings-close"]
                try requireSetup(close.exists && !close.frame.isEmpty, "Missing Settings close target")
                let filters = app.popovers.firstMatch
                try requireSetup(filters.exists && !filters.frame.isEmpty, "Missing Filters bounds")
                let target = CGPoint(x: close.frame.midX, y: close.frame.midY)
                try requireSetup(!filters.frame.contains(target), "Filters cover the Settings close target")
                close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            }
            XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
            XCTAssertTrue(settingsWindow(app).textFields["library-search"].wait(
                for: \.isHittable, toEqual: true, timeout: 5
            ))
            XCTAssertTrue(button("library-filters", app).isEnabled)
        }
        // The final Compatibility row must remain reachable in a short
        // popover. Inspect it without changing the bulk-selection fixture.
        try libraryClick("library-filters", in: app)
        let popup = app.popovers.firstMatch
        let list = popup.scrollViews.firstMatch
        let last = popup.buttons["Blocked"]
        try requireSetup(last.existsOrWait(timeout: 5) && list.exists, "Missing Compatibility filter")
        try scrollIntoLibraryPane(last, id: "Blocked", pane: list)
        XCTAssertTrue(last.isEnabled && last.wait(for: \.isHittable, toEqual: true, timeout: 5))
        try requireSetup(ownsForeground(app), "Lost foreground after scrolling Filters")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        XCTAssertEqual(button("library-filters", app).value as? String, "None")
        // Each fixture summary is “Read the <name> guide.” Narrow the search
        // to the source that changes, even when it is outside the rendered rows.
        try librarySearch("annual-report guide", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        try librarySearch("annual-report", in: app)
        try requireSetup(app.staticTexts["1–32 of 32 results"].existsOrWait(timeout: 8),
                         "Expected all 32 local skills before selecting")
        reviewWindow(app, named: "P11 Tool library")
        let page = button("library-select-page", app)
        XCTAssertEqual(page.label.isEmpty ? page.title : page.label, "Select all on page")
        try libraryClick("library-select-page", in: app)
        XCTAssertTrue(app.staticTexts["32 selected"].existsOrWait(timeout: 5))
        reviewWindow(app, named: "P13 Library selection")
        try librarySearch("annual-report-31", in: app)
        try libraryStatus("annual-report-31", "Available", in: app)
        try libraryClick("library-review", in: app)
        try libraryOption("Claude Code", from: "library-destinations", in: app)
        try libraryOption("Reviewer", from: "library-roles", in: app)
        reviewWindow(app, named: "P14 Review tools")
        try await peer("revise-skill")
        try libraryClick("library-review-info", in: app)
        try libraryClick("library-check-sources", in: app)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(app.buttons["library-check-sources"].waitForNonExistence(timeout: 5))
        let apply = button("library-apply", app)
        expect(apply, NSPredicate(format: "enabled == true AND (label == %@ OR title == %@)", "Apply 31", "Apply 31"))
        try reviewShows("1 set aside. Only reviewed tools will be saved.", in: app)
        try checkCodexAndCursorAccessWithoutReviewer(in: app)
        try libraryClick("library-cancel", in: app)
        XCTAssertEqual(app.textFields["library-search"].value as? String, "annual-report-31")
        XCTAssertTrue(app.staticTexts["32 selected"].existsOrWait(timeout: 5))
        try restoreHeldTool("annual-report", reason: "The tool configuration changed.", in: app)
        try libraryClick("library-review", in: app)
        try checkCodexAndCursorAccessWithoutReviewer(in: app)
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
        try libraryClick("library-retry", in: app)
        XCTAssertTrue(error.waitForNonExistence(timeout: 8))
        try libraryStatus("annual-report", "Available", in: app)
        XCTAssertFalse(error.exists)
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        XCTAssertTrue(element("library-held", app).existsOrWait(timeout: 5))
        XCTAssertFalse(app.buttons["library-review"].isEnabled)
        try restoreHeldTool("annual-report", reason: "Save unconfirmed. Check the latest assignment.", in: app)
        try libraryClick("library-review", in: app)
        try checkAccess("All 3 providers · All roles", providers: "For Codex, Claude Code, Cursor Agent", in: app)
        try libraryClick("library-apply", in: app)
        try libraryStatus("annual-report", "Enabled", in: app)
        try librarySearch("format-notes", in: app)
        try libraryStatus("format-notes", "Available", in: app)
        try librarySearch("annual-report", in: app)
        try libraryClick("library-manage-annual-report", in: app)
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
        let filterMenu = app.buttons["library-filters"]
        func verifyLocalSkills(_ status: String) throws {
            expect(filterMenu, NSPredicate(format: "value == %@", "2 active"))
            try requireSetup(app.staticTexts["1–2 of 2 results"].existsOrWait(timeout: 5),
                             "Expected two local skills")
            for name in ["annual-report", "format-notes"] { try libraryStatus(name, status, in: app) }
        }
        try await waitForEvent("catalog-held")
        try librarySearch("annual-report", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        try libraryClick("library-select-annual-report", in: app)
        let query = app.textFields["library-search"]
        try librarySearch("annual-repor", in: app)
        try await peer("release-catalog")
        try await waitForEvent("app/installed")
        try requireSetup(ownsForeground(app), "Lost foreground after discovery")
        app.typeKey("t", modifierFlags: [])
        XCTAssertEqual(query.value as? String, "annual-report", "Refresh lost the local search focus")
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        try libraryClick("library-info", in: app)
        let mode = element("library-catalog-mode", app)
        expect(mode, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@",
                                 "Installed and authorized tools", "Installed and authorized tools"))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(mode.waitForNonExistence(timeout: 5))
        try librarySearch("Slack", in: app)
        XCTAssertTrue(element("library-details-Slack", app).existsOrWait(timeout: 10))
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        let installed = try await observed([])
        XCTAssertFalse(installed.contains { $0.name == "app/list" })
        try libraryClick("library-info", in: app)
        try libraryClick("library-full-catalog", in: app)
        // The controlled directory has two pages. Only the explicit action
        // should request either page, even when searching the installed list.
        try await waitForEvent("app/list", count: 2)
        try await waitForEvent("app/installed", count: 2)
        expect(mode, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Full directory", "Full directory"))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(mode.waitForNonExistence(timeout: 5))
        let complete = try await observed([])
        XCTAssertEqual(complete.filter { $0.name == "app/list" }.count, 2)
        XCTAssertTrue(app.staticTexts["1 selected"].exists)
        XCTAssertEqual(query.value as? String, "Slack")
        try requireSetup(ownsForeground(app), "Lost foreground before clearing library search")
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        try requireSetup(query.exists && ((query.value as? String) ?? "").isEmpty, "Library search did not clear")
        try libraryFilter(["Local files", "Skill"], active: 2, in: app)
        try verifyLocalSkills("Available")
        try libraryClick("library-select-page", in: app)
        XCTAssertTrue(app.staticTexts["2 selected"].existsOrWait(timeout: 5))
        try libraryClick("library-review", in: app)
        try libraryClick("library-apply", in: app)
        for name in ["annual-report", "format-notes"] {
            try libraryStatus(name, "Enabled", in: app)
        }
        closeSheet(app, "Done")
        let editor = element("chat-composer", app)
        let suggestions = app.groups["composer-suggestions"]
        let skillID = "composer-tool-annual-report"
        let row = app.buttons[skillID]
        let remove = app.buttons["chat-skill-remove"]
        func checkSkillPicker() throws {
            button("chat-composer-tools", app).click()
            let search = app.textFields["composer-tool-search"]
            try requireSetup(search.existsOrWait(timeout: 5) && ownsForeground(app), "Tool search unavailable")
            search.click()
            search.typeText("annual-report")
            try requireSetup(row.existsOrWait(timeout: 8), "Missing skill in tool picker")
            XCTAssertFalse(app.buttons["composer-tool-format-notes"].exists)
            row.click()
            try requireSetup(remove.existsOrWait(timeout: 5), "Picker did not attach a skill")
            XCTAssertEqual(remove.label, "Remove skill annual-report")
            XCTAssertEqual(editor.value as? String, "Keep ")
            remove.click()
            XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
            XCTAssertEqual(editor.value as? String, "Keep ")
        }
        draft("Keep ", in: app)
        try checkSkillPicker()
        primary(app)
        XCTAssertEqual(editor.value as? String, "Keep ")
        for prefix in ["/", "@"] {
            draft("Keep " + prefix + "annual", in: app)
            try requireSetup(row.existsOrWait(timeout: 8) && row.isEnabled, "Missing skill suggestion")
            if prefix == "/" {
                editor.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
            } else {
                // The last suggestion can sit flush with the viewport edge.
                // A direct XCTest click tries to scroll this already visible row.
                let list = suggestions.scrollViews.containing(.button, identifier: skillID).element
                let frame = row.frame
                try requireSetup(list.exists && !frame.isEmpty && list.frame.contains(frame)
                                 && suggestions.frame.contains(list.frame)
                                 && app.windows["Multplx"].frame.contains(suggestions.frame) && ownsForeground(app),
                                 "Skill suggestion is outside the active list")
                clickWorkerControl(row, in: app)
            }
            try requireSetup(remove.existsOrWait(timeout: 5), "Autocomplete did not attach a skill")
            XCTAssertTrue(suggestions.waitForNonExistence(timeout: 5))
            XCTAssertEqual(remove.label, "Remove skill annual-report")
            XCTAssertEqual(editor.value as? String, "Keep ")
            remove.click()
            XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        }
        try checkSkillPicker()
        button("chat-composer-tools", app).click()
        button("composer-tool-history", app).click()
        XCTAssertTrue(element("composer-activity", app).existsOrWait(timeout: 5))
        button("Close skills and tools", app).click()
        try await observed([])
        closeSheet(app)
        try openLibrary(in: app)
        // Reopening the pane must preserve the applied filters.
        try verifyLocalSkills("Enabled")
        XCTAssertFalse(app.buttons["library-select-page"].isEnabled)
        try libraryFilter(["Added"], active: 3, in: app)
        try libraryClick("library-select-page", in: app)
        XCTAssertTrue(app.staticTexts["2 selected"].existsOrWait(timeout: 5))
        try libraryClick("library-remove-selected", in: app)
        try reviewShows("Original files", in: app)
        try libraryClick("library-confirm-remove", in: app)
        try reviewShows("Removed 2 assignments.", in: app)
        try libraryFilter(["Clear all"], active: 0, in: app)
        for name in ["annual-report", "format-notes"] {
            try librarySearch(name, in: app)
            try libraryStatus(name, "Available", in: app)
        }
        try await observed([])
    }

    @MainActor @objc
    func testServerSelectionPreservesDestinationsAndRequiresReviewToReenable() async throws {
        let app = try await launchLibrary()
        try openLibrary(in: app)
        try libraryFilter(["Cursor Agent"], active: 1, in: app)
        for (name, status) in [("relocated", "Needs changes"), ("disabled", "Disabled at source")] {
            try librarySearch(name, in: app)
            try libraryStatus(name, status, in: app)
            let box = app.checkBoxes["library-select-" + name]
            XCTAssertTrue(box.exists)
            XCTAssertFalse(box.isEnabled)
            XCTAssertFalse(app.buttons["library-select-page"].isEnabled)
            XCTAssertFalse(app.buttons["library-add-" + name].exists)
            if name == "relocated" {
                try libraryClick("library-details-relocated", in: app)
                try reviewShows("Set cwd to an existing working directory", in: app)
                try await peer("restore-directory")
                try libraryClick("library-recheck-relocated", in: app)
                try libraryDetailStatus("relocated", "Available", in: app)
                closeSheet(app, "library-close")
                try libraryStatus("relocated", "Available", in: app)
                XCTAssertTrue(box.isEnabled)
                XCTAssertTrue(app.buttons["library-select-page"].isEnabled)
            }
        }
        try librarySearch("legacy", in: app)
        try libraryStatus("legacy", "Available", in: app)
        XCTAssertTrue(app.checkBoxes["library-select-legacy"].isEnabled)
        try libraryClick("library-select-legacy", in: app)
        try libraryClick("library-review", in: app)
        try expandReview("Details", in: app)
        try expandReview("example.invalid", in: app)
        try reviewShows("example.invalid/mcp", in: app)
        try libraryClick("library-cancel", in: app)
        XCTAssertTrue(app.staticTexts["1 selected"].existsOrWait(timeout: 5))
        try libraryClick("library-clear", in: app)
        try librarySearch("archive", in: app)
        try libraryStatus("archive", "Available", in: app)
        let details = app.buttons["library-details-archive"]
        let command = app.staticTexts["Local command"]
        XCTAssertEqual(details.value as? String, "Available")
        XCTAssertFalse(command.exists)
        try libraryClick("library-details-archive", in: app)
        XCTAssertTrue(command.existsOrWait(timeout: 5))
        let sheet = app.windows["Multplx"].sheets.firstMatch
        try reviewShows("inert-server", in: app)
        try requirePathControl("Copy executable path", in: sheet)
        assertDetailsHidden(["/commands/", "[]"], in: sheet)
        XCTAssertTrue(sheet.buttons["library-close"].isHittable)
        closeSheet(app, "library-close")
        XCTAssertTrue(command.waitForNonExistence(timeout: 5))
        XCTAssertEqual(details.value as? String, "Available")
        try libraryClick("library-select-archive", in: app)
        try libraryClick("library-review", in: app)
        try libraryOption("Claude Code", from: "library-destinations", in: app)
        try libraryOption("Reviewer", from: "library-roles", in: app)
        try libraryOption("Individual threads", from: "library-roles", in: app)
        expect(app.buttons["library-roles"], NSPredicate(format: "value == %@", "5 selected"))
        try checkAccess("Codex, Cursor Agent · 5 roles", providers: "For Codex, Cursor Agent",
                        roles: "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer", in: app)
        try libraryOption("Individual threads", from: "library-roles", in: app)
        try checkCodexAndCursorAccessWithoutReviewer(in: app)
        try expandReview("Details", in: app)
        try reviewShows("inert-server", in: app)
        try requirePathControl("Copy executable path", in: sheet)
        assertDetailsHidden(["/commands/", "[]"], in: sheet)
        captureReview("Cursor server with selected destinations and roles", in: app)

        try inspectPaths([("Show executable path", try settingsRoot() + "/commands/inert-server")], in: app)
        try libraryClick("library-apply", in: app)
        try libraryStatus("archive", "Enabled", in: app)
        try libraryClick("library-details-archive", in: app)
        try libraryClick("library-toggle-archive", in: app)
        try libraryDetailStatus("archive", "Off", in: app)
        closeSheet(app, "library-close")
        try libraryStatus("archive", "Off", in: app)
        closeSheet(app, "Done")

        try openLibrary(in: app)
        try librarySearch("archive", in: app)
        try libraryStatus("archive", "Off", in: app)
        try libraryClick("library-details-archive", in: app)
        try libraryClick("library-toggle-archive", in: app)
        try checkCodexAndCursorAccessWithoutReviewer(in: app)
        try libraryClick("library-apply", in: app)
        try libraryDetailStatus("archive", "Enabled", in: app)
        XCTAssertTrue(sheet.staticTexts["For Codex, Cursor Agent"].exists)
        try libraryClick("library-remove-archive", in: app)
        try libraryClick("library-cancel", in: app)
        try libraryDetailStatus("archive", "Enabled", in: app)
        try libraryClick("library-remove-archive", in: app)
        try libraryClick("library-confirm-remove", in: app)
        try libraryDetailStatus("archive", "Available", in: app)
        XCTAssertFalse(sheet.buttons["library-toggle-archive"].exists)
        closeSheet(app, "library-close")
        try libraryStatus("archive", "Available", in: app)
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
        selectSettings("settings-folders", in: app)
        let settings = settingsWindow(app)
        try requireSetup(settings.staticTexts["Add a local Git repository to get started."].existsOrWait(timeout: 10),
                         "Expected a workspace without projects")
        settings.buttons["Add project"].click()
        let path = try settingsRoot() + "/Local Checkouts/store-api"
        try libraryClick("projects-input", in: app)
        let input = sheet.textFields["projects-input"]
        input.typeText(path)
        try requireSetup(input.value as? String == path, "Wrong fixture checkout")
        sheet.buttons["Register"].click()
        try requireSetup(settings.staticTexts["1 result"].existsOrWait(timeout: 10), "Project registration failed")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))

        // Skills lists the registered checkout before its tool is enabled in the project.
        try requireSetup(ownsForeground(app), "Lost foreground after registering the project")
        selectSettings("settings-skills", in: app)
        try requireSetup(settings.buttons["skills-add"].wait(for: \.isEnabled, toEqual: true, timeout: 10),
                         "Skills inventory unavailable")
        let skills = settings.textFields["skills-search"]
        try libraryClick("skills-search", in: app, button: skills)
        skills.typeText("project-api")
        try requireSetup(skills.value as? String == "project-api", "Skills search lost focus")
        let rows = settings.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "skills-row-project-project-api-"))
        try requireSetup(rows.firstMatch.existsOrWait(timeout: 10) && rows.count == 1,
                         "Expected one project skill")
        try requireSetup(rows.element.label.contains("store-api") && ownsForeground(app),
                         "Expected the skill from the registered checkout")

        selectSettings("settings-library", in: app)
        try librarySearch("project-api", in: app)
        XCTAssertTrue(settings.staticTexts["No matching tools"].existsOrWait(timeout: 5))
        // Escape dismisses the inner chooser before Filters or Settings.
        try libraryClick("library-filters", in: app)
        try libraryClick("library-project", in: app)
        let workspace = app.buttons["library-scope-workspace"]
        try requireSetup(workspace.existsOrWait(timeout: 5) && workspace.isSelected, "Missing selected workspace")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        let scope = app.buttons["library-project"]
        try requireSetup(scope.isHittable && scope.value as? String == "Workspace", "Project filter dismissed or changed")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(scope.waitForNonExistence(timeout: 5))
        XCTAssertEqual(settings.textFields["library-search"].value as? String, "project-api")
        try libraryProject("store-api", in: app)
        // A longer query used to move these controls to a second row and
        // replace the field while typing. Send the last key without refocusing.
        let query = "project-api-missing-from-store-api"
        try librarySearch(query, in: app)
        try requireSetup(ownsForeground(app), "Lost foreground before continuing the search")
        app.typeKey("x", modifierFlags: [])
        try requireSetup(settings.textFields["library-search"].value as? String == query + "x",
                         "Project search lost keyboard focus")
        XCTAssertTrue(settings.staticTexts["No matching tools"].existsOrWait(timeout: 5))
        try librarySearch("project-api", in: app)
        try libraryStatus("project-api", "Available", in: app)
        try libraryClick("library-select-project-api", in: app)
        try libraryClick("library-review", in: app)
        XCTAssertTrue(sheet.staticTexts["store-api only"].existsOrWait(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Shared"].exists)
        XCTAssertFalse(sheet.staticTexts["store-api only · Keep off"].exists)
        try libraryClick("library-apply", in: app)
        try libraryStatus("project-api", "Enabled", in: app)
        try libraryProject("Workspace", in: app)
        try librarySearch("project-api", in: app)
        XCTAssertTrue(settings.staticTexts["No matching tools"].existsOrWait(timeout: 5))
        XCTAssertFalse(settings.buttons["library-details-project-api"].exists)
        try libraryProject("store-api", in: app)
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
        try libraryClick("library-details-receipts", in: app)
        try libraryClick("library-toggle-receipts", in: app)
        try libraryDetailStatus("receipts", "Off", in: app)
        closeSheet(app, "library-close")
        try libraryStatus("receipts", "Off", in: app)
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }

    @MainActor @objc
    func testToolDiscoveryLeavesLocalTranscriptsOutOfSessionHistoryAndDrafts() async throws {
        let app = try await launchLibrary()
        let window = app.windows["Multplx"]
        let composer = element("chat-composer", app)
        let privateDetails = ["Invoice.jsonl", ".codex/sessions", "/tmp/Acme", "Check the invoice", "Invoice total is 42."]
        draft("Keep my draft", in: app)
        try openLibrary(in: app)
        try librarySearch("annual-report", in: app)
        try libraryStatus("annual-report", "Available", in: app)
        try libraryClick("library-info", in: app)
        let info = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "Provider discovery", "Provider discovery")).firstMatch
        try requireSetup(info.existsOrWait(timeout: 5), "Missing tool discovery explanation")
        XCTAssertFalse(app.buttons["history-import-open"].exists)
        XCTAssertFalse(app.buttons["Imported chats…"].exists)
        XCTAssertFalse(app.buttons["history-choose"].exists)
        XCTAssertFalse(window.sheets.firstMatch.exists)
        assertDetailsHidden(privateDetails, in: app)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(info.waitForNonExistence(timeout: 5))
        XCTAssertEqual(settingsWindow(app).textFields["library-search"].value as? String, "annual-report")
        try libraryStatus("annual-report", "Available", in: app)
        closeSheet(app, "Done")
        XCTAssertEqual(composer.value as? String, "Keep my draft")

        // A nonempty draft used to enable the nested conversations browser.
        // Only the native main session should be listed, even with an
        // existing transcript beside the controlled CLI profile.
        button("workspace-history", app).click()
        let sheet = window.sheets.firstMatch
        try requireSetup(sheet.buttons["history-row-main"].existsOrWait(timeout: 8), "Missing main session")
        XCTAssertTrue(element("workspace-session-history", app).exists)
        XCTAssertEqual(sheet.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history-row-")).count, 1)
        XCTAssertFalse(sheet.buttons["history-browse"].exists)
        XCTAssertFalse(sheet.buttons["Browse conversations in this session"].exists)
        XCTAssertFalse(sheet.buttons["history-import-open"].exists)
        XCTAssertFalse(sheet.buttons["history-open"].exists)
        assertDetailsHidden(privateDetails, in: sheet)
        closeSheet(app, "workspace-session-close")
        XCTAssertEqual(composer.value as? String, "Keep my draft")
        let events = try await peer()
        XCTAssertTrue(events.isEmpty)
    }
}
