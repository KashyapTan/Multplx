import SwiftUI

struct RuntimeSetup: View {
    let workspace: Workspace
    let restoreStatusItem: () -> String
    @Environment(\.dismiss) private var dismiss
    @State private var command: ConsoleCommand?
    @State private var finished = false
    @State private var confirmUpgrade = false
    @State private var revision = 0
    @State private var statusItemResult: String?
    private var environment: [String: String] { PortfolioRuntime.environment }
    private var installed: URL? { try? ChatRuntime.launcherURL() }
    private func tool(_ name: String) -> URL? { ChatRuntime.findExecutable(name, environment: environment) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Workspace settings").font(.title2.bold())
                Spacer()
                if command != nil && finished {
                    Button("Back") { command = nil; finished = false }
                }
                Button("Done") { dismiss() }.disabled(command != nil && !finished)
            }
            Divider()
            if let command {
                ConsolePane(command: command, onExit: { _ in
                    finished = true
                    revision += 1
                    Task { await workspace.reconcile(); await workspace.store.refresh(); workspace.chat.reconnect() }
                }).frame(width: 760, height: 430)
            } else {
                ScrollView {
                    options.id(revision)
                }
                .frame(width: 450, height: 500)
            }
        }.padding(24)
        .interactiveDismissDisabled(command != nil && !finished)
        .confirmationDialog("Run the bundled Multplx installer?", isPresented: $confirmUpgrade) {
            Button("Review upgrade") { install("upgrade") }
        } message: {
            Text("This installs the runtime shipped with this app. The installer will ask before stopping managed sessions or cleaning up stale records. Save active work first.")
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 15) {
            ChatAppearanceSettings()
            Divider()
            if let installed {
                HStack {
                    Label("Multplx installed", systemImage: "checkmark.circle")
                    Spacer()
                    Button("Reconnect Chat", action: workspace.chat.reconnectFromWorkspace)
                        .disabled(workspace.home == nil || workspace.chat.changingConversation)
                }
                Text(verbatim: installed.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if workspace.checking { ProgressView("Running workspace checks…").controlSize(.small) }
                if let error = workspace.startupError { Text(error).textSelection(.enabled) }
                if let warning = workspace.diagnosticsWarning { Text(warning).textSelection(.enabled) }
                if let report = workspace.report, !report.problems.isEmpty {
                    DisclosureGroup("Startup checks · \(report.problems.count) to review") {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(report.problems.indices, id: \.self) { index in
                                    let item = report.problems[index]
                                    Text(item.isPreviousSessionLock ? "Previous session lock" : item.name).font(.headline)
                                    Text(item.message).textSelection(.enabled)
                                    if item.isPreviousSessionLock {
                                        Text("Start or resume a managed conversation to claim the workspace during startup.")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }.frame(height: 160)
                    }
                } else if workspace.report != nil && !workspace.checking && workspace.diagnosticsWarning == nil {
                    Label("Workspace checks passed", systemImage: "checkmark.circle")
                }
                HStack {
                    Button("Run diagnostics") { Task { await workspace.checkWorkspace(full: true) } }
                        .disabled(workspace.checking || workspace.home == nil)
                    Button("Review upgrade and cleanup…") { confirmUpgrade = true }
                }
                Text("If macOS asks for folder access, respond to the prompt to include registered projects in diagnostics.")
                    .font(.caption).foregroundStyle(.secondary)
                if let snapshot = workspace.store.snapshot {
                    Text(snapshot.home).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    let uncertain = snapshot.tasks.filter(\.isReconciliation)
                    if !uncertain.isEmpty {
                        Button("Inspect work needing reconciliation (\(uncertain.count))") {
                            workspace.showTask(uncertain[0].id)
                            dismiss()
                        }
                    }
                }
            } else {
                Text("Install the included Multplx runtime in your user account. This creates the shared workspace for the app and CLI.")
                if workspace.installing {
                    ProgressView("Installing Multplx…").controlSize(.small)
                } else {
                    if let error = workspace.startupError { Text(error).textSelection(.enabled) }
                    Button("Install Multplx") { install("install") }.buttonStyle(.borderedProminent)
                }
            }
            Divider()
            Text("Local tools").font(.headline)
            let missing = ["tmux", "jq", "gh"].filter { tool($0) == nil }
            if missing.isEmpty {
                Label("tmux, jq and GitHub CLI available", systemImage: "checkmark.circle")
            } else {
                Text("Missing " + missing.joined(separator: ", "))
                if let brew = tool("brew") {
                    Button("Install missing tools with Homebrew") { launch(brew, ["install"] + missing) }
                } else { Link("Get Homebrew", destination: URL(string: "https://brew.sh")!) }
            }
            if let codex = tool("codex") {
                HStack {
                    Label("Codex CLI available", systemImage: "checkmark.circle")
                    Spacer()
                    Button("Sign in to Codex") { launch(codex, ["login"]) }
                }
            } else if let brew = tool("brew") {
                Button("Install Codex CLI with Homebrew") { launch(brew, ["install", "--cask", "codex"]) }
            } else { Link("Get Codex CLI", destination: URL(string: "https://developers.openai.com/codex/cli/")!) }
            if let installed {
                Divider()
                Text("Terminal workspace").font(.headline)
                Text("Manage projects, choose a harness or reconnect through the full Multplx CLI.")
                    .foregroundStyle(.secondary)
                Button("Open Multplx CLI") { launch(installed, []) }
            }
            Divider()
            HStack {
                Text("Menu bar").font(.headline)
                Spacer()
                Button("Restore menu bar item") { statusItemResult = restoreStatusItem() }
            }
            if let statusItemResult { Text(statusItemResult).font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func install(_ action: String) {
        guard let script = Bundle.main.url(forResource: "RuntimeSetup", withExtension: "sh") else { return }
        launch(URL(fileURLWithPath: "/bin/bash"), [script.path, action])
    }

    private func launch(_ executable: URL, _ arguments: [String]) {
        command = (executable, arguments, environment)
    }
}
