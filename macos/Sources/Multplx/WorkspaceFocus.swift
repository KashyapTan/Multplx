import SwiftUI

// A focus request must not undo a newer Tab, click or typed character.
@MainActor
private func receivedInput(after timestamp: TimeInterval) -> Bool {
    guard let event = NSApp.currentEvent, event.timestamp > timestamp else { return false }
    return [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
}

/// The composer resigns when Home is disabled, before an overlay's own
/// focus monitor necessarily attaches. Remember the responder at presentation.
@MainActor final class WorkspaceOverlayFocus {
    weak var anchor: NSView?
    private weak var previous: NSView?
    private var selectedAnswer: AnswerSelection?
    private var graphSelection: OrbitPress.Identity?
    private var revision = 0

    func remember(resumeSelectedAnswer: Bool = false) {
        revision += 1
        // Search can hand off directly to worker Chat, then Settings.
        guard previous == nil, let responder = anchor?.window?.firstResponder else { return }
        if let editor = responder as? NSTextView, editor.isFieldEditor {
            previous = editor.delegate as? NSView
        } else {
            previous = responder as? NSView
        }
        graphSelection = (previous as? OrbitSurface)?.keyboardSelection
        selectedAnswer = nil
        if resumeSelectedAnswer, let answer = previous as? ChatSelectableText.TextView, answer.ask != nil {
            selectedAnswer = AnswerSelection(in: answer)
        }
    }

    func clear() {
        previous = nil
        selectedAnswer = nil
        graphSelection = nil
        revision += 1
    }

    func restore() {
        let selection = graphSelection
        let answer = selectedAnswer
        guard let previous else { clear(); return }
        clear()
        let timestamp = ProcessInfo.processInfo.systemUptime
        let request = revision
        DispatchQueue.main.async { [weak self, weak previous] in
            guard let self, self.revision == request, let previous, let owner = self.anchor?.window,
                  previous.window === owner, previous.acceptsFirstResponder, !previous.isHiddenOrHasHiddenAncestor,
                  owner.attachedSheet == nil, !receivedInput(after: timestamp) else { return }
            // A nested modal monitor may already have restored this view.
            if owner.firstResponder !== previous {
                // AppKit can park focus on the root hosting view when a
                // preview disappears. Only resume a read-only answer if the
                // original selection and its Side Chat action still exist.
                if let answer {
                    guard answer.isCurrent, (previous as? ChatSelectableText.TextView)?.ask != nil else { return }
                }
                let current = owner.firstResponder
                let atRoot = current === owner.contentView && (answer != nil || (previous as? NSTextView)?.isEditable == true)
                guard current == nil || current === owner || atRoot else { return }
                owner.makeFirstResponder(previous)
            }
            if let selection { (previous as? OrbitSurface)?.restoreKeyboardSelection(selection) }
        }
    }
}

/// Resolve the native field after SwiftUI has both attached it and disabled
/// the previously active editor. Never reapply on filtering or layout changes.
struct WorkspaceSearchFocus: NSViewRepresentable {
    // When opening search alongside a live composer, both its initial focus
    // and SwiftUI’s automatic selection can still be queued. An explicit
    // request takes precedence over those, but never over newer user input.
    var overridesAutomaticFocus = false

    final class Anchor: NSView {
        var overridesAutomaticFocus = false
        private var requested = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !requested, let window else { return }
            requested = true
            let timestamp = ProcessInfo.processInfo.systemUptime
            let original = window.firstResponder
            DispatchQueue.main.async { [weak self, weak window, weak original] in
                guard let self, let window, self.window === window, !self.isHiddenOrHasHiddenAncestor,
                      window.attachedSheet == nil, !receivedInput(after: timestamp),
                      self.overridesAutomaticFocus || window.firstResponder === original ||
                        window.firstResponder === window || window.firstResponder == nil,
                      let root = window.contentView, let field = self.field(in: root),
                      field.currentEditor() == nil else { return }
                window.makeFirstResponder(field)
            }
        }

        // SwiftUI owns the NSTextField. Restrict the request to the
        // editable field enclosing this background in this exact window.
        private func field(in view: NSView) -> NSTextField? {
            guard !view.isHidden, view.bounds.contains(convert(NSPoint.zero, to: view)) else { return nil }
            if let field = view as? NSTextField, field.isEditable, field.isEnabled { return field }
            for child in view.subviews.reversed() {
                if let match = field(in: child) { return match }
            }
            return nil
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.overridesAutomaticFocus = overridesAutomaticFocus
        return anchor
    }

    func updateNSView(_ view: Anchor, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Anchor, context: Context) -> CGSize? { .zero }
}
