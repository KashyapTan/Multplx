import AppKit
import XCTest

final class ChatUITests: WorkspaceUITestCase {
    @MainActor @objc
    func testChatActivityIsCenteredAndFollowsTheTurn() async throws {
        let app = try launch(demo: false, connectedChat: true, extraEnvironment: chatAppearance(dark: true))

        let window = app.windows["Multplx"]
        let activity = chatElement("chat-activity", in: window)
        let composer = chatElement("chat-composer-container", in: window)
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        XCTAssertFalse(activity.exists)
        let editor = chatElement("chat-composer", in: composer)
        editor.click()
        editor.typeText("Verify turn activity")
        window.buttons["Send"].click()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let status = chatElement("chat-work-status", in: window)
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue((status.value as? String)?.hasPrefix("Working") == true)
        XCTAssertFalse(window.buttons["chat-work"].exists)
        if reduceMotion {
            XCTAssertFalse(activity.exists)
        } else {
            XCTAssertTrue(activity.waitForExistence(timeout: 5))
            XCTAssertEqual(activity.label, "Orchestrator is working")
            XCTAssertEqual(activity.frame.midX, composer.frame.midX, accuracy: 2)
            XCTAssertEqual(composer.frame.minY - activity.frame.maxY, 9.5, accuracy: 2)
            XCTAssertEqual(activity.frame.width, 56, accuracy: 1)
            XCTAssertEqual(activity.frame.height, 18, accuracy: 1)
        }
        captureChat(window.screenshot(), name: reduceMotion ? "Chat · Static turn status" : "Chat · Reservoir above the composer")
        app.buttons["workspace-tab-tasks"].click()
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
        app.buttons["workspace-tab-chat"].click()
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(activity.exists, !reduceMotion)

        _ = try await fixtureResponse("activity/tool", method: "POST")
        _ = try await fixtureResponse("activity/reply", method: "POST")
        XCTAssertTrue(window.staticTexts["Here’s what I found so far."].waitForExistence(timeout: 5))
        XCTAssertEqual(activity.exists, !reduceMotion)
        _ = try await fixtureResponse("activity/approval", method: "POST")
        let approve = window.buttons["Approve Once"]
        XCTAssertTrue(approve.waitForExistence(timeout: 5))
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))

        approve.click()
        XCTAssertTrue(approve.waitForNonExistence(timeout: 5))
        if reduceMotion {
            XCTAssertFalse(activity.exists)
        } else {
            XCTAssertTrue(activity.waitForExistence(timeout: 5))
        }
        _ = try await fixtureResponse("activity/complete", method: "POST")
        XCTAssertTrue(activity.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["Here’s what I found so far. The check is finishing."].waitForExistence(timeout: 5))
    }

    @MainActor @objc
    func testChatKeepsAnswerVisibleWhileInspectingWork() throws {
        let app = try launch(demo: false, connectedChat: true, extraEnvironment: ["MX_TEST_CHAT_WORK": "1"])
        let window = app.windows["Multplx"]
        let answer = window.staticTexts["The sidebar is ready for review."]
        let work = window.buttons["chat-work"]
        let update = window.staticTexts["I’ll check the layout and run the tests."]
        let summary = window.staticTexts["Compare the two header centers."]
        let output = window.staticTexts["All layout tests passed."]
        XCTAssertTrue(answer.waitForExistence(timeout: 20))
        XCTAssertTrue(work.isHittable)
        XCTAssertFalse(update.exists)
        XCTAssertFalse(output.exists)
        captureChat(window.screenshot(), name: "Chat · collapsed work")

        work.hover()
        work.click()
        XCTAssertTrue(update.waitForExistence(timeout: 4))
        XCTAssertTrue(window.buttons["chat-work-agent"].exists)
        XCTAssertFalse(summary.exists)
        window.buttons["chat-work-reasoning"].click()
        XCTAssertTrue(summary.waitForExistence(timeout: 4))
        XCTAssertFalse(window.staticTexts["Private provider text"].exists)
        window.buttons["chat-work-command"].click()
        XCTAssertTrue(output.waitForExistence(timeout: 4))
        XCTAssertTrue(answer.exists)
        captureChat(window.screenshot(), name: "Chat · expanded work")
        work.click()
        XCTAssertTrue(output.waitForNonExistence(timeout: 4))
        XCTAssertTrue(answer.exists)
        XCTAssertEqual(window.buttons.matching(identifier: "chat-message-copy").count, 2)
    }

    @MainActor @objc
    func testChatSidebarKeepsPrimaryDraftAndProvidesWorkspaceActions() throws {
        let app = try launch(demo: false, connectedChat: true, composerGraph: true)
        let window = app.windows["Multplx"]
        XCTAssertTrue(window.staticTexts["Previous response"].waitForExistence(timeout: 20))
        let toggle = window.buttons["chat-sidebar-toggle"]
        let projects = window.buttons["chat-project-picker"]
        let task = window.buttons["chat-new-task"]
        XCTAssertTrue(projects.waitForExistence(timeout: 10))
        let editor = chatElement("chat-composer", in: window)
        editor.click()
        editor.typeText("Keep this draft")
        XCTAssertEqual(toggle.frame.width, 36, accuracy: 2)
        toggle.click()
        XCTAssertTrue(projects.waitForNonExistence(timeout: 4))
        toggle.click()
        XCTAssertTrue(task.waitForExistence(timeout: 4))
        XCTAssertEqual(editor.value as? String, "Keep this draft")
        let branch = window.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "chat-branch-", "#task:coordinator")).firstMatch
        let nested = window.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@", "worker-chat-", "#task:nested")).firstMatch
        XCTAssertTrue(nested.waitForExistence(timeout: 5))
        branch.click()
        XCTAssertTrue(nested.waitForNonExistence(timeout: 5))
        branch.click()
        XCTAssertTrue(nested.waitForExistence(timeout: 5))
        window.buttons["chat-hierarchy"].click()
        XCTAssertTrue(window.staticTexts["Agent hierarchy"].waitForExistence(timeout: 5))
        window.buttons["workspace-tab-chat"].click()
        XCTAssertTrue(task.waitForExistence(timeout: 4))
        XCTAssertEqual(editor.value as? String, "Keep this draft")
        task.click()
        XCTAssertTrue(chatElement("graph-composer", in: app).waitForExistence(timeout: 4))
        app.buttons["Cancel"].click()
        XCTAssertTrue(projects.waitForExistence(timeout: 4))
        projects.click()
        XCTAssertTrue(app.buttons["task-project-all"].waitForExistence(timeout: 4))
        app.buttons["task-project-all"].click()
        XCTAssertEqual(editor.value as? String, "Keep this draft")
    }

    @MainActor @objc
    func testChatFollowsConsecutiveRepliesUntilScrollingUp() async throws {
        let app = try launch(demo: false, connectedChat: true)
        let window = app.windows["Multplx"]
        let first = window.staticTexts["Previous response"]
        XCTAssertTrue(first.waitForExistence(timeout: 20))
        resizeWorkspace(window: window, toWidth: 850)
        let editor = chatElement("chat-composer", in: window)
        let composer = chatElement("chat-composer-container", in: window)
        let header = window.buttons["chat-sidebar-toggle"]

        let transcript = window.scrollViews.containing(.any, identifier: "chat-message-assistant").firstMatch

        func isVisible(_ text: XCUIElement) -> Bool {
            guard text.exists else { return false }
            let frame = text.frame
            return !frame.isEmpty && frame.minY >= header.frame.maxY && frame.maxY < composer.frame.minY
        }

        func assertVisible(_ text: XCUIElement, line: UInt = #line) {
            // A response may appear before the provider acknowledges the send.
            // The composer retains the draft until that acknowledgement.
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                isVisible(text) && editor.value as? String == ""
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed,
                           "Expected a visible reply and an empty composer", line: line)
        }

        func send(_ message: String) {
            editor.click()
            editor.typeText(message)
            window.buttons["chat-composer-send"].click()
        }

        // Cross the first overflow and send again without changing recipients.
        for round in 1...4 {
            send("Orchestrator round \(round)")
            assertVisible(window.staticTexts["Reply to Orchestrator round \(round)"])
        }
        captureChat(window.screenshot(), name: "Chat · consecutive replies above composer")
        // Scrolling the window itself targets the title bar on macOS.
        XCTAssertTrue(transcript.exists)
        XCTAssertFalse(isVisible(first))
        for _ in 0..<5 where !isVisible(first) {
            transcript.scroll(byDeltaX: 0, deltaY: 500)
        }
        assertVisible(first)
        captureChat(window.screenshot(), name: "Chat · reading an earlier reply")
        let readingPosition = first.frame.minY
        send("Orchestrator round 5")
        assertVisible(first)
        XCTAssertEqual(first.frame.minY, readingPosition, accuracy: 2)
        let fifth = window.staticTexts["Reply to Orchestrator round 5"]
        XCTAssertFalse(isVisible(fifth))
        // Scroll to the actual bottom, past the fifth reply's attribution and padding.
        transcript.scroll(byDeltaX: 0, deltaY: -1500)
        assertVisible(fifth)
        send("Stream a long report")
        assertVisible(window.staticTexts["Report in progress."])
        XCTAssertFalse(window.staticTexts["End of the report."].exists)
        captureChat(window.screenshot(), name: "Chat · intermediate stream above composer")
        _ = try await fixtureResponse("activity/report", method: "POST")
        assertVisible(window.staticTexts["End of the report."])
        send("Orchestrator round 6")
        let latest = window.staticTexts["Reply to Orchestrator round 6"]
        assertVisible(latest)
        app.buttons["workspace-tab-tasks"].click()
        app.buttons["workspace-tab-chat"].click()
        assertVisible(latest)
        captureChat(window.screenshot(), name: "Chat · short reply after a long stream")
    }

    @MainActor @objc
    func testChatLoadsEarlierMessagesInOrder() throws {
        let app = try launch(demo: false, connectedChat: true, extraEnvironment: ["MX_TEST_NATIVE_OLDER_PAGE": "1"])
        let window = app.windows["Multplx"]
        let previous = window.staticTexts["Previous request"]
        let earlier = window.staticTexts["Earlier request"]
        let load = window.buttons["chat-load-earlier"]
        XCTAssertTrue(previous.waitForExistence(timeout: 20))
        XCTAssertTrue(load.waitForExistence(timeout: 4))
        XCTAssertFalse(earlier.exists)
        load.click()
        XCTAssertTrue(earlier.waitForExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["Earlier response"].exists)
        XCTAssertTrue(previous.isHittable)
        XCTAssertLessThan(earlier.frame.maxY, previous.frame.minY)
        XCTAssertTrue(load.waitForNonExistence(timeout: 4))
    }

    @MainActor @objc
    func testComposerContextAndNativeSettingsPopovers() throws {
        let app = try launch(demo: false, connectedChat: true)
        let window = app.windows["Multplx"]
        let composer = window.descendants(matching: .any).matching(identifier: "chat-composer-container").firstMatch
        let context = composer.buttons["chat-session-context"]
        let model = composer.buttons["chat-session-model"]
        let effort = composer.buttons["chat-session-effort"]
        XCTAssertTrue(context.waitForExistence(timeout: 20))
        XCTAssertEqual(model.value as? String, "fixture-primary")
        XCTAssertEqual(effort.value as? String, "Medium")

        context.hover()
        let details = app.descendants(matching: .any).matching(identifier: "chat-context-details").firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 4))
        let contextSummary = [details.label, details.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(contextSummary.contains("Context window"))
        XCTAssertTrue(contextSummary.contains("13% used"))
        XCTAssertTrue(contextSummary.contains("34,000 / 258,400 tokens"))

        window.staticTexts["Previous response"].hover()
        XCTAssertTrue(details.waitForNonExistence(timeout: 4))
        model.click()
        let alternate = app.buttons["chat-session-option-model-fixture-alternate"]
        XCTAssertTrue(alternate.waitForExistence(timeout: 4))
        alternate.click()
        let changedModel = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "fixture-alternate"), object: model)
        XCTAssertEqual(XCTWaiter.wait(for: [changedModel], timeout: 5), .completed)

        effort.click()
        let extraHigh = app.buttons["chat-session-option-effort-xhigh"]
        XCTAssertTrue(extraHigh.waitForExistence(timeout: 4))
        extraHigh.click()
        let changedEffort = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Extra High"), object: effort)
        XCTAssertEqual(XCTWaiter.wait(for: [changedEffort], timeout: 5), .completed)
        XCTAssertTrue(window.staticTexts["Previous response"].exists)
    }

    @MainActor @objc
    func testChatAppearanceChangesLayoutAndPersists() throws {
        let app = try launch(demo: false, connectedChat: true, extraEnvironment: chatAppearance(dark: false))
        let response = app.staticTexts["Previous response"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        let window = app.windows["Multplx"]
        let composer = chatElement("chat-composer-container", in: window)
        let appearance = window.toolbars.buttons["workspace-setup"]
        let reset = app.buttons["chat-font-size"]
        let fitWindow = chatAppearanceChoice("Fit Window", in: app)
        let compact = chatAppearanceChoice("Compact", in: app)

        clickToolbarButton(appearance)
        app.buttons["settings-messages-square"].click()
        XCTAssertTrue(reset.waitForExistence(timeout: 4))
        XCTAssertTrue(fitWindow.exists)
        fitWindow.click()
        reset.click()
        XCTAssertEqual(reset.value as? String, "16 points")
        dismissChatAppearance(in: app)
        let expanded = composer.frame
        let defaultTextHeight = response.frame.height
        XCTAssertGreaterThan(expanded.width, window.frame.width - 315)

        let copy = chatElement("chat-message-assistant", in: window).buttons["chat-message-copy"]
        XCTAssertTrue(copy.isHittable)
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "Previous response")
        captureChat(window.screenshot(), name: "Chat · light · fit window · 16 pt")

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
        fitWindow.click()
        reset.click()
    }

    @MainActor @objc
    func testDarkChatKeepsUserAndAssistantRowsDistinct() throws {
        let app = try launch(demo: false, connectedChat: true, extraEnvironment: chatAppearance(dark: true))
        let window = app.windows["Multplx"]
        let request = window.staticTexts["Previous request"]
        let response = window.staticTexts["Previous response"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        XCTAssertTrue(request.isHittable)
        XCTAssertTrue(window.toolbars.buttons["workspace-setup"].isHittable)
        let composer = chatElement("chat-composer-container", in: window)
        XCTAssertEqual(request.frame.minX, response.frame.minX + 20, accuracy: 2)
        XCTAssertEqual(response.frame.minX, composer.frame.minX, accuracy: 2)

        let screenshot = window.screenshot()
        captureChat(screenshot, name: "Chat · dark · aligned user and assistant messages")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot.pngRepresentation))
        let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
        let emptySpaceX = Int((composer.frame.maxX - window.frame.minX - 24) * scale)
        func brightness(x: Int, y: Int) throws -> CGFloat {
            let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            return (pixel.redComponent + pixel.greenComponent + pixel.blueComponent) / 3
        }
        let userY = Int((request.frame.midY - window.frame.minY) * scale)
        let assistantY = Int((response.frame.midY - window.frame.minY) * scale)
        XCTAssertGreaterThan(try brightness(x: emptySpaceX, y: userY), try brightness(x: emptySpaceX, y: assistantY) + 0.025)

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
    func testChatKeepsItsNavigationAndHeaderActionsThroughFullScreen() throws {
        try verifyChatBrandingThroughFullScreen(dark: true)
    }

    @MainActor @objc
    func testLightChatKeepsTheSidebarBrandThroughFullScreen() throws {
        try verifyChatBrandingThroughFullScreen(dark: false)
    }

    @MainActor
    private func verifyChatBrandingThroughFullScreen(dark: Bool) throws {
        let app = try launch(demo: false, connectedChat: true, extraEnvironment: chatAppearance(dark: dark))
        let window = app.windows["Multplx"]
        let response = window.staticTexts["Previous response"]
        XCTAssertTrue(response.waitForExistence(timeout: 20))
        let windowedSize = window.frame.size
        let console = window.buttons["chat-console"]
        let newChat = window.buttons["chat-new"]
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
            XCTAssertEqual(mark.frame.midY, console.frame.midY, accuracy: 1)
            let toggle = window.buttons["chat-sidebar-toggle"]
            XCTAssertEqual(toggle.frame.midY, mark.frame.midY, accuracy: 1)
            XCTAssertEqual(toggle.frame.midX, window.buttons["chat-hierarchy"].frame.midX, accuracy: 1)
            XCTAssertGreaterThan(toggle.frame.minX, title.frame.maxX)
            XCTAssertTrue(toggle.isHittable)
            assertWorkspaceActions(in: app)
            XCTAssertEqual(title.frame.midY, newChat.frame.midY, accuracy: 1)
            XCTAssertGreaterThanOrEqual(agents.frame.minY - mark.frame.midY, 32)
            XCTAssertEqual(mark.frame.width, mark.frame.height * 579 / 400, accuracy: 2)
            XCTAssertLessThan(mark.frame.maxX, title.frame.minX)
            XCTAssertEqual(mark.frame.midY, title.frame.midY, accuracy: 2)
            XCTAssertLessThan(mark.frame.maxY, agents.frame.minY)
            XCTAssertEqual(mark.frame.minX, agents.frame.minX, accuracy: 2)
            XCTAssertEqual(app.toolbars.descendants(matching: .any).matching(identifier: "chat-brand-mark").count, 0)
            XCTAssertFalse(chatElement("workspace-mark", in: app).exists)
            XCTAssertFalse(window.staticTexts["MULTPLX"].exists)
            XCTAssertTrue(console.isHittable)
            XCTAssertTrue(newChat.isHittable)
            XCTAssertLessThan(console.frame.midX, newChat.frame.midX)
            XCTAssertEqual(console.frame.midY, newChat.frame.midY, accuracy: 2)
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
        let console = window.buttons["chat-console"]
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
        let middle = Int((console.frame.midY - bounds.minY) * scale)
        let radius = Int(30 * scale)
        let header = try sample(x, middle)
        let body = try sample(x, middle + radius)
        XCTAssertGreaterThan(abs(header - body), 0.008)
        let allowed = (min(header, body) - 0.006) ... (max(header, body) + 0.006)
        for y in middle - radius ... middle + radius {
            XCTAssertTrue(allowed.contains(try sample(x, y)), "Unexpected Chat header rule at row \(y)")
        }
    }

    @MainActor
    private func chatAppearance(dark: Bool) -> [String: String] {
        ["MX_TEST_CONSOLE_FIXTURE": "1", "MX_TEST_CONSOLE_APPEARANCE": dark ? "dark" : "light"]
    }

    @MainActor
    private func chatElement(_ identifier: String, in element: XCUIElement) -> XCUIElement {
        element.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func chatAppearanceChoice(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch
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
