import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testConnectProvidersAndSaveIndependentModelDefaults() async throws {
        let app = try await launch(connectedChat: true)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        button("chat-model-settings", app).click()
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
        button("chat-model-settings", app).click()
        for role in selections {
            XCTAssertEqual(button("models-edit-" + role, app).value as? String,
                           "Codex · fixture" + (role == "researcher" ? " · Medium" : ""))
        }
        XCTAssertFalse(app.buttons["models-provider-pi"].exists)
        try await observed([])
    }

    @MainActor @objc
    func testCancelledLoginDoesNotTurnIntoAnApprovalOnReconnect() async throws {
        let app = try await launch(profile: "signed-out")
        button("chat-connect", app).click()
        button("Choose Existing…", app).click()
        chooseSettingsItem("codex", in: try settingsRoot() + "/.host-e2e", app: app)
        try await waitForEvent("account/login/start")
        button("Cancel sign-in", app).click()
        try await waitForEvent("account/login/cancel")
        draft("Not yet sent", in: app)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        button("chat-connect", app).click()
        app.sheets.buttons["Connect"].firstMatch.click()
        try await waitForEvent("account/login/start", count: 2)
        try await peer("finish-login")
        try await chooseCurrentModel(app)
        XCTAssertEqual(element("chat-composer", app).value as? String, "Not yet sent")
        XCTAssertTrue(button("chat-composer-send", app).isEnabled)
    }

    @MainActor @objc
    func testCurrentModelCannotChangeDuringABusyTurn() async throws {
        let app = try await launch(connectedChat: true)
        send("wait", in: app)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        button("chat-model-settings", app).click()
        XCTAssertFalse(button("models-edit-current", app).isEnabled)
        XCTAssertTrue(app.staticTexts["Wait for the turn and its queue to finish before changing the model."].exists)
        try await peer("finish-wait")
        expect(button("models-edit-current", app), NSPredicate(format: "enabled == true"))
        try await observed(["wait"])
    }
}

extension MultplxUITests {
    @MainActor @objc
    func testAccountSignOutRequiresConfirmationAndPreservesThePrivateDraft() async throws {
        let app = try await launch(connectedChat: true)
        draft("Keep after sign-out", in: app)
        button("chat-model-settings", app).click()
        let account = button("models-details-codex", app)
        XCTAssertFalse(app.buttons["models-sign-out-codex"].exists)
        account.click()
        let review = button("models-sign-out-codex", app)
        review.click()
        let confirm = button("Sign Out", app)
        button("Cancel", app).click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        let cancelled = try await observed([])
        XCTAssertFalse(cancelled.contains { $0.name == "account/logout" })
        review.click()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        try await waitForEvent("account/logout")
        let connect = button("models-provider-codex", app)
        expect(connect, NSPredicate(format: "label == %@", "Connect Codex"))
        app.windows["Multplx"].sheets.firstMatch.buttons["Done"].click()
        XCTAssertTrue(button("chat-connect", app).isEnabled)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep after sign-out")
        let events = try await observed([])
        XCTAssertEqual(events.filter { $0.name == "account/logout" }.count, 1)
        XCTAssertFalse(events.contains { $0.name == "account/login/start" })
    }
}
