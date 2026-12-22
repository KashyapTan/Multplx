import AppKit
import XCTest

final class ChatUITests: WorkspaceUITestCase {
    @MainActor @objc
    func testWorkspaceThemeAndMenuAttentionPersistWithDraft() async throws {
        let app = try await launch()
        draft("Keep my settings draft", in: app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        button("workspace-setup", app).click()
        try clickSetting("settings-messages-square", in: sheet)
        let black = button("settings-theme-black", app)
        black.click()
        XCTAssertTrue(black.isSelected)
        try clickSetting("settings-panel-top", in: sheet)
        let attention = element("settings-menu-attention", app)
        try requireSetup(attention.existsOrWait(timeout: 5) && attention.isHittable, "Missing attention dot switch")
        let before = try XCTUnwrap(attention.value as? NSNumber)
        attention.click()
        expect(attention, NSPredicate(format: "value != %@", before))
        closeSheet(app, "Done")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep my settings draft")
        app.typeKey(",", modifierFlags: .command)
        try clickSetting("settings-panel-top", in: sheet)
        XCTAssertNotEqual(try XCTUnwrap(attention.value as? NSNumber), before)
        attention.click()
        expect(attention, NSPredicate(format: "value == %@", before))
        try clickSetting("settings-messages-square", in: sheet)
        XCTAssertTrue(black.isSelected)
        let orbit = button("settings-theme-orbit", app)
        orbit.click()
        XCTAssertTrue(orbit.isSelected)
        closeSheet(app, "Done")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep my settings draft")
        try await observed([])
    }

    @MainActor @objc
    func testChatAppearanceChangesLayoutAndPersists() async throws {
        let app = try await launch(connectedChat: true, dark: false)
        send("Previous request", in: app)
        let response = message("Received: Previous request", in: app)
        try requireSetup(response.existsOrWait(timeout: 20), "Missing controlled reply")
        let window = app.windows["Multplx"]
        let composer = chatElement("chat-composer-container", in: window)
        let appearance = window.buttons["workspace-setup"]
        let reset = app.buttons["chat-font-size"]
        let wide = chatAppearanceChoice("Wide", in: app)
        let compact = chatAppearanceChoice("Compact", in: app)

        clickToolbarButton(appearance)
        try clickSetting("settings-messages-square", in: window.sheets.firstMatch)
        XCTAssertTrue(reset.waitForExistence(timeout: 4))
        XCTAssertTrue(wide.waitForExistence(timeout: 4))
        wide.click()
        reset.click()
        XCTAssertEqual(reset.value as? String, "16 points")
        dismissChatAppearance(in: app)
        XCTAssertLessThanOrEqual(composer.frame.width, 396)
        primary(app)
        let expanded = composer.frame
        let defaultTextHeight = response.frame.height
        let sheet = window.sheets.firstMatch
        XCTAssertEqual(expanded.width, min(sheet.frame.width - 48, 880), accuracy: 2)

        let copy = window.buttons["chat-message-copy"]
        XCTAssertFalse(copy.exists)
        try clickMessage(response, in: app, source: .reply) {
            try requireSetup(copy.existsOrWait(timeout: 5), "Reply did not expose Copy")
            try requireSetup(copy.isHittable, "Reply Copy is clipped")
        }
        let model = element("chat-message-attribution", app)
        XCTAssertTrue(model.exists)
        XCTAssertEqual(model.value as? String ?? model.label, "fixture")
        prepareClipboard()
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Received: Previous request")
        captureChat(window.screenshot(), name: "Transcript · wide · 16 pt")
        closeSheet(app)

        clickToolbarButton(appearance)
        try clickSetting("settings-messages-square", in: window.sheets.firstMatch)
        XCTAssertTrue(compact.waitForExistence(timeout: 4))
        compact.click()
        let increase = app.buttons["Increase chat text size"]
        for _ in 0..<3 { increase.click() }
        XCTAssertEqual(reset.value as? String, "19 points")
        dismissChatAppearance(in: app)
        primary(app)
        XCTAssertEqual(composer.frame.width, min(expanded.width, 600), accuracy: 2)
        XCTAssertEqual(composer.frame.midX, expanded.midX, accuracy: 2)
        XCTAssertGreaterThan(response.frame.height, defaultTextHeight)

        app.terminate()
        app.launch()
        try requireSetup(response.existsOrWait(timeout: 20), "Missing controlled reply")
        primary(app)
        XCTAssertEqual(composer.frame.width, min(sheet.frame.width - 48, 600), accuracy: 2)
        XCTAssertGreaterThan(response.frame.height, defaultTextHeight)
        closeSheet(app)
        clickToolbarButton(appearance)
        try clickSetting("settings-messages-square", in: window.sheets.firstMatch)
        XCTAssertTrue(reset.waitForExistence(timeout: 4))
        XCTAssertEqual(reset.value as? String, "19 points")
        captureChat(app.screenshot(), name: "Chat appearance · persisted reading preferences")
        wide.click()
        reset.click()
    }

    @MainActor @objc
    func testDarkChatKeepsUserAndAssistantRowsDistinct() async throws {
        let app = try await launch(connectedChat: true, dark: true)
        let text = "Review changes\nInclude tests"
        let editor = element("chat-composer", app)
        draft("Review changes", in: app)
        try requireSetup(ownsForeground(app), "Test app lost focus before the second line")
        editor.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: .shift)
        editor.typeText("Include tests")
        try requireSetup(editor.value as? String == text, "Multiline prompt differs")
        let send = button("chat-composer-send", app)
        expect(send, NSPredicate(format: "enabled == true AND label == %@", "Send"))
        try requireSetup(ownsForeground(app), "Test app lost focus before sending")
        send.click()
        expect(editor, NSPredicate(format: "value == %@", ""))
        let window = app.windows["Multplx"]
        let response = message("Received: " + text, in: app)
        try requireSetup(response.existsOrWait(timeout: 20), "Missing controlled reply")
        try await waitForEvent("terminal")
        XCTAssertTrue(window.buttons["workspace-setup"].isHittable)
        let request = message(text, in: app)
        let expand = button("chat-message-expand", app)
        let composer = element("chat-composer-container", app)
        XCTAssertLessThanOrEqual(composer.frame.width, 396)
        XCTAssertLessThan(request.frame.maxY, response.frame.minY)
        XCTAssertGreaterThan(request.frame.minX, response.frame.minX)
        XCTAssertGreaterThan(expand.frame.midX, request.frame.maxX)
        XCTAssertEqual(response.frame.minX, composer.frame.minX + 13, accuracy: 2)
        XCTAssertEqual(expand.frame.maxX, composer.frame.maxX - 17, accuracy: 2)
        XCTAssertEqual(response.frame.maxX, expand.frame.maxX, accuracy: 1)
        XCTAssertFalse(element("chat-message-tray", app).exists)
        let shot = window.screenshot()
        captureChat(shot, name: "Orbit · compact user and assistant rows")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
        let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
        // The prompt has a tinted bubble. The answer shares the graphite background.
        let x = Int((request.frame.minX - window.frame.minX - 5) * scale)
        func brightness(_ y: CGFloat) throws -> CGFloat {
            let row = Int((y - window.frame.minY) * scale)
            return try XCTUnwrap(bitmap.colorAt(x: x, y: row)?.usingColorSpace(.sRGB)).redComponent
        }
        XCTAssertGreaterThan(try brightness(request.frame.midY), try brightness(response.frame.midY) + 0.01)
        try checkDisclosureEdges(in: app, text: text, compact: true)
        let open = try clickMessage(request, in: app, source: .compact) {
            try requireSetup(element("chat-message-tray", app).existsOrWait(timeout: 5),
                             "Compact prompt did not expose its actions")
            XCTAssertEqual(expand.value as? String, "Collapsed")
            try requireSetup(request.value as? String == "Expanded", "Compact actions are not attached to the selected prompt")
            XCTAssertTrue(element("chat-message-timestamp", app).exists)
            _ = try requireMessageAction("chat-message-copy", in: app)
            _ = try requireMessageAction("chat-message-edit", in: app)
            return try requireMessageAction("chat-message-open", in: app)
        }
        open.click()
        transcript(app, recipient: "Orchestrator")
        XCTAssertTrue(response.exists)
        XCTAssertFalse(element("chat-message-tray", app).exists)
        try checkDisclosureEdges(in: app, text: text, compact: false)
        try await observed([text])
    }

    // Use the foreground application's live button frame. Expanding a prompt
    // can move the Home strip, so measure the collapse target again.
    @MainActor private func checkDisclosureEdges(in app: XCUIApplication, text: String, compact: Bool) throws {
        let prompt = message(text, in: app)
        let disclosure = button("chat-message-expand", app)
        let full = element("chat-message-full", app)
        let viewport = compact ? element("orbit-recent", app)
            : app.scrollViews.containing(.any, identifier: "chat-message-details").firstMatch
        try requireSetup(prompt.existsOrWait(timeout: 5) && viewport.existsOrWait(timeout: 5), "Missing prompt or viewport")
        let collapsedHeight = prompt.frame.height
        let size: CGFloat = compact ? 22 : 26
        for expanding in [true, false] {
            let label = expanding ? "Expand prompt" : "Collapse prompt"
            let value = expanding ? "Collapsed" : "Expanded"
            try requireSetup(disclosure.label == label && disclosure.value as? String == value
                             && disclosure.isEnabled && disclosure.isHittable, "Unavailable \(label)")
            let frame = disclosure.frame
            XCTAssertEqual(frame.size, CGSize(width: size, height: size))
            try requireSetup(viewport.frame.contains(frame), "Disclosure \(frame) outside reader \(viewport.frame)")
            let offset = CGVector(dx: expanding ? frame.width - 2 : 2, dy: frame.height / 2)
            try requireSetup(ownsForeground(app), "Test app lost focus before \(label)")
            disclosure.coordinate(withNormalizedOffset: .zero).withOffset(offset).click()
            let nextLabel = expanding ? "Collapse prompt" : "Expand prompt"
            let nextValue = expanding ? "Expanded" : "Collapsed"
            expect(disclosure, NSPredicate(format: "label == %@ AND value == %@", nextLabel, nextValue))
            if expanding {
                XCTAssertTrue(full.existsOrWait(timeout: 5))
                XCTAssertGreaterThan(prompt.frame.height, collapsedHeight)
            } else {
                XCTAssertTrue(full.waitForNonExistence(timeout: 5))
                XCTAssertEqual(prompt.frame.height, collapsedHeight)
            }
            XCTAssertTrue(viewport.frame.contains(prompt.frame))
            XCTAssertTrue(viewport.frame.contains(disclosure.frame))
            XCTAssertFalse(element("chat-message-tray", app).exists)
        }
    }

    @MainActor @objc
    func testChatKeepsItsNavigationAndHeaderActionsThroughFullScreen() async throws {
        try await verifyChatBrandingThroughFullScreen(dark: true)
    }

    @MainActor @objc
    func testLightSystemKeepsGraphiteHeaderThroughFullScreen() async throws {
        try await verifyChatBrandingThroughFullScreen(dark: false)
    }

    @MainActor
    private func verifyChatBrandingThroughFullScreen(dark: Bool) async throws {
        let app = try await launch(connectedChat: true, dark: dark)
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        let response = message("Received: Previous request", in: app)
        try requireSetup(response.existsOrWait(timeout: 20), "Missing controlled reply")
        let windowedSize = window.frame.size
        let appearance = dark ? "dark system" : "light system"
        let titles = window.staticTexts.matching(identifier: "Multplx")
        let title = titles.firstMatch
        let agents = element("workspace-agent-menu", app)
        let finder = window.buttons["workspace-find-agent"]
        let browser = window.buttons["workspace-browser"]
        let settings = window.buttons["workspace-setup"]
        let inbox = window.buttons["orbit-inbox-button"]
        func checkHeader(_ state: String) throws {
            try requireSetup(response.existsOrWait(timeout: 6), "Missing Home reply during " + state)
            assertCenteredNavigation(in: app)
            assertWorkspaceActions(in: app)
            XCTAssertEqual(window.title, "Multplx")
            try requireSetup(agents.exists && title.exists, "Missing Home header during " + state)
            XCTAssertNotEqual(title.identifier, "task-brand-title")
            XCTAssertEqual(title.value as? String ?? title.label, "Multplx")
            XCTAssertLessThan(title.frame.maxX, agents.frame.minX)
            XCTAssertLessThan(agents.frame.maxX, finder.frame.minX)
            XCTAssertEqual(agents.frame.midY, title.frame.midY, accuracy: 2)
            XCTAssertEqual(finder.frame.midY, settings.frame.midY, accuracy: 2)
            XCTAssertFalse(window.toolbars.buttons["workspace-setup"].exists)
            XCTAssertEqual(window.buttons.matching(identifier: "workspace-find-agent").count, 1)
            browser.hover()
            let shot = window.screenshot()
            captureChat(shot, name: "\(state) · \(appearance) · Browser hover")
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
            let bounds = window.frame
            let scale = CGFloat(bitmap.pixelsWide) / bounds.width
            func brightness(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
                let point = CGPoint(x: (x - bounds.minX) * scale, y: (y - bounds.minY) * scale)
                return try XCTUnwrap(bitmap.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB)).redComponent
            }
            let midY = browser.frame.midY
            let hover = try brightness(browser.frame.minX + 5, midY)
            let idle = try brightness(settings.frame.minX + 5, midY)
            XCTAssertGreaterThan(hover, idle + 0.01)
            let emptyX = (inbox.frame.maxX + window.buttons["workspace-recenter"].frame.minX) / 2
            // Compare a strip of the empty header. Keep isolated stars, reject an opaque rule.
            let samples = try (-15...15).map { y in
                try (-5...5).map { x in try brightness(emptyX + CGFloat(x), midY + CGFloat(y)) }.sorted()[5]
            }
            XCTAssertLessThan(try XCTUnwrap(samples.max()), 0.2)
            XCTAssertLessThan(try XCTUnwrap(samples.max()) - XCTUnwrap(samples.min()), 0.04)
        }

        try checkHeader("Windowed")
        draft("Keep through full screen", in: app)
        primary(app)
        checkSheet(app)
        XCTAssertFalse(agents.exists)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(window.sheets.firstMatch.waitForNonExistence(timeout: 5), "Escape left the transcript open")
        let view = app.menuBars.menuBarItems["View"]
        view.click()
        let enterFullScreen = view.menuItems["Enter Full Screen"]
        XCTAssertTrue(enterFullScreen.existsOrWait(timeout: 4))
        enterFullScreen.click()
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.size != windowedSize
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 8), .completed)
        try checkHeader("Full screen")
        tasks(app)
        checkSheet(app)
        // The Tasks sidebar has its own Multplx title. There must be
        // exactly one title while the Home header is covered.
        let taskTitle = window.sheets.firstMatch.staticTexts["task-brand-title"]
        try requireSetup(taskTitle.exists && titles.count == 1 && title.identifier == taskTitle.identifier,
                         "Expected only the Tasks sidebar title")
        try requireSetup(!agents.exists, "Home agent menu remained accessible behind Tasks")
        closeSheet(app, "Close tasks")
        try requireSetup(!window.sheets.firstMatch.exists, "Tasks remained open")
        primary(app)
        try requireSetup(response.existsOrWait(timeout: 5), "Missing reply after reopening transcript")
        app.typeKey("2", modifierFlags: .command)
        try requireSetup(window.sheets.firstMatch.waitForNonExistence(timeout: 5), "Graph shortcut left transcript open")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep through full screen")
        try checkHeader("Full screen · after Tasks and Transcript")
        try await observed(["Previous request"])
    }

    enum MessageSource: String { case reply, edit, compact, history }

    // Keep the real pointer gesture unchanged. Only read geometry and the
    // isolated test app's counters after a disclosure assertion has failed.
    @MainActor
    func clickMessage<T>(_ target: XCUIElement, in app: XCUIApplication, source: MessageSource,
                         check: () throws -> T) rethrows -> T {
        let start = ProcessInfo.processInfo.systemUptime
        target.click()
        let end = ProcessInfo.processInfo.systemUptime
        do {
            return try check()
        } catch {
            let elapsed = ProcessInfo.processInfo.systemUptime - end
            let timing = "clickMs=\(Int((end - start) * 1000)) checkMs=\(Int(elapsed * 1000))"
            let controls = messageGeometry(target, in: app)
            let data = try? Data(contentsOf: URL(filePath: settingsRoot() + "/.host-e2e/message-click.json"))
            print("UI pointer=click source=\(source.rawValue) \(timing) \(controls) stages=[\(Self.messageCounts(data))]")
            throw error
        }
    }

    @MainActor
    private func messageGeometry(_ target: XCUIElement, in app: XCUIApplication) -> String {
        let window = app.windows["Multplx"]
        guard app.state == .runningForeground else { return "workspace=inactive" }
        guard window.exists else { return "workspace=missing" }
        let origin = window.frame.origin
        func box(_ element: XCUIElement) -> String {
            guard element.exists else { return "absent" }
            let frame = element.frame
            return String(format: "%.1f,%.1f,%.1f,%.1f", frame.minX - origin.x, frame.minY - origin.y,
                          frame.width, frame.height)
        }
        let viewport = window.scrollViews.containing(.button, identifier: "chat-message-details").firstMatch
        let tray = window.groups["chat-message-tray"]
        var state = "absent"
        if target.exists {
            switch target.value as? String {
            case "Expanded": state = "expanded"
            case "Collapsed": state = "collapsed"
            default: state = "unknown"
            }
            state += " enabled=\(target.isEnabled) hittable=\(target.isHittable)"
        }
        return "workspace=foreground target=\(box(target)) viewport=\(box(viewport)) tray=\(box(tray)) state=\(state)"
    }

    static func messageCounts(_ data: Data?) -> String {
        let keys = ["installed", "down", "outside", "armed", "drag", "up",
                    "invalidated", "linked", "committed", "closed", "shown", "hidden"]
        guard let data, data.count <= 1024,
              let counts = try? JSONDecoder().decode([String: Int].self, from: data),
              counts.keys.allSatisfy(keys.contains),
              counts.values.allSatisfy({ (0...999_999).contains($0) }) else { return "unavailable" }
        return keys.map { "\($0)=\(counts[$0] ?? 0)" }.joined(separator: " ")
    }

    @MainActor
    func requireMessageAction(_ id: String, in app: XCUIApplication) throws -> XCUIElement {
        let action = app.buttons[id]
        try requireSetup(action.existsOrWait(timeout: 8), "Missing message action " + id)
        try requireSetup(action.isEnabled && action.isHittable, "Unavailable message action " + id)
        return action
    }

    @MainActor
    private func chatElement(_ identifier: String, in element: XCUIElement) -> XCUIElement {
        element.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func clickSetting(_ action: String, in sheet: XCUIElement) throws {
        let control = sheet.buttons[action]
        // At the hosted display height, Chat appearance initially lies below
        // the scrollable sidebar. Done belongs to the fixed header.
        if action != "Done" {
            revealSettingsControl(control, in: sheet, paneAnchor: "settings-models")
        }
        try requireSetup(control.existsOrWait(timeout: 5), "Missing settings control")
        try requireSetup(control.isHittable && sheet.frame.contains(control.frame), "Settings control is clipped")
        control.click()
    }

    @MainActor
    private func chatAppearanceChoice(_ title: String, in app: XCUIApplication) -> XCUIElement {
        chatElement("chat-reading-width", in: app.windows["Multplx"].sheets.firstMatch).buttons[title]
    }

    @MainActor
    private func dismissChatAppearance(in app: XCUIApplication) {
        app.sheets.firstMatch.buttons["Done"].click()
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertFalse(app.buttons["chat-font-size"].exists)
    }

    @MainActor
    private func captureChat(_ screenshot: XCUIScreenshot, name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

extension ChatUITests {
    @MainActor @objc
    func testChatActivityFollowsBusyConversationAndDisappearsAtCompletion() async throws {
        let app = try await launch(connectedChat: true)
        let activity = element("chat-activity", app)
        XCTAssertFalse(activity.exists)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertFalse(activity.exists)
        } else {
            XCTAssertTrue(activity.waitForExistence(timeout: 5))
            XCTAssertEqual(activity.label, "Orchestrator is working")
            XCTAssertLessThan(activity.frame.maxY, element("chat-composer-container", app).frame.minY)
        }
        closeSheet(app)
        tasks(app)
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["chat-stop"].exists)
        closeSheet(app, "Close tasks")
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        try await peer("finish-wait")
        try received("wait", in: app)
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
    }

    @MainActor @objc
    func testHistorySearchNeverReplaysOrRetargetsAnUnsentDraft() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("private note", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received("private note", in: app)
        draft("worker draft", in: app, worker: true)
        closeSheet(app)
        draft("main draft", in: app)
        app.typeKey("h", modifierFlags: [.command, .shift])
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let search = sheet.textFields["Search conversations"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("no matching words")
        XCTAssertTrue(sheet.staticTexts["No conversations found"].waitForExistence(timeout: 5))
        search.typeKey("a", modifierFlags: .command)
        search.typeText("PRIVATE NOTE")
        try received("private note", in: app)
        XCTAssertTrue(sheet.staticTexts["Your draft stays in its original conversation."].exists)
        button("history-open", app).click()
        transcript(app, recipient: "Writer")
        expect(element("worker-composer", app), NSPredicate(format: "value == %@", "worker draft"))
        closeSheet(app)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "main draft"))
        let events = try await observed(["private note"])
        XCTAssertFalse(events.contains { $0.name == "thread/resume" })
    }

    @MainActor @objc
    func testFindAgentKeepsPrimaryDraftAndProvidesWorkspaceActions() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        draft("Keep this draft", in: app)
        let finder = button("workspace-find-agent", app)
        XCTAssertEqual(finder.frame.width, 36, accuracy: 2)
        let nodes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "orbit-node-"))
        let nested = nodes.matching(NSPredicate(format: "label BEGINSWITH %@", "leaf,")).element
        let scope = nodes.matching(NSPredicate(format: "label BEGINSWITH %@", "scope,")).element
        XCTAssertTrue(nested.existsOrWait(timeout: 5))
        XCTAssertTrue(nested.label.contains("Reports to scope"))
        let scopeID = String(scope.identifier.dropFirst("orbit-node-".count))
        try requireSetup(!scopeID.isEmpty, "Missing scope identity")
        // Native node IDs include both the home and conversation IDs.
        // XCTest's identifier subscript can abort on this long string.
        let branch = app.buttons.matching(NSPredicate(format: "identifier == %@", "agent-branch-" + scopeID)).element
        find(app, name: "scope")
        try requireSetup(branch.existsOrWait(timeout: 8), "Missing scope branch control")
        XCTAssertEqual(branch.label, "Collapse branch")
        branch.click()
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(nested.waitForNonExistence(timeout: 5))
        app.typeKey("f", modifierFlags: .command)
        try requireSetup(branch.existsOrWait(timeout: 8), "Missing collapsed scope branch")
        XCTAssertEqual(branch.label, "Expand branch")
        branch.click()
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(nested.existsOrWait(timeout: 5))
        nested.hover()
        let frozen = nested.frame
        XCTAssertTrue(nested.label.contains("Reports to scope"))
        XCTAssertEqual(nested.frame, frozen)
        nested.click()
        transcript(app, recipient: "leaf")
        let visibility = button("agent-toolbar-visibility", app)
        expect(visibility, NSPredicate(format: "enabled == true AND label == %@", "Hide from graph"))
        visibility.click()
        expect(visibility, NSPredicate(format: "enabled == true AND label == %@", "Restore to graph"))
        XCTAssertFalse(button("Center this agent", app).isEnabled)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        closeSheet(app)
        XCTAssertTrue(nested.waitForNonExistence(timeout: 5))
        XCTAssertTrue(scope.exists)
        find(app, name: "Hidden from graph")
        let hidden = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "orbit-open-", "leaf")).element
        try requireSetup(hidden.existsOrWait(timeout: 5), "A hidden worker must remain reachable")
        hidden.click()
        transcript(app, recipient: "leaf")
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        button("agent-tab-details", app).click()
        let restore = button("agent-graph-visibility", app)
        expect(restore, NSPredicate(format: "enabled == true AND label == %@", "Restore to graph"))
        revealSettingsControl(restore, in: app.windows["Multplx"].sheets.firstMatch, paneAnchor: "agent-graph-visibility")
        restore.click()
        expect(visibility, NSPredicate(format: "enabled == true AND label == %@", "Hide from graph"))
        closeSheet(app)
        XCTAssertTrue(nested.existsOrWait(timeout: 5))
        XCTAssertTrue(nested.label.contains("Reports to scope"))
        tasks(app)
        button("task-project-picker", app).click()
        let allProjects = button("task-project-all", app)
        try requireSetup(ownsForeground(app) && allProjects.isEnabled && allProjects.label == "All projects"
                         && !allProjects.frame.isEmpty && !allProjects.frame.isInfinite,
                         "Expected the All projects row")
        allProjects.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        try requireSetup(allProjects.waitForNonExistence(timeout: 5), "Project picker did not dismiss")
        closeSheet(app, "Close tasks")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep this draft")
        try await observed(["delegate", "coordinate", "investigate"])
    }

    @MainActor @objc
    func testConsecutiveRepliesRemainOrderedAndCopyExcludesProviderInternals() async throws {
        let app = try await launch(connectedChat: true)
        resizeWorkspace(window: app.windows["Multplx"], toWidth: 850)
        let composer = element("chat-composer-container", app)
        let messages = (1...5).map { "Read part \($0)" }
        for request in messages {
            send(request, in: app)
            try received(request, in: app)
            let response = message("Received: " + request, in: app)
            XCTAssertLessThan(response.frame.maxY, composer.frame.minY)
            XCTAssertLessThan(message(request, in: app).frame.minY, response.frame.minY)
            expect(button("chat-composer-send", app), NSPredicate(format: "label == %@", "Send"))
        }
        let recent = element("orbit-recent", app)
        let labels = recent.descendants(matching: .any).matching(identifier: "chat-message-details")
            .allElementsBoundByIndex.sorted { $0.frame.minY < $1.frame.minY }.map(\.label)
        XCTAssertEqual(labels, ["Read part 4", "Received: Read part 4", "Read part 5", "Received: Read part 5"])
        XCTAssertFalse(message("Read part 1", in: app).exists)
        primary(app)
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 8))
        let transcript = app.scrollViews.containing(.any, identifier: "chat-message-details").firstMatch
        XCTAssertTrue(transcript.exists)
        transcript.scroll(byDeltaX: 0, deltaY: 1600)
        let first = message("Read part 1", in: app)
        try requireSetup(first.isHittable, "First prompt is not hittable after scrolling")
        let copy = try clickMessage(first, in: app, source: .history) {
            // Mouse-up can be delivered asynchronously by the native text selector.
            let action = try requireMessageAction("chat-message-copy", in: app)
            try requireSetup(first.value as? String == "Expanded", "First prompt actions did not open")
            return action
        }
        prepareClipboard()
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Read part 1")
        let events = try await observed(messages)
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 1)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@ OR value CONTAINS %@", "thread/resume", "configRequirements/read"
        )).firstMatch.exists)
    }

    @MainActor @objc
    func testNewTaskDraftValidationAndCancellationWithoutDispatch() async throws {
        let app = try await launch(connectedChat: true)
        tasks(app)
        button("taskCreation.open", app).click()
        XCTAssertFalse(button("taskCreation.submit", app).isEnabled)
        let brief = element("taskCreation.brief", app)
        brief.click()
        brief.typeText("Retain this assignment")
        element("taskCreation.role", app).click()
        app.menuItems["Implementer"].click()
        XCTAssertTrue(app.staticTexts["Choose a project for implementation."].waitForExistence(timeout: 5))
        XCTAssertFalse(button("taskCreation.submit", app).isEnabled)
        button("taskCreation.done", app).click()
        button("taskCreation.open", app).click()
        expect(brief, NSPredicate(format: "value == %@", "Retain this assignment"))
        XCTAssertFalse(button("taskCreation.submit", app).isEnabled)
        try await observed([])
    }

    @MainActor @objc
    func testSettingsKeepMultilineDraftThroughResizeAndKeyboardZoom() async throws {
        let app = try await launch()
        draft("Keep", in: app)
        let editor = element("chat-composer", app)
        editor.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: .shift)
        editor.typeText("this draft")
        let window = app.windows["Multplx"]
        resizeWorkspace(window: window, toWidth: 860)
        for key in ["=", "-", "0"] {
            app.typeKey(key, modifierFlags: .command)
            button("workspace-setup", app).click()
            let sheet = window.sheets.firstMatch
            XCTAssertTrue(sheet.waitForExistence(timeout: 5))
            for action in ["settings-models", "settings-messages-square", "Done"] {
                try clickSetting(action, in: sheet)
            }
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
            XCTAssertEqual(editor.value as? String, "Keep\nthis draft")
        }
    }
}
