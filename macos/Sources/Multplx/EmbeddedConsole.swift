import SwiftUI
import SwiftTerm

typealias ConsoleCommand = (executable: URL, arguments: [String], environment: [String: String])

struct ConsoleDraft: LocalizedError, Identifiable {
    let id = UUID()
    let text: String
    var destination: AgentConsoleDestination?
    var errorDescription: String? { "Finish sending in the provider console. Check the conversation before retrying." }
}

extension View {
    func consoleDraft(_ draft: Binding<ConsoleDraft?>) -> some View {
        sheet(item: draft) { ConsoleDraftView(draft: $0) }
    }
}

private struct ConsoleDraftView: View {
    @EnvironmentObject var controller: ChatController
    let draft: ConsoleDraft
    var body: some View { EmbeddedConsole(controller: controller, initialText: draft.text, destination: draft.destination) }
}

struct EmbeddedConsole: View {
    @ObservedObject var controller: ChatController
    var initialText: String? = nil
    var existingOnly = false
    var destination: AgentConsoleDestination?
    @State private var command: ConsoleCommand?
    @State private var error: String?
    @State private var displaySize: CGSize?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let size = ConsoleSheetLayout.size(on: displaySize ?? NSScreen.main?.visibleFrame.size)
        let changed = destination.map { $0 != controller.agentConsoleDestination } ?? false
        ConsolePane(command: changed ? nil : command, draft: initialText,
                    error: changed ? "The agent session changed. Reopen its conversation." : error, close: { dismiss() })
            .padding(16)
            .frame(width: size.width, height: size.height)
            .astraPanel()
            .background(ConsoleDisplayReader { displaySize = $0 }.allowsHitTesting(false))
            .task {
                do {
                    if let destination {
                        command = try await controller.agentConsoleCommand(for: destination)
                    } else {
                        command = try await controller.terminalCommand(existingOnly: existingOnly)
                    }
                } catch { self.error = error.localizedDescription }
            }
            .onDisappear { controller.reconnect() }
    }
}

enum ConsoleSheetLayout {
    static func size(on display: CGSize?) -> CGSize {
        let display = display ?? CGSize(width: 1024, height: 672)
        return CGSize(width: min(1440, floor(display.width - min(56, display.width * 0.08))),
                      height: min(960, floor(display.height - min(56, display.height * 0.08))))
    }
}

private struct ConsoleDisplayReader: NSViewRepresentable {
    let onChange: (CGSize) -> Void

    func makeNSView(context: Context) -> Reader { Reader(onChange: onChange) }
    func updateNSView(_ reader: Reader, context: Context) { reader.onChange = onChange }

    @MainActor final class Reader: NSView {
        var onChange: (CGSize) -> Void

        init(onChange: @escaping (CGSize) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(displayChanged),
                                      name: NSWindow.didChangeScreenNotification, object: nil)
            notifications.addObserver(self, selector: #selector(displayChanged),
                                      name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            displayChanged()
        }

        @objc private func displayChanged() {
            // A sheet binds to its parent window after AppKit attaches it.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let screen = window.sheetParent?.screen ?? window.screen else { return }
                onChange(screen.visibleFrame.size)
            }
        }
    }
}

struct ConsolePane: View {
    let command: ConsoleCommand?
    var draft: String? = nil
    var error: String? = nil
    var close: (() -> Void)? = nil
    var title = "Orchestrator CLI"
    var onCommands: (() -> Void)? = nil
    var onReady: (LocalProcessTerminalView) -> Void = { _ in }
    var onExit: (Int32?) -> Void = { _ in }
    @State private var terminal: LocalProcessTerminalView?
    @State private var status: String?
    @State private var inserted = false
    @AppStorage("consoleFontSize") private var savedFontSize = ConsoleTypography.defaultSize
    @Environment(\.colorScheme) private var scheme

    private var fontSize: Int { ConsoleTypography.clamp(savedFontSize) }
    private var palette: ConsolePalette { ConsolePalette(dark: scheme == .dark) }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                if close != nil {
                    AstraLabel(title, icon: "square-terminal")
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1)
                }
                if let onCommands {
                    Button {
                        terminal?.window?.makeFirstResponder(terminal)
                        onCommands()
                    } label: { AstraLabel("Commands", icon: "command") }
                    .disabled(terminal == nil || status != nil)
                    .help("Show the provider’s slash commands")
                    .accessibilityIdentifier("provider-commands")
                }
                Spacer(minLength: 0)
                if command != nil { textSizeControls }
                if let close { Button("Back to chat", action: close).fixedSize() }
            }
            .buttonStyle(AstraButtonStyle())
            .frame(minHeight: 32)
            if let command {
                if let draft, !draft.isEmpty, !inserted {
                    HStack {
                        Text(draft).font(.body.monospaced()).lineLimit(1).textSelection(.enabled)
                        Spacer(minLength: 8)
                        Button("Insert into CLI") {
                            guard let terminal else { return }
                            terminal.pasteText(draft)
                            terminal.window?.makeFirstResponder(terminal)
                            inserted = true
                        }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .fixedSize()
                        .disabled(terminal == nil || status != nil || draft.contains("\u{1b}"))
                    }
                }
                TerminalHost(command: command, fontSize: fontSize, palette: palette, ready: {
                    terminal = $0
                    onReady($0)
                },
                             ended: { message, code in
                    status = message
                    onExit(code)
                })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(12)
                .background(Color(nsColor: palette.background), in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(AstraStyle.line).allowsHitTesting(false)
                }
                if let status {
                    Text(status).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } else if let error {
                VStack(spacing: 12) {
                    AstraIcon("square-terminal", size: 32)
                    Text("Console unavailable").font(.system(size: 18, weight: .semibold))
                    Text(verbatim: error).textSelection(.enabled).foregroundStyle(AstraStyle.muted)
                        .multilineTextAlignment(.center).frame(maxWidth: 420)
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WorkspaceLoading("Opening console…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var textSizeControls: some View {
        AstraTextSize(scope: "console", value: fontSize,
                      range: ConsoleTypography.minimumSize...ConsoleTypography.maximumSize,
                      defaultSize: ConsoleTypography.defaultSize, set: resizeText)
    }

    private func resizeText(to size: Int) {
        savedFontSize = size
        if let terminal { terminal.window?.makeFirstResponder(terminal) }
    }
}

enum ConsoleTypography {
    static let minimumSize = 9
    static let defaultSize = 13
    static let maximumSize = 20

    static func clamp(_ size: Int) -> Int { min(max(size, minimumSize), maximumSize) }
}

struct ConsolePalette {
    let dark: Bool

    var background: NSColor { Self.color(dark ? 0x191d25 : 0xf9fafc) }
    var foreground: NSColor { Self.color(dark ? 0xe1e7f0 : 0x1c2430) }
    var accent: NSColor { Self.color(dark ? 0x8ab8ff : 0x1c5dad) }
    var selection: NSColor { Self.color(dark ? 0x324e75 : 0xccddf3) }

    var ansi: [SwiftTerm.Color] {
        let values: [UInt32] = dark ? [
            0x242b36, 0xef8990, 0x8bd1a3, 0xe3bf78, 0x8caef1, 0xcea2e1, 0x7dcbd1, 0xc2ccdb,
            0x8290a4, 0xffa4a8, 0xa6dfb6, 0xf2d38e, 0xaac6ff, 0xe1baf2, 0xa2dce2, 0xf4f7fb
        ] : [
            0x29313c, 0xa93440, 0x20633f, 0x78540b, 0x244fa5, 0x7d397d, 0x0e6370, 0xd5dce6,
            0x5a6576, 0xc73948, 0x24734c, 0x89600a, 0x2b5cb9, 0x904494, 0x176d7b, 0xffffff
        ]
        return values.map { value in
            SwiftTerm.Color(red: UInt16(value >> 16 & 255) * 257,
                            green: UInt16(value >> 8 & 255) * 257,
                            blue: UInt16(value & 255) * 257)
        }
    }

    private static func color(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16 & 255) / 255,
                green: CGFloat(value >> 8 & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}

@MainActor
final class ConsoleViewport: NSView {
    let terminal = LocalProcessTerminalView(frame: .zero)
    private var start: ((LocalProcessTerminalView) -> Void)?
    private var startScheduled = false
    private var dark: Bool?

    init(fontSize: Int, palette: ConsolePalette, start: @escaping (LocalProcessTerminalView) -> Void) {
        self.start = start
        super.init(frame: .zero)
        clipsToBounds = true
        terminal.autoresizingMask = [.width, .height]
        terminal.minimumContrastRatio = 4.5
        terminal.collapseBrightColorsToBase = false
        terminal.useBrightColors = false
        setFontSize(fontSize)
        applyPalette(palette)
        addSubview(terminal)
    }

    required init?(coder: NSCoder) { nil }

    func applyPalette(_ palette: ConsolePalette) {
        guard dark != palette.dark else { return }
        dark = palette.dark
        terminal.nativeBackgroundColor = palette.background
        terminal.nativeForegroundColor = palette.foreground
        terminal.selectedTextBackgroundColor = palette.selection
        terminal.selectedTextForegroundColor = palette.foreground
        terminal.caretColor = palette.accent
        terminal.caretTextColor = palette.background
        terminal.progressBarColor = palette.accent
        terminal.installColors(palette.ansi)
        terminal.updateColorScheme(palette.dark ? .dark : .light)
    }

    func setFontSize(_ fontSize: Int) {
        let size = CGFloat(ConsoleTypography.clamp(fontSize))
        guard terminal.font.pointSize != size else { return }
        terminal.font = .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    override func layout() {
        super.layout()
        terminal.frame = bounds
        scheduleStart()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleStart()
    }

    private func scheduleStart() {
        guard start != nil, !startScheduled, window != nil, bounds.width >= 40, bounds.height >= 40 else { return }
        startScheduled = true
        // The first usable layout may precede the final sheet size in the same run-loop turn.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            startScheduled = false
            guard let start, window != nil, bounds.width >= 40, bounds.height >= 40 else { return }
            terminal.frame = bounds
            self.start = nil
            start(terminal)
        }
    }

    func stop() {
        start = nil
        terminal.processDelegate = nil
        terminal.terminate()
    }
}

private struct TerminalHost: NSViewRepresentable {
    let command: ConsoleCommand
    let fontSize: Int
    let palette: ConsolePalette
    let ready: (LocalProcessTerminalView) -> Void
    let ended: (String, Int32?) -> Void

    func makeCoordinator() -> Delegate { Delegate(ended) }

    func makeNSView(context: Context) -> ConsoleViewport {
        let delegate = context.coordinator
        return ConsoleViewport(fontSize: fontSize, palette: palette) { view in
            view.processDelegate = delegate
            var environment = command.environment
            environment["TERM"] = "xterm-256color"
            environment["COLORTERM"] = "truecolor"
            environment["COLORFGBG"] = palette.dark ? "15;0" : "0;15"
            view.startProcess(executable: command.executable.path, args: command.arguments,
                              environment: environment.map { "\($0.key)=\($0.value)" },
                              currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
            ready(view)
            view.window?.makeFirstResponder(view)
        }
    }

    func updateNSView(_ view: ConsoleViewport, context: Context) {
        view.setFontSize(fontSize)
        view.applyPalette(palette)
    }

    static func dismantleNSView(_ view: ConsoleViewport, coordinator: Delegate) { view.stop() }

    @MainActor final class Delegate: NSObject, LocalProcessTerminalViewDelegate {
        let ended: (String, Int32?) -> Void
        init(_ ended: @escaping (String, Int32?) -> Void) { self.ended = ended }
        func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func processTerminated(source: TerminalView, exitCode: Int32?) {
            ended(exitCode.map { "CLI exited with status \($0)." } ?? "CLI disconnected.", exitCode)
        }
        func processFailedToStart(source: TerminalView, error: LocalProcessError) {
            ended(error.localizedDescription, nil)
        }
    }
}
