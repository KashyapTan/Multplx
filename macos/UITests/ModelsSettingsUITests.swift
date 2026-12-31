import AppKit
import XCTest

extension WorkspaceUITestCase {
    // SwiftUI may join consecutive text into one AXStaticText carrying only
    // the first identifier. Read the displayed provider rows in AX order,
    // never an unrelated label elsewhere in the window or a hidden copy.
    @MainActor
    func providerNotice(in window: XCUIElement, above action: XCUIElement, panel: XCUIElement? = nil) throws -> String {
        let identifiers: Set<String> = [
            "provider-setup-status", "provider-setup-diagnostics", "provider-setup-introduction",
            "provider-setup-access", "provider-setup-detail", "provider-setup-workspace"
        ]
        let bounds = (panel ?? window).frame
        let limit = action.frame.minY
        var rows: [String] = []
        @MainActor func collect(_ node: any XCUIElementSnapshot) throws {
            if node.elementType == .staticText && identifiers.contains(node.identifier) {
                try requireSetup(!node.frame.isEmpty && bounds.contains(node.frame) && node.frame.maxY <= limit,
                                 "Provider notice clipped or outside its review")
                rows.append(node.value as? String ?? node.label)
            }
            for child in node.children { try collect(child) }
        }
        try collect(window.snapshot())
        return rows.joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    @MainActor
    func requireMissingCLI(_ name: String, in window: XCUIElement) throws {
        let missing = name + " CLI missing"
        let status = window.staticTexts["provider-setup-status"]
        expect(status, NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", missing, missing), timeout: 18)
        let message = try providerNotice(in: window, above: window.buttons["chat-connect"])
        try requireSetup(message.hasPrefix(missing + " ") && message.contains("Install the official CLI"),
                         "Missing provider installation guidance")
        if name == "Cursor Agent" {
            try requireSetup(message.contains("may replace the agent and cursor-agent commands"),
                             "Missing command replacement warning")
        }
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testModelChoicesSurviveWorkerCompletionAndStartOneBatchFromInbox() async throws {
        let app = try await launch(connectedChat: true)
        let delegate = assignment("wait", name: "Observer")
        try createTask("wait", name: "Observer", in: app)
        try await waitForEvent("input", count: 2)
        let prompt = "Choose models for three reviews."
        send(prompt, in: app)
        try received("Requested three reviews", in: app)
        try await waitForEvent("terminal", count: 2)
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
                try await waitForEvent("terminal", count: 3)
                try await observed([delegate, "wait", prompt])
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
        returnedToInbox(app, category: "All events")
        XCTAssertTrue(request.waitForNonExistence(timeout: 8))
        closeSheet(app, "orbit-inbox-close")
        expect(button("orbit-inbox-button", app), NSPredicate(format: "value CONTAINS %@", "0 open questions"))
        XCTAssertFalse(app.buttons["choose-models"].exists)
        try await waitForEvent("terminal", count: 6)
        let calls = try await observed([delegate, "wait", prompt, "wait", "wait", "wait"])
        XCTAssertEqual(Set(calls.filter { $0.name == "input" }.map(\.session)).count, 5)
    }

    @MainActor @objc
    func testQualifiedRequestUsesCompactOnceAndPreservesResearcherDefault() async throws {
        let app = try await launch(connectedChat: true, profile: "routing")
        models(app)
        let researcher = button("models-edit-researcher", app)
        revealSettingsControl(researcher, in: settingsWindow(app))
        researcher.click()
        button("models-choice-codex-fixture", app).click()
        button("models-save", app).click()
        XCTAssertTrue(app.buttons["models-save"].waitForNonExistence(timeout: 8))
        expect(researcher, NSPredicate(format: "value == %@", "Codex · fixture"))
        closeSheet(app, "Done")

        let prompt = "Use Codex for compact for task A."
        send(prompt, in: app)
        try await waitForEvent("terminal", count: 2)
        let events = try await observed([prompt, "Investigate A"])
        let inputs = events.filter { $0.name == "input" }
        try requireSetup(inputs.count == 2 && inputs[0].session != inputs[1].session, "Missing separate worker turn")
        // Join actual peer selections to the worker, independently of the
        // graph title and the orchestrator's text response.
        let data = try await fixtureRequest("events")
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        for (input, model) in zip(inputs, ["fixture", "compact"]) {
            let choices = records.filter { $0["event"] as? String == "selection" && $0["session"] as? String == input.session }
            XCTAssertEqual(choices.count, 1)
            let selected = try XCTUnwrap(choices.first?["data"] as? [Any])
            XCTAssertEqual(selected.first as? String, model)
        }
        XCTAssertFalse(app.buttons["choose-models"].exists)
        expect(button("orbit-inbox-button", app), NSPredicate(format: "value CONTAINS %@", "0 open questions"))
        models(app)
        expect(button("models-edit-researcher", app), NSPredicate(format: "value == %@", "Codex · fixture"))
        closeSheet(app, "Done")
        try await observed([prompt, "Investigate A"])
    }

    @MainActor @objc
    func testConnectProvidersAndSaveIndependentModelDefaults() async throws {
        let app = try await launch(connectedChat: true)
        models(app)
        let settings = settingsWindow(app)
        let current = button("models-edit-current", app)
        let initial = try XCTUnwrap(current.value as? String)
        let selections = ["primary", "worker", "researcher"]
        XCTAssertTrue(button("models-edit-worker", app).wait(for: \.isEnabled, toEqual: true, timeout: 8))
        reviewWindow(app, named: "P09 Models and accounts")
        for role in selections {
            let row = button("models-edit-" + role, app)
            revealSettingsControl(row, in: settings)
            row.click()
            let choice = button("models-choice-codex-fixture", app)
            XCTAssertTrue(choice.isEnabled && choice.isHittable)
            XCTAssertFalse(app.buttons["models-permissions"].exists)
            XCTAssertFalse(app.buttons["models-option-serviceTier"].exists)
            for provider in ["claude", "cursor"] {
                XCTAssertFalse(app.staticTexts["models-unavailable-" + provider].exists)
                let hidden = NSPredicate(format: "identifier BEGINSWITH %@", "models-choice-" + provider + "-")
                XCTAssertEqual(app.buttons.matching(hidden).count, 0)
            }
            choice.click()
            XCTAssertTrue(button("models-save", app).isHittable)
            if role == "worker" { reviewWindow(app, named: "P10 Model picker") }
            if role == "researcher" {
                element("models-effort", app).click()
                button("models-effort-medium", app).click()
            }
            button("models-save", app).click()
            XCTAssertTrue(app.buttons["models-save"].waitForNonExistence(timeout: 8))
            XCTAssertEqual(current.value as? String, initial, "Changing " + role + " also changed Current chat")
        }
        let row = button("models-edit-primary", app)
        revealSettingsControl(row, in: settings)
        row.click()
        button("models-automatic", app).click()
        button("models-cancel", app).click()
        XCTAssertTrue(app.buttons["models-save"].waitForNonExistence(timeout: 5))
        closeSheet(app, "Done")
        models(app)
        for role in selections {
            let title = "Codex · fixture" + (role == "researcher" ? " · Medium" : "")
            expect(button("models-edit-" + role, app), NSPredicate(format: "value == %@", title))
        }
        XCTAssertFalse(app.buttons["models-provider-pi"].exists)
        selectSettings("settings-chat", in: app)
        XCTAssertEqual(button("chat-setting-model", app).value as? String, "Codex · fixture")
        XCTAssertEqual(button("chat-setting-permissions", app).value as? String, "Full access")
        expect(element("settings-default-permissions", app), NSPredicate(format: "value == %@", "Full access"))
        let info = button("settings-busy-info", app)
        let guidance = app.staticTexts["About Queue and Steer"]
        XCTAssertFalse(guidance.exists)
        revealSettingsControl(info, in: settings)
        reviewWindow(app, named: "P03 Chat")
        info.click()
        XCTAssertTrue(guidance.existsOrWait(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(guidance.waitForNonExistence(timeout: 5))
        XCTAssertTrue(settings.exists)
        expect(element("settings-default-permissions", app), NSPredicate(format: "value == %@", "Full access"))
        let permissions = button("chat-setting-permissions", app)
        revealSettingsControl(permissions, in: settings)
        permissions.click()
        XCTAssertTrue(button("chat-permission-read_only", app).isEnabled)
        XCTAssertFalse(app.buttons["chat-permission-workspace_edit"].exists)
        XCTAssertTrue(button("chat-permission-full_access", app).isEnabled)
        XCTAssertFalse(app.buttons["models-save"].exists)
        button("chat-permission-cancel", app).click()
        XCTAssertTrue(app.buttons["chat-permission-save"].waitForNonExistence(timeout: 5))
        let effort = button("chat-setting-effort", app)
        revealSettingsControl(effort, in: settings)
        effort.click()
        XCTAssertFalse(app.buttons["chat-permission-save"].exists)
        element("models-effort", app).click()
        button("models-effort-medium", app).click()
        button("models-save", app).click()
        XCTAssertTrue(app.buttons["models-save"].waitForNonExistence(timeout: 8))
        closeSheet(app, "Done")
        button("workspace-setup", app).click()
        XCTAssertEqual(button("chat-setting-effort", app).value as? String, "Medium")
        XCTAssertEqual(button("chat-setting-model", app).value as? String, "Codex · fixture")
        try await observed([])
    }

    @MainActor
    private func checkSetupPrivacy(in window: XCUIElement, omittingIdentity: Bool = false) throws {
        // Check every visible control locally. Mixed AX value types can
        // stall a remote CONTAINS predicate and omit checkbox labels.
        let directory = URL(fileURLWithPath: try settingsRoot()).lastPathComponent
        var fragments = [directory, "user@example.invalid", "fixture@example.invalid", "fixture-only"]
        if omittingIdentity { fragments += ["us…@ex…", "fi…@ex…", " · Workspace ", " · Plan ", "Profile settings"] }
        func exposesSignInState(_ node: any XCUIElementSnapshot) -> Bool {
            let fields = [node.label, node.title, node.value as? String].compactMap { $0 }
            return fields.contains { text in fragments.contains { text.contains($0) } }
                || node.children.contains(where: exposesSignInState)
        }
        let snapshot = try window.snapshot()
        try requireSetup(!exposesSignInState(snapshot), "Sign-in state exposed in the workspace")
    }

    @MainActor
    private func reviewFirstRunTerms(_ provider: String, in app: XCUIApplication, signedOut: Bool = false) throws {
        let window = app.windows["Multplx"]
        let name = provider == "claude" ? "Claude Code" : (provider == "cursor" ? "Cursor Agent" : "Codex")
        let title = (signedOut ? "Sign in to " : "Connect ") + name
        let action = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", title, title)).element
        try requireSetup(action.existsOrWait(timeout: 18), "Missing provider consent action")
        let notice = try providerNotice(in: window, above: action)
        if signedOut {
            XCTAssertTrue(window.staticTexts["provider-setup-status"].exists)
            XCTAssertTrue(notice.hasPrefix("Signed out of Codex "))
            XCTAssertTrue(notice.contains("The official CLI will guide you through sign-in."))
        } else {
            XCTAssertFalse(element("provider-setup-status", app).exists)
            XCTAssertFalse(element("provider-profile-details", app).exists)
        }
        XCTAssertTrue(notice.contains("Agents use your CLI account, settings and integrations."))
        let terms = provider == "cursor" ? "Review Cursor plan access separately after sign-in." :
            "Your existing billing settings, fees and org policies apply."
        XCTAssertTrue(notice.contains(terms))
        XCTAssertEqual(notice.contains("AGENTS.md"), provider == "codex")
        if provider == "codex" {
            XCTAssertTrue(notice.contains("Agents share this workspace and personal AGENTS.md."))
            XCTAssertTrue(notice.contains("Trusted hooks can run commands and see prompts."))
        } else {
            XCTAssertFalse(window.staticTexts["provider-setup-workspace"].exists)
        }
        XCTAssertTrue(action.isHittable)
        XCTAssertFalse(window.buttons["provider-open-login"].exists)
        XCTAssertFalse(window.buttons["provider-cursor-plan-on"].exists)
        try checkSetupPrivacy(in: window)
    }

    @MainActor @objc
    func testFirstRunMissingProvidersRescanWithoutInstallingOrSigningIn() async throws {
        let app = try await launch(dark: true, reviewFirstSetup: true)
        let window = app.windows["Multplx"]
        try requireSetup(ownsForeground(app), "Lost foreground before resizing setup")
        if window.frame.width > 865 { resizeWorkspace(window: window, toWidth: 860) }
        try requireSetup(element("provider-setup-selector", app).existsOrWait(timeout: 18), "Missing provider choices")
        for (provider, name) in [("claude", "Claude Code"), ("cursor", "Cursor Agent"), ("codex", "Codex")] {
            let choice = button("provider-select-" + provider, app)
            XCTAssertEqual(choice.label.isEmpty ? choice.title : choice.label, name)
            try requireSetup(choice.isHittable && ownsForeground(app), "Unavailable provider selector")
            choice.click()
            try requireMissingCLI(name, in: window)
            XCTAssertTrue(choice.isSelected)
            let guide = window.buttons["chat-connect"]
            let title = provider == "cursor" ? "View Cursor installer" : "Installation instructions"
            XCTAssertEqual(guide.label.isEmpty ? guide.title : guide.label, title)
            XCTAssertTrue(guide.isHittable)
            XCTAssertTrue(window.buttons["provider-check-again"].isHittable)
            XCTAssertTrue(window.buttons["provider-more-options"].isHittable)
            XCTAssertTrue(window.buttons["provider-setup-later"].isHittable)
            XCTAssertFalse(window.buttons["provider-open-login"].exists)
            reviewWindow(app, named: "R18 Missing \(name) dark compact")
        }
        let initial = try await peer()
        XCTAssertTrue(initial.isEmpty)
        try await peer("discover-codex")
        let refresh = window.buttons["provider-check-again"]
        try requireSetup(refresh.isEnabled && ownsForeground(app), "Cannot rescan controlled peer")
        refresh.click()
        try await waitForEvent("account/read")
        try reviewFirstRunTerms("codex", in: app)
        try checkSetupPrivacy(in: window, omittingIdentity: true)
        reviewWindow(app, named: "R18 Detected Codex dark compact")
        XCTAssertTrue(window.buttons["provider-setup-later"].isHittable)
        try setUpLater(app)
        // Deferred users can still inspect the exact account before connecting.
        models(app)
        let settings = settingsWindow(app)
        let account = button("models-details-codex", app)
        revealSettingsControl(account, in: settings)
        account.click()
        let masked = settings.staticTexts["provider-setup-status"]
        let preview = "us…@ex… · Workspace Personal · Plan Plus"
        expect(masked, NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", preview, preview))
        XCTAssertTrue(settings.buttons["models-provider-codex"].isEnabled)
        let profile = settings.buttons["Which profile settings apply?"]
        try requireSetup(profile.existsOrWait(timeout: 5) && profile.isHittable, "Missing CLI profile details")
        profile.click()
        let full = settings.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "tool activity", "tool activity")).firstMatch
        XCTAssertTrue(full.existsOrWait(timeout: 5))
        try checkSetupPrivacy(in: window)
        closeSheet(app, "Done")
        let events = try await observed([])
        XCTAssertFalse(events.contains { ["account/login/start", "account/logout", "thread/start"].contains($0.name) })
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
    }

    @MainActor @objc
    func testFirstRunAdditionalAccountsRequireSelectionAndSeparateCursorPlanConsent() async throws {
        let app = try await launch(profile: "providers", dark: false, reviewFirstSetup: true)
        let window = app.windows["Multplx"]
        let claude = window.checkBoxes["provider-add-claude"]
        let cursor = window.checkBoxes["provider-add-cursor"]
        let connect = window.buttons["provider-connect-selected"]
        try requireSetup(cursor.existsOrWait(timeout: 30) && claude.existsOrWait(timeout: 8), "Missing controlled provider previews")
        func checked(_ choice: XCUIElement) throws -> Bool {
            try XCTUnwrap(choice.value as? NSNumber).boolValue
        }
        XCTAssertEqual(claude.label.isEmpty ? claude.title : claude.label, "Claude Code")
        XCTAssertEqual(cursor.label.isEmpty ? cursor.title : cursor.label, "Cursor Agent")
        XCTAssertFalse(try checked(claude))
        XCTAssertFalse(try checked(cursor))
        XCTAssertFalse(connect.exists)
        claude.click()
        XCTAssertTrue(connect.existsOrWait(timeout: 5))
        // Consent for one set of previews never transfers to another primary.
        for (provider, name) in [("claude", "Claude Code"), ("cursor", "Cursor Agent"), ("codex", "Codex")] {
            button("provider-select-" + provider, app).click()
            let title = "Connect " + name
            expect(window.buttons["chat-connect"], NSPredicate(format: "label == %@ OR title == %@", title, title))
            XCTAssertFalse(connect.exists)
            try reviewFirstRunTerms(provider, in: app)
            try checkSetupPrivacy(in: window, omittingIdentity: true)
            reviewWindow(app, named: "R18 Review \(name) light")
        }
        XCTAssertFalse(try checked(claude))
        XCTAssertFalse(try checked(cursor))
        claude.click()
        cursor.click()
        XCTAssertTrue(try checked(claude))
        XCTAssertTrue(try checked(cursor))
        let warning = "Review Cursor plan access separately after connecting."
        XCTAssertTrue(window.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", warning, warning)).firstMatch.exists)
        expect(connect, NSPredicate(format: "label == %@ OR title == %@", "Connect 3 accounts", "Connect 3 accounts"))
        let preview = try await observed([])
        XCTAssertTrue(preview.contains { $0.name == "account/read" })
        XCTAssertGreaterThanOrEqual(preview.filter { $0.name == "status" }.count, 2)
        XCTAssertFalse(preview.contains { ["login", "account/login/start", "thread/start"].contains($0.name) })
        revealSettingsControl(connect, in: window)
        reviewWindow(app, named: "R18 Connect selected accounts")
        try requireSetup(ownsForeground(app) && connect.isEnabled, "Cannot confirm controlled previews")
        connect.click()

        let plan = window.buttons["provider-cursor-plan-on"]
        try requireSetup(plan.existsOrWait(timeout: 30) && plan.isEnabled, "Missing separate Cursor plan approval")
        XCTAssertEqual(plan.label.isEmpty ? plan.title : plan.label, "Use my Cursor plan")
        XCTAssertFalse(window.textViews["chat-composer"].exists)
        revealSettingsControl(plan, in: window)
        // The combined account review can join this text with the Cursor heading.
        let charges = "Cursor bills this account under its current plan and team policies. " +
            "Usage beyond included limits may incur charges."
        let terms = window.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", charges, charges)).element
        try requireSetup(terms.exists && !terms.frame.isEmpty && window.frame.contains(terms.frame) &&
                         terms.frame.maxY <= plan.frame.minY, "Missing Cursor plan and usage charges")
        try checkSetupPrivacy(in: window)
        reviewWindow(app, named: "R18 Review Cursor plan")
        try requireSetup(ownsForeground(app), "Lost foreground before controlled plan approval")
        plan.click()
        try requireSetup(element("workspace-first-setup", app).waitForNonExistence(timeout: 18),
                         "Account review did not finish")
        XCTAssertTrue(window.textViews["chat-composer"].existsOrWait(timeout: 8))
        models(app)
        for provider in ["codex", "claude", "cursor"] {
            let row = button("models-details-" + provider, app)
            expect(row, NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "CLI profile", "Connected"))
        }
        closeSheet(app, "Done")
        let events = try await observed([])
        XCTAssertFalse(events.contains { ["login", "account/login/start", "account/logout", "thread/start"].contains($0.name) })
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
            try checkSetupPrivacy(in: window)
        }
        try reviewFirstRunTerms("codex", in: app, signedOut: true)
        reviewWindow(app, named: "R18 Sign in with Codex")
        try await acceptCodex(app, action: "Sign in to Codex")
        try await waitForEvent("account/login/start")
        try checkBrowserStep()
        XCTAssertTrue(welcome.exists)
        XCTAssertTrue(setup.exists)
        XCTAssertFalse(window.buttons["provider-select-cursor"].exists)
        reviewWindow(app, named: "R18 Sign-in handoff")
        cancel.click()
        try await waitForEvent("account/login/cancel")
        let check = window.buttons.matching(identifier: "chat-connect")
            .matching(NSPredicate(format: "label == %@ OR title == %@", "Check account", "Check account")).element
        try requireSetup(check.existsOrWait(timeout: 8) && check.isEnabled && check.isHittable,
                         "Cancellation should require a new account check")
        let cancelled = try providerNotice(in: window, above: check)
        try requireSetup(window.staticTexts["provider-setup-status"].exists &&
                         cancelled == "Codex installed Connection cancelled.", "Cancellation was not confirmed")
        XCTAssertTrue(welcome.exists)
        XCTAssertFalse(browser.exists)
        XCTAssertFalse(cancel.exists)
        try checkSetupPrivacy(in: window)
        reviewWindow(app, named: "R18 Canceled connection")
        check.click()
        try requireSetup(retry.existsOrWait(timeout: 8), "Signed-out CLI must offer a new sign-in after cancellation")
        let first = try await observed([])
        let firstLogin = try XCTUnwrap(first.first { $0.name == "account/login/start" })
        XCTAssertEqual(first.filter { $0.name == "cancel-matched" }.map(\.session), [firstLogin.session])
        try setUpLater(app)
        draft("Not yet sent", in: app)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertFalse(retry.exists)
        let review = element("home-provider-review", app)
        try openHomeProviderReview(app)
        try reviewFirstRunTerms("codex", in: app, signedOut: true)
        try setUpLater(app)
        XCTAssertTrue(review.waitForNonExistence(timeout: 5))
        expect(editor, NSPredicate(format: "value == %@", "Not yet sent"))
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertFalse(retry.exists)
        let deferred = try await observed([])
        XCTAssertFalse(deferred.contains { ["account/logout", "thread/start"].contains($0.name) })
        XCTAssertEqual(deferred.filter { $0.name.hasPrefix("account/login/") }.map(\.name),
                       ["account/login/start", "account/login/cancel"])
        try openHomeProviderReview(app)
        try reviewFirstRunTerms("codex", in: app, signedOut: true)
        try requireSetup(retry.existsOrWait(timeout: 5) && retry.isEnabled && retry.isHittable && ownsForeground(app),
                         "Missing explicit login retry")
        retry.click()
        try await waitForEvent("account/login/start", count: 2)
        try checkBrowserStep()
        XCTAssertFalse(welcome.exists)
        XCTAssertTrue(review.exists)
        // The review hides Home from accessibility. Its draft must remain
        // inaccessible to editing and sending until the handoff completes.
        XCTAssertFalse(editor.exists)
        XCTAssertFalse(window.buttons["chat-composer-send"].exists)
        try await observed([])
        // The signed UI target intercepts the system sign-in handoff.
        browser.click()
        expect(browser, NSPredicate(format: "label == %@ OR title == %@", "Open again", "Open again"))
        XCTAssertFalse(element("companion.browser.address", app).exists)
        XCTAssertFalse(window.sheets.firstMatch.exists)
        XCTAssertTrue(cancel.isEnabled)
        try await peer("finish-login")
        try requireSetup(review.waitForNonExistence(timeout: 12), "Successful sign-in left Home review open")
        expect(editor, NSPredicate(format: "value == %@", "Not yet sent"))
        try await chooseCurrentModel(app)
        XCTAssertEqual(editor.value as? String, "Not yet sent")
        XCTAssertTrue(button("chat-composer-send", app).isEnabled)
        XCTAssertFalse(browser.exists)
        XCTAssertFalse(cancel.exists)
        let events = try await observed([])
        XCTAssertEqual(events.filter { $0.name == "cancel-matched" }.map(\.session), [firstLogin.session])
        XCTAssertEqual(events.filter { $0.name.hasPrefix("account/login/") }.map(\.name),
                       ["account/login/start", "account/login/cancel", "account/login/start"])
    }

    @MainActor @objc
    func testCurrentModelCannotChangeDuringABusyTurn() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        XCTAssertTrue(button("agent-tab-timeline", app).isHittable)
        button("graph-message-recipient", app).click()
        let settings = button("Agent settings", app)
        XCTAssertFalse(app.buttons["agent-tab-results"].exists)
        XCTAssertFalse(app.buttons["agent-tab-browser"].exists)
        settings.click()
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
        revealSettingsControl(review, in: settingsWindow(app))
        review.click()
        let confirm = try sheetButton("Disconnect", app)
        try sheetButton("Cancel", app).click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let cancelled = try await observed([])
        XCTAssertFalse(cancelled.contains { $0.name == "account/logout" })
        review.click()
        XCTAssertTrue(confirm.existsOrWait(timeout: 5))
        confirm.click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let connect = button("models-provider-codex", app)
        expect(connect, NSPredicate(format: "label == %@ OR title == %@", "Check account", "Check account"))
        closeSheet(app, "Done")
        XCTAssertFalse(element("workspace-first-setup", app).exists)
        XCTAssertFalse(app.buttons["provider-open-login"].exists)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep after disconnect")
        XCTAssertFalse(app.buttons["chat-connect"].exists)
        let overlay = element("home-provider-review", app)
        try openHomeProviderReview(app)
        let check = button("chat-connect", app)
        try requireSetup(check.label == "Check account" || check.title == "Check account", "Expected a local disconnect")
        try requireSetup(ownsForeground(app) && check.isHittable && check.isEnabled, "Cannot check local account")
        check.click()
        try reviewFirstRunTerms("codex", in: app)
        reviewWindow(app, named: "W6 Deferred provider review")
        try requireSetup(ownsForeground(app), "Lost foreground before dismissing account review")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(overlay.waitForNonExistence(timeout: 5), "Escape did not close account review")
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Keep after disconnect"))
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertFalse(app.buttons["chat-connect"].exists)
        try await observed([])
        try openHomeProviderReview(app)
        try reviewFirstRunTerms("codex", in: app)
        try await acceptCodex(app)
        try requireSetup(overlay.waitForNonExistence(timeout: 12), "Reconnection left Home review open")
        expect(button("chat-composer-send", app), NSPredicate(format: "enabled == true"))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep after disconnect")
        let events = try await observed([])
        XCTAssertFalse(events.contains { $0.name == "account/logout" || $0.name == "account/login/start" })
    }

    @MainActor @objc
    func testDiscoveredEnterpriseCLIStartsAndResumesWithoutLoginOrDuplicateTurns() async throws {
        let app = try await launch(profile: "enterprise", dark: false, reviewFirstSetup: true)
        try reviewFirstRunTerms("codex", in: app)
        try checkSetupPrivacy(in: app.windows["Multplx"], omittingIdentity: true)
        reviewWindow(app, named: "R18 Detected Codex light")
        try await acceptCodex(app)
        try await chooseCurrentModel(app)
        // The fixture has a known account limit and no conversation history.
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-usage", in: app)
        let usage = settingsWindow(app)
        XCTAssertTrue(usage.staticTexts["No activity recorded in the last 30 days."].existsOrWait(timeout: 8))
        expect(usage.buttons["usage-codex-details"], NSPredicate(format: "value CONTAINS %@", "68% remaining"))
        XCTAssertFalse(element("usage-chart", app).exists)
        XCTAssertFalse(usage.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "Reported cost")).firstMatch.exists)
        closeSheet(app, "Done")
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
        try requireSetup(discover.wait(for: \.isHittable, toEqual: true, timeout: 8) && ownsForeground(app), "Cannot open provider lookup")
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
        let sheet = settingsWindow(app)
        XCTAssertFalse(sheet.buttons["diagnostics-refresh-codex"].exists)
        selectSettings("settings-rotate-cw", in: app)
        let disclosure = button("Codex diagnostics", app)
        revealSettingsControl(disclosure, in: sheet, paneAnchor: "settings-graph-reset")
        disclosure.click()
        let refresh = sheet.buttons["diagnostics-refresh-codex"]
        try requireSetup(refresh.existsOrWait(timeout: 8) && refresh.label == "Refresh diagnostics",
                         "Missing named Codex diagnostics refresh")
        try requireSetup(refresh.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Initial diagnostics still running")
        revealSettingsControl(refresh, in: sheet)
        refresh.click()
        let check = sheet.buttons["diagnostics-check-codex"]
        try requireSetup(check.existsOrWait(timeout: 8) && (check.label == "Run a check" || check.title == "Run a check"),
                         "Missing Codex diagnostic menu")
        try requireSetup(check.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Missing diagnostic checks")
        revealSettingsControl(check, in: sheet)
        check.click()
        let auth = app.buttons["diagnostics-codex-authentication"]
        try requireSetup(auth.existsOrWait(timeout: 5) && auth.isEnabled && auth.isHittable, "Missing sign-in check")
        XCTAssertEqual(auth.label.isEmpty ? auth.title : auth.label, "Verify authentication")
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
        revealSettingsControl(copy, in: sheet)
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
