import AppKit
import XCTest

final class ChatUITests: WorkspaceUITestCase {
    @MainActor @objc
    func testChatOpensLocalDocumentsAndExplainsMissingFilesWithoutSendingTheDraft() async throws {
        let app = try await launch(connectedChat: true, profile: "previews")
        let request = "Show the release files."
        send(request, in: app)
        try received(request, in: app, timeout: 20)
        try await waitForEvent("terminal", count: 2)
        selectWorker("Writer", in: app)
        draft("Keep this comment", in: app, worker: true)
        try await checkLocalDocuments(in: app, fromReceipt: false)
        try openDocument("Missing.txt", in: app)
        let failure = element("file-preview-error", app).staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@ OR label CONTAINS %@", "File not found", "File not found")).firstMatch
        XCTAssertTrue(failure.existsOrWait(timeout: 5))
        button("file-preview-retry", app).click()
        XCTAssertTrue(failure.existsOrWait(timeout: 5))
        let reader = try filePreview(in: app)
        assertDetailsHidden(["Local reports/"], in: reader)
        reader.buttons["file-preview-close"].click()
        try requireSetup(reader.waitForNonExistence(timeout: 5), "Missing-file viewer stayed open")
        transcript(app, recipient: "Writer")
        expect(element("worker-composer", app), NSPredicate(format: "value == %@", "Keep this comment"))
        let events = try await peer()
        XCTAssertEqual(events.filter { $0.name == "input" }.count, 2)
    }

    @MainActor @objc
    func testVerifiedArtifactOpensLocalDocumentsAndReturnsToTasks() async throws {
        let app = try await launch(connectedChat: true, profile: "previews")
        let request = "Share the file receipt."
        send(request, in: app)
        try received(request, in: app, timeout: 20)
        try await waitForEvent("terminal", count: 2)
        tasks(app)
        let search = app.textFields["task-search"]
        search.click()
        search.typeText("Release documents")
        button("Browse artifacts", app).click()
        let inner = app.textFields["artifact-search"]
        try requireSetup(inner.existsOrWait(timeout: 5), "Missing artifact search")
        inner.click()
        inner.typeText("Release")
        expect(inner, NSPredicate(format: "value == %@", "Release"))
        expect(search, NSPredicate(format: "value == %@", "Release documents"))
        let entry = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "artifact-result-", "Release documents")).element
        try requireSetup(entry.existsOrWait(timeout: 8) && entry.isHittable, "Missing verified release report")
        entry.click()
        let reader = try filePreview(in: app)
        try checkReceiptPointer(in: app, reader: reader)
        try await checkLocalDocuments(in: app, fromReceipt: true)
        reader.buttons["file-preview-close"].click()
        XCTAssertTrue(reader.waitForNonExistence(timeout: 5))
        expect(search, NSPredicate(format: "value == %@", "Release documents"))
    }

    @MainActor
    private func checkReceiptPointer(in app: XCUIApplication, reader: XCUIElement) throws {
        // The keyboard actions are separate buttons. Exercise the selectable
        // receipt itself before Tab can reveal one of those buttons.
        let text = reader.textViews["file-preview-receipt-text"]
        let back = reader.buttons["file-preview-back"]
        let lines = ["Release documents", "", "Dashboard · Status board.html · Plan.md", "", "Notes.txt · Missing.txt"]
        let expected = lines.joined(separator: "\n")
        // Receipt text has no inset and fits its lines. Both targets start at
        // the leading edge. Measure again after selection changes focus.
        func lineHeight() throws -> CGFloat {
            try requireSetup(text.wait(for: \.isHittable, toEqual: true, timeout: 5) &&
                             text.value as? String == expected && !back.exists, "Expected the five-line release receipt")
            let frame = text.frame
            let height = frame.height / CGFloat(lines.count)
            try requireSetup(reader.frame.contains(frame) && (16...32).contains(height) && frame.width >= height * 18,
                             "Clipped or wrapped receipt text \(frame)")
            try requireSetup(ownsForeground(app), "Receipt lost foreground")
            return height
        }
        let row = try lineHeight()
        let origin = text.coordinate(withNormalizedOffset: .zero)
        let dashboard = origin.withOffset(CGVector(dx: row, dy: row * 2.5))
        let end = origin.withOffset(CGVector(dx: row * 3, dy: row * 2.5))
        dashboard.click(forDuration: 0.15, thenDragTo: end)

        func openNotesAndReturn(_ action: String) throws {
            let height = try lineHeight()
            let notes = reader.textViews["file-preview-text"]
            let heading = reader.staticTexts["Notes.txt"]
            try requireSetup(!notes.exists && !heading.exists, "Notes still present before " + action)
            text.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: height, dy: height * 4.5)).click()

            try requireSetup(notes.existsOrWait(timeout: 5) && heading.exists && !text.exists &&
                             (notes.value as? String)?.trimmingCharacters(in: .newlines) == "Keep the old build available.",
                             action + " did not open Notes.txt")
            try requireSetup(ownsForeground(app) && back.isHittable, "Missing Back from Notes.txt")
            back.click()
            try requireSetup(back.waitForNonExistence(timeout: 5) && notes.waitForNonExistence(timeout: 5) &&
                             !heading.exists && text.existsOrWait(timeout: 5) && text.value as? String == expected,
                             "One Back should restore the original release receipt after " + action)
        }

        // These are separate physical interactions. The restored receipt has
        // no selection and must open the document on its very first click.
        try openNotesAndReturn("First click after selecting Dashboard")
        try openNotesAndReturn("First click on the restored receipt")
    }

    @MainActor
    private func openDocument(_ name: String, in app: XCUIApplication, click: Bool = false) throws {
        let overlay = element("file-preview", app)
        let inReader = overlay.exists
        let container = inReader ? overlay : agentWindow(app)
        let prefix = inReader ? "file-preview-link-" : "chat-file-link-"
        let link = container.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label BEGINSWITH 'Open ' AND label CONTAINS %@", prefix, name)).element
        try requireSetup(link.existsOrWait(timeout: 8) && link.isEnabled && ownsForeground(app),
                         "Missing local file action for " + name)
        XCTAssertEqual(container.links.count, 0, "Native URL actions could bypass the app's local reader")
        // These buttons overlap. XCTest can report an inactive sibling as hittable
        // or miss the visible one. Follow the keyboard indicator shown by the app.
        if !inReader { element("worker-composer", app).click() }
        for _ in 0..<18 {
            try requireSetup(ownsForeground(app), "Lost focus while finding " + name)
            // Shift-Tab leaves the composer without inserting indentation.
            app.typeKey(XCUIKeyboardKey.tab.rawValue, modifierFlags: inReader ? [] : .shift)
            if link.value as? String == "Keyboard focus" { break }
        }
        try requireSetup(link.value as? String == "Keyboard focus" && ownsForeground(app),
                         "Tab did not reach " + name)
        if click {
            // Click the visible button, bypassing the overlapping AX hit test.
            let frame = link.frame
            let bounds = container.frame
            try requireSetup(!frame.isEmpty && bounds.contains(frame), "Clipped file action for " + name)
            container.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - bounds.minX, dy: frame.midY - bounds.minY)).click()
        } else {
            app.typeKey(" ", modifierFlags: [])
        }
        let reader = try filePreview(in: app)
        let heading = reader.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ OR title == %@ OR value == %@", name, name, name)).firstMatch
        try requireSetup(heading.existsOrWait(timeout: 5), "Wrong document after opening " + name)
        XCTAssertFalse(element("chat-message-tray", app).exists)
    }

    @MainActor
    private func checkLocalDocuments(in app: XCUIApplication, fromReceipt: Bool) async throws {
        for name in ["Status board.html", "Plan.md", "Notes.txt"] {
            try openDocument(name, in: app, click: name == "Notes.txt")
            let source = element("file-preview-text", app)
            let back = app.buttons["file-preview-back"]
            if name == "Status board.html" {
                // Match only rendered content, never the file title or its source.
                let web = element("file-preview", app).webViews.firstMatch
                try await requirePreviewText("Release dashboard", in: web, exact: true)
                let toggle = button("file-preview-source", app)
                XCTAssertEqual(toggle.label, "View source")
                reviewWindow(app, named: "HTML report in the document viewer")
                toggle.click()
                expect(source, NSPredicate(format: "value CONTAINS %@", "<h1>Release dashboard</h1>"))
            } else if name == "Plan.md" {
                let markdown = element("file-preview-markdown", app)
                XCTAssertTrue(markdown.existsOrWait(timeout: 5))
                // The Notes link inside Plan.md is relative to the document, not the agent.
                try openDocument("Notes.txt", in: app)
                expect(source, NSPredicate(format: "value CONTAINS %@", "Keep the old build available."))
                back.click()
                XCTAssertTrue(markdown.existsOrWait(timeout: 5))
            } else {
                expect(source, NSPredicate(format: "value CONTAINS %@", "Keep the old build available."))
            }
            if fromReceipt {
                back.click()
                XCTAssertTrue(element("file-preview-receipt", app).existsOrWait(timeout: 5))
            } else {
                app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
                XCTAssertTrue(element("file-preview", app).waitForNonExistence(timeout: 5))
                XCTAssertFalse(element("chat-message-tray", app).exists)
            }
        }
    }

    @MainActor @objc
    func testInlineDiagramsAndHTMLExpandWithoutOpeningMessageActions() async throws {
        let app = try await launch(connectedChat: true, profile: "previews")
        prepareClipboard()
        let request = "Prepare the release review."
        send(request, in: app)
        try received(request, in: app, timeout: 20)
        try await waitForEvent("terminal", count: 3)
        for (name, source, before, after) in [
            ("Planner", "A[Build] --> B[Verify]", "Proposed rollout", "before deploying."),
            ("Designer", "<h1>Ready for release</h1>", "Current status", "End of report.")
        ] {
            selectWorker(name, in: app)
            let window = agentWindow(app)
            let reply = window.groups["chat-message-assistant"]
            let preview = element("inline-visualization", app)
            try requireSetup(preview.existsOrWait(timeout: 8), "Missing visualization")
            preview.hover()
            XCTAssertFalse(reply.buttons["inline-visualization-toggle"].exists)
            let toggle = reply.buttons["inline-visualization-source"]
            try requireSetup(toggle.existsOrWait(timeout: 8), "Missing inline preview in " + name + " reply")
            // A paragraph with an app-owned link exposes its visible words as a
            // single accessible label. Ordinary prose is still a static text value.
            for phrase in [before, after] {
                try await requirePreviewText(phrase, in: reply, timeout: .seconds(5))
            }
            // Designer also sent a regular HTML code example. Only the explicit preview gets a card.
            if name == "Designer" {
                if !toggle.isHittable { window.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: 1600) }
                // The literal code is selectable. The rendered HTML heading also
                // appears as text in XCTest, but its value is a numeric level.
                try await requirePreviewText("<code>Example only</code>", in: reply, exact: true, timeout: .seconds(5))
            }
            try requireSetup(app.buttons.matching(identifier: "inline-visualization-source").count == 1,
                             "Expected exactly one inline preview")
            try requireSetup(toggle.wait(for: \.isHittable, toEqual: true, timeout: 5) && ownsForeground(app),
                             "Cannot interact with the inline preview")
            let expand = button("inline-visualization-expand", app)
            expect(expand, NSPredicate(format: "enabled == true"))
            reviewWindow(app, named: name + " inline preview with surrounding prose")
            let switcher = button("inline-visualization-source", app)
            switcher.click()
            expect(switcher, NSPredicate(format: "label == %@", "Show preview"))
            try await requirePreviewText(source, in: reply, timeout: .seconds(5))
            XCTAssertFalse(element("chat-message-tray", app).exists)
            button("inline-visualization-copy", app).click()
            XCTAssertTrue(NSPasteboard.general.string(forType: .string)?.contains(source) == true)
            XCTAssertFalse(element("chat-message-tray", app).exists)
            switcher.click()
            expand.click()
            let reader = try filePreview(in: app)
            reader.buttons["file-preview-source"].click()
            expect(element("file-preview-text", app), NSPredicate(format: "value CONTAINS %@", source))
            app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
            XCTAssertTrue(reader.waitForNonExistence(timeout: 5))
            transcript(app, recipient: name)
            XCTAssertFalse(element("chat-message-tray", app).exists)
            if name == "Planner" {
                try openDocument("Plan.md", in: app)
                XCTAssertTrue(element("file-preview-markdown", app).existsOrWait(timeout: 5))
                button("file-preview-close", app).click()
                XCTAssertTrue(reader.waitForNonExistence(timeout: 5))
            }
            closeSheet(app)
        }
        let events = try await peer()
        XCTAssertEqual(events.filter { $0.name == "input" }.count, 3)
    }

    @MainActor @objc
    func testWorkspaceThemeAndMenuAttentionPersistWithDraft() async throws {
        let app = try await launch()
        draft("Keep my settings draft", in: app)
        button("workspace-setup", app).click()
        selectSettings("settings-messages-square", in: app)
        let black = button("settings-theme-black", app)
        revealSettingsControl(black, in: settingsWindow(app), paneAnchor: "chat-font-size")
        black.click()
        XCTAssertTrue(black.isSelected)
        selectSettings("settings-user-preferences", in: app)
        let attention = element("settings-menu-attention", app)
        revealSettingsControl(attention, in: settingsWindow(app), paneAnchor: "settings-restore-menu")
        try requireSetup(attention.existsOrWait(timeout: 5) && attention.isHittable, "Missing attention dot switch")
        let before = try XCTUnwrap(attention.value as? NSNumber)
        attention.click()
        expect(attention, NSPredicate(format: "value != %@", before))
        closeSheet(app, "Done")
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep my settings draft")
        app.typeKey(",", modifierFlags: .command)
        selectSettings("settings-user-preferences", in: app)
        revealSettingsControl(attention, in: settingsWindow(app), paneAnchor: "settings-restore-menu")
        XCTAssertNotEqual(try XCTUnwrap(attention.value as? NSNumber), before)
        attention.click()
        expect(attention, NSPredicate(format: "value == %@", before))
        selectSettings("settings-messages-square", in: app)
        XCTAssertTrue(black.isSelected)
        let orbit = button("settings-theme-orbit", app)
        revealSettingsControl(orbit, in: settingsWindow(app), paneAnchor: "chat-font-size")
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
        selectSettings("settings-messages-square", in: app)
        XCTAssertTrue(reset.existsOrWait(timeout: 4))
        XCTAssertTrue(wide.existsOrWait(timeout: 4))
        revealSettingsControl(wide, in: settingsWindow(app), paneAnchor: "chat-font-size")
        wide.click()
        revealSettingsControl(reset, in: settingsWindow(app), paneAnchor: "chat-font-size")
        reset.click()
        XCTAssertEqual(reset.value as? String, "16 points")
        dismissChatAppearance(in: app)
        XCTAssertLessThanOrEqual(composer.frame.width, 424)
        primary(app)
        try checkChatColumns(app, readingWidth: 880)
        func focusTranscript() throws {
            // Compare both reading preferences against the same full viewport,
            // even if either side was already collapsed on a smaller display.
            for panel in ["agent-threads", "agent-rail"] {
                let close = app.buttons[panel + "-close"]
                if close.exists { close.click() }
                try requireSetup(app.buttons[panel + "-open"].existsOrWait(timeout: 5),
                                 "Missing control to show " + panel)
            }
        }
        try focusTranscript()
        let expanded = composer.frame
        let defaultTextHeight = response.frame.height
        let sheet = agentWindow(app)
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
        selectSettings("settings-messages-square", in: app)
        XCTAssertTrue(compact.existsOrWait(timeout: 4))
        revealSettingsControl(compact, in: settingsWindow(app), paneAnchor: "chat-font-size")
        compact.click()
        let slider = element("chat-text-size-slider", app)
        revealSettingsControl(slider, in: settingsWindow(app), paneAnchor: "chat-font-size")
        // The slider covers 12...24 in single-point steps.
        slider.coordinate(withNormalizedOffset: CGVector(dx: 7.0 / 12, dy: 0.5)).click()
        expect(reset, NSPredicate(format: "value == %@", "19 points"))
        reviewWindow(app, named: "P04 Chat appearance")
        dismissChatAppearance(in: app)
        primary(app)
        try focusTranscript()
        XCTAssertEqual(composer.frame.width, min(expanded.width, 600), accuracy: 2)
        XCTAssertEqual(composer.frame.midX, expanded.midX, accuracy: 2)
        XCTAssertGreaterThan(response.frame.height, defaultTextHeight)

        app.terminate()
        app.launch()
        try requireSetup(response.existsOrWait(timeout: 20), "Missing controlled reply")
        primary(app)
        try focusTranscript()
        XCTAssertEqual(composer.frame.width, min(sheet.frame.width - 48, 600), accuracy: 2)
        XCTAssertGreaterThan(response.frame.height, defaultTextHeight)
        closeSheet(app)
        clickToolbarButton(appearance)
        selectSettings("settings-messages-square", in: app)
        XCTAssertTrue(reset.existsOrWait(timeout: 4))
        XCTAssertEqual(reset.value as? String, "19 points")
        captureChat(app.screenshot(), name: "Chat appearance · persisted reading preferences")
        revealSettingsControl(wide, in: settingsWindow(app), paneAnchor: "chat-font-size")
        wide.click()
        revealSettingsControl(reset, in: settingsWindow(app), paneAnchor: "chat-font-size")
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
        XCTAssertLessThanOrEqual(composer.frame.width, 424)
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
    func testLightSystemKeepsLightHeaderThroughFullScreen() async throws {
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
        let wordmark = window.buttons["workspace-recenter"]
        let newSession = window.buttons["workspace-new-session"]
        let newThread = window.buttons["workspace-new-thread"]
        let finder = window.buttons["workspace-find-agent"]
        let settings = window.buttons["workspace-setup"]
        let inbox = window.buttons["orbit-inbox-button"]
        func checkHeader(_ state: String) throws {
            try requireSetup(response.existsOrWait(timeout: 6), "Missing Home reply during " + state)
            assertCenteredNavigation(in: app)
            assertWorkspaceActions(in: app)
            XCTAssertEqual(window.title, "Multplx")
            try requireSetup(newSession.exists && newThread.exists && wordmark.exists, "Missing Home header during " + state)
            XCTAssertFalse(element("workspace-agent-menu", app).exists)
            XCTAssertFalse(window.buttons["workspace-terminal"].exists)
            XCTAssertFalse(window.buttons["workspace-browser"].exists)
            XCTAssertLessThan(inbox.frame.maxX, newSession.frame.minX)
            XCTAssertEqual(newSession.frame.maxX, newThread.frame.minX, accuracy: 2)
            XCTAssertEqual(newThread.frame.maxX, finder.frame.minX, accuracy: 2)
            XCTAssertEqual(newSession.frame.midY, wordmark.frame.midY, accuracy: 2)
            XCTAssertEqual(finder.frame.midY, settings.frame.midY, accuracy: 2)
            XCTAssertFalse(window.toolbars.buttons["workspace-setup"].exists)
            XCTAssertEqual(window.buttons.matching(identifier: "workspace-find-agent").count, 1)
            settings.hover()
            let resting = try XCTUnwrap(NSBitmapImageRep(data: window.screenshot().pngRepresentation))
            finder.hover()
            let shot = window.screenshot()
            captureChat(shot, name: "\(state) · \(appearance) · Search hover")
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
            let bounds = window.frame
            let scale = CGFloat(bitmap.pixelsWide) / bounds.width
            func brightness(_ x: CGFloat, _ y: CGFloat, in image: NSBitmapImageRep? = nil) throws -> CGFloat {
                let point = CGPoint(x: (x - bounds.minX) * scale, y: (y - bounds.minY) * scale)
                return try XCTUnwrap((image ?? bitmap).colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB)).redComponent
            }
            let finderFrame = finder.frame
            let midY = finderFrame.midY
            // Compare the same glyph at rest and under the pointer. A fitted
            // keyboard cue is verified separately by the hosted focus tests.
            func contrastChange(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
                let delta = try brightness(x, y, in: resting) - brightness(x, y)
                return dark ? delta : -delta
            }
            let changes = try (-8...8).flatMap { x in
                try (-8...8).map { y in try contrastChange(finderFrame.midX + CGFloat(x), midY + CGFloat(y)) }
            }.sorted()
            XCTAssertGreaterThan(changes[changes.count - 12], 0.018)
            let gutter = try (-6...6).map { y in
                abs(try contrastChange(finderFrame.minX + 5, midY + CGFloat(y)))
            }.sorted()
            XCTAssertLessThan(gutter[gutter.count / 2], 0.025)
            let emptyX = (inbox.frame.maxX + newSession.frame.minX) / 2
            // Compare a strip of the empty header. Keep isolated stars, reject an opaque rule.
            let samples = try (-15...15).map { y in
                try (-5...5).map { x in try brightness(emptyX + CGFloat(x), midY + CGFloat(y)) }.sorted()[5]
            }
            if dark {
                XCTAssertLessThan(try XCTUnwrap(samples.max()), 0.2)
            } else {
                XCTAssertGreaterThan(try XCTUnwrap(samples.min()), 0.8)
            }
            XCTAssertLessThan(try XCTUnwrap(samples.max()) - XCTUnwrap(samples.min()), 0.04)
        }

        try checkHeader("Windowed")
        draft("Keep through full screen", in: app)
        primary(app)
        checkSheet(app)
        XCTAssertFalse(newSession.exists || newThread.exists || wordmark.exists)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(element("agent-window", app).waitForNonExistence(timeout: 5), "Escape left the transcript open")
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
        let tasksTitle = window.sheets.firstMatch.staticTexts.matching(identifier: "Tasks")
        try requireSetup(tasksTitle.count == 1 && !wordmark.exists, "Expected only the Tasks board header")
        XCTAssertFalse(window.buttons["task-sidebar-toggle"].exists)
        try requireSetup(!newSession.exists && !newThread.exists, "Home actions remained accessible behind Tasks")
        closeSheet(app, "Close tasks")
        try requireSetup(!window.sheets.firstMatch.exists, "Tasks remained open")
        primary(app)
        try requireSetup(response.existsOrWait(timeout: 5), "Missing reply after reopening transcript")
        app.typeKey("2", modifierFlags: .command)
        try requireSetup(element("agent-window", app).waitForNonExistence(timeout: 5), "Graph shortcut left transcript open")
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

    private static let messageCounterKeys = [
        "installed", "down", "outside", "armed", "drag", "up",
        "invalidated", "linked", "committed", "closed", "shown", "hidden"
    ]

    private static func messageCounters(_ data: Data?) -> [String: Int]? {
        guard let data, data.count <= 1024,
              let counts = try? JSONDecoder().decode([String: Int].self, from: data),
              counts.keys.allSatisfy(messageCounterKeys.contains),
              counts.values.allSatisfy({ (0...999_999).contains($0) }) else { return nil }
        return counts
    }

    static func messageCounts(_ data: Data?) -> String {
        guard let counts = messageCounters(data) else { return "unavailable" }
        return messageCounterKeys.map { "\($0)=\(counts[$0] ?? 0)" }.joined(separator: " ")
    }

    @MainActor
    func checkWorkerLink(_ reply: XCUIElement, in app: XCUIApplication) throws {
        // The signed app consumes chat links locally. Only our exact loopback
        // URL increments this counter. No external app or network is involved.
        let port = try fixtureValue("FixturePort")
        try requireSetup(app.launchEnvironment["MX_UI_TEST_LINK_PORT"] == port && ownsForeground(app),
                         "Missing the signed link fixture")
        let file = URL(filePath: try settingsRoot() + "/.host-e2e/message-click.json")
        let before = try XCTUnwrap(Self.messageCounters(try Data(contentsOf: file)))
        try requireSetup(before["linked", default: 0] == 0 && reply.isHittable,
                         "Expected a visible reply with no earlier link activity")
        // The rendered reply is one line, with 'Received: ' followed by
        // the longer linked title. Use a physical click on the link text.
        let link = reply.links.firstMatch
        if link.exists && link.isHittable {
            link.click()
        } else {
            reply.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
        let recorded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            Self.messageCounters(try? Data(contentsOf: file))?["linked"] == 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [recorded], timeout: 5), .completed)
        XCTAssertTrue(ownsForeground(app))
        XCTAssertFalse(app.windows["Multplx"].sheets.firstMatch.exists)
        XCTAssertFalse(element("chat-message-tray", app).exists)
        XCTAssertEqual(reply.value as? String, "Collapsed")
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
    private func chatAppearanceChoice(_ title: String, in app: XCUIApplication) -> XCUIElement {
        chatElement("chat-reading-width", in: element("settings-window", app)).buttons[title]
    }

    @MainActor
    private func dismissChatAppearance(in app: XCUIApplication) {
        closeSheet(app, "Done")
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
        let reduced = element("chat-working-static", app)
        let orchestrator = button("orbit-node-graph:orchestrator", app)
        XCTAssertTrue(orchestrator.label.hasPrefix("Orchestrator,"))
        XCTAssertFalse(orchestrator.label.contains("Working"))
        let finder = button("workspace-find-agent", app)
        finder.hover()
        reviewWindow(app, named: "P26 Idle graph without a focused node")
        let sendControl = button("chat-composer-send", app)
        let sendFrame = sendControl.frame
        // Accessibility may round the same scaled edge differently after a
        // control swap. Keep the tolerance well below one physical pixel.
        func checkFrame(_ actual: CGRect, _ expected: CGRect, line: UInt = #line) {
            XCTAssertEqual(actual.origin.x, expected.origin.x, accuracy: 1e-6, line: line)
            XCTAssertEqual(actual.origin.y, expected.origin.y, accuracy: 1e-6, line: line)
            XCTAssertEqual(actual.width, expected.width, accuracy: 1e-6, line: line)
            XCTAssertEqual(actual.height, expected.height, accuracy: 1e-6, line: line)
        }
        let stop = app.buttons["chat-stop"]
        let composer = element("chat-composer-container", app)
        XCTAssertFalse(activity.exists || reduced.exists || stop.exists)
        send("wait", in: app)
        XCTAssertTrue(message("wait", in: app).existsOrWait(timeout: 5))
        expect(stop, NSPredicate(format: "enabled == true AND label == %@", "Stop turn"))
        checkFrame(stop.frame, sendFrame)
        XCTAssertFalse(sendControl.exists)
        XCTAssertFalse(activity.exists || reduced.exists)
        XCTAssertFalse(app.staticTexts["Accepted"].exists)
        expect(orchestrator, NSPredicate(format: "label CONTAINS %@", "Working"))
        reviewWindow(app, named: "P29 Active graph and Stop")
        // The caption appears on inspection only. VoiceOver retains the
        // identity and working state even when the pointer leaves the graph.
        let workingLabel = orchestrator.label
        orchestrator.hover()
        XCTAssertEqual(orchestrator.label, workingLabel)
        reviewWindow(app, named: "P29 Working orchestrator on hover")
        finder.hover()
        XCTAssertEqual(orchestrator.label, workingLabel)
        XCTAssertTrue(stop.isEnabled)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let indicator = reduceMotion ? reduced : activity
        XCTAssertTrue(indicator.existsOrWait(timeout: 5))
        XCTAssertFalse((reduceMotion ? activity : reduced).exists)
        // The animated element exposes its label even when AXValue is an empty string.
        // Reduce Motion presents static text, which can expose the same words as its value.
        let workingText = "Orchestrator is working"
        expect(indicator, NSPredicate(format: "label == %@ OR value == %@", workingText, workingText))
        XCTAssertLessThan(indicator.frame.maxY, composer.frame.minY)
        XCTAssertEqual(indicator.frame.midX, composer.frame.midX, accuracy: 2)
        XCTAssertFalse(app.staticTexts["Accepted"].exists)
        reviewWindow(app, named: "P41 Orchestrator Chat during a turn")
        let modalStop = stop.frame
        draft("Keep through Timeline", in: app)
        checkFrame(stop.frame, modalStop)
        let timeline = button("agent-tab-timeline", app)
        let header = button("graph-message-recipient", app)
        let headerFrame = header.frame
        timeline.click()
        XCTAssertTrue(timeline.isSelected)
        checkFrame(header.frame, headerFrame)
        XCTAssertEqual(header.value as? String, "To Orchestrator")
        let rows = agentWindow(app).descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-timeline-row-"))
        XCTAssertTrue(rows.firstMatch.existsOrWait(timeout: 5))
        XCTAssertTrue(indicator.waitForNonExistence(timeout: 5))
        XCTAssertFalse(stop.exists || composer.exists)
        button("agent-tab-chat", app).click()
        transcript(app, recipient: "Orchestrator")
        XCTAssertTrue(indicator.existsOrWait(timeout: 5))
        XCTAssertEqual(element("chat-composer", app).value as? String, "Keep through Timeline")
        closeSheet(app)
        XCTAssertTrue(indicator.waitForNonExistence(timeout: 5))
        XCTAssertTrue(stop.isEnabled)
        checkFrame(stop.frame, sendFrame)
        XCTAssertTrue(orchestrator.label.contains("Working"))
        tasks(app)
        XCTAssertFalse(activity.exists || reduced.exists || stop.exists)
        closeSheet(app, "Close tasks")
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing active turn")
        try await peer("finish-wait")
        try received("wait", in: app)
        XCTAssertTrue(indicator.waitForNonExistence(timeout: 5))
        XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
        XCTAssertEqual(button("chat-composer-send", app).frame, modalStop)
        closeSheet(app)
        checkFrame(button("chat-composer-send", app).frame, sendFrame)
        expect(orchestrator, NSPredicate(format: "NOT (label CONTAINS %@)", "Working"))
        XCTAssertFalse(activity.exists || reduced.exists || stop.exists)
        let events = try await observed(["wait"])
        XCTAssertEqual(events.filter { $0.name == "terminal" }.map(\.text), ["completed"])
        XCTAssertFalse(events.contains { $0.name == "turn/interrupt" })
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
        let current = sheet.buttons["history-row-main"]
        try requireSetup(current.existsOrWait(timeout: 5) && current.isSelected, "Missing current workspace session")
        XCTAssertTrue(element("workspace-session-history", app).exists)
        XCTAssertEqual(sheet.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "history-row-")).count, 1)
        XCTAssertFalse(sheet.buttons["history-browse"].exists)
        XCTAssertFalse(sheet.buttons["history-open"].exists)
        XCTAssertFalse(sheet.buttons["history-import-open"].exists)
        XCTAssertFalse(sheet.textFields["Search conversations"].exists)
        XCTAssertFalse(sheet.staticTexts["Conversations"].exists)
        current.click()
        try requireSetup(sheet.waitForNonExistence(timeout: 5), "Current session did not close History")
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "main draft"))
        // Search for the worker inside this session, independently of History.
        app.typeKey("f", modifierFlags: .command)
        let search = app.textFields["orbit-agent-search"]
        try requireSetup(search.existsOrWait(timeout: 5), "Missing agent search")
        search.click()
        search.typeText("no matching words")
        XCTAssertTrue(app.staticTexts["No matching agents"].existsOrWait(timeout: 5))
        search.typeKey("a", modifierFlags: .command)
        search.typeText("WRITER")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        transcript(app, recipient: "Writer")
        try received("private note", in: app)
        expect(element("worker-composer", app), NSPredicate(format: "value == %@", "worker draft"))
        closeSheet(app)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "main draft"))
        let events = try await observed([assignment("private note", name: "Writer"), "private note"])
        let worker = try XCTUnwrap(events.first { $0.name == "input" && $0.text == "private note" })
        assertPredictionLoad(events, worker: worker.session)
        XCTAssertEqual(events.filter { $0.name == "turn/start" }.count, 2)
        XCTAssertFalse(events.contains { $0.name == "turn/interrupt" })
    }

    @MainActor @objc
    func testFindAgentKeepsPrimaryDraftAndProvidesWorkspaceActions() async throws {
        let app = try await launch(connectedChat: true)
        send("delegate", in: app)
        try await waitForEvent("input", count: 3)
        draft("Keep this draft", in: app)
        let finder = button("workspace-find-agent", app)
        XCTAssertEqual(finder.frame.width, 36, accuracy: 2)
        let search = app.textFields["orbit-agent-search"]
        func typeInSearch(_ query: String) throws {
            // Never target the field, click it or press Tab. The first
            // keystroke must go to the new search instead of the Home draft.
            try requireSetup(ownsForeground(app), "The signed fixture lost focus before typing")
            app.typeText(query)
            try requireSetup(search.existsOrWait(timeout: 5) && search.value as? String == query,
                             "Search did not receive the complete query on opening")
        }
        try requireSetup(ownsForeground(app), "The signed fixture lost focus before Search")
        app.typeKey("f", modifierFlags: .command)
        try typeInSearch("no matching words")
        XCTAssertTrue(app.staticTexts["No matching agents"].existsOrWait(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(search.waitForNonExistence(timeout: 5), "Escape did not close Search")
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Keep this draft"))
        let nodes = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "orbit-node-"))
        let nested = nodes.matching(NSPredicate(format: "label BEGINSWITH %@", "leaf,")).element
        let scope = nodes.matching(NSPredicate(format: "label BEGINSWITH %@", "scope,")).element
        XCTAssertTrue(nested.existsOrWait(timeout: 5))
        reviewWindow(app, named: "P26 Graph with delegated branch")
        XCTAssertTrue(nested.label.contains("Reports to scope"))
        finder.click()
        try typeInSearch("scope")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        transcript(app, recipient: "scope")
        closeSheet(app)
        XCTAssertTrue(scope.existsOrWait(timeout: 5))
        XCTAssertTrue(nested.existsOrWait(timeout: 5))
        nested.hover()
        let frozen = nested.frame
        XCTAssertTrue(nested.label.contains("Reports to scope"))
        reviewWindow(app, named: "P26 Worker on hover after opening the parent chat")
        XCTAssertEqual(nested.frame, frozen)
        nested.click()
        transcript(app, recipient: "leaf")
        XCTAssertFalse(element("chat-activity", app).exists)
        XCTAssertFalse(element("chat-working-static", app).exists)
        button("graph-message-recipient", app).click()
        let visibility = button("agent-toolbar-visibility", app)
        expect(visibility, NSPredicate(format: "enabled == true AND label == %@", "Hide from graph"))
        visibility.click()
        expect(visibility, NSPredicate(format: "enabled == true AND label == %@", "Restore to graph"))
        XCTAssertFalse(button("Center this agent", app).isEnabled)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(visibility.waitForNonExistence(timeout: 5))
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        closeSheet(app)
        XCTAssertTrue(nested.waitForNonExistence(timeout: 5))
        XCTAssertTrue(scope.exists)
        finder.click()
        try typeInSearch("Hidden from graph")
        let hidden = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "orbit-open-", "leaf")).element
        try requireSetup(hidden.existsOrWait(timeout: 5), "A hidden worker must remain reachable")
        reviewWindow(app, named: "P30 Hidden agent in search")
        hidden.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).click()
        transcript(app, recipient: "leaf")
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        // Opening a hidden result must not restore it or disturb its active turn.
        button("graph-message-recipient", app).click()
        expect(visibility, NSPredicate(format: "enabled == true AND label == %@", "Restore to graph"))
        visibility.click()
        expect(visibility, NSPredicate(format: "enabled == true AND label == %@", "Hide from graph"))
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(visibility.waitForNonExistence(timeout: 5))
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
    func testPromptSuggestionFollowsMainAcrossGraphAndChatWithoutSending() async throws {
        let app = try await launch(connectedChat: true)
        let request = "suggestion fixture"
        let expected = "Which checks should I run next?"
        send(request, in: app)
        let hint = element("composer-insert-suggestion", app)
        try requireSetup(hint.existsOrWait(timeout: 15), "No Tab hint on Home")
        let editor = element("chat-composer", app)
        editor.click()
        editor.typeKey(XCUIKeyboardKey.tab.rawValue, modifierFlags: [])
        expect(editor, NSPredicate(format: "value == %@", expected))
        XCTAssertTrue(hint.waitForNonExistence(timeout: 4))
        reviewWindow(app, named: "Graph suggestion accepted")
        editor.typeKey("z", modifierFlags: .command)
        let restored = hint.existsOrWait(timeout: 4)
        reviewWindow(app, named: "Graph after Command Z")
        try requireSetup(restored, "Undo did not restore the graph suggestion")
        editor.typeKey("z", modifierFlags: [.command, .shift])
        expect(editor, NSPredicate(format: "value == %@", expected))
        reviewWindow(app, named: "Graph after Redo")
        editor.typeKey("a", modifierFlags: .command)
        editor.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        try requireSetup(hint.existsOrWait(timeout: 5), "Clearing the draft lost the suggestion")

        primary(app)
        let chatEditor = element("chat-composer", app)
        try requireSetup(hint.existsOrWait(timeout: 5), "No hint in the same chat")
        chatEditor.click()
        chatEditor.typeText("x")
        expect(chatEditor, NSPredicate(format: "value == %@", "x"))
        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        let undo = edit.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Undo'")).firstMatch
        try requireSetup(undo.existsOrWait(timeout: 4) && undo.isEnabled, "Edit > Undo unavailable after typing")
        undo.click()
        try requireSetup(hint.existsOrWait(timeout: 4), "Undo did not clear typed text in chat")
        chatEditor.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: [])
        expect(chatEditor, NSPredicate(format: "value == %@", expected))
        chatEditor.typeKey("z", modifierFlags: .command)
        try requireSetup(hint.existsOrWait(timeout: 4), "Undo did not restore the chat suggestion")
        reviewWindow(app, named: "Chat after Command Z")
        let events = try await observed([request])
        XCTAssertEqual(events.filter { $0.name == "thread/sample" }.count, 1)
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
    func testIndividualThreadsStayIndependentAcrossHomeSidebarAndRelaunch() async throws {
        let app = try await launch(connectedChat: true, profile: "preferences")
        let mainDraft = "Keep the release checklist here"
        let plan = "Plan the launch"
        let planTitle = "Launch plan"
        let notes = "Draft release notes"
        let notesTitle = "Release notes draft"
        let editor = element("worker-composer", app)
        let model = app.buttons["worker-composer-model"]
        let usage = app.buttons["worker-composer-context"]
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "agent-thread-"))
        // Retain identity across the first message's title change. Long, owner-qualified
        // keys need an explicit predicate rather than the identifier subscript.
        func control(_ prefix: String, _ key: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier == %@", prefix + key)).element
        }
        func newThread(_ title: String, typing text: String) throws -> String {
            transcript(app, recipient: title)
            let row = rows.matching(NSPredicate(format: "label == %@", title)).element
            try requireSetup(row.existsOrWait(timeout: 5) && row.isSelected, "New thread was not selected")
            expect(row, NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "Individual thread", "Draft"))
            XCTAssertFalse(app.buttons["agent-side-chat-open"].exists)
            XCTAssertFalse(element("chat-message-details", app).exists)
            expect(editor, NSPredicate(format: "value == %@", ""))
            expect(model, NSPredicate(format: "value == %@ AND enabled == true", "fixture"))
            expect(usage, NSPredicate(format: "value == %@", "Unavailable"))
            let key = String(row.identifier.dropFirst("agent-thread-".count))
            // Target the app so clicking the editor cannot hide a lost focus transition.
            try requireSetup(ownsForeground(app), "Lost focus before typing in a new thread")
            app.typeText(text)
            expect(editor, NSPredicate(format: "value == %@", text))
            return key
        }

        draft(mainDraft, in: app)
        let add = button("workspace-new-thread", app)
        XCTAssertEqual(add.label, "New Thread")
        XCTAssertTrue(add.isHittable)
        XCTAssertGreaterThan(add.frame.minX, button("orbit-inbox-button", app).frame.maxX)
        add.click()
        let first = try newThread("Thread 1", typing: plan)
        model.click()
        button("models-choice-codex-compact", app).click()
        button("models-effort", app).click()
        button("models-effort-low", app).click()
        button("models-save", app).click()
        expect(model, NSPredicate(format: "value == %@ AND enabled == true", "compact"))
        expect(editor, NSPredicate(format: "value == %@", plan))
        let launches = ["thread/start", "thread/resume", "thread/sample", "turn/start", "turn/interrupt"]
        let idle = try await observed([])
        XCTAssertFalse(idle.contains { launches.contains($0.name) })
        reviewWindow(app, named: "New individual thread with model and unsent prompt")
        button("worker-composer-send", app).click()
        expect(control("agent-thread-", first), NSPredicate(format: "label == %@", planTitle))
        try received(plan, in: app)
        XCTAssertTrue(button("agent-side-chat-open", app).isHittable)
        expect(control("agent-thread-", first), NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "Individual thread", "Worker"))
        expect(usage, NSPredicate(format: "value == %@", "25% used · 75% available"))
        draft("Include a timeline", in: app, worker: true)
        try await waitForEvent("sample-replied")
        let before = try await observed([plan])
        let planSession = try XCTUnwrap(before.first { $0.name == "input" }?.session)
        assertPredictionLoad(before, worker: planSession)

        let create = button("agent-threads-new-thread", app)
        XCTAssertEqual(create.label, "New Thread")
        XCTAssertTrue(create.isHittable && button("agent-threads-new", app).isHittable)
        create.click()
        let second = try newThread("Thread 2", typing: "@Launch")
        XCTAssertNotEqual(first, second)
        let suggestion = button("composer-chat-" + planTitle, app)
        XCTAssertTrue(suggestion.label.contains("Current"))
        try requireSetup(ownsForeground(app), "Lost focus before dismissing thread references")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(suggestion.waitForNonExistence(timeout: 5))
        let after = try await observed([plan])
        XCTAssertEqual(before.filter { launches.contains($0.name) }, after.filter { launches.contains($0.name) })
        send(notes, in: app, worker: true)
        expect(control("agent-thread-", second), NSPredicate(format: "label == %@", notesTitle))
        try received(notes, in: app)
        XCTAssertTrue(button("agent-side-chat-open", app).isHittable)
        draft("Mention the beta", in: app, worker: true)
        try await waitForEvent("sample-replied", count: 2)
        let events = try await observed([plan, notes])
        let notesSession = try XCTUnwrap(events.last { $0.name == "input" }?.session)
        XCTAssertNotEqual(planSession, notesSession)
        assertPredictionLoad(Array(events.dropFirst(after.count)), worker: notesSession)
        let log = try await fixtureRequest("events")
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: log) as? [[String: Any]])
        let choices = records.filter { $0["event"] as? String == "selection" }
        XCTAssertEqual(choices.count, 2)
        let selected = try XCTUnwrap(choices.first?["data"] as? [Any])
        XCTAssertEqual(selected.prefix(2).compactMap { $0 as? String }, ["compact", "low"])
        let original = try XCTUnwrap(choices.last?["data"] as? [Any])
        XCTAssertEqual(original.first as? String, "fixture")

        let head = button("agent-thread-graph:orchestrator", app)
        head.click()
        transcript(app, recipient: "Orchestrator")
        XCTAssertTrue(head.isSelected)
        XCTAssertFalse(element("chat-message-details", app).exists)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", mainDraft))
        XCTAssertEqual(button("chat-composer-model", app).value as? String, "fixture")
        XCTAssertEqual(button("chat-composer-context", app).value as? String, "Unavailable")
        closeSheet(app)

        func checkGraph() throws {
            for (key, title) in [(first, planTitle), (second, notesTitle)] {
                let node = control("orbit-node-", key)
                try requireSetup(node.existsOrWait(timeout: 10), "Missing individual thread on Home")
                XCTAssertTrue(node.label.hasPrefix(title))
                XCTAssertTrue(node.label.contains("Individual thread"))
                XCTAssertFalse(node.label.contains("Reports to"))
            }
            XCTAssertTrue(app.buttons["orbit-node-graph:orchestrator"].exists)
        }
        try checkGraph()
        reviewWindow(app, named: "Home with two independent threads")
        app.terminate()
        app.launch()
        try checkGraph()
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", mainDraft))
        let home = try await observed([plan, notes])
        XCTAssertEqual(home.filter { launches.contains($0.name) }, events.filter { launches.contains($0.name) })

        // Predictions live in memory. After relaunch only the opened thread
        // may load its saved reply for one sample, without replaying a turn.
        func reopened(_ session: String, since previous: [Event]) async throws -> [Event] {
            let replies = previous.filter { $0.name == "sample-replied" }.count
            try await waitForEvent("sample-replied", count: replies + 1)
            let current = try await observed([plan, notes])
            let added = Array(current.dropFirst(previous.count))
            XCTAssertEqual(added.filter { launches.contains($0.name) }.map(\.name), ["thread/resume", "thread/sample"])
            assertPredictionLoad(added, worker: session)
            return current
        }

        let node = control("orbit-node-", first)
        node.hover()
        node.click()
        transcript(app, recipient: planTitle)
        XCTAssertTrue(control("agent-thread-", first).isSelected)
        try received(plan, in: app)
        XCTAssertFalse(message("Received: " + notes, in: app).exists)
        expect(editor, NSPredicate(format: "value == %@", "Include a timeline"))
        XCTAssertEqual(model.value as? String, "compact")
        XCTAssertEqual(button("worker-composer-effort", app).value as? String, "Low")
        reviewWindow(app, named: "Reopened individual thread with its conversation and draft")
        let firstOpen = try await reopened(planSession, since: home)
        control("agent-thread-", second).click()
        transcript(app, recipient: notesTitle)
        XCTAssertTrue(control("agent-thread-", second).isSelected)
        try received(notes, in: app)
        XCTAssertFalse(message("Received: " + plan, in: app).exists)
        expect(editor, NSPredicate(format: "value == %@", "Mention the beta"))
        XCTAssertEqual(model.value as? String, "fixture")
        let secondOpen = try await reopened(notesSession, since: firstOpen)
        XCTAssertEqual(secondOpen.filter { $0.name == "sample-replied" }.map(\.session),
                       [planSession, notesSession, planSession, notesSession])
    }

    @MainActor @objc
    func testIndividualThreadDelegatesInItsOwnBranch() async throws {
        let app = try await launch(connectedChat: true, profile: "preferences")
        let review = "coordinate a review"
        let mainRequest = assignment(review, name: "Lead")
        try createTask(review, name: "Lead", in: app, role: "Coordinator")
        try await waitForEvent("terminal", count: 2)
        draft("Main checklist", in: app)
        button("workspace-new-thread", app).click()
        transcript(app, recipient: "Thread 1")
        let opening = "Plan the launch"
        let title = "Launch plan"
        send(opening, in: app, worker: true)
        try received(opening, in: app)
        transcript(app, recipient: title)
        try await waitForEvent("terminal", count: 3)
        try await observed([mainRequest, review, opening])

        let brief = "private note"
        let request = assignment(brief, name: "Writer")
        send(request, in: app, worker: true)
        try received(request, in: app)
        try await waitForEvent("terminal", count: 5)
        let expected = [mainRequest, review, opening, request, brief]
        let events = try await observed(expected)
        let sessions = events.filter { $0.name == "input" }.map(\.session)
        // Main, Lead, individual thread and Writer each have a provider session.
        try requireSetup(sessions.count == expected.count, "Missing provider session")
        XCTAssertEqual(Set(sessions).count, 4)
        XCTAssertEqual(sessions[2], sessions[3])

        func row(_ name: String) throws -> XCUIElement {
            let thread = app.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND label == %@", "agent-thread-", name)).element
            try requireSetup(thread.existsOrWait(timeout: 5), "Missing thread " + name)
            return thread
        }
        let owner = try row(title)
        let writer = try row("Writer")
        XCTAssertTrue(owner.isSelected)
        XCTAssertLessThan(owner.frame.midY, writer.frame.midY)
        XCTAssertFalse(message("Received: " + brief, in: app).exists)
        reviewWindow(app, named: "Individual thread and its delegated worker")
        writer.click()
        transcript(app, recipient: "Writer")
        try received(brief, in: app)
        XCTAssertFalse(message("Received: " + opening, in: app).exists)
        let lead = try row("Lead")
        let head = button("agent-thread-graph:orchestrator", app)
        head.click()
        transcript(app, recipient: "Orchestrator")
        try received(mainRequest, in: app)
        XCTAssertFalse(message(request, in: app).exists)
        XCTAssertFalse(message("Received: " + brief, in: app).exists)
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Main checklist"))

        // Match the exact sidebar identities on Home, including the two parents.
        let branches: [(String, String, String?)] = [
            (owner.identifier, title, nil), (writer.identifier, "Writer", title),
            (lead.identifier, "Lead", "Orchestrator")
        ]
        closeSheet(app)
        for (id, name, parent) in branches {
            let key = id.dropFirst("agent-thread-".count)
            let node = app.buttons.matching(NSPredicate(format: "identifier == %@", "orbit-node-" + key)).element
            try requireSetup(node.existsOrWait(timeout: 8), "Missing graph node " + name)
            XCTAssertTrue(node.label.hasPrefix(name + ","))
            if let parent { XCTAssertTrue(node.label.hasSuffix("Reports to " + parent)) }
            else { XCTAssertFalse(node.label.contains("Reports to")) }
        }
        reviewWindow(app, named: "Separate delegated branches on Home")
        try await observed(expected)
    }

    @MainActor @objc
    func testTasksAreDelegatedFromChatWithoutManualCreationRoutes() async throws {
        let app = try await launch(connectedChat: true)
        func assertNoCreationForm() {
            let controls = app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier BEGINSWITH %@", "taskCreation."))
            XCTAssertFalse(controls.firstMatch.exists)
            XCTAssertFalse(app.buttons["New task"].exists)
            XCTAssertFalse(app.buttons["New Task"].exists)
        }
        send("hello", in: app)
        try received("hello", in: app)
        draft("delegate", in: app)
        tasks(app)
        XCTAssertTrue(app.staticTexts["No active tasks"].existsOrWait(timeout: 5))
        let cards = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "task-row-"))
        XCTAssertEqual(cards.count, 0)
        assertNoCreationForm()
        closeSheet(app, "Close tasks")
        primary(app)
        button("graph-message-recipient", app).click()
        let taskTab = button("agent-tab-tasks", app)
        XCTAssertFalse(app.buttons["agent-tab-activity"].exists)
        XCTAssertFalse(app.buttons["agent-tab-details"].exists)
        XCTAssertFalse(app.buttons["agent-tab-results"].exists)
        XCTAssertFalse(app.buttons["agent-tab-browser"].exists)
        XCTAssertTrue(button("agent-tab-files", app).isEnabled)
        taskTab.click()
        XCTAssertTrue(app.popovers.firstMatch.waitForNonExistence(timeout: 5))
        assertNoCreationForm()
        XCTAssertFalse(app.buttons["Details"].exists)
        button("agent-tab-chat", app).click()
        transcript(app, recipient: "Orchestrator")
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "delegate"))
        try await observed(["hello"])
        button("chat-composer-send", app).click()
        try await waitForEvent("input", count: 4)
        closeSheet(app)
        tasks(app)
        let leaf = cards.matching(NSPredicate(format: "label == %@", "leaf")).element
        try requireSetup(leaf.existsOrWait(timeout: 8), "Delegated task did not reach Tasks")
        let delegated = cards.allElementsBoundByIndex
        XCTAssertEqual(delegated.map(\.label).sorted(), ["leaf", "scope"])
        XCTAssertEqual(Set(delegated.map(\.identifier)).count, 2)
        // Carry the exact board identities through to the tree, including the
        // leaf's owner. A same-named button in the right panel cannot satisfy this.
        func thread(_ name: String) throws -> XCUIElement {
            let key = try XCTUnwrap(delegated.first { $0.label == name }).identifier.dropFirst("task-row-".count)
            // Owner-qualified task keys can exceed XCTest's identifier subscript limit.
            return app.buttons.matching(NSPredicate(format: "identifier == %@", "agent-thread-" + key)).element
        }
        let coordinator = try thread("scope")
        let worker = try thread("leaf")
        assertNoCreationForm()
        if !leaf.isSelected { leaf.click() }
        try taskChatButton(for: leaf, model: "Codex, fixture", in: app).click()
        transcript(app, recipient: "leaf")
        let timeline = button("agent-tab-timeline", app)
        timeline.click()
        XCTAssertTrue(timeline.isSelected)
        let rows = agentWindow(app).descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "agent-timeline-row-"))
        XCTAssertTrue(rows.firstMatch.existsOrWait(timeout: 8))
        expect(element("graph-message-recipient", app), NSPredicate(format: "value == %@", "To leaf"))
        reviewWindow(app, named: "P40 Delegated worker Timeline")
        let head = button("agent-thread-graph:orchestrator", app)
        XCTAssertTrue(button("agent-threads-tree", app).isSelected)
        try requireSetup(worker.existsOrWait(timeout: 5) && coordinator.exists, "Missing nested threads")
        XCTAssertTrue(worker.isSelected)
        XCTAssertLessThan(head.frame.maxY, coordinator.frame.midY)
        XCTAssertLessThan(coordinator.frame.maxY, worker.frame.midY)
        expect(head, NSPredicate(format: "value CONTAINS %@", "Head orchestrator"))
        expect(coordinator, NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@ AND value CONTAINS %@",
                                        "Sub-orchestrator", "Codex", "fixture"))
        button("agent-threads-status", app).click()
        let working = button("agent-threads-group-working", app)
        XCTAssertTrue(button("agent-threads-status", app).isSelected)
        XCTAssertTrue(worker.isSelected && timeline.isSelected)
        working.click()
        try requireSetup(worker.waitForNonExistence(timeout: 5), "Collapsed group still exposes its worker")
        XCTAssertTrue(head.isHittable && timeline.isSelected)
        working.click()
        try requireSetup(worker.existsOrWait(timeout: 5) && worker.isSelected, "Expanded group lost selection")
        let search = button("agent-threads-search", app)
        let query = element("agent-threads-query", app)
        func filterThreads() throws {
            try requireSetup(search.isHittable && ownsForeground(app), "Thread search unavailable")
            search.click()
            try requireSetup(ownsForeground(app), "The signed fixture lost focus before search")
            // Typing through the application catches an unfocused search field.
            // Clicking or typing through the field would give it focus.
            app.typeText("leaf")
            try requireSetup(query.existsOrWait(timeout: 5) && query.value as? String == "leaf",
                             "Thread search did not receive the complete query on opening")
        }
        try filterThreads()
        try requireSetup(working.waitForNonExistence(timeout: 5) && worker.isSelected, "Search did not filter the group")
        XCTAssertTrue(timeline.isSelected)
        search.click()
        try requireSetup(working.existsOrWait(timeout: 5) && worker.isSelected, "Search lost grouped selection")
        button("agent-threads-tree", app).click()
        button("agent-tab-chat", app).click()
        draft("Leaf notes", in: app, worker: true)
        try filterThreads()
        let workerDraft = element("worker-composer", app)
        expect(workerDraft, NSPredicate(format: "value == %@", "Leaf notes"))
        try requireSetup(ownsForeground(app), "The signed fixture lost focus before Escape")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(query.waitForNonExistence(timeout: 5) && coordinator.existsOrWait(timeout: 5)
                         && worker.isSelected, "Escape did not restore the selected worker in the tree")
        expect(workerDraft, NSPredicate(format: "value == %@", "Leaf notes"))

        func switchTo(_ target: XCUIElement, _ name: String, expecting text: String) throws {
            try requireSetup(target.isHittable && ownsForeground(app), "Thread is unavailable")
            target.click()
            transcript(app, recipient: name)
            XCTAssertTrue(target.isSelected)
            XCTAssertTrue(button("agent-side-chat-open", app).isHittable)
            let editor = element(name == "Orchestrator" ? "chat-composer" : "worker-composer", app)
            expect(editor, NSPredicate(format: "value == %@", text))
        }
        try switchTo(coordinator, "scope", expecting: "")
        draft("Scope notes", in: app, worker: true)
        try switchTo(head, "Orchestrator", expecting: "")
        draft("Main notes", in: app)
        try switchTo(worker, "leaf", expecting: "Leaf notes")
        try switchTo(coordinator, "scope", expecting: "Scope notes")
        try switchTo(head, "Orchestrator", expecting: "Main notes")
        try await observed(["hello", "delegate", "coordinate", "investigate"])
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
            checkSettingsWindow(app)
            for action in ["settings-models", "settings-messages-square"] {
                selectSettings(action, in: app)
            }
            closeSheet(app, "Done")
            XCTAssertEqual(editor.value as? String, "Keep\nthis draft")
        }
    }
}

extension ChatUITests {
    @MainActor @objc
    func testSideChatLeavesTheFirstTurnRunningAndOnlyAddsAnAnswerToTheDraft() async throws {
        let app = try await launch(connectedChat: true)
        // At 80% zoom, 884 window points give both panels room to dock
        // and resize without reaching a limit on a 1024-point desktop.
        let window = app.windows["Multplx"]
        try requireSetup(ownsForeground(app), "Lost focus before resizing the workspace")
        app.typeKey("0", modifierFlags: .command)
        if abs(window.frame.width - 884) > 2 { resizeWorkspace(window: window, toWidth: 884) }
        let scale: CGFloat = 0.8
        app.typeKey("-", modifierFlags: .command)
        app.typeKey("-", modifierFlags: .command)
        let open = app.buttons["agent-side-chat-open"]
        let panel = element("side-chat-pane", app)
        let side = app.textViews["side-chat-composer"]
        let editor = element("chat-composer", app)
        let note = "Keep this private note"
        let question = "Why now?"
        XCTAssertFalse(open.exists || panel.exists)
        send("wait", in: app)
        primary(app)
        try requireSetup(button("chat-stop", app).isEnabled, "Missing busy source")
        draft(note, in: app)
        let rail = element("agent-thread-rail", app)
        let divider = element("agent-rail-divider", app)
        func resize(_ pane: XCUIElement, by delta: CGFloat, using input: () -> Void) throws {
            try requireSetup(ownsForeground(app) && pane.exists && divider.exists, "Missing docked panel or divider")
            let before = pane.frame
            let edge = divider.frame.midX
            input()
            let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                abs(pane.frame.width - before.width - delta) <= 2
            }, object: nil)
            let result = XCTWaiter.wait(for: [moved], timeout: 5)
            try requireSetup(result == .completed,
                             "Expected width change \(delta), got \(pane.frame.width - before.width) for \(pane.identifier)")
            XCTAssertEqual(pane.frame.maxX, before.maxX, accuracy: 2)
            XCTAssertEqual(divider.frame.midX, edge - delta, accuracy: 2)
        }
        func drag(_ pane: XCUIElement, by delta: CGFloat) throws {
            try resize(pane, by: delta) {
                let handle = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                handle.click(forDuration: 0.2, thenDragTo: handle.withOffset(CGVector(dx: -delta, dy: 0)))
            }
        }
        func arrows(_ pane: XCUIElement) throws {
            try resize(pane, by: -16 * scale) {
                app.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: [])
            }
            try resize(pane, by: 16 * scale) {
                app.typeKey(XCUIKeyboardKey.leftArrow.rawValue, modifierFlags: [])
            }
        }

        try requireSetup(rail.existsOrWait(timeout: 5) && divider.exists, "Missing Tasks and Git")
        try drag(rail, by: 20 * scale)
        try arrows(rail)
        try drag(rail, by: -10 * scale)
        let originalWidth = rail.frame.width
        button("agent-side-chat-open", app).click()
        try requireSetup(side.existsOrWait(timeout: 5) && side.isEnabled &&
                         side.wait(for: \.isHittable, toEqual: true, timeout: 5), "Missing side composer")
        XCTAssertFalse(rail.exists)
        try await observed(["wait"])

        try drag(panel, by: -50 * scale)
        XCTAssertTrue(panel.frame.contains(side.frame))
        try drag(panel, by: 50 * scale)
        XCTAssertTrue(panel.frame.contains(side.frame))
        try arrows(panel)
        XCTAssertTrue(side.isHittable && panel.frame.contains(side.frame))
        reviewWindow(app, named: "Side Chat during the first turn")

        // Do not click the editor first. Escape from the focused divider
        // must dismiss only Side Chat and restore the resized task rail.
        try requireSetup(ownsForeground(app), "Lost focus before divider Escape")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        try requireSetup(panel.waitForNonExistence(timeout: 5) && rail.existsOrWait(timeout: 5),
                         "Divider Escape did not restore Tasks and Git")
        XCTAssertEqual(rail.frame.width, originalWidth, accuracy: 2)
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        XCTAssertEqual(editor.value as? String, note)
        open.click()
        try requireSetup(side.wait(for: \.isHittable, toEqual: true, timeout: 5), "Side editor did not reopen")
        side.click()
        try requireSetup(ownsForeground(app), "Lost focus after clicking the resized editor")
        app.typeText(question)
        expect(side, NSPredicate(format: "value == %@", question))
        XCTAssertEqual(editor.value as? String, note)
        let sendQuestion = button("side-chat-send", app)
        expect(sendQuestion, NSPredicate(format: "enabled == true"))
        sendQuestion.click()
        let add = app.buttons["side-chat-add"]
        try requireSetup(add.existsOrWait(timeout: 20) && add.isEnabled, "Missing side answer")
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        XCTAssertEqual(editor.value as? String, note)
        button("side-chat-close", app).click()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        try requireSetup(rail.existsOrWait(timeout: 5), "Task rail did not return after closing Side Chat")
        XCTAssertEqual(rail.frame.width, originalWidth, accuracy: 2)
        XCTAssertFalse(message(question, in: app).exists)
        XCTAssertFalse(message("Received: " + question, in: app).exists)
        XCTAssertEqual(editor.value as? String, note)
        open.click()
        try requireSetup(add.existsOrWait(timeout: 5), "Used side conversation did not reopen")
        button("side-chat-new", app).click()
        XCTAssertTrue(add.waitForNonExistence(timeout: 5))
        XCTAssertTrue(element("side-chat-history", app).exists)
        XCTAssertEqual(side.value as? String, "")
        button("side-chat-close", app).click()
        open.click()
        try requireSetup(add.existsOrWait(timeout: 5), "Unused side conversation replaced the saved conversation")
        add.click()
        expect(editor, NSPredicate(format: "value BEGINSWITH %@ AND value CONTAINS %@", note, "Received: " + question))
        XCTAssertTrue(button("chat-stop", app).isEnabled)
        if panel.exists { button("side-chat-close", app).click() }
        closeSheet(app)
        XCTAssertFalse(open.exists || panel.exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "orbit-node-")).count, 1)
        tasks(app)
        XCTAssertTrue(app.staticTexts["No active tasks"].existsOrWait(timeout: 5))
        closeSheet(app, "Close tasks")
        try await peer("finish-wait")
        try received("wait", in: app)
        XCTAssertTrue((editor.value as? String)?.contains("Received: " + question) == true)
        let events = try await peer()
        XCTAssertFalse(events.contains { ["turn/steer", "turn/interrupt"].contains($0.name) })
        let inputs = events.filter { $0.name == "input" }
        XCTAssertEqual(inputs.count, 2)
        XCTAssertEqual(inputs.first?.text, "wait")
        XCTAssertNotEqual(inputs.first?.session, inputs.last?.session)
        let envelope = try XCTUnwrap(inputs.last?.text)
        XCTAssertFalse(envelope.contains(note))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(envelope.utf8)) as? [String: Any])
        XCTAssertEqual(body["question"] as? String, question)
    }

    @MainActor @objc
    func testAskInSideChatQuotesOnlyTheSelectionInNarrowZoomedChat() async throws {
        let app = try await launch(connectedChat: true)
        let prompt = "Explain orchard timing"
        send(prompt, in: app)
        try received(prompt, in: app)
        XCTAssertFalse(element("chat-answer-text", app).exists)
        resizeWorkspace(window: app.windows["Multplx"], toWidth: 850)
        app.typeKey("=", modifierFlags: .command)
        primary(app)
        draft("Leave this draft alone", in: app)
        let answer = element("chat-answer-text", app)
        try requireSetup(answer.existsOrWait(timeout: 5), "No selectable response")
        // Double-click the first word of the synthetic reply, “Received”.
        answer.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 18, dy: 10)).doubleClick()
        let ask = try requireMessageAction("chat-selection-ask", in: app)
        XCTAssertEqual(ask.label, "Ask in Side Chat")
        ask.click()
        let side = app.textViews["side-chat-composer"]
        expect(side, NSPredicate(format: "value CONTAINS %@ AND NOT (value CONTAINS %@)", "Received", "orchard"))
        try requireSetup(side.wait(for: \.isHittable, toEqual: true, timeout: 5) && side.isEnabled,
                         "Quoted side editor is not reachable")
        XCTAssertTrue(agentWindow(app).frame.contains(side.frame))
        XCTAssertTrue(element("side-chat-pane", app).frame.contains(side.frame))
        XCTAssertFalse(element("chat-message-tray", app).exists)
        let quote = try XCTUnwrap(side.value as? String)
        side.click()
        try requireSetup(ownsForeground(app), "Lost focus after clicking the quoted editor")
        app.typeKey(XCUIKeyboardKey.downArrow.rawValue, modifierFlags: .command)
        app.typeText("Why?")
        expect(side, NSPredicate(format: "value == %@", quote + "Why?"))
        reviewWindow(app, named: "Unsent selection in narrow Side Chat")
        button("side-chat-close", app).click()
        XCTAssertTrue(side.waitForNonExistence(timeout: 5))
        transcript(app, recipient: "Orchestrator")
        // The text view has focus after selection. The shortcut must use that
        // new range, even with another unsent side question in history.
        answer.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 18, dy: 10)).doubleClick()
        try requireSetup(ownsForeground(app), "Lost focus before selecting the reply")
        app.typeKey("a", modifierFlags: .command)
        _ = try requireMessageAction("chat-selection-ask", in: app)
        app.typeKey("s", modifierFlags: [.shift, .command])
        expect(side, NSPredicate(format: "value CONTAINS %@", "Received: " + prompt))
        // A shortcut must focus the new draft without an editor click.
        let reply = try XCTUnwrap(side.value as? String)
        try requireSetup(ownsForeground(app), "Lost focus after quoting with the keyboard")
        app.typeText("When?")
        expect(side, NSPredicate(format: "value == %@", reply + "When?"))
        button("side-chat-close", app).click()
        XCTAssertTrue(side.waitForNonExistence(timeout: 5))
        expect(element("chat-composer", app), NSPredicate(format: "value == %@", "Leave this draft alone"))
        try await observed([prompt])
    }
}
