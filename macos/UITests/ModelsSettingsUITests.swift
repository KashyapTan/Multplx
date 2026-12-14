import AppKit
import Foundation
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testConnectProvidersAndSaveIndependentModelDefaults() throws {
        let app = try launchSettings("models")
        let window = app.windows["Multplx"]
        let sheet = window.sheets.firstMatch

        func openModels() {
            app.typeKey(",", modifierFlags: .command)
            let models = sheet.buttons["settings-models"]
            XCTAssertTrue(models.waitForExistence(timeout: 5))
            models.click()
            XCTAssertTrue(sheet.buttons["models-edit-primary"].waitForExistence(timeout: 10))
        }

        func feedback(_ message: String) -> XCUIElement {
            sheet.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ OR value == %@", message, message)).firstMatch
        }

        openModels()
        let codex = sheet.buttons["models-provider-codex"]
        XCTAssertTrue(codex.waitForExistence(timeout: 10))
        XCTAssertEqual(codex.value as? String, "Signed out")
        codex.click()
        // The card becomes read-only once the CLI confirms the new account.
        XCTAssertTrue(codex.waitForNonExistence(timeout: 10))

        let cursor = sheet.buttons["models-provider-cursor"]
        XCTAssertTrue(cursor.waitForExistence(timeout: 5))
        cursor.click()
        let cancelLogin = sheet.buttons["Cancel Cursor"]
        XCTAssertTrue(cancelLogin.waitForExistence(timeout: 5))
        XCTAssertFalse(sheet.buttons["models-refresh"].isEnabled)
        cancelLogin.click()
        let cancelled = feedback("Cancelled. Check again to see any changes.")
        XCTAssertTrue(cancelled.waitForExistence(timeout: 5))
        XCTAssertTrue(cancelLogin.waitForNonExistence(timeout: 5))
        XCTAssertEqual(cursor.value as? String, "Signed out")

        sheet.buttons["models-provider-pi"].click()
        // The Touch Bar also mirrors this alert action.
        let login = window.buttons["Sign in with ChatGPT"]
        XCTAssertTrue(login.waitForExistence(timeout: 5))
        login.click()
        let failed = feedback("Sign-in didn’t finish. Check your browser or update Pi, then try again.")
        XCTAssertTrue(failed.waitForExistence(timeout: 10))
        sheet.buttons["models-refresh"].click()
        XCTAssertTrue(failed.waitForNonExistence(timeout: 5))
        XCTAssertTrue(cancelled.waitForNonExistence(timeout: 5))

        func choose(_ name: String, _ option: String) {
            let menu = app.descendants(matching: .any).matching(identifier: "models-" + name).firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 5), name)
            menu.click()
            let item = app.menuItems[option]
            XCTAssertTrue(item.waitForExistence(timeout: 5), option)
            item.click()
        }

        let selections = [
            (role: "primary", provider: "Codex", model: "gpt-5.4", effort: "High"),
            (role: "worker", provider: "Claude", model: "sonnet", effort: "Medium"),
            (role: "researcher", provider: "Codex", model: "gpt-5.4-mini", effort: "Low")
        ]
        let cancel = window.buttons["models-cancel"]
        let save = window.buttons["models-save"]
        for selection in selections {
            let row = sheet.buttons["models-edit-" + selection.role]
            revealSettingsControl(row, in: sheet, paneAnchor: "models-edit-primary")
            row.click()
            choose("provider", selection.provider)
            if selection.role == "researcher" {
                choose("model", "Custom ID…")
                let field = app.textFields["models-custom-id"]
                XCTAssertTrue(field.waitForExistence(timeout: 5))
                field.click()
                field.typeText("invalid id")
                XCTAssertFalse(save.isEnabled)
                app.typeKey("a", modifierFlags: .command)
                field.typeText(selection.model)
                XCTAssertEqual(field.value as? String, selection.model)
            } else {
                choose("model", selection.model)
            }
            choose("effort", selection.effort)
            XCTAssertTrue(save.isEnabled)
            save.click()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 10))
            XCTAssertEqual(row.value as? String, "\(selection.provider) · \(selection.model) · \(selection.effort)")
        }

        // Discard an actual change, then force a new read from the workspace.
        let primary = sheet.buttons["models-edit-primary"]
        revealSettingsControl(primary, in: sheet, paneAnchor: "models-edit-primary")
        primary.click()
        choose("effort", "Low")
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        sheet.buttons["Done"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        openModels()
        for selection in selections {
            let row = sheet.buttons["models-edit-" + selection.role]
            XCTAssertEqual(row.value as? String, "\(selection.provider) · \(selection.model) · \(selection.effort)")
        }
    }
}
