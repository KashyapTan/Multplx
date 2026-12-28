import AppKit
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testProjectsRegisterCheckoutsAndManageServiceGroup() async throws {
        let root = try settingsRoot() + "/Local Checkouts"
        let app = try await launch(profile: "projects")
        let settings = element("settings-window", app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let input = sheet.textFields["projects-input"]
        let error = element("projects-error", app)
        prepareClipboard()

        func click(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
            let button = name == "Rename" && input.exists ? sheet.buttons[name] : app.buttons[name]
            XCTAssertTrue(button.existsOrWait(timeout: 10), name, file: file, line: line)
            if !button.isEnabled {
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: button)
                XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, name, file: file, line: line)
            }
            button.click()
        }

        func openProjects() {
            app.typeKey(",", modifierFlags: .command)
            selectSettings("settings-folders", in: app)
            XCTAssertTrue(settings.textFields["projects-search"].existsOrWait(timeout: 10))
        }

        func replaceInput(_ text: String) {
            XCTAssertTrue(input.existsOrWait(timeout: 5))
            input.click()
            app.typeKey("a", modifierFlags: .command)
            input.typeText(text)
            XCTAssertEqual(input.value as? String, text)
        }

        openProjects()
        XCTAssertTrue(settings.staticTexts["Add a local Git repository to get started."].exists)
        click("Add project")
        replaceInput("store-web")
        click("Register")
        XCTAssertTrue(error.existsOrWait(timeout: 5))
        XCTAssertEqual(input.value as? String, "store-web")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try sheetButton("Keep editing", app).click()
        XCTAssertEqual(input.value as? String, "store-web")
        let path = root + "/store-web"
        replaceInput(path)
        click("Register")
        XCTAssertTrue(settings.staticTexts["1 result"].existsOrWait(timeout: 10))
        XCTAssertFalse(error.exists)
        // Dynamic fixture roots can exceed XCTest’s 128-character identifier limit.
        let exposed = settings.staticTexts.matching(NSPredicate(
            format: "value == %@ OR label == %@", path, path
        ))
        XCTAssertEqual(exposed.count, 0)
        click("Manage store-web")
        let copy = sheet.buttons.matching(NSPredicate(format: "label == %@", "Copy store-web path")).firstMatch
        XCTAssertTrue(copy.existsOrWait(timeout: 5))
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), path)
        closeSheet(app, "Close project details")

        click("Add project")
        click("Browse…")
        try chooseSettingsItem("store-api", in: root, app: app)
        XCTAssertEqual(input.value as? String, root + "/store-api")
        click("Register")
        XCTAssertTrue(settings.staticTexts["2 results"].existsOrWait(timeout: 10))
        let search = settings.textFields["projects-search"]
        search.click()
        search.typeText("STORE-WEB")
        XCTAssertTrue(settings.buttons["Manage store-web"].exists)
        XCTAssertFalse(settings.buttons["Manage store-api"].exists)
        search.typeText("missing")
        XCTAssertTrue(settings.staticTexts["No matching projects."].existsOrWait(timeout: 5))
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        XCTAssertTrue(settings.buttons["Manage store-api"].existsOrWait(timeout: 5))

        // The registry rejects invalid group names. Correct the draft without leaving the editor.
        XCTAssertFalse(app.buttons["New group"].exists)
        click("Filters")
        button("New group", app).click()
        replaceInput("Bad/name")
        click("Create")
        XCTAssertTrue(error.existsOrWait(timeout: 10))
        XCTAssertEqual(input.value as? String, "Bad/name")
        replaceInput("Store")
        click("Create")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        for name in ["store-web", "store-api"] {
            click("Manage " + name)
            click("Add " + name + " to Store")
            XCTAssertTrue(sheet.buttons["Remove " + name + " from Store"].existsOrWait(timeout: 10))
            closeSheet(app, "Close project details")
        }
        click("Rename")
        XCTAssertTrue(input.existsOrWait(timeout: 5))
        XCTAssertEqual(input.value as? String, "Store")
        replaceInput("Checkout")
        click("Rename")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        XCTAssertTrue(settings.buttons["projects-group-Checkout"].exists)
        click("Manage store-web")
        XCTAssertTrue(sheet.buttons["Remove store-web from Checkout"].existsOrWait(timeout: 10))
        closeSheet(app, "Close project details")
        closeSheet(app, "Done")

        // A fresh model must reproduce both memberships from the registry.
        openProjects()
        XCTAssertFalse(settings.buttons["projects-group-Store"].exists)
        XCTAssertTrue(settings.buttons["Manage store-web"].existsOrWait(timeout: 5))
        click("projects-group-Checkout")
        for name in ["store-web", "store-api"] {
            XCTAssertTrue(settings.buttons["Manage " + name].waitForNonExistence(timeout: 5))
        }
        click("projects-group-Checkout")
        for name in ["store-web", "store-api"] {
            click("Manage " + name)
            XCTAssertTrue(sheet.buttons["Remove " + name + " from Checkout"].existsOrWait(timeout: 5))
            closeSheet(app, "Close project details")
        }
        reviewWindow(app, named: "P07 Projects")
        let capture = XCTAttachment(screenshot: settings.screenshot())
        capture.name = "Projects · Saved checkout memberships"
        capture.lifetime = .keepAlways
        add(capture)
        click("Manage store-api")
        click("Remove store-api from Checkout")
        XCTAssertTrue(sheet.staticTexts["Remove store-api from Checkout?"].existsOrWait(timeout: 5))
        click("Remove from group")
        XCTAssertTrue(sheet.buttons["Add store-api to Checkout"].existsOrWait(timeout: 10))
        closeSheet(app, "Close project details")
        click("Refresh projects")
        click("Delete")
        click("Cancel")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        click("Manage store-web")
        XCTAssertTrue(sheet.buttons["Remove store-web from Checkout"].existsOrWait(timeout: 5))
        closeSheet(app, "Close project details")
        click("Manage store-api")
        XCTAssertTrue(sheet.buttons["Add store-api to Checkout"].existsOrWait(timeout: 5))
        closeSheet(app, "Close project details")
        click("Delete")
        click("Delete group")
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        XCTAssertFalse(settings.buttons["projects-group-Checkout"].exists)
        XCTAssertFalse(settings.buttons["Rename"].exists)
        XCTAssertTrue(settings.staticTexts["2 results"].exists)
        closeSheet(app, "Done")
    }

    @MainActor @objc
    func testSessionPullRequestsCombineChildLinksAndOpenFilesInTheWorkspace() async throws {
        let app = try await launch(connectedChat: true, profile: "pulls")
        let request = "Review both proposals."
        send(request, in: app)
        try received(request, in: app)
        try await waitForEvent("terminal", count: 3)
        let events = try await peer()
        let inputs = events.filter { $0.name == "input" }
        XCTAssertEqual(inputs.first?.text, request)
        XCTAssertEqual(Set(inputs.map(\.session)).count, 3)
        XCTAssertEqual(inputs.dropFirst().compactMap(\.text).sorted(), [
            "Review https://github.com/Tools/Common/pull/1 and https://github.com/tools/common/pull/3",
            "Review https://github.com/tools/common/pull/1 and https://github.com/tools/common/pull/2"
        ])
        draft("Keep this draft", in: app)

        // Use only the signed test target's built-in GitHub fixture.
        app.typeKey(",", modifierFlags: .command)
        let settings = settingsWindow(app)
        selectSettings("settings-github", in: app)
        let connect = button("github-connect-github.com/personal", app)
        revealSettingsControl(connect, in: settings)
        try requireSetup(ownsForeground(app) && connect.isEnabled, "Missing fixture account")
        connect.click()
        let account = settings.buttons["github-account"]
        expect(account, NSPredicate(format: "value == %@", "@personal · github.com"))
        try requireSetup(account.wait(for: \.isEnabled, toEqual: true, timeout: 8), "Repository discovery did not finish")
        revealSettingsControl(account, in: settings)

        // Repositories are lazy. On shorter screens even a connected account
        // can be the last visible row. Scroll its pane until the target exists
        // without assuming which other repositories come first.
        let pane = settings.scrollViews.containing(.button, identifier: "github-account").firstMatch
        try requireSetup(pane.exists && !pane.frame.isEmpty && ownsForeground(app), "Missing GitHub settings pane")
        let common = element("github-repository-tools/common", app)
        for _ in 0..<6 {
            if common.exists { break }
            pane.scroll(byDeltaX: 0, deltaY: -pane.frame.height / 3)
        }
        revealSettingsControl(common, in: settings, paneAnchor: "github-account")
        try requireSetup(common.isEnabled && ownsForeground(app), "Cannot select tools/common")
        let allowed = try XCTUnwrap(common.value as? NSNumber)
        try requireSetup(!allowed.boolValue, "Expected tools/common to require explicit access")
        common.click()
        let enabled = try XCTUnwrap(common.value as? NSNumber)
        try requireSetup(enabled.boolValue, "Repository selection did not take effect")
        selectSettings("settings-widgets", in: app)
        let enable = element("widget-enable-gitPullRequests", app)
        revealSettingsControl(enable, in: settings)
        try requireSetup(enable.isEnabled && ownsForeground(app), "Cannot enable the Git widget")
        XCTAssertEqual(enable.label.isEmpty ? enable.title : enable.label, "Git")
        let visible = try XCTUnwrap(enable.value as? NSNumber)
        try requireSetup(!visible.boolValue, "Git widget was already enabled")
        enable.click()
        XCTAssertTrue(try XCTUnwrap(enable.value as? NSNumber).boolValue)
        closeSheet(app, "Done")

        let filters = ["open", "merged", "closed"].map { button("widget-pr-filter-" + $0, app) }
        for filter in filters { expect(filter, NSPredicate(format: "value == %@", "1"), timeout: 12) }
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "widget-pr-github.com/"))
        let open = app.buttons["widget-pr-github.com/tools/common#1"]
        try requireSetup(open.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing open pull request")
        // The first visible row must refresh in place, before a filter change recreates it.
        expect(open, NSPredicate(format: "value CONTAINS %@", "Open, Update desktop layout"), timeout: 12)
        XCTAssertEqual(rows.count, 1)
        reviewWindow(app, named: "Pull requests from two workers")
        let enlarge = button("widget-enlarge-gitPullRequests", app)
        XCTAssertEqual(enlarge.label, "Enlarge Git")
        try inspectSessionPull(2, title: "Refresh release notes", filter: filters[1], enlarged: false, in: app)
        enlarge.click()
        expect(enlarge, NSPredicate(format: "label == %@", "Close enlarged Git"))
        try inspectSessionPull(3, title: "Retire old theme", filter: filters[2], enlarged: true, in: app)
        enlarge.click()
        expect(enlarge, NSPredicate(format: "label == %@", "Enlarge Git"))
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Keep this draft"))
        try checkChatWithHiddenWidgets(app)
        clickToolbarButton(app.windows["Multplx"].buttons["workspace-new-session"])
        button("workspace-session-create", app).click()
        try requireSetup(app.staticTexts["No pull requests in this session."].existsOrWait(timeout: 10),
                         "New session retained earlier pull requests")
        for filter in filters { XCTAssertEqual(filter.value as? String, "0") }
        XCTAssertEqual(rows.count, 0)
        let after = try await observed(inputs.compactMap(\.text))
        XCTAssertFalse(after.contains { ["thread/resume", "turn/interrupt"].contains($0.name) })
    }

    @MainActor
    private func checkChatWithHiddenWidgets(_ app: XCUIApplication) throws {
        func toggleWidgets(show: Bool) throws {
            app.typeKey(",", modifierFlags: .command)
            let settings = settingsWindow(app)
            selectSettings("settings-widgets", in: app)
            for name in ["tasks", "gitPullRequests"] {
                let toggle = element("widget-enable-" + name, app)
                revealSettingsControl(toggle, in: settings)
                let value = try XCTUnwrap(toggle.value as? NSNumber)
                try requireSetup(value.boolValue != show && ownsForeground(app), "Unexpected widget state")
                toggle.click()
                XCTAssertEqual(try XCTUnwrap(toggle.value as? NSNumber).boolValue, show)
            }
            closeSheet(app, "Done")
        }

        try toggleWidgets(show: false)
        XCTAssertFalse(element("orbit.tasks", app).exists || element("orbit.gitPullRequests", app).exists)
        primary(app)
        let rail = element("agent-thread-rail", app)
        func showRail() throws {
            let open = app.buttons["agent-rail-open"]
            if open.exists { open.click() }
            try requireSetup(rail.existsOrWait(timeout: 5), "Missing chat side panel")
        }
        // A mounted button can be visible while an overlapping accessibility
        // group intercepts the hit. Check both hit routing and the physical click.
        @discardableResult
        func clickRail(_ control: XCUIElement, label: String, row: Bool) throws -> String {
            try requireSetup(control.wait(for: \.isEnabled, toEqual: true, timeout: 8),
                             "Missing or disabled " + label)
            try requireSetup(control.wait(for: \.isHittable, toEqual: true, timeout: 8),
                             "Cannot reach " + label + " in the chat side panel")
            try requireSetup(control.label == label, "Wrong accessible label for " + label)
            let id = control.identifier
            let frame = control.frame
            if row {
                let list = rail.scrollViews.containing(NSPredicate(format: "identifier == %@", id)).element
                try requireSetup(list.exists && list.frame.contains(frame), "Clipped row for " + label)
            }
            try requireSetup(!frame.isEmpty && rail.frame.insetBy(dx: 2, dy: 2).contains(frame)
                             && app.windows["Multplx"].frame.contains(frame) && ownsForeground(app),
                             "Cannot click " + label + " inside the chat side panel")
            clickWorkerControl(control, in: app)
            return id
        }
        try showRail()
        expect(button("agent-rail-tasks-filter", app), NSPredicate(format: "value == %@", "All, 2"))
        let task = rail.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "agent-rail-task-", "Writer")).element
        let taskID = try clickRail(task, label: "Writer", row: true)
        let key = taskID.dropFirst("agent-rail-task-".count)
        transcript(app, recipient: "Writer")
        let selected = app.buttons.matching(NSPredicate(format: "identifier == %@", "agent-thread-" + key)).element
        try requireSetup(selected.existsOrWait(timeout: 8) && selected.isSelected, "Rail opened the wrong thread")
        draft("Review later", in: app, worker: true)
        try showRail()
        expect(button("agent-rail-git-filter", app), NSPredicate(format: "value == %@", "All, 3"))
        let open = rail.buttons["widget-pr-github.com/tools/common#1"]
        expect(open, NSPredicate(format: "value CONTAINS %@", "Update desktop layout"), timeout: 12)
        try clickRail(open, label: "View github.com/tools/common#1", row: true)
        let inspector = try pullInspector("Update desktop layout", in: app)
        XCTAssertTrue(inspector.buttons["pr-viewer-files"].existsOrWait(timeout: 8))
        XCTAssertFalse(app.textViews["worker-composer"].exists)
        inspector.buttons["pr-viewer-close"].click()
        try requireSetup(inspector.waitForNonExistence(timeout: 5), "Pull request stayed open")
        try clickRail(rail.buttons["agent-rail-close"], label: "Close Tasks and Git", row: false)
        try requireSetup(rail.waitForNonExistence(timeout: 5), "Chat side panel stayed open")
        transcript(app, recipient: "Writer")
        expect(element("worker-composer", app), NSPredicate(format: "value == %@", "Review later"))
        closeSheet(app)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Keep this draft"))
        try toggleWidgets(show: true)
    }

    @MainActor
    private func pullInspector(_ title: String, in app: XCUIApplication) throws -> XCUIElement {
        let inspector = element("widget-inspector-gitPullRequests", app)
        try requireSetup(inspector.existsOrWait(timeout: 8), "Missing in-app pull request viewer")
        let heading = inspector.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ OR title == %@ OR value == %@", title, title, title)).firstMatch
        try requireSetup(heading.existsOrWait(timeout: 8), "Missing pull request title: " + title)
        let close = button("pr-viewer-close", app)
        try requireSetup(close.isHittable, "Missing pull request dismissal")
        let window = app.windows["Multplx"].frame
        let panel = inspector.frame
        // The panel fills the content with 22 pt insets. AppKit may reserve a title bar above it.
        XCTAssertTrue(window.contains(panel) && panel.contains(close.frame))
        XCTAssertEqual(panel.midX, window.midX, accuracy: 3)
        XCTAssertEqual(panel.width, window.width - 44, accuracy: 6)
        XCTAssertEqual(window.maxY - panel.maxY, 22, accuracy: 4)
        XCTAssertGreaterThanOrEqual(panel.height, window.height - 86)
        XCTAssertLessThanOrEqual(panel.height, window.height - 38)
        XCTAssertTrue(element("pr-viewer-external", app).existsOrWait(timeout: 5))
        return inspector
    }

    @MainActor
    private func inspectSessionPull(_ number: Int, title: String, filter: XCUIElement,
                                    enlarged: Bool, in app: XCUIApplication) throws {
        filter.click()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "widget-pr-github.com/"))
        let row = app.buttons["widget-pr-github.com/tools/common#\(number)"]
        let widget = element("orbit.gitPullRequests", app)
        try requireSetup(row.wait(for: \.isHittable, toEqual: true, timeout: 8), "Missing filtered pull request")
        XCTAssertTrue(filter.isSelected)
        XCTAssertEqual(rows.count, 1)
        let original = widget.frame
        row.click()
        let inspector = try pullInspector(title, in: app)
        let close = inspector.buttons["pr-viewer-close"]
        if enlarged {
            button("pr-viewer-timeline", app).click()
            button("pr-viewer-files", app).click()
            button("pr-viewer-file-Sources/Theme.swift", app).click()
            let patch = element("pr-viewer-patch", app)
            try requireSetup(patch.existsOrWait(timeout: 5) && !patch.frame.isEmpty, "Missing file patch")
            reviewWindow(app, named: "Pull request file from enlarged Git")
            // Escape belongs to the reader even when enlarged Git also accepts it.
            try requireSetup(ownsForeground(app), "Lost foreground before dismissing the reader")
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        } else {
            reviewWindow(app, named: "Pull request summary from standard Git")
            close.click()
        }
        try requireSetup(inspector.waitForNonExistence(timeout: 5), "Pull request viewer remained open")
        try requireSetup(row.wait(for: \.isHittable, toEqual: true, timeout: 5), "Source pull request did not return")
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(filter.isSelected)
        XCTAssertEqual(button("widget-enlarge-gitPullRequests", app).label, enlarged ? "Close enlarged Git" : "Enlarge Git")
        XCTAssertEqual(widget.frame, original)
    }

    @MainActor @objc
    func testGitHubCLIAccountsKeepRepositoryChoicesSeparateAcrossSettingsPages() async throws {
        let app = try await launch(profile: "github")
        draft("Review the checkout", in: app)
        app.typeKey(",", modifierFlags: .command)
        let settings = settingsWindow(app)
        selectSettings("settings-github", in: app)
        let personal = button("github-connect-github.com/personal", app)
        XCTAssertTrue(settings.buttons["github-connect-forge.example.test/workshop"].exists)
        XCTAssertTrue(settings.staticTexts["Unreachable"].exists)
        XCTAssertFalse(settings.buttons["github-connect-lab.ghe.com/offline"].exists)
        revealSettingsControl(personal, in: settings)
        personal.click()

        let account = settings.buttons["github-account"]
        let common = element("github-repository-tools/common", app)
        func checkRepositories(_ login: String, host: String, selected: Bool) throws {
            expect(account, NSPredicate(format: "value == %@", "@\(login) · \(host)"))
            revealSettingsControl(account, in: settings)
            let repository = element("github-repository-" + login + "/desktop", app)
            try requireSetup(repository.existsOrWait(timeout: 8), "Missing repositories for " + login)
            revealSettingsControl(repository, in: settings)
            revealSettingsControl(common, in: settings)
            XCTAssertEqual(try XCTUnwrap(common.value as? NSNumber).boolValue, selected)
            XCTAssertTrue(settings.buttons["settings-folders"].exists)
        }
        func choose(_ label: String) throws {
            revealSettingsControl(account, in: settings)
            account.click()
            let entry = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND (label == %@ OR title == %@)", "github-account-", label, label)).element
            try requireSetup(entry.existsOrWait(timeout: 5) && entry.isEnabled && entry.isHittable,
                             "Unavailable account " + label)
            entry.click()
            XCTAssertTrue(entry.waitForNonExistence(timeout: 5))
        }
        try checkRepositories("personal", host: "github.com", selected: false)
        common.click()
        XCTAssertTrue(try XCTUnwrap(common.value as? NSNumber).boolValue)
        try choose("@workshop · forge.example.test")
        try checkRepositories("workshop", host: "forge.example.test", selected: false)
        XCTAssertFalse(element("github-repository-personal/desktop", app).exists)
        reviewWindow(app, named: "P08 GitHub")
        selectSettings("settings-folders", in: app)
        XCTAssertTrue(settings.textFields["projects-search"].existsOrWait(timeout: 8))
        selectSettings("settings-github", in: app)
        try checkRepositories("workshop", host: "forge.example.test", selected: false)
        try choose("@personal · github.com")
        try checkRepositories("personal", host: "github.com", selected: true)
        try choose("@second · github.com · Switch…")
        let confirm = try sheetButton("Switch account", app)
        try sheetButton("Cancel", app).click()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5))
        try checkRepositories("personal", host: "github.com", selected: true)
        XCTAssertFalse(element("github-repository-second/desktop", app).exists)
        try choose("@second · github.com · Switch…")
        try sheetButton("Switch account", app).click()
        try checkRepositories("second", host: "github.com", selected: false)
        closeSheet(app, "Done")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Review the checkout")
        try await observed([])
    }
}
