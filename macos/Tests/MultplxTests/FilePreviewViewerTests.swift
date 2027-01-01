import ScrollChrome
import SwiftUI
import Testing
import WebKit
@testable import Multplx

@MainActor
struct FilePreviewViewerTests {
    private func document(_ name: String, text: String? = nil) throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let file = root.appending(path: name)
        try text?.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    @Test func accessibleLinksUseTheOriginalDocumentAndRestoreItOnBack() async throws {
        let plan = try document("Plan.md", text: """
        # Rollout checklist

        Read the [Notes.txt](Notes.txt) before shipping.

        [Open the platform guide](Board.md)
        """)
        defer { try? FileManager.default.removeItem(at: plan.deletingLastPathComponent()) }
        let notes = plan.deletingLastPathComponent().appending(path: "Notes.txt")
        try "Review finished".write(to: notes, atomically: true, encoding: .utf8)
        let navigation = FilePreviewNavigation()
        navigation.open(.init(target: plan.path))
        let view = HostedView(Color.clear.filePreviewLayer(navigation, store: PortfolioStore(preview: true),
                                                          host: nil, scale: 1)
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        func link() -> HostedWidgetElement? {
            view.widgetElements().first { $0.role == .button && $0.id == "file-preview-link-0" }
        }
        try await view.wait(for: "accessible file link") { link()?.isEnabled == true }
        #expect(link()?.label == "Open Notes.txt")
        #expect(view.widgetElements().contains {
            $0.id == "file-preview-link-1" && $0.label == "Open the platform guide · Board.md"
        })
        #expect(view.displayedText("Read the Notes.txt before shipping.") != nil)
        try await view.clickButton("View source")
        try await view.wait(for: "no active links in raw source") { link() == nil }
        try await view.clickButton("Preview")
        try await view.wait(for: "restored file link") { link() != nil }
        try #require(link()).press()
        try await view.wait(for: "relative link") { view.views(NSTextView.self).first?.string == "Review finished" }
        #expect(navigation.current?.request.path == notes.path)
        try await view.clickButton("Go back")
        try await view.wait(for: "original document") { navigation.current?.request.path == plan.path && link() != nil }
        try await view.clickButton("Close preview")
        #expect(!navigation.isPresented)
    }

    @Test(arguments: [true, false])
    func staticHTMLExplainsBlockedLinksWithoutNavigating(inline: Bool) async throws {
        let html = """
        <style>body{margin:0} a{display:block;padding:32px}</style>
        <a href="Board.md">Morning train</a>
        """
        let view = HostedView(Group {
            if inline {
                InlineVisualization(language: "html", source: html)
            } else {
                FilePreviewViewer(request: .init(inlineHTML: html), store: PortfolioStore(preview: true), close: {})
            }
        }.environment(\.accessibilityEnabled, true), width: 640, height: 360)
        defer { view.close() }
        try await view.wait(for: "offline preview") {
            guard let web = view.views(WKWebView.self).first else { return false }
            return !web.isLoading && web.estimatedProgress == 1
        }
        let web = try #require(view.views(WKWebView.self).first)
        let original = try #require(web.url)
        let message = "Links are disabled in this preview."
        func feedback() -> Bool {
            view.widgetElements().contains {
                $0.id == "preview-disabled-link" && ($0.label == message || $0.value == message)
            }
        }
        #expect(!feedback())
        // Activate the actual anchor in the test host's isolated content world.
        // The preview document itself is never granted JavaScript.
        _ = try await web.evaluateJavaScript("document.querySelector('a').click()", contentWorld: .defaultClient)
        try await view.wait(for: "blocked link feedback") { feedback() }
        #expect(view.views(WKWebView.self).first === web)
        #expect(web.url == original)
        #expect(!web.canGoBack && !web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        if !inline {
            try await view.clickButton("View source")
            try await view.wait(for: "dismissal on source view") {
                view.views(WKWebView.self).isEmpty && !feedback()
            }
        }
    }

    @Test func linkedTextPreservesUnicodeAndRevealsSourceLine() async throws {
        let lines = (1...150).map { "Message \($0) 🪶\t✓" }
        let contents = lines.joined(separator: "\r\n")
        let file = try document("Change log.md", text: contents)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let view = HostedView(FilePreviewViewer(request: .init(target: file.absoluteString + "#L140"),
                                                store: PortfolioStore(preview: true), close: {})
            .environment(\.accessibilityEnabled, true), width: 780, height: 480)
        defer { view.close() }
        try await view.wait(for: "linked line visible") {
            view.views(NSTextView.self).first?.enclosingScrollView?.documentVisibleRect.minY ?? 0 > 0
        }
        let text = try #require(view.views(NSTextView.self).first)
        #expect(text.string.utf8.elementsEqual(contents.utf8))
        #expect(!text.isEditable && text.isSelectable && !text.isAutomaticLinkDetectionEnabled)
        let range = try #require(FilePreviewText.lineRange(140, in: contents))
        #expect((contents as NSString).substring(with: range) == lines[139])
        #expect(text.textStorage?.attribute(.backgroundColor, at: range.location, effectiveRange: nil) != nil)
        #expect(FilePreviewText.lineRange(0, in: contents) == nil)
        #expect(FilePreviewText.lineRange(Int.max, in: contents) == nil)
        try await view.clickButton("Preview")
        try await view.wait(for: "rendered Markdown") { view.views(NSTextView.self).allSatisfy { $0.string != contents } }
        #expect(try String(contentsOf: file, encoding: .utf8) == contents)
    }

    @Test func missingFileCanBeRetriedAndEscapeClosesTheViewer() async throws {
        let file = try document("Overview.txt")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var closes = 0
        var backs = 0
        let view = HostedView(FilePreviewViewer(request: .init(target: file.path), store: PortfolioStore(preview: true),
                                                back: { backs += 1 }, close: { closes += 1 })
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "specific error") { view.displayedText(FilePreviewFailure.missing.localizedDescription) != nil }
        #expect(view.displayedText { $0.contains(file.deletingLastPathComponent().path) } == nil)
        let prose = "# A literal heading\nSome text, including [links](file:///private)."
        try prose.write(to: file, atomically: true, encoding: .utf8)
        try await view.clickButton("Try again")
        try await view.wait(for: "plain text") { view.views(NSTextView.self).first?.string == prose }
        let editor = try #require(view.views(NSTextView.self).first)
        #expect(!editor.isEditable && !editor.isRichText && !editor.importsGraphics)
        #expect(editor.font?.isFixedPitch == false)
        try await view.clickButton("Go back")
        try await view.clickButton("Close preview")
        #expect(backs == 1 && closes == 1)
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        #expect(AstraModalMonitor.route(escape))
        #expect(backs == 1 && closes == 2)
    }

    @Test func unresolvedDestinationsDoNotOfferAnInertRetry() async throws {
        for request in [FilePreviewRequest(target: "relative/file.md"), .init(target: "data:text/plain,example"),
                        .init(attachment: ChatAttachment(reference: "opaque-reference"))] {
            let view = HostedView(FilePreviewViewer(request: request, store: PortfolioStore(preview: true), close: {})
                .environment(\.accessibilityEnabled, true))
            defer { view.close() }
            try await view.wait(for: "reason") { view.widgetElements().contains { $0.id == "file-preview-error" } }
            #expect(!view.widgetElements().contains { $0.id == "file-preview-retry" })
        }
    }

    @Test func nativeReceiptsKeepChecksAndLimitationsVisibleAlongsideFileLinks() async throws {
        let notes = try document("Notes.txt", text: "Review finished")
        defer { try? FileManager.default.removeItem(at: notes.deletingLastPathComponent()) }
        let checkout = "/Users/alice/Work/.multplx-worktrees-123/abcdef"
        let title = "Report [Dashboard](\(notes.absoluteString))"
        let label = "Report Dashboard · Notes.txt"
        let receipt = """
        \(title)
        <style>body{display:none}</style>

        \(checkout)
        Branch topic
        Base 1234
        Commit 5678

        Reported checks
        failed

        Limitations
        offline only

        [Notes](\(notes.absoluteString)) · [Second](sandbox:\(notes.path))
        """
        let peer = NativePortfolioPeer(source: receipt, path: nil, summary: title)
        let store = PortfolioStore(host: NativeHostStore(transport: peer))
        await store.refresh()
        let navigation = FilePreviewNavigation()
        let file = try #require(store.snapshot?.artifacts.first)
        #expect(file.title == title && file.displayTitle == label)
        #expect(FilePreviewRequest(artifact: file).displayName == label)
        let plain = PortfolioArtifact(title: "Release documents", kind: file.kind, sourcePath: nil, route: nil,
                                      nativeTarget: file.nativeTarget)
        #expect(plain.displayTitle == plain.title)
        let row = HostedView(TaskArtifactRow(file: file) {}.environment(\.accessibilityEnabled, true))
        defer { row.close() }
        try await row.wait(for: "abbreviated task tooltip") { row.widgetElements().contains { $0.help == label } }
        #expect(!row.widgetElements().contains { ($0.label + $0.value + $0.help).contains(notes.path) })
        navigation.open(.init(artifact: file))
        let view = HostedView(Color.clear.filePreviewLayer(navigation, store: store, host: nil, scale: 1)
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "literal receipt") {
            view.displayedText { value in
                value.contains("<style>body{display:none}</style>") && value.contains("Reported checks\nfailed")
                    && value.contains("Limitations\noffline only") && value.contains("Report")
                    && value.contains("Workspace\nBranch topic\nBase 1234\nCommit 5678") && !value.contains(checkout)
            } != nil
        }
        #expect(view.views(WKWebView.self).isEmpty)
        #expect(view.widgetElements().contains { $0.help == label })
        func receiptActions() async throws -> [HostedWidgetElement] {
            // The new buttons can mount while the previous AppKit text
            // view is still attached. Inspect the settled receipt itself.
            var elements: [HostedWidgetElement] = []
            try await view.wait(for: "receipt links after the source or file has detached") {
                let texts = view.views(NSTextView.self).map { $0.accessibilityIdentifier() }
                guard texts.contains("file-preview-receipt-text"), !texts.contains("file-preview-text") else { return false }
                elements = view.widgetElements()
                return !elements.contains { $0.id == "file-preview-text" }
                    && elements.contains { $0.id == "file-preview-link-0" }
                    && elements.contains { $0.id == "file-preview-link-1" }
            }
            #expect(!elements.contains { $0.role == .link })
            #expect(!elements.contains { ($0.id + $0.label + $0.value + $0.help).contains(notes.path) })
            #expect(!elements.contains { ($0.id + $0.label + $0.value + $0.help).contains(checkout) })
            let body = try #require(view.views(NSTextView.self).first {
                $0.accessibilityIdentifier() == "file-preview-receipt-text"
            })
            #expect(body.isSelectable && !body.isEditable)
            #expect(!body.isAutomaticDataDetectionEnabled && !body.isAutomaticLinkDetectionEnabled)
            let native = body.attributedString()
            #expect(!native.string.contains(notes.path) && !native.string.contains(checkout))
            // Accessibility child suppression alone can hide an underlying
            // NSLink attribute on one OS and expose it on another.
            var destinations = 0
            var underlines = 0
            native.enumerateAttributes(in: NSRange(location: 0, length: native.length)) { attributes, _, _ in
                if attributes[.underlineStyle] != nil { underlines += 1 }
                if attributes[.link] != nil || attributes.values.contains(where: { value in
                    let text = String(describing: value)
                    return text.contains(notes.path) || text.contains(checkout)
                }) { destinations += 1 }
            }
            #expect(destinations == 0)
            #expect(underlines == 3)
            let buttons = elements.filter { $0.id.hasPrefix("file-preview-link-") }.sorted { $0.id < $1.id }
            #expect(buttons.map(\.label) == ["Open Dashboard · Notes.txt", "Open Second · Notes.txt"])
            #expect(buttons.allSatisfy { $0.role == .button && $0.isEnabled })
            return buttons
        }

        _ = try await receiptActions()
        try await view.clickButton("View source")
        try await view.wait(for: "verbatim checkout path in source") { view.views(NSTextView.self).first?.string == receipt }
        try await view.clickButton("Preview")
        var buttons = try await receiptActions()
        for index in 0..<2 {
            let id = "file-preview-link-\(index)"
            try #require(buttons.first { $0.id == id }).press()
            try await view.wait(for: "in-app file") { view.views(NSTextView.self).first?.string == "Review finished" }
            #expect(navigation.current?.request.path == notes.path)
            try await view.clickButton("Go back")
            buttons = try await receiptActions()
        }
    }

    /// An unrelated press must cancel a queued receipt action, even when it
    /// does not start another gesture on the receipt.
    private final class OtherTarget: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}
    }

    private enum ReceiptInteraction {
        case selection, adjacentRelease, shortDrag, admittedClick, trackedShortDrag
        case open(String, fromLeft: CGFloat? = nil, folder: String)
        case trackedClick, trackedCancellation, lostFocus, superseded, detached
        case repeatedDestination, modified, unrelatedPress
    }

    @Test func receiptPointerUsesTheSelectedOccurrenceAndPreservesTextSelection() async throws {
        // Each independent interaction starts with a new window and recognizer.
        // Keep every dependent sequence, including selection then activation,
        // on one receipt. An opened document replaces the receipt in the app.
        try await exercise(.selection)
        try await exercise(.adjacentRelease)
        try await exercise(.shortDrag)
        try await exercise(.admittedClick)
        try await exercise(.trackedShortDrag)
        try await exercise(.open("Other", folder: "Second"))
        try await exercise(.open("Repeat", folder: "First"))
        try await exercise(.open("Overview", folder: "First"))
        try await exercise(.open("Right", fromLeft: -1, folder: "First"))
        try await exercise(.open("Right", fromLeft: 1, folder: "Second"))
        try await exercise(.open("Left", folder: "First"))
        try await exercise(.open("Right", folder: "Second"))
        try await exercise(.repeatedDestination)
        try await exercise(.modified)
        try await exercise(.trackedClick)
        try await exercise(.trackedCancellation)
        try await exercise(.lostFocus)
        try await exercise(.superseded)
        try await exercise(.unrelatedPress)
        try await exercise(.detached)
    }

    @MainActor private final class ReceiptLifetime {
        weak var detachedText: NSTextView?
    }

    private func exercise(_ interaction: ReceiptInteraction, line: Int = #line) async throws {
        let lifetime = ReceiptLifetime()
        try await PromptTrackingLoop().run {
            try await runReceipt(interaction, line: line, lifetime: lifetime)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while lifetime.detachedText != nil {
            try #require(ContinuousClock.now < deadline, "Discarded receipt text view was not released")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func runReceipt(_ interaction: ReceiptInteraction, line: Int, lifetime: ReceiptLifetime) async throws {
        let previews = FilePreviewNavigation()
        let receipt = FilePreviewReceipt(text: """
        ✅ [Overview](file:///tmp/First/Notes.txt)
        Report [Other](sandbox:/tmp/Second/Notes.txt)
        Again [Repeat](file:///tmp/First/Notes.txt)
        [Left](file:///tmp/First/Notes.txt)[Right](sandbox:/tmp/Second/Notes.txt)
        """)
        #expect(receipt.actions.count == 2)
        let view = HostedView(receipt.filePreviewLinks(for: AgentFixture.target("leaf"))
            .environment(previews)
            .environment(\.accessibilityEnabled, true), width: 480, height: 180)
        defer { view.close() }
        let fixture = try ReceiptFixture(view: view, previews: previews, interaction: interaction, line: line)
        try await fixture.run(lifetime)
    }

    @MainActor private final class ReceiptFixture<Content: View>: FileLinkFixture<Content> {
        let previews: FilePreviewNavigation
        let interaction: ReceiptInteraction
        let line: Int

        init(view: HostedView<Content>, previews: FilePreviewNavigation,
             interaction: ReceiptInteraction, line: Int) throws {
            self.previews = previews
            self.interaction = interaction
            self.line = line
            let text = try #require(view.views(NSTextView.self).first)
            try super.init(view: view, text: text)
        }

        func run(_ lifetime: ReceiptLifetime) async throws {
            try await focus()
            let start = try point("Overview")
            let end = try point("Other")
            switch interaction {
            case .selection:
                try await checkSelection(from: start, to: end)

            case .adjacentRelease:
                let left = try point("Right", fromLeft: -1)
                try await click(left, releasingAt: point("Right", fromLeft: 1))
                #expect(!previews.isPresented, "Changing links between press and release must cancel the click")

            case .shortDrag:
                try await drag(from: start, to: CGPoint(x: start.x + 1, y: start.y))
                #expect(!previews.isPresented, "A small drag within a link must still count as a drag")

            case .admittedClick:
                // A positive control for the same delegate and release path.
                try admitPress(at: end)
                try await finishDispatch()
                try await expectDocument("Second")

            case .trackedShortDrag:
                try await checkTrackedShortDrag(from: start, to: end)

            case let .open(label, offset, folder):
                try await click(point(label, fromLeft: offset))
                try await expectDocument(folder)

            case .repeatedDestination:
                try await click(start, releasingAt: point("Repeat"))
                #expect(!previews.isPresented, "The same URL at two positions is still two different links")

            case .modified:
                for flags: NSEvent.ModifierFlags in [.shift, .command, .option, .control] {
                    try admitPress(at: start, modifiers: flags, expectedAdmission: false)
                    try await finishDispatch()
                    #expect(!previews.isPresented, "Modified press opened a document")
                }

            case .trackedClick:
                try admitPress(at: end, releasingAt: CGPoint(x: end.x + 1, y: end.y))
                try await finishDispatch()
                try await expectDocument("Second")

            case .trackedCancellation:
                try await checkTrackedCancellation(from: start, to: end)

            case .lostFocus:
                try admitPress(at: end)
                try #require(!previews.isPresented)
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: view.window)
                try await finishDispatch()
                #expect(!previews.isPresented)

            case .superseded:
                try await checkSupersession(from: end, to: start)

            case .unrelatedPress:
                try checkUnrelatedPress(at: end)
                try await finishDispatch()
                #expect(!previews.isPresented)

            case .detached:
                try admitPress(at: end)
                try #require(!previews.isPresented)
                lifetime.detachedText = text
                view.window.contentView = nil
                try await finishDispatch()
                #expect(!previews.isPresented)
            }
        }

        private func checkSelection(from start: CGPoint, to end: CGPoint) async throws {
            let first = (text.string as NSString).range(of: "Overview")
            try #require(first.location != NSNotFound)
            text.setSelectedRange(NSRange(location: first.location, length: 0))
            text.moveRightAndModifySelection(nil)
            #expect(text.selectedRange() == NSRange(location: first.location, length: 1))
            #expect(!previews.isPresented)
            try await click(CGPoint(x: view.host.bounds.maxX - 16, y: end.y), expectedAdmission: false)
            #expect(!previews.isPresented)
            text.setSelectedRange(.init(location: 0, length: 0))
            try await drag(from: start, to: end)
            try await view.wait(for: "selection across receipt links") { text.selectedRange().length > 1 }
            #expect(!previews.isPresented)

            // A click on selected text can move slightly without becoming a drag.
            let press = try point("Other", selectedOnly: true)
            try await click(press, releasingAt: CGPoint(x: press.x + 1, y: press.y))
            try await expectDocument("Second")
        }

        private func checkTrackedShortDrag(from start: CGPoint, to end: CGPoint) async throws {
            let moved = CGPoint(x: start.x + 1, y: start.y)
            // Both presses must reach the same recognizer on this receipt.
            let dragRecognizer = try admitPress(at: start, draggingTo: moved)
            try await finishDispatch()
            #expect(!previews.isPresented)
            let clickRecognizer = try admitPress(at: end)
            try #require(clickRecognizer === dragRecognizer)
            try await finishDispatch()
            try await expectDocument("Second")
        }

        private func checkTrackedCancellation(from start: CGPoint, to end: CGPoint) async throws {
            let left = try point("Right", fromLeft: -1)
            try admitPress(at: left, releasingAt: point("Right", fromLeft: 1))
            try await finishDispatch()
            #expect(!previews.isPresented)
            try admitPress(at: start, draggingTo: end)
            try await finishDispatch()
            #expect(!previews.isPresented)
        }

        private func checkSupersession(from first: CGPoint, to second: CGPoint) async throws {
            // This pair deliberately shares one turn to supersede the queued release.
            try admitPress(at: first)
            try #require(!previews.isPresented)
            try admitPress(at: second, delivery: .ordinary)
            try await finishDispatch()
            try await expectDocument("First")
        }

        private func checkUnrelatedPress(at point: CGPoint) throws {
            try admitPress(at: point)
            try #require(!previews.isPresented)
            let other = OtherTarget(frame: view.host.bounds)
            view.host.addSubview(other)
            defer { other.removeFromSuperview() }
            try #require(view.host.hitTest(view.host.convert(point, to: view.host.superview)) === other)
            try view.clickMessage(point)
            try #require(view.window.lastMessageRoute.contains(" down"))
        }

        private func expectDocument(_ folder: String) async throws {
            try await view.wait(for: "receipt \(interaction)", line: line) { previews.current != nil }
            #expect(previews.current?.request.path == "/tmp/\(folder)/Notes.txt", "\(interaction)")
            #expect(!previews.canGoBack, "Repeated activation for \(interaction)")
        }
    }

    /// Receipts and selectable Chat answers share the same native link recognizer.
    @MainActor class FileLinkFixture<Content: View> {
        let view: HostedView<Content>
        let text: NSTextView
        let layout: NSLayoutManager
        let container: NSTextContainer

        init(view: HostedView<Content>, text: NSTextView) throws {
            self.view = view
            self.text = text
            layout = try #require(text.layoutManager)
            container = try #require(text.textContainer)
            view.window.simulatesKeyWindow = true
            try #require(view.window.isKeyWindow && !view.window.canBecomeKey)
        }

        func focus() async throws {
            try #require(view.window.makeFirstResponder(text))
            try await finishDispatch()
        }

        func clickLink(_ label: String) async throws {
            try #require(view.window.firstResponder === text)
            try await click(point(label))
        }

        // AppKit can finish a release on the next turn even when the current
        // selection or document already matches an immediate assertion.
        @MainActor private final class Turn { var finished = false }

        fileprivate func finishDispatch() async throws {
            let turn = Turn()
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { turn.finished = true }
            }
            try await view.wait(for: "end of native link mouse tracking") { turn.finished }
        }

        fileprivate func click(_ position: CGPoint, releasingAt release: CGPoint? = nil,
                               expectedAdmission: Bool = true) async throws {
            try admitPress(at: position, releasingAt: release, delivery: .ordinary,
                           expectedAdmission: expectedAdmission)
            try await finishDispatch()
        }

        fileprivate func drag(from start: CGPoint, to end: CGPoint) async throws {
            try view.drag(from: start, to: end)
            try await finishDispatch()
        }

        fileprivate func point(_ label: String, fromLeft offset: CGFloat? = nil,
                               selectedOnly: Bool = false) throws -> CGPoint {
            view.host.layoutSubtreeIfNeeded()
            layout.ensureLayout(for: container)
            let labelRange = (text.string as NSString).range(of: label)
            try #require(labelRange.location != NSNotFound)
            let range = selectedOnly ? NSIntersectionRange(labelRange, text.selectedRange()) : labelRange
            try #require(range.length > 0)
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            let origin = text.textContainerOrigin
            let x = offset.map { rect.minX + $0 } ?? rect.midX
            let position = CGPoint(x: x, y: rect.midY)
            let hit = layout.glyphIndex(for: position, in: container)
            try #require(hit < layout.numberOfGlyphs)
            let glyphRect = layout.boundingRect(forGlyphRange: NSRange(location: hit, length: 1), in: container)
            try #require(glyphRect.contains(position))
            let character = layout.characterIndexForGlyph(at: hit)
            if let offset {
                // Test the last glyph on the left and the first on the right.
                try #require(character == range.location + (offset < 0 ? -1 : 0))
            } else {
                try #require(NSLocationInRange(character, range), "Missed the glyphs of \(label)")
            }
            let local = CGPoint(x: x + origin.x, y: rect.midY + origin.y)
            try #require(text.visibleRect.contains(local))
            try #require(view.host.hitTest(text.convert(local, to: view.host.superview)) === text)
            return text.convert(local, to: view.host)
        }

        fileprivate enum ReleaseDelivery { case ordinary, tracked }

        /// An invisible window can consume a down for activation. Start every
        /// file link click at the installed delegate and deliver a real release
        /// either through the application or a synchronous tracker. The signed
        /// UI test exercises physical down/up delivery on a foreground window.
        @discardableResult
        fileprivate func admitPress(at start: CGPoint, draggingTo end: CGPoint? = nil,
                                    releasingAt release: CGPoint? = nil, delivery: ReleaseDelivery = .tracked,
                                    modifiers: NSEvent.ModifierFlags = [], expectedAdmission: Bool = true) throws
            -> NSGestureRecognizer {
            let recognizer = try #require(text.gestureRecognizers.first {
                $0.delaysPrimaryMouseButtonEvents && $0.delegate === $0 && $0.target == nil && $0.action == nil
            })
            try #require(recognizer.isEnabled && recognizer.view === text)
            func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try #require(view.host.hitTest(view.host.convert(point, to: view.host.superview)) === text)
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: view.host.convert(point, to: nil), modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
                try #require(event.window === view.window)
                return event
            }
            let down = try mouse(.leftMouseDown, start)
            let drag = try end.map { try mouse(.leftMouseDragged, $0) }
            let up = try mouse(.leftMouseUp, release ?? end ?? start)
            var admission: Bool?
            var peeked: NSEvent?
            var received: NSEvent?
            view.window.sendClick(down: down, drag: drag, up: up, pointerOnly: true) { event in
                if event === down {
                    admission = recognizer.delegate?.gestureRecognizer?(
                        recognizer, shouldAttemptToRecognizeWith: event)
                    if delivery == .tracked {
                        peeked = view.window.nextEvent(matching: .leftMouseUp, until: .distantPast,
                                                       inMode: .eventTracking, dequeue: false)
                        received = view.window.nextEvent(matching: .leftMouseUp, until: .distantPast,
                                                         inMode: .eventTracking, dequeue: true)
                    }
                } else {
                    if event === up { received = event }
                    NSApplication.shared.sendEvent(event)
                }
            }
            try #require(admission == expectedAdmission && received === up)
            let route = view.window.lastMessageRoute
            switch delivery {
            case .ordinary:
                try #require(route.contains(" up") && !route.contains("tracked-up"))
            case .tracked:
                try #require(peeked === up && route.contains("tracked-up") && route.contains("routed-up"))
                try #require(route.contains("routed-drag") == (drag != nil))
            }
            return recognizer
        }
    }

    @Test func inMemoryDiagramsKeepTheirOriginalSourceAndUseTheWindow() async throws {
        let svg = #"<svg width="100%" viewBox="0 0 200 80"><text x="10" y="48">Diagram</text></svg>"#
        let source = "flowchart LR\n  First --> Last"
        let request = FilePreviewRequest(inlineHTML: svg, name: "Diagram", source: source)
        let view = HostedView(FilePreviewViewer(request: request, store: PortfolioStore(preview: true), close: {})
            .environment(\.accessibilityEnabled, true), width: 942, height: 587)
        defer { view.close() }
        try await view.wait(for: "diagram rendered") {
            view.views(WKWebView.self).first?.estimatedProgress == 1
        }
        let web = try #require(view.views(WKWebView.self).first)
        #expect(web.configuration.websiteDataStore.isPersistent == false)
        #expect(web.configuration.defaultWebpagePreferences.allowsContentJavaScript == false)
        #expect(web.configuration.userContentController.userScripts.isEmpty)
        #expect(web.uiDelegate is ArtifactHTML.Coordinator)
        #expect(web.bounds.width == view.host.bounds.width)
        #expect(web.bounds.height > view.host.bounds.height * 0.90)
        #expect(!view.widgetElements().contains { $0.id == "copy-path" })
        try await view.clickButton("View source")
        try await view.wait(for: "diagram source") { view.views(NSTextView.self).first?.string == source }
        #expect(view.views(WKWebView.self).isEmpty)
    }

    @Test func standaloneVectorUsesTheStaticSandboxAndKeepsItsExactSource() async throws {
        let svg = """
        <svg viewBox="0 0 100 80" xmlns="http://www.w3.org/2000/svg">
          <rect width="100" height="80" fill="#218a47"/>
          <script>document.querySelector('rect').setAttribute('fill', 'red')</script>
        </svg>
        """
        let file = try document("Graphic.svg", text: svg)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let view = HostedView(FilePreviewViewer(request: .init(target: file.path),
                                                store: PortfolioStore(preview: true), close: {})
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.wait(for: "SVG rendered") { view.views(WKWebView.self).first?.estimatedProgress == 1 }
        let web = try #require(view.views(WKWebView.self).first)
        let snapshot = try await web.takeSnapshot(configuration: nil)
        let image = try #require(snapshot.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: image))
        let color = try #require(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        #expect(color.greenComponent > color.redComponent + 0.2)
        try await view.clickButton("View source")
        try await view.wait(for: "original SVG") { view.views(NSTextView.self).first?.string == svg }
    }

    @Test func scriptOnlyPageFallsBackToSource() async throws {
        let html = "<!doctype html><div id='root'></div><script>document.body.innerHTML='unsafe'</script>"
        let view = HostedView(FilePreviewViewer(request: .init(inlineHTML: html),
                                                store: PortfolioStore(preview: true), close: {}))
        defer { view.close() }
        try await view.wait(for: "source for script-only page") { view.views(NSTextView.self).first?.string == html }
        #expect(view.views(WKWebView.self).isEmpty)
    }

    @Test func pdfPagesAreBoundedBitmapsWithPagingAndZoom() async throws {
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 600, height: 400)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for gray in [CGFloat(0.2), 0.8] {
            context.beginPDFPage(nil)
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(box)
            context.endPDFPage()
        }
        context.closePDF()
        guard case .rendered(let image, let count) = FilePreviewPDF.render(data as Data, page: 2) else {
            Issue.record("Page 2 failed to render")
            return
        }
        #expect(count == 2)
        #expect(image.width == 3072 && image.height == 2048)
        guard case .invalid = FilePreviewPDF.render(data as Data, page: 3) else {
            Issue.record("Invalid page accepted")
            return
        }
        let file = try document("Test.pdf")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try (data as Data).write(to: file)
        let view = HostedView(FilePreviewViewer(request: .init(target: file.path),
                                                store: PortfolioStore(preview: true), close: {})
            .environment(\.accessibilityEnabled, true))
        defer { view.close() }
        try await view.clickButton("Next page")
        try await view.wait(for: "second page") {
            view.widgetElements().contains { $0.label == "Previous page" && $0.isEnabled }
        }
        try await view.clickButton("Zoom in")
        try await view.clickButton("Zoom out")
        try await view.clickButton("Zoom in")
        try await view.clickButton("Fit to window")
        try await view.clickButton("Previous page")
        try await view.wait(for: "first page") {
            view.widgetElements().contains { $0.label == "Next page" && $0.isEnabled }
        }
        #expect(view.views(WKWebView.self).isEmpty)
    }
}
