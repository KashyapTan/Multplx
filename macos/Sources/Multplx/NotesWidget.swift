import SwiftUI

@MainActor struct NotesWidget: View {
    let context: WidgetContext

    var body: some View {
        let workspace = context.workspace
        if !workspace.demo, let home = workspace.home, home == workspace.host.home,
           context.snapshot.home == home.path, let id = workspace.host.snapshot?.homeID, !id.isEmpty {
            let file = NotesWidgetFile(home: home, homeID: id)
            NotesWidgetContent(page: workspace.widgetNotes.page(for: file), collapsed: context.collapsed)
                .id(file)
        } else {
            Text("Workspace unavailable").foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

@MainActor struct NotesWidgetContent: View {
    let page: NotesWidgetPage
    let collapsed: Bool

    var body: some View {
        if collapsed {
            ViewThatFits(in: .horizontal) {
                Text(page.summary).fixedSize()
                WidgetSymbol(page.unsaved || page.phase == .unavailable ? .warning : .text, label: page.summary)
            }.foregroundStyle(.secondary).accessibilityLabel(page.summary)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                switch page.phase {
                case .idle, .loading:
                    Text("Opening notes…").foregroundStyle(.secondary)
                case .unavailable:
                    Button { Task { await page.open() } } label: {
                        HStack(spacing: 5) {
                            WidgetSymbol(.retry, label: "Try opening notes again")
                            Text("Retry opening notes")
                        }.frame(minHeight: 22)
                    }
                        .help("Try opening local notes again")
                        .accessibilityLabel("Couldn’t open local notes. Try again.")
                case .ready:
                    NotesWidgetEditor(page: page)
                        .disabled(!page.acceptsEdits)
                        .id(page.loadID)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if let problem = page.problem { warning(problem) }
                }
            }
            .task { await page.open() }
            .onDisappear { page.flush() }
        }
    }

    private func warning(_ problem: NotesWidgetFile.Failure) -> some View {
        let message = switch problem {
        case .changed: "Unsaved. The file changed. Copy your text before quitting."
        case .tooLarge: "Unsaved. Shorten this note to 4 MB or less."
        case .unavailable: "Unsaved. Check your storage and retry."
        }
        let title = switch problem {
        case .changed: "Unsaved. Copy your note."
        case .tooLarge: "Shorten to 4 MB to save."
        case .unavailable: "Retry saving"
        }
        return Button { page.flush() } label: {
            HStack(spacing: 5) {
                WidgetSymbol(.warning, label: message)
                Text(title).font(.astra(.caption)).lineLimit(2)
            }
            .frame(minHeight: 22).foregroundStyle(.orange)
        }
        .help("Retry saving. \(message)")
        .accessibilityLabel("Retry saving notes")
        .accessibilityValue(message)
    }
}

@MainActor private struct NotesWidgetEditor: NSViewRepresentable {
    let page: NotesWidgetPage

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let undo = UndoManager()
        let page: NotesWidgetPage
        var monitor: Any?

        init(page: NotesWidgetPage) { self.page = page }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
            page.acceptsEdits
        }

        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { page.edit(editor.string) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(page: page) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollablePlainDocumentContentTextView()
        scroll.focusRingType = .none
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.installAstraScrollers()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.focusRingType = .none
        editor.drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = CGSize(width: 1, height: 4)
        editor.font = .astra(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize)
        editor.textColor = .labelColor
        editor.insertionPointColor = .labelColor
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        if #available(macOS 15, *) { editor.writingToolsBehavior = .none }
        editor.setAccessibilityIdentifier("widget-notes-editor")
        editor.setAccessibilityLabel("Notes")
        editor.setAccessibilityHelp("Plain text saved automatically on this Mac. Return inserts a new line.")
        editor.string = page.text
        editor.delegate = context.coordinator

        // The chat composer has a window-wide Command-Return shortcut.
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak editor] event in
            guard let editor, let window = editor.window, window === event.window, window.firstResponder === editor,
                  editor.isEditable, event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76
            else { return event }
            editor.insertNewlineIgnoringFieldEditor(nil)
            return nil
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        if !context.environment.isEnabled, let window = editor.window, window.firstResponder === editor {
            window.makeFirstResponder(nil)
        }
        if editor.isEditable != context.environment.isEnabled {
            editor.isEditable = context.environment.isEnabled
            editor.setAccessibilityEnabled(editor.isEditable)
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.undo.removeAllActions()
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.delegate = nil
        editor.string = ""
    }
}
