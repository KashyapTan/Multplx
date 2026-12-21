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
        XCTAssertEqual(button("chat-composer-send", app).label, "Queue")
    }

    @MainActor @objc
    func testIdenticalQueuedMessagesKeepFocusAndReconcileOncePerSubmission() async throws {
        let app = try await launch(connectedChat: true)
        try waiting(app)
        let sheet = app.windows["Multplx"].sheets.firstMatch
        let editor = sheet.textViews["chat-composer"]
        let prompt = "Repeat"
        let messages = sheet.descendants(matching: .any).matching(identifier: "chat-message-details")
        let prompts = messages.matching(NSPredicate(format: "label == %@", prompt))
        let replies = messages.matching(NSPredicate(format: "label == %@", "Received: " + prompt))
        draft(prompt, in: app)
        pressReturn(app)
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
        let statuses = sheet.staticTexts.matching(identifier: "chat-message-status")
            .matching(NSPredicate(format: "label == %@ OR value == %@", "Queued", "Queued"))
        XCTAssertTrue(statuses.element(boundBy: 1).existsOrWait(timeout: 5))
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(statuses.count, 2)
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
        XCTAssertTrue(last.waitForExistence(timeout: 5))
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

    @MainActor @objc
    func testSteerInterruptsMainOnlyAndPreservesItsExistingQueue() async throws {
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
        send("Stop and rename", in: app, as: "Steer", enter: true)
        try received("later", in: app)
        let events = try await observed(["delegate", "coordinate", "investigate", "Stop and rename", "later"])
        let starts = events.filter { $0.name == "input" }
        let main = try XCTUnwrap(starts.first)
        let interrupted = events.filter { $0.name == "turn/interrupt" }
        XCTAssertEqual(interrupted.map(\.turn), [main.turn])
        XCTAssertEqual(interrupted.map(\.session), [main.session])
        XCTAssertEqual(Set(starts.prefix(3).map(\.session)).count, 3)
        XCTAssertEqual(starts.suffix(2).map(\.session), [main.session, main.session])
        XCTAssertEqual(Set(starts.map(\.turn)).count, 5)
        XCTAssertEqual(events.filter { ["input", "turn/interrupt", "terminal"].contains($0.name) }.map(\.name),
                       ["input", "input", "input", "turn/interrupt", "terminal", "input", "terminal", "input", "terminal"])
        let terminal = try XCTUnwrap(events.first { $0.name == "terminal" })
        XCTAssertEqual(terminal.turn, main.turn)
        XCTAssertEqual(terminal.text, "interrupted")
        for name in ["scope", "leaf"] {
            selectWorker(name, in: app)
            noAgentTerminal(app)
            try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
            XCTAssertEqual(button("worker-composer-send", app).label, "Queue")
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
        button("chat-stop", app).click()
        let resume = button("chat-resume", app)
        let paused = try await observed(["wait"])
        XCTAssertEqual(paused.filter { $0.name == "terminal" }.map(\.text), ["interrupted"])
        XCTAssertTrue(resume.isEnabled)
        _ = queue(1, in: app)
        resume.click()
        try received("stop and start later", in: app)
        let events = try await observed(["wait", "stop and start later"])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 1)
    }

    @MainActor @objc
    func testUnconfirmedStopRetainsReplacementAndFencesRecovery() async throws {
        let app = try await launch(connectedChat: true)
        try waiting(app, prompt: "ignore-stop")
        send("existing", in: app, as: "Queue")
        mode("steer", in: app, recipient: "Orchestrator")
        send("replacement", in: app, as: "Steer")
        try requireUnconfirmedTurn(in: app)
        XCTAssertTrue(app.buttons["chat-stop"].waitForNonExistence(timeout: 10))
        queue(2, in: app).click()
        let replacement = queuedText("replacement", in: app)
        XCTAssertTrue(replacement.existsOrWait(timeout: 5))
        XCTAssertLessThan(replacement.frame.midY, queuedText("existing", in: app).frame.midY)
        draft("keep locally", in: app)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
        button("chat-check-delivery", app).click()
        closeSheet(app)
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Multplx"].sheets.firstMatch
        let workspace = settings.buttons["settings-panels-top-left"]
        try requireSetup(workspace.existsOrWait(timeout: 8) && workspace.isHittable, "Missing Workspace settings")
        workspace.click()
        let refresh = settings.buttons["Check again"]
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
        try received("worker after", in: app)
        closeSheet(app)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Private draft"))
        send("main only", in: app, enter: true)
        try received("main only", in: app)
        let events = try await observed(["wait", "new direction", "worker after", "main only"])
        let starts = events.filter { $0.name == "input" }
        let worker = try XCTUnwrap(starts.first)
        XCTAssertEqual(Set(starts.prefix(3).map(\.session)), [worker.session])
        XCTAssertNotEqual(starts.last?.session, worker.session)
        XCTAssertEqual(events.filter { $0.name == "turn/interrupt" }.map(\.turn), [worker.turn])
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.text), ["interrupted", "completed", "completed", "completed"])
    }

    @MainActor @objc
    func testChatPicksFileAndKeepsUnsubmittedDraftWhenCancellingSelection() async throws {
        let app = try await launch(connectedChat: true)
        draft("Review invoice", in: app)
        func attachFiles() throws {
            let name = "Add files, skills or tools"
            let add = app.windows["Multplx"].menuButtons.matching(NSPredicate(
                format: "identifier == %@ OR label == %@ OR title == %@", "chat-composer-add", name, name)).element
            try requireSetup(add.existsOrWait(timeout: 5) && add.isHittable && ownsForeground(app),
                             "Missing Home attachment menu")
            try requireSetup(add.label == name || add.title == name, "Unnamed Home attachment menu")
            add.click()
            let files = app.menuItems["Attach files…"]
            let tools = app.menuItems["Skills and tools…"]
            try requireSetup(files.existsOrWait(timeout: 5) && files.isEnabled, "Missing file picker action")
            try requireSetup(tools.exists && tools.isEnabled, "Missing skills and tools action")
            try requireSetup(ownsForeground(app), "Lost foreground before choosing files")
            files.click()
        }
        try attachFiles()
        let chooser = app.windows["Multplx"].sheets["open-panel"]
        XCTAssertTrue(chooser.waitForExistence(timeout: 8))
        let cancel = try alertButton("Cancel", in: chooser.buttons)
        XCTAssertEqual(cancel.identifier, "CancelButton")
        cancel.click()
        XCTAssertTrue(chooser.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Review invoice")
        XCTAssertFalse(element("draft-attachments", app).exists)
        try attachFiles()
        try chooseSettingsItem("note.txt", in: try settingsRoot(), app: app)
        XCTAssertTrue(element("draft-attachments", app).waitForExistence(timeout: 5))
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
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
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
        expect(recover, NSPredicate(format: "enabled == true AND label == %@", "Recover conversation…"))
        XCTAssertTrue(button("chat-check-delivery", app).isEnabled)
        XCTAssertFalse(app.buttons["chat-resume"].exists)
        XCTAssertFalse(button("chat-composer-send", app).isEnabled)
    }

    @MainActor
    func createTask(_ text: String, name: String, in app: XCUIApplication,
                    project: String? = nil, role: String? = nil) throws {
        tasks(app)
        button("taskCreation.open", app).click()
        let field = element("taskCreation.name", app)
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.click()
        field.typeText(name)
        let brief = element("taskCreation.brief", app)
        brief.click()
        brief.typeText(text)
        if let selected = role ?? (project == nil ? nil : "Implementer") {
            element("taskCreation.role", app).click()
            app.menuItems[selected].click()
        }
        if let project {
            element("taskCreation.project", app).click()
            app.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", project)).firstMatch.click()
        }
        let submit = button("taskCreation.submit", app)
        expect(submit, NSPredicate(format: "enabled == true"))
        submit.click()
        let receipt = element("taskCreation.receipt", app)
        try requireSetup(receipt.existsOrWait(timeout: 10), "Missing task receipt")
        expect(receipt, NSPredicate(format: "value == %@ OR label == %@", "Saved", "Saved"))
        try requireSetup(receipt.exists, "Task receipt disappeared before dismissal")
        button("taskCreation.done", app).click()
        XCTAssertTrue(app.buttons["taskCreation.done"].waitForNonExistence(timeout: 5))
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
        XCTAssertTrue(app.buttons["Remove note.txt"].waitForExistence(timeout: 8))

        let removed = fixture.appendingPathComponent("Remove me.txt")
        paste(fileItem(removed), in: app)
        let removeButton = app.buttons["Remove Remove me.txt"]
        XCTAssertTrue(removeButton.waitForExistence(timeout: 8))
        removeButton.click()
        XCTAssertFalse(removeButton.exists)

        let imageBytes = try composerImagePNG()
        let image = NSPasteboardItem()
        XCTAssertTrue(image.setData(imageBytes, forType: .png))
        editor.click()
        paste(image, in: app)
        let preview = app.buttons["Preview Pasted Image.png"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        preview.click()
        let previewImage = element("attachment-image-preview", app)
        XCTAssertTrue(previewImage.waitForExistence(timeout: 5))
        captureComposer(app, named: "Chat attachment chips and image preview")
        app.buttons["attachment-preview-close"].click()
        XCTAssertTrue(previewImage.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Remove Pasted Image.png"].exists)
        preview.click()
        XCTAssertTrue(previewImage.waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertFalse(previewImage.exists)

        editor.click()
        paste("Composer root attachment test" as NSString, in: app)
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
    func testTaskSidebarAndGraphPreserveTheSelectedRecipientAcrossTwoTurns() async throws {
        let app = try await launch(connectedChat: true)
        let url = "http://127.0.0.1:" + (try fixtureValue("FixturePort")) + "/"
        let brief = "fixture project " + url
        try createTask(brief, name: "Writer", in: app)
        selectWorker("Writer", in: app)
        try received(brief, in: app)
        inspectTask(app)
        let search = app.textFields["task-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("Writer")
        let toggle = button("task-sidebar-toggle", app)
        XCTAssertEqual(toggle.frame.width, 36, accuracy: 2)
        toggle.click()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        toggle.click()
        expect(search, NSPredicate(format: "value == %@", "Writer"))
        button("task-message-agent", app).click()
        let recipient = element("graph-message-recipient", app)
        expect(recipient, NSPredicate(format: "value == %@", "To Writer"))
        send("via task", in: app, worker: true, enter: true)
        try received("via task", in: app)
        button("Close", app).click()
        button("task-view-agent", app).click()
        button("agent-tab-chat", app).click()
        expect(recipient, NSPredicate(format: "value == %@", "To Writer"))
        send("via graph", in: app, worker: true)
        try received("via graph", in: app)
        noAgentTerminal(app)
        button("agent-tab-tasks", app).click()
        button("Open task details", app).click()
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        button("task-view-agent", app).click()
        transcript(app, recipient: "Writer")
        button("agent-tab-browser", app).click()
        XCTAssertTrue(app.staticTexts[url].existsOrWait(timeout: 5))
        XCTAssertFalse(element("companion.browser.address", app).exists)
        let open = button("Open in Browser", app)
        expect(open, NSPredicate(format: "enabled == true"))
        open.click()
        _ = try browserLink("Next page", in: app, timeout: 10)
        XCTAssertEqual(element("companion.browser.address", app).value as? String, url)
        let events = try await observed([brief, "via task", "via graph"])
        XCTAssertEqual(Set(events.filter { $0.name == "input" }.map(\.session)).count, 1)
    }

    @MainActor @objc
    func testAttentionAndAgentViewsCannotGrantWritesToReadOnlyMain() async throws {
        let app = try await launch(connectedChat: true)
        // Restrict just this conversation. Fresh sessions start with Full access.
        button("workspace-setup", app).click()
        let current = button("chat-setting-permissions", app)
        XCTAssertEqual(current.value as? String, "Full access")
        current.click()
        let permissions = element("models-permissions", app)
        XCTAssertTrue(permissions.existsOrWait(timeout: 5))
        permissions.click()
        app.menuItems["Read only"].click()
        button("models-save", app).click()
        XCTAssertTrue(app.buttons["models-save"].waitForNonExistence(timeout: 8))
        expect(current, NSPredicate(format: "value == %@", "Read only"))
        XCTAssertTrue(button("settings-default-full_access", app).isSelected)
        closeSheet(app, "Done")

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
        button("settings-folders", app).click()
        button("Add project", app).click()
        let path = app.textFields["projects-input"]
        XCTAssertTrue(path.waitForExistence(timeout: 5))
        path.click()
        path.typeText(try settingsRoot() + "/Local Checkouts/store-web")
        button("Register", app).click()
        XCTAssertTrue(app.staticTexts["1 registered"].waitForExistence(timeout: 10))
        app.sheets.firstMatch.buttons["Done"].click()
        draft("private main draft", in: app)
        for (name, choice) in [("First", "chat-decline"), ("Second", "chat-allow")] {
            try createTask("permission", name: name, in: app, project: "store-web")
            selectWorker(name, in: app)
            XCTAssertTrue(element("chat-prompt", app).waitForExistence(timeout: 12))
            XCTAssertFalse(element("chat-answer-field", app).exists)
            XCTAssertFalse(app.buttons["chat-choice-0"].exists)
            closeSheet(app)
            openInbox(app, summary: "0 open questions, 1 approval")
            let decision = inboxRow("permission", from: name, in: app)
            decision.click()
            inboxDetail(app)
            XCTAssertTrue(element("orbit-inbox-permission", app).existsOrWait(timeout: 8))
            XCTAssertFalse(element("chat-answer-field", app).exists)
            XCTAssertFalse(app.buttons["chat-choice-0"].exists)
            expect(button("chat-allow", app), NSPredicate(format: "enabled == true"))
            expect(button("chat-decline", app), NSPredicate(format: "enabled == true"))
            XCTAssertFalse(app.buttons["chat-allow-session"].exists, "Command approval is single-use")
            let prior = try await peer()
            XCTAssertEqual(prior.filter { $0.name == "permission" }.count, name == "First" ? 0 : 1)
            button(choice, app).click()
            try await waitForEvent("permission", count: name == "First" ? 1 : 2)
            returnedToInbox(app, category: "All")
            closeSheet(app, "orbit-inbox-close")
            expect(button("orbit-inbox-button", app), NSPredicate(format: "value CONTAINS %@", "0 approvals"))
            selectWorker(name, in: app)
            try received("permission", in: app)
            closeSheet(app)
            expect(element("chat-composer", app), NSPredicate(format: "value == %@", "private main draft"))
        }
        let events = try await observed(["permission", "permission"])
        XCTAssertEqual(events.filter { $0.name == "permission" }.map(\.text), ["decline", "accept"])
        XCTAssertEqual(events.filter { $0.name == "input" }.map(\.session), events.filter { $0.name == "permission" }.map(\.session))
        XCTAssertEqual(Set(events.filter { $0.name == "permission" }.map(\.session)).count, 2)
    }
}
