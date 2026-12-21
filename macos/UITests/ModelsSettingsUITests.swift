import AppKit
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testModelChoicesSurviveWorkerCompletionAndStartOneBatchFromInbox() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("wait", name: "Observer", in: app)
        try await waitForEvent("input")
        let prompt = "Choose models for three reviews."
        send(prompt, in: app)
        try received("Requested three reviews", in: app)
        try await waitForEvent("terminal")
        openInbox(app, summary: "1 open question")
        let list = app.windows["Multplx"].sheets.firstMatch
        let request = list.buttons["choose-models"]
        try requireSetup(request.existsOrWait(timeout: 8) && request.isEnabled, "Missing model batch")
        request.click()
        let picker = inboxDetail(app, control: "model-start")
        let start = picker.buttons["model-start"]
        XCTAssertFalse(start.isEnabled)
        let search = picker.textFields["model-search"]
        for index in 1...3 {
            try requireSetup(ownsForeground(app) && search.isHittable, "Model search unavailable")
            search.click()
            search.typeText("fixture")
            search.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
            if index < 3 {
                expect(search, NSPredicate(format: "value == %@", ""))
                XCTAssertFalse(start.isEnabled)
            }
            if index == 1 {
                // Change the workspace cursor underneath the still-open picker.
                try await peer("finish-wait")
                try await waitForEvent("terminal", count: 2)
                try await observed(["wait", prompt])
            }
        }
        expect(start, NSPredicate(format: "enabled == true"))
        XCTAssertEqual(picker.buttons.matching(NSPredicate(format: "label CONTAINS %@", "fixture · Codex")).count, 3)
        // The picker can replace its controls with a terminal outcome. Check
        // the complete child sheet, including that state, above the same list.
        let modelSheet = list.sheets.containing(.any, identifier: "model-picker").element
        try requireSetup(modelSheet.exists && modelSheet.buttons["model-start"].isHittable,
                         "Expected the selected batch in the nested model sheet")
        start.click()
        guard modelSheet.waitForNonExistence(timeout: 8) else {
            let outcome = modelSheet.staticTexts["model-outcome"].exists
            XCTFail("The submitted model sheet stayed open. Outcome shown: \(outcome)")
            return
        }
        returnedToInbox(app, category: "All")
        XCTAssertTrue(request.waitForNonExistence(timeout: 8))
        closeSheet(app, "orbit-inbox-close")
        expect(button("orbit-inbox-button", app), NSPredicate(format: "value CONTAINS %@", "0 open questions"))
        XCTAssertFalse(app.buttons["choose-models"].exists)
        try await waitForEvent("terminal", count: 5)
        let calls = try await observed(["wait", prompt, "wait", "wait", "wait"])
        XCTAssertEqual(Set(calls.filter { $0.name == "input" }.map(\.session)).count, 5)
    }

    @MainActor @objc
    func testConnectProvidersAndSaveIndependentModelDefaults() async throws {
        let app = try await launch(connectedChat: true)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        models(app)
        let selections = ["primary", "worker", "researcher"]
        for role in selections {
            let row = button("models-edit-" + role, app)
            revealSettingsControl(row, in: sheet, paneAnchor: "models-edit-primary")
            row.click()
            let provider = element("models-provider", app)
            XCTAssertTrue(provider.waitForExistence(timeout: 5))
            provider.click()
            XCTAssertFalse(app.menuItems["Claude"].isEnabled)
            XCTAssertFalse(app.menuItems["Cursor"].isEnabled)
            app.menuItems["Codex"].click()
            if role == "researcher" {
                element("models-effort", app).click()
                app.menuItems["Medium"].click()
            }
            button("models-save", app).click()
            XCTAssertTrue(app.buttons["models-save"].waitForNonExistence(timeout: 8))
        }
        let row = button("models-edit-primary", app)
        revealSettingsControl(row, in: sheet, paneAnchor: "models-edit-primary")
        row.click()
        element("models-provider", app).click()
        app.menuItems["Automatic"].click()
        button("models-cancel", app).click()
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        models(app)
        for role in selections {
            XCTAssertEqual(button("models-edit-" + role, app).value as? String,
                           "Codex · fixture" + (role == "researcher" ? " · Medium" : ""))
        }
        XCTAssertFalse(app.buttons["models-provider-pi"].exists)
        button("settings-chat", app).click()
        XCTAssertEqual(button("chat-setting-model", app).value as? String, "fixture")
        XCTAssertEqual(button("chat-setting-permissions", app).value as? String, "Full access")
        XCTAssertTrue(button("settings-default-full_access", app).isSelected)
        let info = button("settings-busy-info", app)
        let guidance = app.staticTexts["About Queue and Steer"]
        XCTAssertFalse(guidance.exists)
        info.click()
        XCTAssertTrue(guidance.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(guidance.waitForNonExistence(timeout: 5))
        XCTAssertTrue(sheet.exists)
        XCTAssertTrue(button("settings-default-full_access", app).isSelected)
        button("chat-setting-effort", app).click()
        let permissions = element("models-permissions", app)
        XCTAssertTrue(permissions.existsOrWait(timeout: 5))
        permissions.click()
        XCTAssertTrue(app.menuItems["Read only"].isEnabled)
        XCTAssertFalse(app.menuItems["Workspace edit"].exists)
        app.menuItems["Full access"].click()
        element("models-effort", app).click()
        app.menuItems["Medium"].click()
        button("models-save", app).click()
        XCTAssertTrue(app.buttons["models-save"].waitForNonExistence(timeout: 8))
        closeSheet(app, "Done")
        button("workspace-setup", app).click()
        XCTAssertEqual(button("chat-setting-effort", app).value as? String, "Medium")
        XCTAssertEqual(button("chat-setting-model", app).value as? String, "fixture")
        try await observed([])
    }

    @MainActor @objc
    func testCancelledLoginDoesNotTurnIntoAnApprovalOnReconnect() async throws {
        let app = try await launch(profile: "signed-out", reviewFirstSetup: true)
        let window = app.windows["Multplx"]
        let welcome = element("workspace-first-setup", app)
        let setup = element("provider-setup", app)
        let browser = window.buttons["provider-open-login"]
        let cancel = window.buttons["provider-cancel"]
        // The primary identifier is also used by the installation guide.
        // Bind the click to the exact reviewed sign-in action.
        let retry = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", "Sign in to Codex", "Sign in to Codex")).element
        let editor = element("chat-composer", app)
        func checkBrowserStep() throws {
            // Cancel also exists while the account is being verified. Wait for
            // the actual sign-in handoff and check that it has not auto-opened.
            try requireSetup(browser.existsOrWait(timeout: 8), "Missing sign-in handoff")
            XCTAssertEqual(browser.label.isEmpty ? browser.title : browser.label, "Open auth.openai.com")
            XCTAssertTrue(browser.isEnabled)
            XCTAssertTrue(cancel.isEnabled)
            XCTAssertEqual(cancel.label.isEmpty ? cancel.title : cancel.label, "Cancel sign-in")
            XCTAssertFalse(window.buttons["provider-setup-later"].exists)
            XCTAssertFalse(window.sheets.firstMatch.exists)
            // Inspect the complete window locally. A remote CONTAINS predicate
            // on mixed AX value types can stall the entire automation session.
            func exposesSignInState(_ node: any XCUIElementSnapshot) -> Bool {
                let fields = [node.label, node.title, node.value as? String]
                return fields.contains { $0?.contains("fixture-only") == true }
                    || node.children.contains(where: exposesSignInState)
            }
            let snapshot = try window.snapshot()
            try requireSetup(!exposesSignInState(snapshot), "Sign-in state exposed in the workspace")
        }
        try await acceptCodex(app, action: "Sign in to Codex")
        try await waitForEvent("account/login/start")
        try checkBrowserStep()
        XCTAssertTrue(welcome.exists)
        XCTAssertTrue(setup.exists)
        cancel.click()
        try await waitForEvent("account/login/cancel")
        let cancelled = window.staticTexts.matching(identifier: "provider-setup-diagnostics")
            .matching(NSPredicate(format: "label == %@ OR value == %@",
                                  "Connection cancelled.", "Connection cancelled.")).firstMatch
        try requireSetup(cancelled.existsOrWait(timeout: 8), "Cancellation was not confirmed")
        XCTAssertTrue(welcome.exists)
        XCTAssertFalse(browser.exists)
        XCTAssertFalse(cancel.exists)
        let check = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", "Check account", "Check account")).element
        try requireSetup(check.existsOrWait(timeout: 5) && check.isEnabled, "Cancellation should require a new account check")
        check.click()
        try requireSetup(retry.existsOrWait(timeout: 8), "Signed-out CLI must offer a new sign-in after cancellation")
        let first = try await observed([])
        let firstLogin = try XCTUnwrap(first.first { $0.name == "account/login/start" })
        XCTAssertEqual(first.filter { $0.name == "cancel-matched" }.map(\.session), [firstLogin.session])
        try setUpLater(app)
        draft("Not yet sent", in: app)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        try requireSetup(retry.existsOrWait(timeout: 5) && retry.isEnabled && ownsForeground(app),
                         "Missing explicit login retry")
        retry.click()
        try await waitForEvent("account/login/start", count: 2)
        try checkBrowserStep()
        XCTAssertFalse(welcome.exists)
        XCTAssertEqual(editor.value as? String, "Not yet sent")
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        // Only the signed UI target injects the isolated browser opener.
        browser.click()
        expect(browser, NSPredicate(format: "label == %@ OR title == %@", "Open again", "Open again"))
        XCTAssertTrue(cancel.isEnabled)
        try await peer("finish-login")
        try await chooseCurrentModel(app)
        XCTAssertEqual(editor.value as? String, "Not yet sent")
        XCTAssertTrue(button("chat-composer-send", app).isEnabled)
        XCTAssertFalse(browser.exists)
        XCTAssertFalse(cancel.exists)
        let events = try await observed([])
        XCTAssertEqual(events.filter { $0.name.hasPrefix("account/login/") }.map(\.name),
                       ["account/login/start", "account/login/cancel", "account/login/start"])
    }

    @MainActor @objc
    func testCurrentModelCannotChangeDuringABusyTurn() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        button("Agent settings", app).click()
        XCTAssertFalse(button("models-edit-current", app).isEnabled)
        XCTAssertTrue(app.staticTexts["Wait for this turn and its queue to finish before changing settings."].exists)
        try await peer("finish-wait")
        expect(button("models-edit-current", app), NSPredicate(format: "enabled == true"))
        try await observed(["wait"])
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testDisconnectRequiresConfirmationAndPreservesCLILoginAndDraft() async throws {
        let app = try await launch(connectedChat: true)
        draft("Keep after disconnect", in: app)
        models(app)
        let account = button("models-details-codex", app)
        XCTAssertFalse(app.buttons["models-sign-out-codex"].exists)
        account.click()
        XCTAssertFalse(app.buttons["models-sign-out-codex"].exists)
        let review = button("models-disconnect-codex", app)
        revealSettingsControl(review, in: app.windows["Multplx"].sheets.firstMatch, paneAnchor: "models-details-codex")
        review.click()
        let confirm = try sheetButton("Disconnect", app)
        try sheetButton("Cancel", app).click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let cancelled = try await observed([])
        XCTAssertFalse(cancelled.contains { $0.name == "account/logout" })
        review.click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let connect = button("models-provider-codex", app)
        expect(connect, NSPredicate(format: "label == %@ OR title == %@", "Check account", "Check account"))
        closeSheet(app, "Done")
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        XCTAssertFalse(app.buttons["provider-open-login"].exists)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep after disconnect")
        let check = button("chat-connect", app)
        try requireSetup(check.label == "Check account" || check.title == "Check account", "Expected a local disconnect")
        check.click()
        try await acceptCodex(app)
        expect(button("chat-composer-send", app), NSPredicate(format: "enabled == true"))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep after disconnect")
        let events = try await observed([])
        XCTAssertFalse(events.contains { $0.name == "account/logout" || $0.name == "account/login/start" })
    }

    @MainActor @objc
    func testDiscoveredEnterpriseCLIStartsAndResumesWithoutLoginOrDuplicateTurns() async throws {
        let app = try await launch(profile: "enterprise", reviewFirstSetup: true)
        try await acceptCodex(app)
        try await chooseCurrentModel(app)
        send("First reply", in: app, enter: true)
        try received("First reply", in: app)
        let initial = try await observed(["First reply"])
        XCTAssertTrue(initial.contains { $0.name == "account/rateLimits/read" })
        let session = try XCTUnwrap(initial.first { $0.name == "input" }?.session)
        try requireSetup(ownsForeground(app), "Lost the controlled app before restart")
        app.terminate()
        app.launch()
        try received("First reply", in: app, timeout: 18)
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        send("Resume here", in: app)
        try received("Resume here", in: app)
        let events = try await observed(["First reply", "Resume here"])
        XCTAssertEqual(events.filter { $0.name == "input" }.map(\.session), [session, session])
        XCTAssertTrue(events.contains { $0.name == "thread/resume" })
        XCTAssertFalse(events.contains { $0.name == "account/login/start" || $0.name == "account/logout" })
        // Opening a Codex session reads its native skills. This must not
        // trigger app discovery or an app directory download.
        let sessionSkillReads = events.filter { $0.name == "skills/list" }.count
        XCTAssertFalse(events.contains { ["app/installed", "app/list"].contains($0.name) })

        draft("Keep @oncall", in: app)
        let discover = app.links["composer-tool-discover"]
        try requireSetup(discover.existsOrWait(timeout: 8), "Missing opt-in provider lookup")
        XCTAssertEqual(discover.label, "Discover provider tools…")
        let typed = try await observed(["First reply", "Resume here"])
        XCTAssertEqual(typed.filter { $0.name == "skills/list" }.count, sessionSkillReads)
        XCTAssertFalse(typed.contains { ["app/installed", "app/list"].contains($0.name) })
        try requireSetup(ownsForeground(app) && discover.isHittable, "Cannot open provider lookup")
        discover.click()
        try await waitForEvent("app/installed")
        let search = app.textFields["composer-tool-search"]
        try requireSetup(search.existsOrWait(timeout: 8) && search.value as? String == "oncall",
                         "The picker did not keep the requested tool name")
        try requireSetup(app.buttons["composer-tool-oncall"].existsOrWait(timeout: 8), "Missing installed skill")
        button("Close skills and tools", app).click()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep @oncall")
        let opened = try await observed(["First reply", "Resume here"])
        XCTAssertEqual(opened.filter { $0.name == "skills/list" }.count, sessionSkillReads + 1)
        XCTAssertFalse(opened.contains { $0.name == "app/list" })
    }

    @MainActor @objc
    func testDiagnosticsRefreshDoesNotStartATurnOrExposeSignInDetails() async throws {
        let app = try await launch(connectedChat: true, profile: "enterprise")
        models(app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        button("models-details-codex", app).click()
        let disclosure = button("Provider diagnostics", app)
        revealSettingsControl(disclosure, in: sheet, paneAnchor: "models-details-codex")
        disclosure.click()
        let refresh = sheet.buttons["diagnostics-refresh-codex"]
        try requireSetup(refresh.existsOrWait(timeout: 8) && refresh.label == "Refresh diagnostics",
                         "Missing named Codex diagnostics refresh")
        try requireSetup(refresh.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Initial diagnostics still running")
        revealSettingsControl(refresh, in: sheet, paneAnchor: "models-details-codex")
        refresh.click()
        let check = sheet.menuButtons["diagnostics-check-codex"]
        try requireSetup(check.existsOrWait(timeout: 8) && (check.label == "Run a check" || check.title == "Run a check"),
                         "Missing Codex diagnostic menu")
        try requireSetup(check.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Missing diagnostic checks")
        check.click()
        let auth = app.menuItems["Verify authentication"]
        try requireSetup(auth.existsOrWait(timeout: 5) && auth.isEnabled, "Missing sign-in check")
        let previous = try await peer().filter { $0.name == "account/read" }.count
        auth.click()
        try await waitForEvent("account/read", count: previous + 1)
        let success = sheet.staticTexts["The CLI confirmed sign-in."]
        try requireSetup(success.existsOrWait(timeout: 8), "Missing sign-in check result")
        let status = sheet.staticTexts["diagnostics-readiness-codex"]
        XCTAssertTrue(status.existsOrWait(timeout: 8))
        expect(status, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", "Ready", "Ready"))
        let copy = sheet.buttons["diagnostics-copy-codex"]
        try requireSetup(copy.existsOrWait(timeout: 8) && copy.isEnabled, "Missing sanitized report action")
        XCTAssertEqual(copy.label.isEmpty ? copy.title : copy.label, "Copy diagnostics")
        assertDetailsHidden(["fixture-only", "user@example.invalid"], in: sheet)
        revealSettingsControl(copy, in: sheet, paneAnchor: "models-details-codex")
        prepareClipboard()
        copy.click()
        expect(copy, NSPredicate(format: "label == %@ OR title == %@", "Report copied", "Report copied"))
        let report = try XCTUnwrap(NSPasteboard.general.string(forType: .string))
        XCTAssertTrue(report.contains("Provider: Codex"))
        XCTAssertTrue(report.contains("Execution: Ready"))
        let root = try settingsRoot()
        for privateValue in [root, "fixture-only", "user@example.invalid", "auth.openai.com"] {
            XCTAssertFalse(report.contains(privateValue), "The copied report exposed private details")
        }
        let events = try await observed([])
        XCTAssertFalse(events.contains { ["thread/start", "turn/start", "account/login/start"].contains($0.name) })
    }
}
