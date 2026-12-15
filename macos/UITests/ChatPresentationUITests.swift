import AppKit
import XCTest

final class ChatUITests: WorkspaceUITestCase {
    @MainActor @objc
    func testChatAppearanceChangesLayoutAndPersists() async throws {
        let app = try await launch(connectedChat: true, dark: false)
        send("Previous request", in: app)
        let response = app.staticTexts["Received: Previous request"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        let window = app.windows["Multplx"]
        let composer = chatElement("chat-composer-container", in: window)
        let appearance = window.toolbars.buttons["workspace-setup"]
        let reset = app.buttons["chat-font-size"]
        let wide = chatAppearanceChoice("Wide", in: app)
        let compact = chatAppearanceChoice("Compact", in: app)

        clickToolbarButton(appearance)
        app.buttons["settings-messages-square"].click()
        XCTAssertTrue(reset.waitForExistence(timeout: 4))
        XCTAssertTrue(wide.waitForExistence(timeout: 4))
        wide.click()
        reset.click()
        XCTAssertEqual(reset.value as? String, "16 points")
        dismissChatAppearance(in: app)
        let expanded = composer.frame
        let defaultTextHeight = response.frame.height
        XCTAssertEqual(expanded.width, min(window.frame.width - 247 - 2 * 24, 880), accuracy: 2)

        let answer = chatElement("chat-message-assistant", in: window)
        let copy = answer.buttons["chat-message-copy"]
        XCTAssertFalse(copy.exists)
        answer.buttons["chat-message-details"].click()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertTrue(copy.isHittable)
        prepareClipboard()
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Received: Previous request")
        captureChat(window.screenshot(), name: "Chat · light · wide · 16 pt")

        clickToolbarButton(appearance)
        app.buttons["settings-messages-square"].click()
        XCTAssertTrue(compact.waitForExistence(timeout: 4))
        compact.click()
        let increase = app.buttons["Increase chat text size"]
        for _ in 0..<3 { increase.click() }
        XCTAssertEqual(reset.value as? String, "19 points")
        dismissChatAppearance(in: app)
        XCTAssertEqual(composer.frame.width, min(expanded.width, 600), accuracy: 2)
        XCTAssertEqual(composer.frame.midX, expanded.midX, accuracy: 2)
        XCTAssertGreaterThan(response.frame.height, defaultTextHeight)

        app.terminate()
        app.launch()
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        XCTAssertEqual(composer.frame.width, min(window.frame.width - 295, 600), accuracy: 4)
        XCTAssertGreaterThan(response.frame.height, defaultTextHeight)
        clickToolbarButton(appearance)
        app.buttons["settings-messages-square"].click()
        XCTAssertTrue(reset.waitForExistence(timeout: 4))
        XCTAssertEqual(reset.value as? String, "19 points")
        captureChat(app.screenshot(), name: "Chat appearance · persisted reading preferences")
        wide.click()
        reset.click()
    }

    @MainActor @objc
    func testDarkChatKeepsUserAndAssistantRowsDistinct() async throws {
        let app = try await launch(connectedChat: true, dark: true)
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        let request = window.buttons["chat-message-expand"]
        let response = window.staticTexts["Received: Previous request"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        XCTAssertTrue(request.isHittable)
        XCTAssertTrue(window.toolbars.buttons["workspace-setup"].isHittable)
        let composer = chatElement("chat-composer-container", in: window)
        XCTAssertEqual(request.label, "Expand prompt, Previous request")
        let inset = min(100, max(0, composer.frame.width - 220) * 0.18)
        XCTAssertEqual(request.frame.minX, response.frame.minX + inset + 16, accuracy: 2)
        XCTAssertEqual(response.frame.minX, composer.frame.minX, accuracy: 2)

        let screenshot = window.screenshot()
        captureChat(screenshot, name: "Chat · dark · aligned user and assistant messages")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot.pngRepresentation))
        let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
        // Both rows have short fixture text. Sample the space just before
        // the prompt's 28-point chevron, clear of the trailing details icon.
        let emptySpaceX = Int((request.frame.maxX - window.frame.minX - 40) * scale)
        func brightness(x: Int, y: Int) throws -> CGFloat {
            let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            return (pixel.redComponent + pixel.greenComponent + pixel.blueComponent) / 3
        }
        let userY = Int((request.frame.midY - window.frame.minY) * scale)
        let assistantY = Int((response.frame.midY - window.frame.minY) * scale)
        let background = try brightness(x: emptySpaceX, y: assistantY)
        XCTAssertLessThan(background, 0.2, "Expected the dark conversation background")
        XCTAssertGreaterThan(try brightness(x: emptySpaceX, y: userY), background + 0.025)

        // Sample the empty strip between the wordmark and the sidebar toggle,
        // crossing both edges of the brand row, including single-pixel rules.
        let railX = Int(150 * scale)
        let rail = try (Int(28 * scale)...Int(114 * scale)).map { try brightness(x: railX, y: $0) }
        XCTAssertLessThan(try XCTUnwrap(rail.max()) - XCTUnwrap(rail.min()), 0.008,
                          "The sidebar should use a single background through the brand and Agents heading")

        // The two backgrounds meet directly at the split. Scan every row,
        // preserving the horizontal rule on the conversation side only.
        let splitX = Int(247 * scale)
        let bodyY = Int(180 * scale)
        XCTAssertGreaterThan(try brightness(x: splitX - 6, y: bodyY), try brightness(x: splitX + 6, y: bodyY))
        for y in 0 ..< bitmap.pixelsHigh {
            let left = try brightness(x: splitX - 6, y: y)
            let right = try brightness(x: splitX + 6, y: y)
            let allowed = (min(left, right) - 0.008) ... (max(left, right) + 0.008)
            for x in splitX - 2 ... splitX + 2 {
                if try !allowed.contains(brightness(x: x, y: y)) {
                    return XCTFail("Unexpected vertical sidebar rule at pixel (\(x), \(y))")
                }
            }
        }
    }

    @MainActor @objc
    func testChatKeepsItsNavigationAndHeaderActionsThroughFullScreen() async throws {
        try await verifyChatBrandingThroughFullScreen(dark: true)
    }

    @MainActor @objc
    func testLightChatKeepsTheSidebarBrandThroughFullScreen() async throws {
        try await verifyChatBrandingThroughFullScreen(dark: false)
    }

    @MainActor
    private func verifyChatBrandingThroughFullScreen(dark: Bool) async throws {
        let app = try await launch(connectedChat: true, dark: dark)
        send("Previous request", in: app)
        let window = app.windows["Multplx"]
        let response = window.staticTexts["Received: Previous request"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        let windowedSize = window.frame.size
        let models = window.buttons["chat-model-settings"]
        let historyButton = window.buttons["chat-history"]
        let agents = chatElement("chat-agents-heading", in: window)
        let mark = chatElement("chat-brand-mark", in: window)
        let title = chatElement("chat-brand-title", in: window)
        let view = app.menuBars.menuBarItems["View"]
        let appearance = dark ? "dark" : "light"

        func checkChatHeader() {
            XCTAssertTrue(response.waitForExistence(timeout: 6))
            assertCenteredNavigation(in: app)
            XCTAssertTrue(mark.exists)
            XCTAssertEqual(window.title, "Multplx")
            XCTAssertTrue(agents.exists)
            XCTAssertTrue(title.exists)
            XCTAssertEqual(title.value as? String ?? title.label, "Multplx")
            XCTAssertEqual(mark.frame.minX - window.frame.minX, 12, accuracy: 2)
            XCTAssertEqual(mark.frame.height, 22, accuracy: 1)
            XCTAssertEqual(mark.frame.midY, models.frame.midY, accuracy: 1)
            let toggle = window.buttons["chat-sidebar-toggle"]
            XCTAssertEqual(toggle.frame.midY, mark.frame.midY, accuracy: 1)
            XCTAssertEqual(toggle.frame.midX, window.buttons["chat-hierarchy"].frame.midX, accuracy: 1)
            XCTAssertGreaterThan(toggle.frame.minX, title.frame.maxX)
            XCTAssertTrue(toggle.isHittable)
            assertWorkspaceActions(in: app)
            XCTAssertEqual(title.frame.midY, historyButton.frame.midY, accuracy: 1)
            XCTAssertGreaterThanOrEqual(agents.frame.minY - mark.frame.midY, 32)
            XCTAssertEqual(mark.frame.width, mark.frame.height * 579 / 400, accuracy: 2)
            XCTAssertLessThan(mark.frame.maxX, title.frame.minX)
            XCTAssertEqual(mark.frame.midY, title.frame.midY, accuracy: 2)
            XCTAssertLessThan(mark.frame.maxY, agents.frame.minY)
            XCTAssertEqual(mark.frame.minX, agents.frame.minX, accuracy: 2)
            XCTAssertEqual(app.toolbars.descendants(matching: .any).matching(identifier: "chat-brand-mark").count, 0)
            XCTAssertFalse(chatElement("workspace-mark", in: app).exists)
            XCTAssertFalse(window.staticTexts["MULTPLX"].exists)
            XCTAssertTrue(models.isHittable)
            XCTAssertTrue(historyButton.isHittable)
            XCTAssertLessThan(models.frame.midX, historyButton.frame.midX)
            XCTAssertEqual(models.frame.midY, historyButton.frame.midY, accuracy: 2)
        }

        // Compare the same clear title-bar area between the tabs and the
        // action buttons, leaving Chat's distinct sidebar background intact.
        var chatBackground: NSColor?
        func checkTitleBar(_ state: String) throws {
            let shot = window.screenshot()
            captureChat(shot, name: "\(state) · \(appearance) · title bar")
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
            let bounds = window.frame
            let scale = CGFloat(bitmap.pixelsWide) / bounds.width
            let tab = window.buttons["workspace-tab-tasks"].frame
            let history = window.toolbars.buttons["workspace-history"].frame
            let x = Int(((tab.maxX + history.minX) / 2 - bounds.minX) * scale)
            let y = Int((tab.midY - bounds.minY) * scale)
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            // Use Chat's empty right margin as the reference to account for
            // the display profile applied to screenshots on each runner.
            if chatBackground == nil {
                let margin = bitmap.pixelsWide - Int(16 * scale)
                chatBackground = bitmap.colorAt(x: margin, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            }
            let reference = try XCTUnwrap(chatBackground)
            XCTAssertEqual(color.redComponent, reference.redComponent, accuracy: 0.008, state)
            XCTAssertEqual(color.greenComponent, reference.greenComponent, accuracy: 0.008, state)
            XCTAssertEqual(color.blueComponent, reference.blueComponent, accuracy: 0.008, state)
        }

        checkChatHeader()
        try checkNavigationAppearance(window: window, dark: dark)
        try checkTitleBar("Chat")
        window.buttons["chat-sidebar-toggle"].click()
        XCTAssertTrue(mark.waitForNonExistence(timeout: 5))
        try checkTitleBar("Chat with sidebar hidden")
        window.buttons["chat-sidebar-toggle"].click()
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        window.buttons["workspace-tab-agents"].click()
        let orbit = window.buttons["graph-orbit-toggle"]
        XCTAssertTrue(orbit.waitForExistence(timeout: 10))
        try checkTitleBar("Agents")
        orbit.click()
        if app.staticTexts["3D view unavailable"].waitForExistence(timeout: 2) {
            app.windows["Multplx"].sheets.buttons["OK"].click()
            XCTAssertTrue(orbit.isHittable)
        } else {
            XCTAssertTrue(window.buttons["Reset orbit"].waitForExistence(timeout: 5))
            try checkTitleBar("Agents in 3D")
            orbit.click()
        }
        window.buttons["workspace-tab-tasks"].click()
        XCTAssertTrue(window.textFields["task-search"].waitForExistence(timeout: 5))
        try checkTitleBar("Tasks")
        window.buttons["workspace-tab-chat"].click()
        checkChatHeader()
        view.click()
        let enterFullScreen = view.menuItems["Enter Full Screen"]
        XCTAssertTrue(enterFullScreen.waitForExistence(timeout: 4))
        enterFullScreen.click()
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.size != windowedSize
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 8), .completed)
        checkChatHeader()
        captureChat(window.screenshot(), name: "Chat · \(appearance) · full-screen sidebar brand")

        app.typeKey("2", modifierFlags: .command)
        XCTAssertTrue(window.staticTexts["Agent hierarchy"].waitForExistence(timeout: 5))
        XCTAssertFalse(mark.exists)
        XCTAssertFalse(title.exists)
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(window.textFields["task-search"].waitForExistence(timeout: 5))
        XCTAssertFalse(mark.exists)
        XCTAssertFalse(title.exists)
        app.typeKey("1", modifierFlags: .command)
        checkChatHeader()
    }

    @MainActor
    private func checkNavigationAppearance(window: XCUIElement, dark: Bool) throws {
        let chat = window.buttons["workspace-tab-chat"]
        let agents = window.buttons["workspace-tab-agents"]
        let tasks = window.buttons["workspace-tab-tasks"]
        let bounds = window.frame
        let models = window.buttons["chat-model-settings"]
        agents.hover()
        let shot = window.screenshot()
        captureChat(shot, name: "Chat · hover Agents · " + (dark ? "dark" : "light"))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
        let scale = CGFloat(bitmap.pixelsWide) / bounds.width
        func sample(_ x: Int, _ y: Int) throws -> CGFloat {
            try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)).redComponent
        }
        func fill(_ tab: XCUIElement) throws -> CGFloat {
            let frame = tab.frame
            let value = try sample(Int((frame.minX - bounds.minX + 5) * scale),
                                   Int((frame.midY - bounds.minY) * scale))
            return dark ? value : 1 - value
        }
        XCTAssertTrue(chat.isSelected)
        XCTAssertFalse(agents.isSelected)
        let hover = try fill(agents)
        XCTAssertGreaterThan(try fill(chat), hover + 0.01)
        XCTAssertGreaterThan(hover, try fill(tasks) + 0.01)

        // The header is one tonal band. At either boundary there must be no
        // extra bright or dark stroke outside the two adjacent background tones.
        let x = Int((bounds.width - 180) * scale)
        let middle = Int((models.frame.midY - bounds.minY) * scale)
        let radius = Int(30 * scale)
        let header = try sample(x, middle)
        let body = try sample(x, middle + radius)
        if dark {
            XCTAssertLessThan(body, 0.2, "Expected the dark conversation background")
        } else {
            XCTAssertGreaterThan(body, 0.9, "Expected the light conversation background")
        }
        XCTAssertGreaterThan(abs(header - body), 0.008)
        let allowed = (min(header, body) - 0.006) ... (max(header, body) + 0.006)
        for y in middle - radius ... middle + radius {
            XCTAssertTrue(allowed.contains(try sample(x, y)), "Unexpected Chat header rule at row \(y)")
        }
    }

    @MainActor
    private func chatElement(_ identifier: String, in element: XCUIElement) -> XCUIElement {
        element.descendants(matching: .any).matching(identifier: identifier).firstMatch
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
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertFalse(activity.exists)
        } else {
            XCTAssertTrue(activity.waitForExistence(timeout: 5))
            XCTAssertEqual(activity.label, "Orchestrator is working")
            XCTAssertLessThan(activity.frame.maxY, element("chat-composer-container", app).frame.minY)
        }
        button("workspace-tab-tasks", app).click()
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["chat-stop"].exists)
        button("workspace-tab-chat", app).click()
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        try await peer("finish-wait")
        received("wait", in: app)
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
    }

    @MainActor @objc
    func testHistorySearchNeverReplaysOrRetargetsAnUnsentDraft() async throws {
        let app = try await launch(connectedChat: true)
        createTask("private note", name: "Writer", in: app)
        selectWorker("Writer", in: app)
        received("private note", in: app)
        draft("worker draft", in: app, worker: true)
        button("chat-orchestrator", app).click()
        draft("main draft", in: app)
        button("workspace-history", app).click()
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let search = sheet.textFields["Search conversations"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("no matching words")
        XCTAssertTrue(sheet.staticTexts["No conversations found"].waitForExistence(timeout: 5))
        search.typeKey("a", modifierFlags: .command)
        search.typeText("PRIVATE NOTE")
        XCTAssertTrue(sheet.staticTexts["Received: private note"].waitForExistence(timeout: 5))
        XCTAssertTrue(sheet.staticTexts["Your draft stays in its original conversation."].exists)
        button("history-open", app).click()
        expect(element("worker-composer", app), NSPredicate(format: "value == %@", "worker draft"))
        button("chat-orchestrator", app).click()
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "main draft"))
        let events = try await observed(["private note"])
        XCTAssertFalse(events.contains { $0.name == "thread/resume" })
    }

    @MainActor @objc
    func testChatSidebarKeepsPrimaryDraftAndProvidesWorkspaceActions() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        draft("Keep this draft", in: app)
        let toggle = button("chat-sidebar-toggle", app)
        XCTAssertEqual(toggle.frame.width, 36, accuracy: 2)
        toggle.click()
        XCTAssertTrue(app.buttons["chat-project-picker"].waitForNonExistence(timeout: 5))
        toggle.click()
        let nested = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "worker-chat-", "leaf")).firstMatch
        XCTAssertTrue(nested.waitForExistence(timeout: 5))
        button("Collapse scope", app).click()
        XCTAssertTrue(nested.waitForNonExistence(timeout: 5))
        button("Expand scope", app).click()
        XCTAssertTrue(nested.waitForExistence(timeout: 5))
        button("chat-hierarchy", app).click()
        XCTAssertTrue(app.staticTexts["Agent hierarchy"].waitForExistence(timeout: 5))
        button("workspace-tab-chat", app).click()
        button("chat-project-picker", app).click()
        button("task-project-all", app).click()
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
            received(request, in: app)
            let response = app.staticTexts["Received: " + request]
            XCTAssertLessThan(response.frame.maxY, composer.frame.minY)
            XCTAssertLessThan(button("Expand prompt, " + request, app).frame.minY, response.frame.minY)
            XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 8))
        }
        let transcript = app.scrollViews.containing(.any, identifier: "chat-message-assistant").firstMatch
        XCTAssertTrue(transcript.exists)
        transcript.scroll(byDeltaX: 0, deltaY: 1600)
        XCTAssertTrue(button("Expand prompt, Read part 1", app).isHittable)
        let events = try await observed(messages)
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 1)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@ OR value CONTAINS %@", "thread/resume", "configRequirements/read"
        )).firstMatch.exists)
    }

    @MainActor @objc
    func testNewTaskDraftValidationAndCancellationWithoutDispatch() async throws {
        let app = try await launch(connectedChat: true)
        button("chat-new-task", app).click()
        XCTAssertFalse(button("taskCreation.submit", app).isEnabled)
        let brief = element("taskCreation.brief", app)
        brief.click()
        brief.typeText("Retain this assignment")
        element("taskCreation.role", app).click()
        app.menuItems["Implementer"].click()
        XCTAssertTrue(app.staticTexts["Choose a project for implementation."].waitForExistence(timeout: 5))
        XCTAssertFalse(button("taskCreation.submit", app).isEnabled)
        button("taskCreation.done", app).click()
        button("chat-new-task", app).click()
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
                let control = sheet.buttons[action]
                XCTAssertTrue(control.waitForExistence(timeout: 5))
                XCTAssertTrue(control.isHittable)
                XCTAssertTrue(sheet.frame.contains(control.frame))
                control.click()
            }
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
            XCTAssertEqual(editor.value as? String, "Keep\nthis draft")
        }
    }
}
