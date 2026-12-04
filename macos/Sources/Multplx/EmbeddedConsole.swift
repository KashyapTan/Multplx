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
            HStack {
                Label("Orchestrator CLI", systemImage: "terminal").font(.headline)
                Spacer()
                Button("Back to chat") { dismiss() }
            }.padding()
            if let command {
                ConsolePane(command: command, draft: initialText)
            } else if let error {
                ContentUnavailableView(error, systemImage: "terminal")
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .frame(minWidth: 780, idealWidth: 940, minHeight: 480, idealHeight: 640)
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

    var body: some View {
        VStack(spacing: 0) {
            if let draft, !draft.isEmpty, !inserted {
                HStack {
                    Text(draft).font(.body.monospaced()).lineLimit(1).textSelection(.enabled)
                    Spacer()
                    Button("Insert into CLI") {
                        guard let terminal else { return }
                        terminal.pasteText(draft)
                        terminal.window?.makeFirstResponder(terminal)
                        inserted = true
                    }.disabled(terminal == nil || status != nil || draft.contains("\u{1b}"))
                }.padding(10)
            }
            TerminalHost(command: command, ready: { terminal = $0 }, ended: { message, code in
                status = message
                onExit(code)
            })
            if let status { Text(status).padding(10).textSelection(.enabled) }
        }
    }
}

private struct TerminalHost: NSViewRepresentable {
    let command: ConsoleCommand
    let ready: (LocalProcessTerminalView) -> Void
    let ended: (String, Int32?) -> Void

    func makeCoordinator() -> Delegate { Delegate(ended) }

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 900, height: 540))
        view.processDelegate = context.coordinator
        var environment = command.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        view.startProcess(executable: command.executable.path, args: command.arguments,
                          environment: environment.map { "\($0.key)=\($0.value)" },
                          currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
        DispatchQueue.main.async {
            ready(view)
            view.window?.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ view: LocalProcessTerminalView, context: Context) {}

    static func dismantleNSView(_ view: LocalProcessTerminalView, coordinator: Delegate) {
        view.processDelegate = nil
        view.terminate()
    }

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
