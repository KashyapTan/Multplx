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
        try openCounterSettings("Update failed", in: app)
        closeSheet(app, "Done")
        try counter(3, step: 2, in: app).click()
        try counter(5, step: 2, in: app)

        // The proposed release would change the increment back to one.
        // The last approved release must remain usable during review.
        send(access, in: app)
        try received("Requested draft access", in: app)
        try counter(5, step: 2, in: app).click()
        try counter(7, step: 2, in: app)
        try openCounterSettings("Review access", in: app)
        let settings = settingsWindow(app)
        func choose(_ id: String) throws {
            let control = settings.buttons[id]
            revealSettingsControl(control, in: settings)
            try requireSetup(ownsForeground(app) && control.isEnabled, "Cannot use " + id)
            control.click()
        }
        try choose("widget-details-orbit-counter")
        let approve = settings.buttons["widget-approve-orbit-counter"]
        try requireSetup(approve.existsOrWait(timeout: 5) && !approve.isEnabled,
                         "Draft access must require an explicit grant")
        let grant = element("widget-grant-orbit-counter-agent.draft", app)
        try requireSetup(grant.existsOrWait(timeout: 5), "Missing draft permission")
        XCTAssertFalse(try XCTUnwrap(grant.value as? NSNumber).boolValue)
        try choose("widget-reject-orbit-counter")
        expectCounterStatus("Update rejected", in: app)
        closeSheet(app, "Done")

        try await waitForEvent("terminal", count: 4)
        app.terminate()
        app.launch()
        try counter(7, step: 2, in: app).click()
        try counter(9, step: 2, in: app)
        try await observed([create, update, broken, access])
    }

    @MainActor @discardableResult
    private func counter(_ count: Int, step: Int, in app: XCUIApplication) throws -> XCUIElement {
        let text = "Orbit \(count) plus \(step)"
        let button = app.windows["Multplx"].buttons.matching(
            NSPredicate(format: "title == %@ OR label == %@", text, text)
        ).firstMatch
        try requireSetup(button.wait(for: \.isHittable, toEqual: true, timeout: 15), "Missing live button " + text)
        try requireSetup(button.wait(for: \.isEnabled, toEqual: true, timeout: 8) && ownsForeground(app),
                         "Counter did not receive the live ready acknowledgment")
        return button
    }

    @MainActor
    private func openCounterSettings(_ status: String, in app: XCUIApplication) throws {
        try requireSetup(ownsForeground(app), "Lost foreground before opening widget settings")
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-widgets", in: app)
        expectCounterStatus(status, in: app)
    }

    @MainActor
    private func expectCounterStatus(_ status: String, in app: XCUIApplication) {
        let item = element("widget-status-orbit-counter", app)
        expect(item, NSPredicate(format: "label == %@ OR value == %@ OR title == %@", status, status, status),
               timeout: 12)
    }
}
