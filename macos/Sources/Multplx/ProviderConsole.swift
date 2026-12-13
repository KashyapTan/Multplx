import SwiftUI
import SwiftTerm

struct ProviderConsole: View {
    @ObservedObject var controller: ChatController
    let provider: ChatHarness
    @State private var showsTranscript = true
    @State private var command: ConsoleCommand?
    @State private var error: String?
    @State private var commandError: String?
    @State private var requestingCommands = false
    @State private var availableCommands: NativeSlashCapabilities?
    @State private var commandSource: UUID?
    @State private var showingCommands = false
    @State private var setting: NativeSettingRequest?
    @State private var terminal: LocalProcessTerminalView?

    var body: some View {
        VStack(spacing: 10) {
            if controller.primaryProvider == provider, let slash = controller.primarySlashContext {
                HStack {
                    ChatSessionControls(telemetry: controller.sessionTelemetry, slash: slash)
                    Spacer()
                    if !controller.messages.isEmpty {
                        Button(showsTranscript ? "Hide Transcript" : "Show Transcript") { showsTranscript.toggle() }
                            .buttonStyle(AstraButtonStyle())
                    }
                    Button(action: showCommands) { AstraLabel("Commands", icon: "command") }
                        .buttonStyle(AstraButtonStyle())
                        .disabled(requestingCommands)
                        .help("Show the provider’s slash commands")
                        .accessibilityIdentifier("provider-commands")
                        .popover(isPresented: $showingCommands) { commandMenu }
                }
            }
            if let commandError {
                AstraLabel(commandError, icon: "circle-info")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            // Always keep the CLI mounted for native controls, prompts and input.
            VSplitView {
                if showsTranscript, controller.primaryProvider == provider, !controller.messages.isEmpty {
                    ProviderTranscript(controller: controller, provider: provider)
                        .frame(minHeight: 100)
                        .id(controller.primarySlashContext?.sourceID)
                }
                ConsolePane(command: command, error: error, onReady: { terminal = $0 }, onExit: { _ in controller.reconnect() })
                    .frame(minHeight: 180)
            }
        }
        .padding(14)
        .accessibilityIdentifier("inline-provider-console")
        .sheet(item: $setting) { NativeSettingView(request: $0) }
        .onChange(of: controller.primarySlashContext?.sourceID) { _, _ in
            showingCommands = false
            availableCommands = nil
            commandSource = nil
            setting = nil
        }
        .task {
            do { command = try await controller.inlineConsoleCommand(for: provider) }
            catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private var commandMenu: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(provider.displayName) commands").font(.headline)
            if let availableCommands, !availableCommands.commands.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(availableCommands.commands) { suggestion in
                            if ["model", "effort", "thinking"].contains(suggestion.name) {
                                Button { useCommand(suggestion.text) } label: { commandLabel(suggestion) }
                                    .buttonStyle(.plain).astraSelection(false)
                            } else {
                                commandLabel(suggestion)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(2)
                }
                .frame(maxHeight: 255)
            }
            Divider()
            Button { useCommand("/") } label: { AstraLabel("Browse all commands in CLI", icon: "square-terminal") }
                .buttonStyle(AstraButtonStyle())
        }
        .padding(12)
        .frame(width: 304, alignment: .leading).astraPanel()
    }

    private func commandLabel(_ suggestion: SlashSuggestion) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(suggestion.text).font(.body.monospaced())
            if let detail = suggestion.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .contentShape(Rectangle())
    }

    private func showCommands() {
        guard let source = controller.primarySlashContext?.sourceID else { return }
        requestingCommands = true
        commandError = nil
        terminal?.window?.makeFirstResponder(nil)
        Task {
            defer { requestingCommands = false }
            do {
                if let capabilities = try await controller.inlineCommandCapabilities(for: provider) {
                    guard controller.primarySlashContext?.sourceID == source else { return }
                    availableCommands = capabilities
                    commandSource = source
                    showingCommands = true
                } else {
                    guard controller.primarySlashContext?.sourceID == source else { return }
                    try await controller.showInlineCommands(for: provider)
                    terminal?.window?.makeFirstResponder(terminal)
                }
            } catch { commandError = error.localizedDescription }
        }
    }

    private func useCommand(_ command: String) {
        showingCommands = false
        guard let source = commandSource, controller.primarySlashContext?.sourceID == source else { return }
        requestingCommands = true
        commandError = nil
        Task {
            defer { requestingCommands = false }
            do {
                guard let slash = controller.primarySlashContext, slash.sourceID == source else { return }
                let invocation = try SlashInvocation(command)
                if ["model", "effort", "thinking"].contains(invocation.name),
                   case .setting(let request) = try await slash.execute(invocation) {
                    guard controller.primarySlashContext?.sourceID == source else { return }
                    setting = request
                } else {
                    guard controller.primarySlashContext?.sourceID == source else { return }
                    try await controller.showInlineCommands(for: provider, invocation: invocation)
                    terminal?.window?.makeFirstResponder(terminal)
                }
            } catch { commandError = error.localizedDescription }
        }
    }
}

/// Keep paging separate from the CLI so revealing earlier messages never remounts the terminal.
struct ProviderTranscript: View {
    @ObservedObject var controller: ChatController
    let provider: ChatHarness
    var restoreAttachments = false
    @State private var anchor: ChatMessage.ID?

    var body: some View {
        VStack(spacing: 8) {
            earlierMessagesControl
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 19) {
                        let rows = restoreAttachments ? controller.messages.map(AgentConversation.restoreAttachments) : controller.messages
                        ChatMessageRows(messages: rows, assistant: provider.displayName)
                    }
                    .chatConversationColumn(inset: 0)
                    .padding(.vertical, 12)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: controller.messages.first?.id) { _, first in
                    guard let previous = anchor, previous != first else { return }
                    anchor = nil
                    let rows = ChatMessageGroup.rows(controller.messages)
                    if let row = rows.first(where: { row in
                        row.first.id == previous || row.continuations.contains { $0.id == previous }
                    }) {
                        proxy.scrollTo(row.id, anchor: .center)
                    }
                }
            }
        }
    }

    @ViewBuilder var earlierMessagesControl: some View {
        if controller.hasEarlierMessages {
            Button {
                anchor = controller.messages.first?.id
                Task {
                    await controller.loadEarlierMessages()
                    if controller.messages.first?.id == anchor { anchor = nil }
                }
            } label: {
                AstraLabel("Load earlier messages", icon: "arrow-up")
            }
            .buttonStyle(AstraButtonStyle())
            .disabled(controller.isLoadingEarlierMessages)
            .accessibilityIdentifier("provider-load-earlier")
        }
    }
}
