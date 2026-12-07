import SwiftUI
import SwiftTerm

typealias ConsoleCommand = (executable: URL, arguments: [String], environment: [String: String])

struct ConsoleDraft: LocalizedError, Identifiable {
    let id = UUID()
    let text: String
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
    var body: some View { EmbeddedConsole(controller: controller, initialText: draft.text) }
}

struct EmbeddedConsole: View {
    @ObservedObject var controller: ChatController
    var initialText: String? = nil
    @State private var command: ConsoleCommand?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Label("Orchestrator CLI", systemImage: "terminal").font(.headline)
                Spacer()
                Button("Back to chat") { dismiss() }.fixedSize()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            Divider()
            if let command {
                ConsolePane(command: command, draft: initialText)
                    .padding(14)
            } else if let error {
                ContentUnavailableView(error, systemImage: "terminal")
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(minWidth: 660, idealWidth: 880, maxWidth: 1080,
               minHeight: 390, idealHeight: 560, maxHeight: 760)
        .task {
            do { command = try await controller.terminalCommand() }
            catch { self.error = error.localizedDescription }
        }
        .onDisappear { controller.reconnect() }
    }
}

struct ConsolePane: View {
    let command: ConsoleCommand
    var draft: String?
    var onExit: (Int32?) -> Void = { _ in }
    @State private var terminal: LocalProcessTerminalView?
    @State private var status: String?
    @State private var inserted = false
    @AppStorage("consoleFontSize") private var savedFontSize = ConsoleTypography.defaultSize

    private var fontSize: Int { ConsoleTypography.clamp(savedFontSize) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let draft, !draft.isEmpty, !inserted {
                    Text(draft).font(.body.monospaced()).lineLimit(1).textSelection(.enabled)
                    Spacer()
                    Button("Insert into CLI") {
                        guard let terminal else { return }
                        terminal.pasteText(draft)
                        terminal.window?.makeFirstResponder(terminal)
                        inserted = true
                    }
                    .fixedSize()
                    .disabled(terminal == nil || status != nil || draft.contains("\u{1b}"))
                } else {
                    Spacer()
                }
                Group {
                    Button("Decrease console text size", systemImage: "minus") { resizeText(to: fontSize - 1) }
                        .help("Decrease console text size")
                        .disabled(fontSize <= ConsoleTypography.minimumSize)
                    Button("\(fontSize) pt") { resizeText(to: ConsoleTypography.defaultSize) }
                        .monospacedDigit()
                        .help("Reset console text size")
                        .accessibilityLabel("Reset console text size")
                        .accessibilityValue("\(fontSize) points")
                        .accessibilityIdentifier("console-font-size")
                    Button("Increase console text size", systemImage: "plus") { resizeText(to: fontSize + 1) }
                        .help("Increase console text size")
                        .disabled(fontSize >= ConsoleTypography.maximumSize)
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
            }
            .padding(.bottom, 8)
            TerminalHost(command: command, fontSize: fontSize, ready: { terminal = $0 }, ended: { message, code in
                status = message
                onExit(code)
            })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.13)).allowsHitTesting(false)
            }
            if let status {
                Text(status).font(.callout).foregroundStyle(.secondary).padding(.top, 9).textSelection(.enabled)
            }
        }
    }

    private func resizeText(to size: Int) {
        savedFontSize = size
        if let terminal { terminal.window?.makeFirstResponder(terminal) }
    }
}

enum ConsoleTypography {
    static let minimumSize = 9
    static let defaultSize = 11
    static let maximumSize = 20

    static func clamp(_ size: Int) -> Int { min(max(size, minimumSize), maximumSize) }
}

@MainActor
final class ConsoleViewport: NSView {
    let terminal = LocalProcessTerminalView(frame: .zero)
    private var start: ((LocalProcessTerminalView) -> Void)?
    private var startScheduled = false

    init(fontSize: Int, start: @escaping (LocalProcessTerminalView) -> Void) {
        self.start = start
        super.init(frame: .zero)
        clipsToBounds = true
        terminal.autoresizingMask = [.width, .height]
        setFontSize(fontSize)
        addSubview(terminal)
    }

    required init?(coder: NSCoder) { nil }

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
    let ready: (LocalProcessTerminalView) -> Void
    let ended: (String, Int32?) -> Void

    func makeCoordinator() -> Delegate { Delegate(ended) }

    func makeNSView(context: Context) -> ConsoleViewport {
        let delegate = context.coordinator
        return ConsoleViewport(fontSize: fontSize) { view in
            view.processDelegate = delegate
            var environment = command.environment
            environment["TERM"] = "xterm-256color"
            environment["COLORTERM"] = "truecolor"
            view.startProcess(executable: command.executable.path, args: command.arguments,
                              environment: environment.map { "\($0.key)=\($0.value)" },
                              currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
            ready(view)
            view.window?.makeFirstResponder(view)
        }
    }

    func updateNSView(_ view: ConsoleViewport, context: Context) { view.setFontSize(fontSize) }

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
