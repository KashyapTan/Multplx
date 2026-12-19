import SwiftUI

struct MCPServerForm: View {
    @Binding var draft: MCPDraft
    @State private var panel: NSOpenPanel?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Server name").fontWeight(.medium)
                TextField("e.g. team-docs", text: $draft.name).astraField()
                    .accessibilityLabel("Server name").accessibilityIdentifier("mcp-name")
            }
            HStack(spacing: 2) {
                AstraSegment(title: "Remote URL", selected: draft.remote) { draft.remote = true }
                AstraSegment(title: "Local command", selected: !draft.remote) { draft.remote = false }
            }.padding(3).astraCard()
            VStack(alignment: .leading, spacing: 8) {
                if draft.remote {
                    Text("Server URL").fontWeight(.medium)
                    TextField("https://example.com/mcp", text: $draft.address).astraField()
                        .accessibilityLabel("Server URL").accessibilityIdentifier("mcp-url")
                } else {
                    command
                }
                Text("Settings are saved on disk. Never enter secrets here.")
                    .font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Providers · This workspace only").fontWeight(.medium)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), alignment: .leading)], spacing: 10) {
                    ForEach(ChatHarness.allCases) { provider in
                        Toggle(provider.displayName, isOn: Binding(get: {
                            draft.targets.contains(provider)
                        }, set: { include in
                            if include { draft.targets.insert(provider) }
                            else {
                                draft.targets.remove(provider)
                                if provider == .codex { draft.enableCodex = false }
                            }
                        })).toggleStyle(.checkbox)
                    }
                }
                if draft.targets.contains(.codex) {
                    Divider()
                    Toggle("Enable in new Codex sessions", isOn: $draft.enableCodex)
                        .toggleStyle(.checkbox).accessibilityIdentifier("mcp-enable-codex")
                    Text(draft.remote
                         ? "If enabled, Codex can contact the server and send it data when using tools."
                         : "If enabled, Codex can run this program with your account’s access.")
                        .font(.callout).foregroundStyle(AstraStyle.muted)
                }
                MCPConfigurationNote(draft: draft)
            }.padding(16).astraCard()
        }.autocorrectionDisabled()
    }

    @ViewBuilder private var command: some View {
        Text("Executable").fontWeight(.medium)
        HStack {
            MCPLiteralInput(title: "Executable", prompt: "Absolute executable path", value: $draft.command)
                .accessibilityIdentifier("mcp-command")
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                self.panel = panel
                panel.begin { response in
                    guard self.panel === panel else { return }
                    self.panel = nil
                    if response == .OK, let url = panel.url { draft.command = url.path }
                }
            }
            .disabled(panel != nil)
            .onDisappear {
                let previous = panel
                panel = nil
                previous?.cancel(nil)
            }
        }
        ForEach(Array(draft.arguments.enumerated()), id: \.element.id) { index, argument in
            HStack {
                let label = "Argument \(index + 1)"
                MCPLiteralInput(title: label, prompt: label, value: Binding(
                    get: { draft.arguments.first { $0.id == argument.id }?.value ?? "" },
                    set: { value in
                        if let current = draft.arguments.firstIndex(where: { $0.id == argument.id }) {
                            draft.arguments[current].value = value
                        }
                    }
                )).accessibilityIdentifier("mcp-argument-\(index + 1)")
                AstraIconButton("Remove argument \(index + 1)", icon: "minus") {
                    draft.arguments.removeAll { $0.id == argument.id }
                }
            }
        }
        Button { draft.arguments.append(.init()) } label: { AstraLabel("Add argument", icon: "plus") }
            .disabled(draft.arguments.count >= 64)
    }
}

struct MCPConfigurationNote: View {
    let draft: MCPDraft

    var body: some View {
        let names = draft.providers.filter { $0 != .codex }.map(\.displayName)
        if !names.isEmpty {
            Text("For \(names.formatted()), Multplx saves settings without starting the server.")
                .font(.callout).foregroundStyle(AstraStyle.muted)
        }
    }
}

/// Keep full path values in the user's editor, never in passive labels or tooltips.
private struct MCPLiteralInput: View {
    let title: String
    let prompt: String
    @Binding var value: String
    @FocusState private var focused: Bool

    var body: some View {
        if !focused && (value.hasPrefix("/") || value.contains("=/")) {
            HStack {
                Text(verbatim: (value as NSString).lastPathComponent).lineLimit(1)
                WorkspacePathButton(path: value, actionLabel: "Copy \(title.lowercased())")
                Spacer()
                AstraIconButton("Clear \(title.lowercased())", icon: "circle-x") { value = "" }
            }.padding(.horizontal, 10).frame(height: 38).astraCard(radius: 9)
        } else {
            TextField(prompt, text: $value).focused($focused).astraField().accessibilityLabel(title)
        }
    }
}
