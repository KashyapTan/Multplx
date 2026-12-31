import AppKit
import ImageIO
import XCTest

extension ChatUITests {
    @MainActor
    private func queue(_ count: Int, in app: XCUIApplication, folded: Bool? = nil) -> XCUIElement {
        let toggle = button("queue-toggle", app)
        expect(toggle, NSPredicate(format: "label CONTAINS %@", "Queued · \(count)"))
        if let folded { XCTAssertEqual(toggle.value as? String, folded ? "Collapsed" : "Expanded") }
        return toggle
    }

    @MainActor
    private func waiting(_ app: XCUIApplication, prompt: String = "wait") throws {
        mode("queue", in: app)
        send(prompt, in: app)
        XCTAssertFalse(app.buttons["queue-toggle"].exists)
        XCTAssertFalse(element("composer-mode", app).exists)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        XCTAssertFalse(app.buttons["chat-composer-send"].exists)
        XCTAssertEqual(button("chat-stop", app).label, "Stop turn")
    }

    @MainActor @objc
    func testIdenticalQueuedMessagesKeepFocusAndReconcileOncePerSubmission() async throws {
        let app = try await launch(connectedChat: true)
        try waiting(app)
        let sheet = agentWindow(app)
        let editor = sheet.textViews["chat-composer"]
        let prompt = "Repeat"
        let messages = sheet.descendants(matching: .any).matching(identifier: "chat-message-details")
        let prompts = messages.matching(NSPredicate(format: "label == %@", prompt))
        let replies = messages.matching(NSPredicate(format: "label == %@", "Received: " + prompt))
        draft(prompt, in: app)
        pressReturn(app)
        let statuses = sheet.staticTexts.matching(identifier: "chat-message-status")
        XCTAssertEqual(editor.value as? String, "")
        XCTAssertFalse(statuses.firstMatch.exists)
        XCTAssertFalse(sheet.progressIndicators["Sending"].exists)
        // Do not click or refocus the editor between submissions.
        app.typeText(prompt)
        XCTAssertEqual(editor.value as? String, prompt)
        XCTAssertTrue(prompts.firstMatch.exists)
        let send = button("chat-composer-send", app)
        try requireSetup(send.isEnabled && send.label == "Queue", "Cannot queue a second identical message")
        send.click()
        app.typeText("Keep typing")
        XCTAssertEqual(editor.value as? String, "Keep typing")
        _ = queue(2, in: app, folded: true)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(statuses.count, 0)
        XCTAssertFalse(sheet.progressIndicators["Sending"].exists)
        XCTAssertEqual(replies.count, 0)
        try await observed(["wait"])
        try await peer("finish-wait")
        try await waitForEvent("terminal", count: 3)
        XCTAssertTrue(replies.element(boundBy: 1).existsOrWait(timeout: 8))
        XCTAssertTrue(statuses.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(editor.value as? String, "Keep typing")
        let events = try await observed(["wait", prompt, prompt])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.turn)).count, 3)
    }

    @MainActor @objc
    func testFoldedQueueCancelDeleteAndEditHoldAcrossCompletion() async throws {
        let app = try await launch(connectedChat: true)
        try waiting(app)
        for text in ["first", "last", "discard"] {
            send(text, in: app, as: "Queue")
        }
        let toggle = queue(3, in: app, folded: true)
        XCTAssertFalse(app.buttons["queue-edit-1"].exists)
        toggle.click()
        let first = button("queue-edit-1", app)
        let last = button("queue-edit-2", app)
        XCTAssertLessThan(first.frame.midY, last.frame.midY)
        XCTAssertLessThan(last.frame.midY - first.frame.midY, 45)
        button("queue-delete-3", app).click()
        _ = queue(2, in: app, folded: false)
        XCTAssertFalse(app.buttons["queue-delete-3"].exists)
        last.click()
        let editor = element("chat-composer", app)
        expect(editor, NSPredicate(format: "value == %@", "last"))
        draft("discard these edits", in: app)
        button("queue-cancel", app).click()
        XCTAssertTrue(last.existsOrWait(timeout: 5))
        first.click()
        expect(editor, NSPredicate(format: "value == %@", "first"))
        draft("revised", in: app)
        try await peer("finish-wait")
        try received("wait", in: app)
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 8))
        try await observed(["wait"])
        XCTAssertEqual(editor.value as? String, "revised")
        XCTAssertTrue(toggle.label.contains("held"))
        editor.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        try received("last", in: app)
        XCTAssertTrue(message("Received: revised", in: app).exists)
        XCTAssertTrue(toggle.waitForNonExistence(timeout: 8))
        let events = try await observed(["wait", "revised", "last"])
        XCTAssertEqual(events.filter { ["input", "terminal"].contains($0.name) }.map(\.name),
                       ["input", "terminal", "input", "terminal", "input", "terminal"])
    }

    @MainActor
    private func assertSteerEcho(_ text: String, editor: String, in app: XCUIApplication,
                                 file: StaticString = #filePath, line: UInt = #line) {
        // Check the same snapshot path as the user, before waiting on the provider log.
        let chat = agentWindow(app)
        let echoes = chat.descendants(matching: .any).matching(identifier: "chat-message-details")
            .matching(NSPredicate(format: "label == %@", text))
        XCTAssertEqual(echoes.count, 1, file: file, line: line)
        XCTAssertTrue(chat.textViews[editor].isEnabled, file: file, line: line)
        XCTAssertFalse(chat.staticTexts["chat-message-status"].exists, file: file, line: line)
        XCTAssertFalse(chat.progressIndicators["Sending"].exists, file: file, line: line)
    }

    @MainActor @objc
    func testSteerGuidesMainInPlaceAndPreservesItsExistingQueue() async throws {
        let app = try await launch(connectedChat: true)
        try waiting(app, prompt: "delegate")
        selectWorker("leaf", in: app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        draft("keep leaf draft", in: app, worker: true)
        closeSheet(app)
        send("later", in: app, as: "Queue")
        XCTAssertFalse(app.buttons["queue-toggle"].exists)
        primary(app)
        _ = queue(1, in: app, folded: true)
        mode("steer", in: app, recipient: "Orchestrator")
        _ = queue(1, in: app, folded: true)
        send("Use the new name", in: app, as: "Steer", enter: true)
        assertSteerEcho("Use the new name", editor: "chat-composer", in: app)
        try await waitForEvent("turn/steer")
        let during = try await peer()
        XCTAssertEqual(during.filter { $0.name == "input" }.map(\.text), ["delegate", "coordinate", "investigate"])
        XCTAssertFalse(during.contains { ["turn/interrupt", "terminal"].contains($0.name) })
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        _ = queue(1, in: app, folded: true)
        try await peer("finish-main")
        try received("later", in: app)
        try await waitForEvent("terminal", count: 2)
        let events = try await peer()
        let starts = events.filter { $0.name == "input" }
        XCTAssertEqual(starts.map(\.text), ["delegate", "coordinate", "investigate", "later"])
        let main = try XCTUnwrap(starts.first)
        let steer = events.filter { $0.name == "turn/steer" }
        XCTAssertEqual(steer.map(\.text), ["Use the new name"])
        XCTAssertEqual(steer.map(\.turn), [main.turn])
        XCTAssertEqual(steer.map(\.session), [main.session])
        XCTAssertEqual(Set(starts.prefix(3).map(\.session)).count, 3)
        XCTAssertEqual(starts.last?.session, main.session)
        XCTAssertEqual(Set(starts.map(\.turn)).count, 4)
        XCTAssertEqual(events.filter { ["input", "turn/steer", "turn/interrupt", "terminal"].contains($0.name) }.map(\.name),
                       ["input", "input", "input", "turn/steer", "terminal", "input", "terminal"])
        let terminal = try XCTUnwrap(events.first { $0.name == "terminal" })
        XCTAssertEqual(terminal.turn, main.turn)
        XCTAssertEqual(terminal.text, "completed")
        for name in ["scope", "leaf"] {
            selectWorker(name, in: app)
            noAgentTerminal(app)
            try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
            if name == "leaf" {
                XCTAssertEqual(button("worker-composer-send", app).label, "Queue")
            } else {
                XCTAssertFalse(app.buttons["worker-composer-send"].exists)
            }
            XCTAssertEqual(element("worker-composer", app).value as? String, name == "leaf" ? "keep leaf draft" : "")
        }
        try await peer("finish-leaf")
        try received("investigate", in: app)
        try await peer("finish-scope")
        selectWorker("scope", in: app)
        try received("coordinate", in: app)
    }

    @MainActor @objc
    func testStopPausesWithoutSendingAndResumeReleasesOnlyTheSelectedQueue() async throws {
        let app = try await launch(connectedChat: true)
        try waiting(app)
        send("stop and start later", in: app, as: "Queue")
        _ = queue(1, in: app)
        closeSheet(app)
        draft("Keep unsent", in: app)
        XCTAssertEqual(button("chat-composer-send", app).label, "Queue")
        button("chat-stop", app).click()
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 8))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep unsent")
        primary(app)
        XCTAssertFalse(element("chat-activity", app).exists)
        XCTAssertFalse(element("chat-working-static", app).exists)
        let resume = button("chat-resume", app)
        let paused = try await observed(["wait"])
        XCTAssertEqual(paused.filter { $0.name == "terminal" }.map(\.text), ["interrupted"])
        XCTAssertTrue(resume.isEnabled)
        _ = queue(1, in: app)
        resume.click()
        try received("stop and start later", in: app)
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep unsent")
        let events = try await observed(["wait", "stop and start later"])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 1)
    }

    @MainActor @objc
    func testUnconfirmedStopRetainsQueueAndFencesRecovery() async throws {
        let app = try await launch(connectedChat: true)
        try waiting(app, prompt: "ignore-stop")
        send("existing", in: app, as: "Queue")
        send("follow-up", in: app, as: "Queue")
        button("chat-stop", app).click()
        try requireUnconfirmedTurn(in: app)
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 10))
        queue(2, in: app).click()
        let followUp = queuedText("follow-up", in: app)
        XCTAssertTrue(followUp.existsOrWait(timeout: 5))
        XCTAssertGreaterThan(followUp.frame.midY, queuedText("existing", in: app).frame.midY)
        draft("keep locally", in: app)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        button("chat-check-delivery", app).click()
        closeSheet(app)
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-rotate-cw", in: app)
        let settings = settingsWindow(app)
        let refresh = settings.buttons["settings-workspace-refresh"]
        revealSettingsControl(refresh, in: settings)
        try requireSetup(refresh.existsOrWait(timeout: 8) && refresh.isHittable, "Missing workspace refresh")
        refresh.click()
        closeSheet(app, "Done")
        primary(app)
        try requireUnconfirmedTurn(in: app, timeout: 5)
        let events = try await observed(["ignore-stop"])
        XCTAssertEqual(events.filter { $0.name == "turn/interrupt" }.count, 1)
        XCTAssertFalse(events.contains { $0.name == "terminal" })
        XCTAssertEqual(element("chat-composer", app).value as? String, "keep locally")
    }

    @MainActor @objc
    func testWorkerQueueSteerAndIndependentMainDraft() async throws {
        let app = try await launch(connectedChat: true)
        mode("queue", in: app)
        try createTask("wait", name: "Writer", in: app)
        draft("Private draft", in: app)
        selectWorker("Writer", in: app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        send("worker after", in: app, worker: true, as: "Queue")
        _ = queue(1, in: app, folded: true)
        mode("steer", in: app, recipient: "Writer")
        send("new direction", in: app, worker: true, as: "Steer")
        assertSteerEcho("new direction", editor: "worker-composer", in: app)
        try await waitForEvent("turn/steer")
        _ = queue(1, in: app, folded: true)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        try await peer("finish-wait")
        try received("worker after", in: app)
        closeSheet(app)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Private draft"))
        send("main only", in: app, enter: true)
        try received("main only", in: app)
        try await waitForEvent("terminal", count: 4)
        let events = try await peer()
        let guidance = events.filter { $0.name == "turn/steer" }
        XCTAssertEqual(guidance.map(\.text), ["new direction"])
        let starts = events.filter { $0.name == "input" }
        XCTAssertEqual(starts.map(\.text), [assignment("wait", name: "Writer"), "wait", "worker after", "main only"])
        let worker = try XCTUnwrap(starts.dropFirst().first)
        XCTAssertEqual(Set(starts.dropFirst().prefix(2).map(\.session)), [worker.session])
        XCTAssertEqual(starts.first?.session, starts.last?.session)
        XCTAssertNotEqual(starts.last?.session, worker.session)
        XCTAssertEqual(guidance.map(\.session), [worker.session])
        XCTAssertEqual(guidance.map(\.turn), [worker.turn])
        XCTAssertFalse(events.contains { $0.name == "turn/interrupt" })
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.text), Array(repeating: "completed", count: 4))
    }

    @MainActor
    private func checkSingleLineComposer(_ app: XCUIApplication, home: Bool) throws {
        let container = element("chat-composer-container", app).frame
        let editor = element("chat-composer", app).frame
        // Only the footer scales. Keep these expectations independent of the app's metrics.
        let scale: CGFloat = 1.15
        let rowHeight = 18 * scale
        let bottomInset = 6 * scale
        let target = 24 * scale
        let iconWidth: CGFloat = 24
        let iconPitch = iconWidth + 1.5
        let edgeCenter = 8 * scale + iconWidth / 2
        let centerY = container.maxY - bottomInset - rowHeight / 2
        if home { XCTAssertEqual(container.width, 424, accuracy: 2) }
        XCTAssertEqual(container.height, 8 + 32 + 2 * scale + rowHeight + bottomInset, accuracy: 1)
        XCTAssertEqual(editor.width, container.width - 28, accuracy: 2)
        XCTAssertEqual(editor.height, 32, accuracy: 1)
        XCTAssertEqual(editor.midX, container.midX, accuracy: 1)

        let leading = ["attach", "reference", "tools"]
        let controls = leading + ["model", "effort", "context", "send"]
        var previous: CGRect?
        for (index, name) in controls.enumerated() {
            let control = button("chat-composer-" + name, app)
            try requireSetup(control.isHittable, "Composer control \(name) is not hittable")
            let frame = control.frame
            XCTAssertTrue(container.contains(frame), name)
            // The edges of a 27.6 pt target snap to whole or half points on 1× and 2× displays.
            XCTAssertGreaterThanOrEqual(frame.height, floor(target), name)
            XCTAssertLessThanOrEqual(frame.height, ceil(target), name)
            let width = name == "model" || name == "effort" ? target : iconWidth
            XCTAssertGreaterThanOrEqual(frame.width, floor(width), name)
            XCTAssertGreaterThanOrEqual(frame.midY - rowHeight / 2, editor.maxY, name)
            XCTAssertEqual(frame.midY, centerY, accuracy: 1, name)
            if let previous { XCTAssertLessThan(previous.maxX, frame.minX, name) }
            previous = frame

            // Model and effort widths depend on their labels. The remaining controls have fixed widths.
            if name == "model" || name == "effort" { continue }
            XCTAssertLessThanOrEqual(frame.width, ceil(width), name)
            let centerX = index < leading.count
                ? container.minX + edgeCenter + CGFloat(index) * iconPitch
                : container.maxX - edgeCenter - CGFloat(controls.count - 1 - index) * iconPitch
            XCTAssertEqual(frame.midX, centerX, accuracy: 1, name)
        }
    }

    @MainActor @objc
    func testComposerChangesModelWithoutLosingDraftAndShowsReportedContext() async throws {
        let app = try await launch(connectedChat: true, profile: "preferences")
        let editor = element("chat-composer", app)
        XCTAssertFalse(element("chat-composer-permissions", app).exists)
        let model = button("chat-composer-model", app)
        let effort = button("chat-composer-effort", app)
        let context = button("chat-composer-context", app)
        let send = button("chat-composer-send", app)
        try checkSingleLineComposer(app, home: true)

        // Exercise the above-button placement with the composer at the screen edge.
        // A restored window can leave room for a system popover below the button.
        let window = app.windows["Multplx"]
        let frame = window.frame
        let screen = try displayFrame(containing: frame)
        let title = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.width / 2, dy: 10))
        if frame.maxY < screen.maxY {
            title.click(forDuration: 0.2, thenDragTo: title.withOffset(CGVector(dx: 0, dy: screen.maxY - frame.maxY)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        draft("Keep this draft", in: app)
        XCTAssertEqual(context.label, "Context window")
        XCTAssertEqual(context.value as? String, "Unavailable")
        context.click()
        let popover = element("chat-composer-context-details", app)
        XCTAssertTrue(popover.existsOrWait(timeout: 5))
        XCTAssertTrue(element("chat-composer-context-unavailable", app).exists)
        let compact = button("chat-composer-compact", app)
        XCTAssertEqual(compact.label, "Compact")
        XCTAssertFalse(compact.isEnabled)
        XCTAssertTrue(popover.frame.contains(compact.frame))
        XCTAssertLessThan(popover.frame.maxY, context.frame.midY)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonExistence(timeout: 5))

        XCTAssertEqual(model.value as? String, "fixture")
        model.click()
        let alternate = button("models-choice-codex-compact", app)
        XCTAssertTrue(app.buttons["models-choice-codex-fixture"].exists)
        XCTAssertFalse(element("models-permissions", app).exists)
        XCTAssertFalse(send.isEnabled)
        reviewWindow(app, named: "P27 Model choice with draft")
        alternate.click()
        button("models-effort", app).click()
        let nestedLow = button("models-effort-low", app)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(nestedLow.waitForNonExistence(timeout: 5))
        XCTAssertTrue(alternate.exists)
        button("models-cancel", app).click()
        XCTAssertTrue(alternate.waitForNonExistence(timeout: 5))
        XCTAssertEqual(model.value as? String, "fixture")
        XCTAssertEqual(editor.value as? String, "Keep this draft")
        model.click()
        button("models-choice-codex-compact", app).click()
        let save = button("models-save", app)
        save.click()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        expect(model, NSPredicate(format: "value == %@ AND enabled == true", "compact"))
        XCTAssertEqual(editor.value as? String, "Keep this draft")
        effort.click()
        let low = button("chat-composer-effort-low", app)
        XCTAssertEqual(low.label, "Low")
        XCTAssertFalse(app.buttons["chat-composer-effort-medium"].exists)
        XCTAssertFalse(app.buttons["chat-composer-effort-persistent"].exists)
        low.click()
        expect(effort, NSPredicate(format: "value == %@ AND enabled == true", "Low"))
        button("workspace-setup", app).click()
        selectSettings("settings-chat", in: app)
        XCTAssertEqual(button("chat-setting-model", app).value as? String, "Codex · compact")
        XCTAssertEqual(button("chat-setting-effort", app).value as? String, "Low")
        closeSheet(app, "Done")
        XCTAssertEqual(editor.value as? String, "Keep this draft")
        try checkSingleLineComposer(app, home: true)
        try await observed([])
        send.click()
        try received("Keep this draft", in: app)
        try await observed(["Keep this draft"])
        let data = try await fixtureRequest("events")
        let events = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let selections = events.filter { $0["event"] as? String == "selection" }
        XCTAssertEqual(selections.count, 1)
        let choice = try XCTUnwrap(selections.first?["data"] as? [Any])
        XCTAssertEqual(choice.prefix(2).compactMap { $0 as? String }, ["compact", "low"])

        let usage = "25% used · 75% available"
        expect(context, NSPredicate(format: "value == %@", usage))
        context.click()
        XCTAssertTrue(popover.existsOrWait(timeout: 5))
        XCTAssertFalse(element("chat-composer-context-unavailable", app).exists)
        let summary = popover.staticTexts["chat-composer-context-usage"]
        XCTAssertTrue(summary.exists)
        XCTAssertTrue(summary.label == "8 of 32 tokens used, 25%" || summary.value as? String == "8 of 32 tokens used, 25%")
        XCTAssertFalse(popover.staticTexts[usage].exists)
        XCTAssertFalse(popover.staticTexts["24 tokens available"].exists)
        reviewWindow(app, named: "P28 Reported context")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(popover.waitForNonExistence(timeout: 5))
        primary(app)
        XCTAssertFalse(element("chat-composer-permissions", app).exists)
        XCTAssertEqual(context.value as? String, usage)
        XCTAssertEqual(model.value as? String, "compact")
        XCTAssertEqual(effort.value as? String, "Low")
        try checkChatColumns(app)
        try checkSingleLineComposer(app, home: false)
    }

    @MainActor @objc
    func testWorkerModelAndEffortStayWithTheSelectedChat() async throws {
        let app = try await launch(connectedChat: true, profile: "preferences")
        try createTask("original", name: "Writer", in: app)
        draft("Keep main draft", in: app)
        selectWorker("Writer", in: app)
        try received("original", in: app)
        draft("Keep worker draft", in: app, worker: true)
        XCTAssertFalse(element("worker-composer-permissions", app).exists)
        let model = button("worker-composer-model", app)
        expect(model, NSPredicate(format: "value == %@ AND enabled == true", "fixture"))
        model.click()
        button("models-choice-codex-compact", app).click()
        button("models-effort", app).click()
        button("models-effort-low", app).click()
        let save = button("models-save", app)
        save.click()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        expect(model, NSPredicate(format: "value == %@", "compact"))
        XCTAssertEqual(button("worker-composer-effort", app).value as? String, "Low")
        XCTAssertEqual(element("worker-composer", app).value as? String, "Keep worker draft")
        closeSheet(app)
        XCTAssertEqual(button("chat-composer-model", app).value as? String, "fixture")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep main draft")
        selectWorker("Writer", in: app)
        XCTAssertEqual(model.value as? String, "compact")
        XCTAssertEqual(button("worker-composer-effort", app).value as? String, "Low")
        XCTAssertEqual(element("worker-composer", app).value as? String, "Keep worker draft")
    }

    @MainActor @objc
    func testChatPicksFileAndKeepsUnsubmittedDraftWhenCancellingSelection() async throws {
        let app = try await launch(connectedChat: true)
        draft("Review invoice", in: app)
        func attachFiles() throws {
            let files = app.buttons["chat-composer-attach"]
            let tools = app.buttons["chat-composer-tools"]
            try requireSetup(files.existsOrWait(timeout: 5) && files.isHittable && files.isEnabled, "Missing file picker action")
            try requireSetup(tools.exists && tools.isHittable && tools.isEnabled, "Missing skills and tools action")
            XCTAssertEqual(files.label, "Attach files")
            XCTAssertEqual(tools.label, "Skills and tools")
            try requireSetup(ownsForeground(app), "Lost foreground before choosing files")
            files.click()
        }
        try attachFiles()
        let chooser = app.windows["Multplx"].sheets["open-panel"]
        XCTAssertTrue(chooser.existsOrWait(timeout: 8))
        let cancel = try alertButton("Cancel", in: chooser.buttons)
        XCTAssertEqual(cancel.identifier, "CancelButton")
        cancel.click()
        XCTAssertTrue(chooser.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Review invoice")
        XCTAssertFalse(element("draft-attachments", app).exists)
        try attachFiles()
        try chooseSettingsItem("note.txt", in: try settingsRoot(), app: app)
        XCTAssertTrue(element("draft-attachments", app).existsOrWait(timeout: 5))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Review invoice")
        let beforeSend = try await observed([])
        XCTAssertFalse(beforeSend.contains { ["app/list", "app/installed", "skills/list"].contains($0.name) })
        button("chat-composer-send", app).click()
        XCTAssertTrue(element("draft-attachments", app).waitForNonExistence(timeout: 8))
        try received("Review invoice", in: app)
        let events = try await peer()
        let attachments = events.filter { $0.name == "attachment" }
        XCTAssertEqual(attachments.map(\.text), ["Attachment \"note.txt\"\nFixture invoice notes.\n"])
        let inputs = events.filter { $0.name == "input" }
        XCTAssertEqual(inputs.count, 1)
        XCTAssertTrue(inputs.first?.text?.contains("Review invoice") == true)
        let root = try settingsRoot()
        XCTAssertFalse(inputs.first?.text?.contains(root) == true)
    }

    @MainActor @objc
    func testChatEditsAndRetriesSelectedMessageWithoutReplacingDraft() async throws {
        let app = try await launch(connectedChat: true)
        primary(app)
        send("Before", in: app)
        try received("Before", in: app)
        draft("Continue working here", in: app)
        let first = element("chat-message-user", app)
        let details = first.descendants(matching: .any)["chat-message-details"]
        XCTAssertFalse(app.buttons["chat-message-edit"].exists)
        let edit = try clickMessage(details, in: app, source: .edit) {
            try requireMessageAction("chat-message-edit", in: app)
        }
        edit.click()
        let editor = element("chat-message-edit-draft", app)
        XCTAssertTrue(editor.existsOrWait(timeout: 5))
        XCTAssertFalse(button("chat-message-action-send", app).isEnabled)
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("After")
        button("chat-message-action-send", app).click()
        try received("After", in: app)
        if details.value as? String == "Collapsed" { details.click() }
        try requireMessageAction("chat-message-retry", in: app).click()
        button("chat-message-action-send", app).click()
        expect(app.descendants(matching: .any).matching(identifier: "chat-message-details")
            .matching(NSPredicate(format: "label == %@", "Received: Before")).element(boundBy: 1),
               NSPredicate(format: "exists == true"))
        try await observed(["Before", "After", "Before"])
        XCTAssertEqual(element("chat-composer", app).value as? String, "Continue working here")
    }
}

extension WorkspaceUITestCase {
    // An unverified submission must offer recovery, never ordinary resume.
    // A verified, paused queue exposes the opposite action.
    @MainActor
    func requireUnconfirmedTurn(in app: XCUIApplication, timeout: TimeInterval = 10) throws {
        let recover = app.buttons["chat-recover"]
        try requireSetup(recover.existsOrWait(timeout: timeout), "Missing conversation recovery")
        expect(recover, NSPredicate(format: "enabled == true AND label == %@", "Recover Conversation…"))
        XCTAssertTrue(button("chat-check-delivery", app).isEnabled)
        XCTAssertFalse(app.buttons["chat-resume"].exists)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
    }

    func assignment(_ text: String, name: String) -> String {
        let request: String
        switch text {
        case "wait": request = "wait for instructions"
        case "question": request = "ask about the release date"
        case "progress-then-question": request = "report progress and ask about the release date"
        case "original": request = "review the original"
        case "private note": request = "write a memo"
        case "permission": request = "check store-web permissions"
        case _ where text.hasPrefix("fixture project "): request = "review the local preview"
        default: request = text
        }
        return "Ask \(name) to \(request)."
    }

    @MainActor
    func createTask(_ text: String, name: String, in app: XCUIApplication,
                    project: String? = nil, role: String? = nil) throws {
        XCTAssertEqual(project, text == "permission" ? "store-web" : nil)
        XCTAssertEqual(role, name == "Lead" ? "Coordinator" : nil)
        let request = assignment(text, name: name)
        let editor = element("chat-composer", app)
        expect(editor, NSPredicate(format: "value == %@", ""))
        send(request, in: app)
        try received(request, in: app)
        tasks(app)
        let cards = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "task-row-", name))
        try requireSetup(cards.firstMatch.existsOrWait(timeout: 12), "Delegated task did not reach Tasks")
        XCTAssertEqual(cards.count, 1)
        XCTAssertFalse(app.buttons["taskCreation.open"].exists)
        closeSheet(app, "Close tasks")
    }
}

extension ChatUITests {
    @MainActor
    private func pressReturn(_ app: XCUIApplication, shift: Bool = false) {
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: shift ? .shift : [])
    }

    @MainActor
    private func captureComposer(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func paste(_ object: NSPasteboardWriting, in app: XCUIApplication) {
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.writeObjects([object]))
        app.typeKey("v", modifierFlags: .command)
    }

    private func fileItem(_ url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        return item
    }

    private func composerImagePNG() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.24, green: 0.63, blue: 0.37, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 8))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @MainActor @objc
    func testChatPastesImageFileAndTextAndSendsOnReturn() async throws {
        let fixture = URL(fileURLWithPath: try settingsRoot())
        let app = try await launch(connectedChat: true)
        primary(app)
        send("Previous request", in: app)
        try received("Previous request", in: app, timeout: 20)
        prepareClipboard()

        let clipboardFile = fixture.appendingPathComponent("note.txt")
        let editor = element("chat-composer", app)
        let singleLine = editor.frame
        let composerBounds = element("chat-composer-container", app).frame
        XCTAssertEqual(composerBounds.minX, message("Received: Previous request", in: app).frame.minX, accuracy: 2)
        let prompt = message("Previous request", in: app)
        let expand = button("chat-message-expand", app)
        XCTAssertGreaterThan(expand.frame.midX, prompt.frame.maxX)
        XCTAssertEqual(expand.frame.maxX + 6, composerBounds.maxX, accuracy: 2)
        editor.click()
        paste(fileItem(clipboardFile), in: app)
        XCTAssertTrue(app.buttons["Remove note.txt"].existsOrWait(timeout: 8))

        let removed = fixture.appendingPathComponent("Remove me.txt")
        paste(fileItem(removed), in: app)
        let removeButton = app.buttons["Remove Remove me.txt"]
        XCTAssertTrue(removeButton.existsOrWait(timeout: 8))
        removeButton.click()
        XCTAssertFalse(removeButton.exists)

        let imageBytes = try composerImagePNG()
        let image = NSPasteboardItem()
        XCTAssertTrue(image.setData(imageBytes, forType: .png))
        editor.click()
        paste(image, in: app)
        let preview = app.buttons["Preview Pasted Image.png"]
        XCTAssertTrue(preview.existsOrWait(timeout: 8))
        preview.click()
        let previewImage = element("attachment-image-preview", app)
        XCTAssertTrue(previewImage.existsOrWait(timeout: 5))
        _ = try filePreview(in: app, attachment: true)
        captureComposer(app, named: "Chat attachment chips and image preview")
        app.buttons["attachment-preview-close"].click()
        XCTAssertTrue(previewImage.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Remove Pasted Image.png"].exists)
        preview.click()
        XCTAssertTrue(previewImage.existsOrWait(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(previewImage.waitForNonExistence(timeout: 5))

        // Escape must restore typing to the same draft without clicking it again.
        try requireSetup(ownsForeground(app), "Lost the composer after dismissing the preview")
        paste("Composer root attachment test" as NSString, in: app)
        expect(editor, NSPredicate(format: "value == %@", "Composer root attachment test"))
        pressReturn(app, shift: true)
        editor.typeText("Second line")
        let request = "Composer root attachment test\nSecond line"
        XCTAssertEqual(editor.value as? String, request)
        XCTAssertGreaterThan(editor.frame.height, singleLine.height + 10)
        XCTAssertLessThan(element("draft-attachments", app).frame.maxY, editor.frame.minY)
        captureComposer(app, named: "Chat composer with two lines and attachments")
        pressReturn(app)

        try await waitForEvent("attachment", count: 2)
        let log = try await observed(["Previous request", request])
        let attachments = log.filter { $0.name == "attachment" }.compactMap(\.text)
        XCTAssertEqual(attachments.count, 2)
        XCTAssertTrue(attachments.contains("Attachment \"note.txt\"\nFixture invoice notes.\n"))
        XCTAssertTrue(attachments.contains("data:image/png;base64," + imageBytes.base64EncodedString()))
        XCTAssertTrue(app.buttons["Remove Pasted Image.png"].waitForNonExistence(timeout: 5))
    }

    @MainActor @objc
    func testFirstSubmissionWaitsLocallyThroughOutageAndRetriesExactlyOnce() async throws {
        let app = try await launch(connectedChat: true, profile: "enterprise")
        primary(app)
        try await peer("offline")
        let text = "Recover this message"
        send(text, in: app)
        let saved = element("queue-saved-local", app)
        try requireSetup(saved.existsOrWait(timeout: 10), "Missing local-only delivery status")
        let timeout = app.staticTexts["The provider timed out. Check connectivity and retry."]
        try requireSetup(timeout.existsOrWait(timeout: 5), "Missing actionable timeout reason")
        let toggle = queue(1, in: app)
        if toggle.value as? String == "Collapsed" { toggle.click() }
        XCTAssertTrue(queuedText(text, in: app).existsOrWait(timeout: 5))
        let paused = try await observed([])
        XCTAssertFalse(paused.contains { $0.name == "turn/start" })
        XCTAssertFalse(app.buttons["chat-recover"].exists)
        let retry = button("chat-resume", app)
        try await peer("restore")
        try requireSetup(ownsForeground(app) && retry.isEnabled, "Cannot retry the waiting message")
        retry.click()
        try received(text, in: app)
        XCTAssertTrue(saved.waitForNonExistence(timeout: 5))
        XCTAssertFalse(toggle.exists)
        let events = try await observed([text])
        XCTAssertEqual(events.filter { $0.name == "turn/start" }.count, 1)
        XCTAssertFalse(events.contains { $0.name == "account/login/start" })
    }

    @MainActor @objc
    func testUnreadProviderQueueBlocksResumeWithoutLosingTheMessage() async throws {
        let app = try await launch(connectedChat: true)
        primary(app)
        send("first", in: app)
        try received("first", in: app)
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 5))
        let before = try await peer().filter { $0.name == "thread/queue/list" }.count
        try await peer("foreign-queue")
        send("do not replay", in: app)
        try await waitForEvent("thread/queue/list", count: before + 1)
        let resume = app.buttons["chat-resume"]
        try requireSetup(resume.existsOrWait(timeout: 10), "Provider queue did not pause")
        XCTAssertEqual(resume.label, "Resume queue")
        XCTAssertFalse(app.buttons["chat-recover"].exists)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        queue(1, in: app).click()
        XCTAssertTrue(queuedText("do not replay", in: app).existsOrWait(timeout: 5))
        button("chat-check-delivery", app).click()
        let events = try await observed(["first"])
        XCTAssertFalse(events.contains { $0.name == "thread/resume" })
    }

    @MainActor @objc
    func testTaskBoardAndGraphPreserveTheSelectedRecipientAcrossTwoTurns() async throws {
        let app = try await launch(connectedChat: true)
        let url = "http://127.0.0.1:" + (try fixtureValue("FixturePort")) + "/"
        let brief = "fixture project " + url
        try createTask(brief, name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received(brief, in: app)
        inspectTask(app)
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.existsOrWait(timeout: 5))
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "task-row-"))
        XCTAssertTrue(cards.firstMatch.existsOrWait(timeout: 5))
        XCTAssertEqual(cards.count, 1)
        search.click()
        search.typeText("Writer")
        let card = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "task-row-", "Writer")).element
        try requireSetup(card.existsOrWait(timeout: 5) && card.isSelected, "Task link lost its selection")
        XCTAssertFalse(app.buttons["task-sidebar-toggle"].exists)
        card.click()
        XCTAssertFalse(card.isSelected)
        XCTAssertFalse(app.buttons["task-view-agent"].exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "task-model-")).firstMatch.exists)
        card.click()
        expect(search, NSPredicate(format: "value == %@", "Writer"))
        let chat = try taskChatButton(for: card, model: "Codex, fixture", in: app)
        reviewWindow(app, named: "P39 Native task with reported model")
        chat.click()
        transcript(app, recipient: "Writer")
        XCTAssertTrue(app.windows["Multplx"].sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(button("agent-tab-timeline", app).isHittable)
        button("graph-message-recipient", app).click()
        let taskTab = button("agent-tab-tasks", app)
        XCTAssertTrue(button("agent-toolbar-visibility", app).isEnabled)
        XCTAssertFalse(app.buttons["agent-tab-details"].exists)
        XCTAssertFalse(app.buttons["agent-tab-activity"].exists)
        XCTAssertFalse(app.buttons["agent-tab-results"].exists)
        XCTAssertFalse(app.buttons["agent-tab-browser"].exists)
        XCTAssertTrue(button("agent-tab-files", app).isEnabled)
        taskTab.click()
        XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 5))
        let agent = agentWindow(app)
        XCTAssertFalse(agent.buttons["Details"].exists)
        let actions = button("Task actions", app)
        revealSettingsControl(actions, in: agent)
        actions.click()
        let unavailable = button("Unavailable actions", app)
        XCTAssertFalse(agent.buttons["agent-action-retire"].exists)
        revealSettingsControl(unavailable, in: agent, paneAnchor: "agent-check-delivery")
        unavailable.click()
        let reason = agent.staticTexts.matching(NSPredicate(
            format: "label BEGINSWITH %@ OR value BEGINSWITH %@", "Retire agent · ", "Retire agent · ")).firstMatch
        XCTAssertTrue(reason.existsOrWait(timeout: 5))
        button("agent-tab-chat", app).click()
        transcript(app, recipient: "Writer")
        try received(brief, in: app)
        send("via task", in: app, worker: true, enter: true)
        try received("via task", in: app)
        let followUp = "[Open the local preview via graph](" + url + ")"
        draft(followUp, in: app, worker: true)
        closeSheet(app)
        XCTAssertTrue(element("orbit-home-chat", app).existsOrWait(timeout: 5))
        XCTAssertFalse(search.exists)
        tasks(app)
        XCTAssertEqual(search.value as? String, "Writer")
        XCTAssertTrue(card.existsOrWait(timeout: 5) && card.isSelected)
        button("task-view-agent", app).click()
        transcript(app, recipient: "Writer")
        expect(element("worker-composer", app), NSPredicate(format: "value == %@", followUp))
        button("worker-composer-send", app).click()
        try received(followUp, in: app)
        try checkWorkerLink(message("Received: " + followUp, in: app), in: app)
        transcript(app, recipient: "Writer")
        noAgentTerminal(app)
        inspectTask(app)
        XCTAssertTrue(cards.firstMatch.existsOrWait(timeout: 5))
        XCTAssertEqual(cards.count, 1)
        XCTAssertTrue(card.existsOrWait(timeout: 5) && card.isSelected)
        button("task-view-agent", app).click()
        transcript(app, recipient: "Writer")
        try received(followUp, in: app)
        XCTAssertFalse(element("companion.browser.address", app).exists)
        XCTAssertFalse(app.buttons["Open in Browser"].exists)
        let events = try await observed([assignment(brief, name: "Writer"), brief, "via task", followUp])
        let starts = events.filter { $0.name == "input" }
        XCTAssertEqual(Set(starts.dropFirst().map(\.session)).count, 1)
        XCTAssertNotEqual(starts.first?.session, starts.last?.session)
    }

    @MainActor @objc
    func testTaskCardReopensQuestionDraftAndAnswersOnlyTheRequestingWorker() async throws {
        let app = try await launch(connectedChat: true)
        try createTask("question", name: "Researcher", in: app)
        try await waitForEvent("terminal", count: 2)
        draft("Keep the main draft", in: app)
        selectWorker("Researcher", in: app)
        let reply = element("chat-answer-field", app)
        try requireSetup(reply.existsOrWait(timeout: 8), "Missing the worker’s question")
        button("agent-threads-status", app).click()
        let needsMe = button("agent-threads-group-needsMe", app)
        let researcher = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "agent-thread-", "Researcher")).element
        expect(needsMe, NSPredicate(format: "value == %@", "1, Expanded"))
        XCTAssertTrue(researcher.isSelected)
        needsMe.click()
        try requireSetup(researcher.waitForNonExistence(timeout: 5), "Needs me retained the collapsed thread")
        XCTAssertTrue(reply.exists)
        needsMe.click()
        try requireSetup(researcher.existsOrWait(timeout: 5) && researcher.isSelected, "Lost question thread")
        button("agent-threads-tree", app).click()
        button("chat-choice-0", app).click()
        expect(reply, NSPredicate(format: "value == %@", "Monday"))

        inspectTask(app)
        XCTAssertTrue(element("task-lane-needsAnswer", app).existsOrWait(timeout: 5))
        let card = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label == %@", "task-row-", "Researcher")).element
        let open = try taskChatButton(for: card, model: "Codex, fixture", in: app)
        XCTAssertFalse(reply.exists)
        XCTAssertFalse(app.buttons["chat-answer"].exists)
        open.click()
        transcript(app, recipient: "Researcher")
        expect(reply, NSPredicate(format: "value == %@", "Monday"))
        let tuesday = button("chat-choice-1", app)
        try requireSetup(tuesday.isHittable && tuesday.isEnabled, "The worker’s second choice is unavailable")
        tuesday.click()
        expect(reply, NSPredicate(format: "value == %@", "Tuesday"))
        XCTAssertTrue(tuesday.isSelected)
        inspectTask(app)
        try await observed([assignment("question", name: "Researcher"), "question"])
        try taskChatButton(for: card, model: "Codex, fixture", in: app).click()
        transcript(app, recipient: "Researcher")
        expect(reply, NSPredicate(format: "value == %@", "Tuesday"))
        let answer = button("chat-answer", app)
        try requireSetup(answer.isEnabled && answer.isHittable, "The reviewed answer is unavailable")
        answer.click()
        try await waitForEvent("terminal", count: 3)
        XCTAssertTrue(reply.waitForNonExistence(timeout: 8))
        XCTAssertFalse(answer.exists)
        transcript(app, recipient: "Researcher")
        inspectTask(app)
        XCTAssertTrue(card.existsOrWait(timeout: 5) && card.isSelected)
        XCTAssertTrue(element("task-lane-needsAnswer", app).waitForNonExistence(timeout: 5))
        closeSheet(app, "Close tasks")
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Keep the main draft"))
        let events = try await peer()
        let starts = events.filter { $0.name == "input" }
        XCTAssertEqual(starts.first?.text, assignment("question", name: "Researcher"))
        let inputs = starts.dropFirst()
        XCTAssertEqual(inputs.count, 2)
        XCTAssertNotEqual(starts.first?.session, inputs.first?.session)
        XCTAssertEqual(inputs.first?.text, "question")
        XCTAssertTrue(inputs.last?.text?.hasSuffix("Tuesday") == true)
        XCTAssertEqual(inputs.first?.session, inputs.last?.session)
        XCTAssertNotEqual(inputs.first?.turn, inputs.last?.turn)
        XCTAssertFalse(events.contains { ["permission", "turn/steer", "turn/interrupt"].contains($0.name) })
    }

    @MainActor @objc
    func testAttentionAndAgentViewsCannotGrantWritesToReadOnlyMain() async throws {
        let app = try await launch(connectedChat: true)
        // Restrict just this conversation. Fresh sessions start with Full access.
        button("workspace-setup", app).click()
        selectSettings("settings-chat", in: app)
        let current = button("chat-setting-permissions", app)
        revealSettingsControl(current, in: settingsWindow(app))
        XCTAssertEqual(current.value as? String, "Full access")
        current.click()
        button("chat-permission-read_only", app).click()
        let save = button("chat-permission-save", app)
        save.click()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        expect(current, NSPredicate(format: "value == %@", "Read only"))
        expect(element("settings-default-permissions", app), NSPredicate(format: "value == %@", "Full access"))
        closeSheet(app, "Done")
        XCTAssertFalse(element("chat-composer-permissions", app).exists)

        send("permission", in: app)
        try await waitForEvent("permission")
        try received("permission", in: app)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        primary(app)
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        XCTAssertFalse(app.buttons["chat-decline"].exists)
        closeSheet(app)
        openInbox(app, summary: "0 approvals")
        XCTAssertFalse(app.buttons["chat-allow"].exists)
        XCTAssertFalse(element("orbit-inbox-permission", app).exists)
        closeSheet(app, "orbit-inbox-close")
        let events = try await observed(["permission"])
        XCTAssertEqual(events.filter { $0.name == "permission" }.map(\.text), ["decline"])
    }

    @MainActor @objc
    func testDeclineAndApproveOnlyBoundWorkerWithoutSubmittingMainDraft() async throws {
        let app = try await launch(connectedChat: true, profile: "projects")
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-folders", in: app)
        button("Add project", app).click()
        let path = app.textFields["projects-input"]
        XCTAssertTrue(path.existsOrWait(timeout: 5))
        path.click()
        path.typeText(try settingsRoot() + "/Local Checkouts/store-web")
        button("Register", app).click()
        XCTAssertTrue(settingsWindow(app).staticTexts["1 result"].existsOrWait(timeout: 10))
        XCTAssertTrue(settingsWindow(app).buttons["Manage store-web"].exists)
        closeSheet(app, "Done")
        // Set up both independent requests before composing the private draft.
        // Only the selected worker's decision may be sent while it is present.
        for name in ["First", "Second"] {
            try createTask("permission", name: name, in: app, project: "store-web")
            selectWorker(name, in: app)
            XCTAssertTrue(element("chat-prompt", app).existsOrWait(timeout: 12))
            XCTAssertFalse(element("chat-answer-field", app).exists)
            XCTAssertFalse(app.buttons["chat-choice-0"].exists)
            closeSheet(app)
        }
        draft("private main draft", in: app)
        for (name, choice) in [("First", "chat-decline"), ("Second", "chat-allow")] {
            openInbox(app, summary: name == "First" ? "0 open questions, 2 approvals" : "0 open questions, 1 approval")
            let decision = inboxRow("permission", from: name, in: app)
            let requestID = decision.identifier
            decision.click()
            let detail = inboxDetail(app)
            XCTAssertTrue(element("orbit-inbox-permission", app).existsOrWait(timeout: 8))
            XCTAssertEqual(decision.value as? String, "Expanded")
            let scope = "Codex requires one-time confirmation for this operation."
            let confirmation = detail.staticTexts.matching(NSPredicate(
                format: "value == %@ OR label == %@", scope, scope)).firstMatch
            XCTAssertTrue(confirmation.existsOrWait(timeout: 5))
            XCTAssertFalse(element("chat-answer-field", app).exists)
            XCTAssertFalse(app.buttons["chat-choice-0"].exists)
            expect(button("chat-allow", app), NSPredicate(format: "enabled == true"))
            expect(button("chat-decline", app), NSPredicate(format: "enabled == true"))
            XCTAssertFalse(app.buttons["chat-allow-session"].exists, "Command approval is single-use")
            if name == "First" { reviewWindow(app, named: "P33 Permission decision") }
            let prior = try await peer()
            XCTAssertEqual(prior.filter { $0.name == "permission" }.count, name == "First" ? 0 : 1)
            button(choice, app).click()
            try await waitForEvent("permission", count: name == "First" ? 1 : 2)
            returnedToInbox(app, category: "All")
            // A command records a binary decision. “Allowed once” is the
            // distinct outcome of choosing an explicit MCP grant scope.
            let history = element("orbit-inbox-permission-history", app)
            let outcome = name == "First" ? "Declined" : "Allowed"
            let recorded = NSPredicate(format: "value == %@ OR label == %@", outcome, outcome)
            let expanded = NSPredicate(format: "identifier == %@ AND value == %@ AND label BEGINSWITH %@",
                                       requestID, "Expanded", "\(name), echo fixture, \(outcome),")
            expect(history, recorded)
            expect(decision, expanded)
            XCTAssertFalse(app.buttons["chat-allow"].exists)
            XCTAssertFalse(app.buttons["chat-decline"].exists)
            decision.click()
            XCTAssertTrue(history.waitForNonExistence(timeout: 5))
            XCTAssertEqual(decision.identifier, requestID)
            XCTAssertTrue(decision.label.hasPrefix("\(name), echo fixture, \(outcome),"))
            if name == "Second" { reviewWindow(app, named: "P34 Resolved permission decisions") }
            decision.click()
            XCTAssertTrue(history.existsOrWait(timeout: 5))
            expect(history, recorded)
            expect(decision, expanded)
            button("orbit-inbox-open-agent", app).click()
            transcript(app, recipient: name)
            XCTAssertFalse(element("orbit-inbox", app).exists)
            try received("permission", in: app)
            closeSheet(app)
            let remaining = name == "First" ? "1 approval" : "0 approvals"
            expect(button("orbit-inbox-button", app), NSPredicate(format: "value CONTAINS %@", remaining))
            expect(element("chat-composer", app), NSPredicate(format: "value == %@", "private main draft"))
        }
        let events = try await observed([assignment("permission", name: "First"), "permission",
                                         assignment("permission", name: "Second"), "permission"])
        let inputs = events.filter { $0.name == "input" }
        let decisions = events.filter { $0.name == "permission" }
        XCTAssertEqual(decisions.map(\.text), ["decline", "accept"])
        XCTAssertEqual(inputs.filter { $0.text == "permission" }.map(\.session), decisions.map(\.session))
        XCTAssertEqual(Set(decisions.map(\.session)).count, 2)
        XCTAssertEqual(Set(inputs.map(\.session)).count, 3)
    }
}
