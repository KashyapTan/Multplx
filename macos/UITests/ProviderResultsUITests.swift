import AppKit
import XCTest

extension MultplxUITests {
    @MainActor @objc
    func testFullAccessDistinguishesRoutinePluginCallsFromRequiredConsent() async throws {
        let app = try await launch(connectedChat: true, profile: "native-plugin")
        button("workspace-setup", app).click()
        selectSettings("settings-chat", in: app)
        XCTAssertEqual(button("chat-setting-permissions", app).value as? String, "Full access")
        closeSheet(app, "Done")
        primary(app)

        let lookup = "controlled native lookup"
        let consent = "controlled native consent"
        send(lookup, in: app)
        try received(lookup, in: app)
        try requireSetup(app.buttons["chat-stop"].waitForNonExistence(timeout: 8), "Lookup did not finish")
        XCTAssertFalse(element("chat-prompt", app).exists)
        let routine = try await observed([lookup])
        XCTAssertTrue(routine.contains { $0.name == "native-status" && $0.text == "generic@local" })
        XCTAssertEqual(routine.filter { $0.name == "native-decision" }.map(\.text), ["accept"])

        // An ordinary approval for this same plugin cannot answer a required consent request.
        send(consent, in: app)
        let prompt = element("chat-prompt", app)
        try requireSetup(prompt.existsOrWait(timeout: 12), "Required provider consent was bypassed")
        let reason = "Full Access · Codex requires your input before it can continue."
        let explanation = prompt.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", reason, reason)).firstMatch
        XCTAssertTrue(explanation.existsOrWait(timeout: 5))
        expect(prompt.buttons["chat-allow"], NSPredicate(format: "enabled == true"))
        XCTAssertFalse(prompt.buttons["chat-allow-session"].exists)
        let waiting = try await observed([lookup, consent])
        XCTAssertEqual(waiting.filter { $0.name == "native-decision" }.map(\.text), ["accept"])
        let decline = prompt.buttons["chat-decline"]
        try requireSetup(decline.wait(for: \.isHittable, toEqual: true, timeout: 5) && ownsForeground(app),
                         "Cannot decline the controlled request")
        decline.click()
        try received(consent, in: app)
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
        let events = try await observed([lookup, consent])
        let decisions = events.filter { $0.name == "native-decision" }
        XCTAssertEqual(decisions.map(\.text), ["accept", "decline"])
        XCTAssertEqual(decisions.map(\.turn), events.filter { $0.name == "input" }.map(\.turn))
    }

    @MainActor @objc
    func testLargeImageResultsShareOneCarouselAndReopenAfterRelaunch() async throws {
        let app = try await launch(connectedChat: true, profile: "native-plugin")
        let request = "controlled image results"
        send(request, in: app)
        try received(request, in: app, timeout: 45)
        try await waitForEvent("terminal")
        let events = try await observed([request])
        XCTAssertEqual(events.filter { $0.name == "native-decision" }.map(\.text), ["accept", "accept"])
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.text), ["completed"])
        let raw = try await fixtureRequest("events")
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [[String: Any]])
        let images = records.filter { $0["event"] as? String == "image-bytes" }
        XCTAssertEqual(images.count, 1)
        let sizes = try XCTUnwrap(images.first?["data"] as? [Int])
        try requireSetup(sizes.count == 3 && sizes[1] > 1_024 * 1_024,
                         "Expected one intermediate image and a pair led by a large PNG")
        try checkFittedImages(in: element("orbit-home-chat", app))
        expect(button("orbit-inbox-button", app), NSPredicate(format: "value CONTAINS %@", "0 approvals"))
        primary(app)
        let chat = agentWindow(app)
        try checkIntermediateImage(in: chat, app: app)
        reviewWindow(app, named: "One carousel for two delivered images")
        try revealSecondImage(in: chat, requirePaging: false)
        try openDeliveredImage(2, in: app)
        XCTAssertFalse(button("media-viewer-next", app).isEnabled)
        button("media-viewer-previous", app).click()
        try checkViewer(1, in: app)
        try inspectOriginalImage(in: app)
        try requireSetup(ownsForeground(app), "Lost the controlled image viewer")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireViewerClosed(app)
        closeSheet(app)
        app.terminate()
        // The Compact reading column forces overflow even on a wide display.
        // Use the launch domain so this test does not change the saved preference.
        app.launchArguments += ["-chatReadingWidth", "compact"]
        app.launch()

        try received(request, in: app, timeout: 20)
        // The completed image turn must not leave settings blocked until the
        // next send. Check Home before navigating or refreshing the session.
        for setting in ["chat-composer-model", "chat-composer-effort"] {
            expect(button(setting, app), NSPredicate(format: "enabled == true"), timeout: 12)
        }
        primary(app)
        try openDeliveredImage(1, in: app)
        button("media-viewer-close", app).click()
        try requireViewerClosed(app)
        try revealSecondImage(in: agentWindow(app), requirePaging: true)
        try openDeliveredImage(2, in: app)
        let viewer = element("media-viewer", app)
        let bounds = viewer.frame
        let margin = CGPoint(x: bounds.minX + 8, y: element("media-viewer-image", app).frame.midY)
        try requireSetup(bounds.contains(margin) && app.windows["Multplx"].frame.contains(margin) && ownsForeground(app),
                         "The viewer margin must be in the signed fixture window")
        viewer.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 8, dy: margin.y - bounds.minY)).click()
        try requireViewerClosed(app)
        for setting in ["chat-composer-model", "chat-composer-effort"] {
            XCTAssertTrue(button(setting, app).isEnabled, setting)
        }
        let inspected = try await observed([request])
        XCTAssertEqual(inspected.filter { $0.name == "image-bytes" }.count, 1)
        let followUp = "after reopening images"
        send(followUp, in: app)
        try received(followUp, in: app)
        let delivered = try await observed([request, followUp])
        XCTAssertEqual(delivered.filter { $0.name == "image-bytes" }.count, 1)
        XCTAssertEqual(delivered.filter { $0.name == "native-decision" }.count, 2)
    }

    @MainActor
    private func checkFittedImages(in chat: XCUIElement) throws {
        let visible = chat.buttons.matching(NSPredicate(format: "identifier MATCHES %@", "chat-image-[0-9]+"))
        let first = try deliveredImage(1, in: chat).frame
        let second = try deliveredImage(2, in: chat).frame
        XCTAssertEqual(visible.count, 2)
        XCTAssertGreaterThan(first.width, 0)
        XCTAssertGreaterThan(second.width, 0)
        XCTAssertGreaterThanOrEqual(first.minX, chat.frame.minX)
        XCTAssertLessThan(first.maxX, second.minX)
        XCTAssertLessThanOrEqual(second.maxX, chat.frame.maxX)
        XCTAssertEqual(first.midY, second.midY, accuracy: 2)
        XCTAssertFalse(chat.buttons["chat-image-previous"].exists)
        XCTAssertFalse(chat.buttons["chat-image-next"].exists)
        XCTAssertFalse(chat.staticTexts["chat-image-position"].exists)
    }

    @MainActor
    private func revealSecondImage(in chat: XCUIElement, requirePaging: Bool) throws {
        let next = chat.buttons["chat-image-next"]
        if !requirePaging && !next.exists {
            try checkFittedImages(in: chat)
            return
        }
        // LazyHStack can expose just the current tile to Accessibility. Compare
        // the two positions as each becomes visible, without requiring both at once.
        let first = try deliveredImage(1, in: chat).frame
        let positions = chat.staticTexts.matching(identifier: "chat-image-position")
        expectImageIndex("1 / 2", on: positions.firstMatch)
        try requireSetup(positions.count == 1, "Expected one image carousel for this turn")
        let previous = chat.buttons["chat-image-previous"]
        try requireSetup(previous.exists && !previous.isEnabled && next.exists && next.isEnabled && next.isHittable,
                         "Cannot advance from the first delivered image")
        XCTAssertLessThan(previous.frame.maxX, next.frame.minX)
        next.click()
        expectImageIndex("2 / 2", on: positions.firstMatch)
        let second = try deliveredImage(2, in: chat).frame
        XCTAssertEqual(first.midY, second.midY, accuracy: 2)
        XCTAssertFalse(next.isEnabled)
        XCTAssertTrue(previous.isEnabled)
    }

    @MainActor
    private func checkIntermediateImage(in chat: XCUIElement, app: XCUIApplication) throws {
        let tools = chat.buttons.matching(NSPredicate(format: "identifier MATCHES %@", "chat-tool-image-[0-9]+"))
        let work = chat.buttons["chat-work"]
        try requireSetup(work.existsOrWait(timeout: 5) && work.value as? String == "Collapsed",
                         "The intermediate capture should remain in collapsed activity")
        XCTAssertFalse(tools.firstMatch.exists)
        work.click()
        let row = chat.buttons.matching(NSPredicate(
            format: "identifier IN %@", ["chat-work-tools", "chat-work-tool"] as NSArray)).firstMatch
        try requireSetup(row.existsOrWait(timeout: 5), "Missing tool activity")
        if row.identifier == "chat-work-tools" && row.value as? String == "Collapsed" { row.click() }
        let intermediate = chat.buttons.matching(identifier: "chat-work-tool").firstMatch
        try requireSetup(intermediate.existsOrWait(timeout: 5), "Missing intermediate tool call")
        intermediate.click()
        try requireSetup(tools.firstMatch.existsOrWait(timeout: 8), "Missing image inside the first tool call")
        XCTAssertEqual(tools.count, 1)
        // The Threads list can precede the transcript, and the horizontal
        // carousel can cover its center. Scroll in the transcript's leading inset.
        let transcript = chat.scrollViews.containing(.button, identifier: "chat-work").element
        try requireSetup(transcript.exists, "Missing transcript containing tool activity")
        let viewport = transcript.frame
        let disclosure = work.frame
        if disclosure.minY < viewport.minY {
            let inset = disclosure.minX - viewport.minX
            try requireSetup(inset > 0 && inset < viewport.width && chat.frame.contains(viewport)
                             && ownsForeground(app), "Cannot scroll inside the active transcript")
            transcript.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: inset / 2, dy: viewport.height / 2))
                .scroll(byDeltaX: 0, deltaY: viewport.height)
        }
        try requireSetup(work.wait(for: \.isHittable, toEqual: true, timeout: 5), "Cannot close tool activity")
        work.click()
        XCTAssertTrue(tools.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertEqual(work.value as? String, "Collapsed")
        try requireSetup(chat.buttons["chat-image-1"].wait(for: \.isHittable, toEqual: true, timeout: 5),
                         "Closing tool details did not restore the delivered images")
    }

    @MainActor
    private func expectImageIndex(_ text: String, on element: XCUIElement) {
        expect(element, NSPredicate(format: "label == %@ OR value == %@", text, text))
    }

    @MainActor
    private func deliveredImage(_ number: Int, in chat: XCUIElement) throws -> XCUIElement {
        let image = chat.buttons["chat-image-\(number)"]
        expect(image, NSPredicate(format: "label BEGINSWITH %@ AND value == %@", "Open image \(number) of 2", "Loaded"),
               timeout: 12)
        try requireSetup(image.wait(for: \.isHittable, toEqual: true, timeout: 5), "Image preview is clipped")
        return image
    }

    @MainActor
    private func openDeliveredImage(_ number: Int, in app: XCUIApplication) throws {
        let image = try deliveredImage(number, in: agentWindow(app))
        try requireSetup(ownsForeground(app), "Lost foreground before opening the selected image")
        image.click()
        try checkViewer(number, in: app)
    }

    @MainActor
    private func checkViewer(_ number: Int, in app: XCUIApplication) throws {
        expectImageIndex("Image \(number) of 2", on: element("media-viewer-index", app))
        try requireSetup(element("media-viewer-image", app).existsOrWait(timeout: 12), "Original image did not load")
        // Distinct original sizes also catch a leaked 96 × 64 intermediate capture.
        let dimensions = number == 1 ? "1024 × 640" : "240 × 320"
        expect(element("media-viewer-metadata", app), NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", dimensions, dimensions))
        XCTAssertFalse(app.buttons["media-viewer-retry"].exists)
    }

    @MainActor
    private func inspectOriginalImage(in app: XCUIApplication) throws {
        let actual = button("media-viewer-actual", app)
        actual.click()
        expect(actual, NSPredicate(format: "value == %@", "100%"))
        button("media-viewer-zoom-in", app).click()
        expect(actual, NSPredicate(format: "value != %@", "100%"))
        let zoom = try XCTUnwrap(actual.value as? String)
        XCTAssertGreaterThan(try XCTUnwrap(Int(zoom.dropLast())), 100)
        button("media-viewer-fit", app).click()
        // Check availability without altering the clipboard or opening a system save panel.
        for id in ["media-viewer-copy", "media-viewer-download"] {
            let control = button(id, app)
            XCTAssertTrue(control.isEnabled && control.isHittable, id)
        }
        reviewWindow(app, named: "Original image and viewer actions")
        let artifact = button("media-viewer-artifact", app)
        try requireSetup(artifact.isEnabled && artifact.isHittable && ownsForeground(app), "Cannot save the fixture image")
        artifact.click()
        expect(artifact, NSPredicate(format: "enabled == false AND label == %@", "Saved as artifact"))
    }

    @MainActor
    private func requireViewerClosed(_ app: XCUIApplication) throws {
        try requireSetup(element("media-viewer", app).waitForNonExistence(timeout: 5), "The image remained open")
        transcript(app, recipient: "Orchestrator")
    }

    @MainActor @objc
    func testVerifiedToolExitAllowsNextMessageWithoutReplayingTheTool() async throws {
        let app = try await launch(connectedChat: true)
        let request = "controlled lost tool"
        let followUp = "after recovery"
        send(request, in: app)
        let review = app.buttons["chat-review-session"]
        expect(review, NSPredicate(format: "label CONTAINS %@", "Last result unknown"), timeout: 20)
        try requireSetup(ownsForeground(app) && review.isHittable, "Cannot inspect the interrupted conversation")
        review.click()
        transcript(app, recipient: "Orchestrator")
        XCTAssertTrue(element("chat-unverified-action", app).existsOrWait(timeout: 8))
        XCTAssertFalse(app.buttons["chat-recover"].exists)
        XCTAssertFalse(app.buttons["chat-resume"].exists)
        XCTAssertTrue(message(request, in: app).exists)
        button("chat-work", app).click()
        expect(element("chat-work-tool", app), NSPredicate(format: "label CONTAINS %@", "Outcome unknown"))
        try await observed([request])
        send(followUp, in: app)
        try received(followUp, in: app)
        try await checkFreshSession(after: request, followUp: followUp)
    }

    @MainActor @objc
    func testQueuedMessageAndDraftSurviveManualRecoveryOfAnInterruptedTool() async throws {
        let app = try await launch(connectedChat: true)
        mode("queue", in: app)
        primary(app)
        let request = "controlled held tool"
        let followUp = "after review"
        let unsent = "keep this draft"
        send(request, in: app)
        try await waitForEvent("tool-pending")
        send(followUp, in: app, as: "Queue")
        expect(button("queue-toggle", app), NSPredicate(format: "label == %@", "Queued · 1"))
        draft(unsent, in: app)
        try await peer("drop-active")
        try requireUnconfirmedTurn(in: app, timeout: 20)
        try await observed([request])
        button("chat-recover", app).click()
        let confirm = try sheetButton("Verify and recover", app)
        try requireSetup(ownsForeground(app), "Lost the controlled recovery confirmation")
        confirm.click()
        button("Open recovered conversation", app).click()

        let resume = button("chat-resume", app)
        try requireSetup(resume.isEnabled, "Recovery did not leave a resumable queue")
        XCTAssertFalse(app.buttons["chat-recover"].exists)
        let editor = element("chat-composer", app)
        XCTAssertEqual(editor.value as? String, unsent)
        let queue = button("queue-toggle", app)
        if queue.value as? String == "Collapsed" { queue.click() }
        XCTAssertTrue(queuedText(followUp, in: app).existsOrWait(timeout: 5))
        XCTAssertTrue(message(request, in: app).exists)
        let paused = try await observed([request])
        XCTAssertFalse(paused.contains { $0.name == "terminal" || $0.name == "thread/resume" })
        try requireSetup(ownsForeground(app) && resume.isHittable, "Cannot resume the reviewed queue")
        resume.click()
        try received(followUp, in: app)
        XCTAssertTrue(queue.waitForNonExistence(timeout: 8))
        XCTAssertEqual(editor.value as? String, unsent)
        try await checkFreshSession(after: request, followUp: followUp)
    }

    private func checkFreshSession(after request: String, followUp: String) async throws {
        try await waitForEvent("terminal")
        let events = try await observed([request, followUp])
        let inputs = events.filter { $0.name == "input" }
        XCTAssertEqual(Set(inputs.map(\.session)).count, 2)
        XCTAssertFalse(events.contains { $0.name == "thread/resume" })
        XCTAssertEqual(events.filter { $0.name == "tool-pending" }.map(\.text), ["lost-call"])
        let interrupted = try XCTUnwrap(inputs.first)
        let completed = try XCTUnwrap(inputs.last)
        XCTAssertEqual(events.filter { $0.name == "peer-loss" }.map(\.session), [interrupted.session])
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.session), [completed.session])
    }
}
