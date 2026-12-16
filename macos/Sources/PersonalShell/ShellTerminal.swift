import ScrollChrome
import SwiftTerm
import SwiftUI

/// A paste always belongs to the original tab. Never look up a destination by
/// the current selection after presenting a confirmation.
@MainActor
final class ShellTerminal: TerminalView {
    static var configuration: TerminalOptions {
        var options = TerminalOptions.default
        options.scrollback = 4_000
        options.enableOsc8Hyperlinks = false
        options.enableRectangularAreaChecksum = false
        options.kittyGraphics.localMediaPolicy = []
        options.kittyClipboardPolicy = []
        return options
    }

    // SwiftTerm manages a standalone NSScroller, not an NSScrollView. Its
    // non-overlay mode reserves actual terminal columns and disables its own
    // transient indicator. Mirror only the three values it publishes per frame.
    private var scrollObservations: [NSKeyValueObservation] = []

    func installScroller() {
        guard scrollObservations.isEmpty, let source = subviews.compactMap({ $0 as? NSScroller }).first else { return }
        scrollerStyle = .legacy
        source.alphaValue = 0
        source.setAccessibilityElement(false)
        let bar = AstraScroller()
        bar.appearance = NSAppearance(named: .darkAqua)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.target = self
        bar.action = #selector(scrollFromBar)
        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: source.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: source.trailingAnchor),
            bar.topAnchor.constraint(equalTo: source.topAnchor),
            bar.bottomAnchor.constraint(equalTo: source.bottomAnchor)
        ])
        scrollObservations = [
            source.observe(\.isEnabled, options: .initial) { source, _ in
                MainActor.assumeIsolated { bar.isEnabled = source.isEnabled }
            },
            source.observe(\.knobProportion, options: .initial) { source, _ in
                MainActor.assumeIsolated { bar.knobProportion = source.knobProportion }
            },
            source.observe(\.doubleValue, options: .initial) { source, _ in
                MainActor.assumeIsolated { bar.doubleValue = source.doubleValue }
            }
        ]
    }

    @objc private func scrollFromBar(_ sender: NSScroller) {
        switch sender.hitPart {
        case .decrementPage: pageUp()
        case .incrementPage: pageDown()
        default: scroll(toPosition: sender.doubleValue)
        }
    }

    var isSelected: () -> Bool = { false }

    var acceptsInput: Bool {
        guard let window else { return false }
        return isSelected() && window.isKeyWindow && window.firstResponder === self && !isHiddenOrHasHiddenAncestor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.isSelected() else { return }
            window.makeFirstResponder(self)
        }
    }

    override func paste(_ sender: Any) {
        guard acceptsInput, let text = NSPasteboard.general.string(forType: .string) else { return }
        guard Self.permitPaste(text, focused: { self.acceptsInput }, confirm: {
            let alert = NSAlert()
            alert.messageText = "Paste multiple lines into this terminal?"
            alert.informativeText = "The pasted lines may run commands immediately."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Paste")
            return alert.runModal() == .alertSecondButtonReturn
        }) else { NSSound.beep(); return }
        pasteText(text)
    }

    static func permitPaste(_ text: String, focused: () -> Bool, confirm: () -> Bool) -> Bool {
        guard focused(), !text.isEmpty, text.utf8.count <= ShellProcess.inputLimit / 2 else { return false }
        let unsafe = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\n\r\t"))
        guard text.rangeOfCharacter(from: unsafe) == nil else { return false }
        if text.rangeOfCharacter(from: .newlines) != nil && !confirm() { return false }
        return focused()
    }
}

@MainActor @Observable
final class ShellTab: Identifiable, TerminalViewDelegate {
    let id = UUID()
    let number: Int
    let directory: URL
    let terminal = ShellTerminal(frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                                 options: ShellTerminal.configuration)
    let process: ShellProcess
    private(set) var exitMessage: String?
    var title: String { "Shell \(number)" }

    init(number: Int, launch: ShellLaunch) throws {
        self.number = number
        directory = launch.directory
        terminal.installScroller()
        let dimensions = terminal.terminalDimensions
        process = try ShellProcess(launch: launch, columns: dimensions.cols, rows: dimensions.rows)
        terminal.nativeBackgroundColor = NSColor(white: 0.045, alpha: 1)
        terminal.nativeForegroundColor = NSColor(white: 0.9, alpha: 1)
        terminal.linkReporting = .none
        terminal.terminalDelegate = self
        // SwiftTerm draws the Mac terminal itself. Expose its keyboard target
        // to assistive technology without putting PTY output in AXValue.
        terminal.setAccessibilityElement(true)
        terminal.setAccessibilityRole(.textArea)
        terminal.setAccessibilityIdentifier("terminal-view")
        terminal.setAccessibilityLabel(title)
        process.output = { [weak terminal] bytes in terminal?.feed(byteArray: bytes) }
        process.ended = { [weak self] status in
            let signal = status & 0x7f
            self?.exitMessage = signal == 0
                ? "Shell exited with status \(status >> 8)."
                : "Shell stopped by signal \(signal)."
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard source === terminal, terminal.acceptsInput else { return }
        if !process.send(data) { NSSound.beep() }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard source === terminal else { return }
        process.resize(columns: newCols, rows: newRows)
    }

    // Keep the tab identity, links, clipboard and notifications under user control.
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func notification(source: TerminalView, title: String, body: String) {}
}

struct TerminalSurface: NSViewRepresentable {
    let tab: ShellTab
    @AppStorage("consoleFontSize") private var size = 13

    func makeNSView(context: Context) -> ShellTerminal { tab.terminal }

    func updateNSView(_ view: ShellTerminal, context: Context) {
        let points = CGFloat(min(max(size, 9), 20))
        if view.font.pointSize != points { view.font = .monospacedSystemFont(ofSize: points, weight: .regular) }
    }

    static func dismantleNSView(_ view: ShellTerminal, coordinator: ()) {
        if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
    }
}
