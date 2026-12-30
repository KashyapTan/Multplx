import AppKit
import Foundation
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testWidgetUpdatesKeepTheLastWorkingCounterAndItsDocumentAcrossRelaunch() async throws {
        let app = try await launch(connectedChat: true)
        let create = "Create an orbit counter."
        let update = "Update the orbit counter."
        let broken = "Break the orbit counter."
        let access = "Give the orbit counter draft access."

        // The controlled peer only stages code. A live, clickable HTML button
        // requires the app to preview, activate and mount the release.
        send(create, in: app)
        try received("Staged orbit counter", in: app)
        try counter(0, step: 1, in: app).click()
        try counter(1, step: 1, in: app)

        send(update, in: app)
        try received("Staged improved counter", in: app)
        try counter(1, step: 2, in: app).click()
        try counter(3, step: 2, in: app)

        send(broken, in: app)
        try received("Staged broken counter", in: app)
        try openCounterSettings(in: app)
        let failure = element("widget-status-orbit-counter", app)
        expect(failure, NSPredicate(format: "label == %@ OR value == %@ OR title == %@",
                                    "Update failed", "Update failed", "Update failed"), timeout: 12)
        closeSheet(app, "Done")
        try counter(3, step: 2, in: app).click()
        try counter(5, step: 2, in: app)

        // Automatic installation is independent of the user's decision
        // about a particular proposed message. This version reads the
        // same document without requesting storage in its manifest.
        send(access, in: app)
        try received("Staged orbit draft", in: app)
        try await waitForEvent("terminal", count: 4)
        try reviewOrbitDraft(in: app, empty: true)
        draft("Keep my notes", in: app)
        try await observed([create, update, broken, access])

        // An enabled widget can be hidden from Home independently.
        try setCounter(.enabled, to: false, in: app)
        try setCounter(.enabled, to: true, in: app)
        try setCounter(.home, to: false, in: app)
        try setCounter(.home, to: true, in: app)

        // Restart with an occupied draft, independently of the transient
        // proposal cooldown. A new request must not replace that text.
        app.terminate()
        app.launch()
        try reviewOrbitDraft(in: app, empty: false)
        try rollBackCounter(in: app)
        try counter(5, step: 2, in: app).click()
        try counter(7, step: 2, in: app)

        app.terminate()
        app.launch()
        try counter(7, step: 2, in: app).click()
        try counter(9, step: 2, in: app)
        try await observed([create, update, broken, access])
    }

    @MainActor @discardableResult
    private func counter(_ count: Int, step: Int, in app: XCUIApplication) throws -> XCUIElement {
        try liveButton("Orbit \(count) plus \(step)", in: app)
    }

    @MainActor
    private func liveButton(_ text: String, in app: XCUIApplication) throws -> XCUIElement {
        let button = app.windows["Multplx"].buttons.matching(
            NSPredicate(format: "title == %@ OR label == %@", text, text)
        ).firstMatch
        try requireSetup(button.wait(for: \.isHittable, toEqual: true, timeout: 15), "Missing live button " + text)
        try requireSetup(button.wait(for: \.isEnabled, toEqual: true, timeout: 8) && ownsForeground(app),
                         "Counter did not receive the live ready acknowledgment")
        return button
    }

    @MainActor
    private func reviewOrbitDraft(in app: XCUIApplication, empty: Bool) throws {
        let editor = element("chat-composer", app)
        expect(editor, NSPredicate(format: "value == %@", empty ? "" : "Keep my notes"), timeout: 18)
        try liveButton("Suggest orbit 5", in: app).click()
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let confirm = sheet.buttons["widget-confirm"]
        try requireSetup(confirm.existsOrWait(timeout: 8) && ownsForeground(app), "Missing native draft review")
        let text = "Orbit count: 5"
        let payload = sheet.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR value == %@ OR title == %@", text, text, text)
        )
        XCTAssertTrue(payload.firstMatch.exists)
        if empty {
            try requireSetup(confirm.wait(for: \.isHittable, toEqual: true, timeout: 5)
                             && confirm.isEnabled && ownsForeground(app), "Cannot insert a reviewed draft")
            confirm.click()
        } else {
            XCTAssertFalse(confirm.isEnabled)
            XCTAssertTrue(sheet.staticTexts["An empty orchestrator draft is required."].exists)
            let cancel = sheet.buttons["Cancel"]
            try requireSetup(cancel.isHittable && cancel.isEnabled && ownsForeground(app), "Cannot cancel proposal")
            cancel.click()
        }
        try requireSetup(sheet.waitForNonExistence(timeout: 5), "Draft review did not close")
        expect(editor, NSPredicate(format: "value == %@", empty ? text : "Keep my notes"))
    }

    @MainActor
    private func openCounterSettings(in app: XCUIApplication) throws {
        try requireSetup(ownsForeground(app), "Lost foreground before opening widget settings")
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-widgets", in: app)
    }

    @MainActor
    private func counterAction(_ action: String, in app: XCUIApplication, selected: Bool? = nil) throws {
        let id = "widget-" + action + "-orbit-counter"
        let control = app.buttons[id]
        if action == "details" { revealSettingsControl(control, in: settingsWindow(app)) }
        try requireSetup(control.wait(for: \.isHittable, toEqual: true, timeout: 5)
                         && control.isEnabled && ownsForeground(app), "Missing widget action " + id)
        if let selected { try requireSetup(control.isSelected == selected, "Unexpected Home placement") }
        control.click()
    }

    private enum CounterSetting { case enabled, home }

    @MainActor
    private func setCounter(_ setting: CounterSetting, to on: Bool, in app: XCUIApplication) throws {
        try openCounterSettings(in: app)
        let toggle = element("widget-enable-extension.orbit-counter", app)
        revealSettingsControl(toggle, in: settingsWindow(app))
        let enabled = try XCTUnwrap(toggle.value as? NSNumber).boolValue
        switch setting {
        case .enabled:
            try requireSetup(enabled != on && toggle.isEnabled && ownsForeground(app), "Unexpected enabled state")
            toggle.click()
            expect(toggle, NSPredicate(format: "value == %@", NSNumber(value: on)))
        case .home:
            try requireSetup(enabled, "Hiding a widget must not disable it")
            try counterAction("details", in: app)
            try counterAction("graph", in: app, selected: !on)
            try requireSetup(app.buttons["widget-graph-orbit-counter"].waitForNonExistence(timeout: 5),
                             "Location menu remained open")
        }
        closeSheet(app, "Done")
        if on {
            _ = try liveButton("Suggest orbit 5", in: app)
        } else {
            XCTAssertTrue(element("orbit.extension.orbit-counter", app).waitForNonExistence(timeout: 8))
            XCTAssertTrue(element("chat-composer", app).wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertFalse(app.buttons["Suggest orbit 5"].exists)
        }
    }

    @MainActor
    private func rollBackCounter(in app: XCUIApplication) throws {
        try openCounterSettings(in: app)
        try counterAction("details", in: app)
        // A wider second page can extend past the display even when every
        // button center remains hittable. Compare the full rows on each page.
        let manage = app.buttons["widget-manage-orbit-counter"]
        try requireSetup(manage.wait(for: \.isHittable, toEqual: true, timeout: 5) && ownsForeground(app),
                         "Locations menu did not open")
        let locationsRow = manage.frame
        try counterAction("manage", in: app)
        let back = app.buttons["widget-back-orbit-counter"]
        try requireSetup(manage.waitForNonExistence(timeout: 5) &&
                         back.wait(for: \.isHittable, toEqual: true, timeout: 5) && ownsForeground(app),
                         "Manage menu did not replace Locations")
        let manageRow = back.frame
        try requireSetup(!locationsRow.isEmpty && !manageRow.isEmpty, "Missing widget menu row geometry")
        let pixel = 1 / (NSScreen.main?.backingScaleFactor ?? 1)
        XCTAssertEqual(manageRow.width, locationsRow.width, accuracy: pixel,
                       "Switching to Manage must preserve the initial popover width")
        let oldAccessControls = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@ OR label IN %@",
            ["widget-approve-orbit-counter", "widget-reject-orbit-counter", "widget-grant-orbit-counter-agent.draft"] as NSArray,
            ["Review access", "Current access", "Share source with other sessions", "Hide on graph"] as NSArray
        ))
        XCTAssertFalse(oldAccessControls.firstMatch.exists)
        try counterAction("rollback", in: app)
        try counterAction("confirm-rollback", in: app)
        try requireSetup(app.buttons["widget-confirm-rollback-orbit-counter"].waitForNonExistence(timeout: 5),
                         "Rollback menu remained open")
        closeSheet(app, "Done")
    }
}
