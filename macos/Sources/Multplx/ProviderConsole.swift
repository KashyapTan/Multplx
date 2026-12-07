import SwiftUI

struct ProviderConsole: View {
    @ObservedObject var controller: ChatController
    let provider: ChatHarness
    @State private var command: ConsoleCommand?
    @State private var error: String?
    @State private var commandError: String?
    @State private var requestingCommands = false

    var body: some View {
        VStack(spacing: 10) {
            if let commandError {
                Label(commandError, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ConsolePane(command: command, error: error,
                        onCommands: controller.primaryProvider == provider && !requestingCommands ? showCommands : nil,
                        onExit: { _ in controller.reconnect() })
        }
        .padding(14)
        .accessibilityIdentifier("inline-provider-console")
        .task {
            do { command = try await controller.inlineConsoleCommand(for: provider) }
            catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func showCommands() {
        requestingCommands = true
        commandError = nil
        Task {
            defer { requestingCommands = false }
            do { try await controller.showInlineCommands(for: provider) }
            catch { commandError = error.localizedDescription }
        }
    }
}
