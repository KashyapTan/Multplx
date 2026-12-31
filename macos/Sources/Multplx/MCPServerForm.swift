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
                    .disabled(draft.editing != nil)
            }
            if draft.editing?.canEditLocal != true {
                HStack(spacing: 2) {
                    AstraSegment(title: "Remote URL", selected: draft.remote) { draft.remote = true }
                    AstraSegment(title: "Local command", selected: !draft.remote) { draft.remote = false }
                }.padding(3).astraCard()
            }
            VStack(alignment: .leading, spacing: 8) {
                if draft.remote {
                    Text("Server URL").fontWeight(.medium)
                    TextField("https://example.com/mcp", text: $draft.address).astraField()
                        .accessibilityLabel("Server URL").accessibilityIdentifier("mcp-url")
                } else {
                    command
                }
                Text("Settings are saved on disk. Never enter secrets here.")
                    .font(.astra(size: 13)).foregroundStyle(AstraStyle.muted)
            }
            if draft.usesLibrary { library } else { profiles }
        }.font(SettingsLayout.rowFont).autocorrectionDisabled()
        .onDisappear {
            let previous = panel
            panel = nil
            previous?.cancel(nil)
        }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Tool library · This workspace only").fontWeight(.medium)
            LibraryMenus(audience: draft.audience) { draft.audience = $0 }
            if draft.editing != nil {
                Text("Saving stops the previous command and clears its credential bindings. Review access before enabling it again.")
                Toggle("Enable the updated command", isOn: $draft.enableLocal)
                    .toggleStyle(.checkbox).astraControlHover().accessibilityIdentifier("mcp-edit-enable-local")
                    .onChange(of: draft.enableLocal) { _, enabled in
                        if !enabled { draft.autostart = false }
                    }
            }
            Toggle("Start now and when Multplx opens", isOn: $draft.autostart)
                .disabled(draft.editing != nil && !draft.enableLocal)
                .toggleStyle(.checkbox).astraControlHover().accessibilityIdentifier("mcp-autostart")
            Text("Leave off to start on demand. Agents need Full Access. Provider and organization rules still apply.")
                .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
        }.padding(16).astraCard()
    }

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Providers · This workspace only").fontWeight(.medium)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), alignment: .leading)], spacing: 10) {
                ForEach(ChatHarness.allCases) { provider in
                    Toggle(isOn: Binding(get: {
                        draft.targets.contains(provider)
                    }, set: { include in
                        if include { draft.targets.insert(provider) }
                        else {
                            draft.targets.remove(provider)
                            if provider == .codex { draft.enableCodex = false }
                        }
                    })) {
                        HStack(spacing: 6) {
                            ProviderMark(provider: provider, size: 12)
                            Text(provider.displayName)
                        }
                    }.toggleStyle(.checkbox).astraControlHover()
                    .accessibilityLabel(provider.displayName)
                }
            }
            if draft.editing != nil && (draft.targets.contains(.codex) || draft.editing?.codexEnabled == true) {
                Text("Saving turns off this server for new Codex sessions. Enable it separately after review.")
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            } else if draft.targets.contains(.codex) {
                Divider()
                Toggle("Enable in new Codex sessions", isOn: $draft.enableCodex)
                    .toggleStyle(.checkbox).astraControlHover().accessibilityIdentifier("mcp-enable-codex")
                Text(draft.remote
                     ? "If enabled, Codex can contact the server and send it data when using tools."
                     : "If enabled, Codex can run this program with your account’s access.")
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            }
            MCPConfigurationNote(draft: draft)
        }.padding(16).astraCard()
    }

    private func choose(directory: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.allowsMultipleSelection = false
        self.panel = panel
        panel.begin { response in
            guard self.panel === panel else { return }
            self.panel = nil
            guard response == .OK, let url = panel.url else { return }
            if directory { draft.cwd = url.path } else { draft.command = url.path }
        }
    }

    @ViewBuilder private var command: some View {
        if draft.editing == nil {
            HStack(spacing: 2) {
                AstraSegment(title: "Tool library", selected: !draft.workspaceSettings) { draft.workspaceSettings = false }
                AstraSegment(title: "Workspace settings", selected: draft.workspaceSettings) { draft.workspaceSettings = true }
            }.padding(3).astraCard()
        }
        Text("Executable").fontWeight(.medium)
        HStack {
            let prompt = draft.usesLibrary ? "Program name or path" : "Absolute executable path"
            MCPLiteralInput(title: "Executable", prompt: prompt, value: $draft.command)
                .accessibilityIdentifier("mcp-command")
            Button("Choose…") { choose(directory: false) }.disabled(panel != nil)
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
                ), previous: index > 0 && index <= draft.arguments.count ? draft.arguments[index - 1].value : nil)
                .accessibilityIdentifier("mcp-argument-\(index + 1)")
                AstraIconButton("Remove argument \(index + 1)", icon: "minus") {
                    draft.arguments.removeAll { $0.id == argument.id }
                }
            }
        }
        Button { draft.arguments.append(.init()) } label: { AstraLabel("Add argument", icon: "plus") }
            .disabled(draft.arguments.count >= 64)
        if draft.usesLibrary {
            Text("Working directory · Optional").fontWeight(.medium)
            HStack {
                MCPLiteralInput(title: "Working directory", prompt: "Absolute folder path", value: $draft.cwd)
                    .accessibilityIdentifier("mcp-cwd")
                Button("Choose folder…") { choose(directory: true) }.disabled(panel != nil)
            }
            Text("Environment variable names · Optional").fontWeight(.medium)
            TextField("e.g. API_TOKEN, DB_HOST", text: $draft.environment).astraField()
                .accessibilityLabel("Environment variable names").accessibilityIdentifier("mcp-env-vars")
        }
    }
}

struct MCPConfigurationNote: View {
    let draft: MCPDraft

    var body: some View {
        let names = draft.providers.filter { $0 != .codex }.map(\.displayName)
        if !names.isEmpty {
            Text("For \(names.formatted()), Multplx saves settings without starting the server.")
                .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
        }
    }
}

/// Keep full path values in the user's editor, never in passive labels or tooltips.
private struct MCPLiteralInput: View {
    let title: String
    let prompt: String
    @Binding var value: String
    var previous: String?
    @FocusState private var focused: Bool
    @State private var editing = false

    var body: some View {
        if !editing && !focused && value.contains("/") {
            HStack {
                if case let .path(option, path) = ToolArgument(value, previous: previous) {
                    Text(verbatim: (option.isEmpty ? "" : option + "=") + WorkspaceLocation.pathLabel(path))
                        .lineLimit(1).truncationMode(.middle)
                    WorkspacePathButton(path: path, actionLabel: "Copy \(title.lowercased()) path")
                } else {
                    Text(verbatim: title)
                }
                Spacer()
                AstraIconButton("Edit \(title.lowercased())", icon: "pencil") { editing = true }
                AstraIconButton("Clear \(title.lowercased())", icon: "circle-x") { value = "" }
            }.padding(.horizontal, 10).frame(minHeight: 38).astraCard(radius: 9)
        } else {
            TextField(prompt, text: $value).focused($focused).astraField().accessibilityLabel(title)
                .onAppear { if editing { focused = true } }
                .onChange(of: focused) { _, active in if !active { editing = false } }
        }
    }
}
