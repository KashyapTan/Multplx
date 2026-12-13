import AppKit
import Foundation

/// Binds slash commands to the current attempt and the actual foreground provider.
struct ManagedSlashPane {
    struct Receipt: Decodable, Equatable {
        struct Binding: Decodable, Equatable {
            let socket: String?
            let pane: String?
            let session: String?
            let terminal: String?
            let surface: String?
        }

        let schema: String
        let task: String
        let attempt: String
        let harness: ChatHarness
        let backend: String
        let owner: ChatTarget.Owner
        let binding: Binding
    }

    private struct Request: Encodable {
        let route: ManagedChatRoute
        let harness: ChatHarness
        let focusOwner: ChatTarget.Owner?
    }

    let route: ManagedChatRoute
    let provider: ChatHarness
    let home: URL
    let environment: [String: String]
    let receipt: Receipt

    static func connect(route: ManagedChatRoute, provider: ChatHarness, home: URL,
                        environment: [String: String]) async throws -> Self {
        let home = try ChatRuntime.canonicalSlashHome(home)
        var env = environment
        for key in ["MX_TASK_ID", "MX_REPORT_STATE_OVERRIDE", "MX_STATE_OVERRIDE", "TMUX", "TMUX_PANE",
                    "HERDR_ENV", "HERDR_PANE_ID", "CMUX_WORKSPACE_ID", "CMUX_SURFACE_ID"] {
            env.removeValue(forKey: key)
        }
        env["MX_HOME"] = home.path
        if env["HOME"]?.hasPrefix("/") != true {
            env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        }
        let receipt = try await read(route: route, provider: provider, home: home, environment: env)
        return Self(route: route, provider: provider, home: home, environment: env, receipt: receipt)
    }

    @MainActor func session() async throws -> SlashConsoleSession {
        try await verify()
        let binding = receipt.binding
        switch route.backend {
        case "tmux":
            if let socket = binding.socket, socket.hasPrefix("/"), let pane = binding.pane,
               pane.hasPrefix("%"), UInt64(pane.dropFirst()) != nil,
               let tmux = executable("tmux", override: "MX_TMUX_BIN") {
                let arguments = ["-S", socket, "attach-session", "-f", "active-pane", "-t", pane]
                return SlashConsoleSession(command: (tmux, arguments, environment), activate: { invocation in
                    try await activateTmux(invocation, tmux: tmux, socket: socket, pane: pane)
                })
            }
        case "herdr":
            if let session = binding.session, let terminal = binding.terminal,
               let herdr = executable("herdr", override: "MX_HERDR_BIN") {
                let arguments = ["--session", session, "terminal", "attach", terminal]
                return SlashConsoleSession(command: (herdr, arguments, environment), activateInTerminal: activate)
            }
        case "cmux":
            if binding.surface == route.endpoint {
                return SlashConsoleSession(command: nil, openExternal: {
                    let current = try await Self.read(route: route, provider: provider, home: home,
                                                      environment: environment, focusOwner: receipt.owner)
                    guard current == receipt else { throw changed }
                    _ = NSRunningApplication.runningApplications(withBundleIdentifier: "com.cmuxterm.app").first?.activate()
                })
            }
        default: break
        }
        throw ChatFailure.unavailable("The selected worker has no attachable \(provider.displayName) terminal.")
    }

    private func executable(_ name: String, override: String) -> URL? {
        guard let path = environment[override] else { return ChatRuntime.findExecutable(name, environment: environment) }
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static func read(route: ManagedChatRoute, provider: ChatHarness, home: URL,
                             environment: [String: String], focusOwner: ChatTarget.Owner? = nil) async throws -> Receipt {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let payload = try encoder.encode(Request(route: route, harness: provider, focusOwner: focusOwner))
        let data = try await ChatRuntime.command(
            PortfolioRuntime.defaultExecutable(environment: environment),
            ["send", "--workspace-console", home.path], environment: environment, input: payload, timeout: 15
        )
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.schema == "mx-workspace-console.v1", receipt.task == route.task,
              receipt.attempt == route.attempt, receipt.backend == route.backend, receipt.harness == provider,
              receipt.owner.pid > 1, !receipt.owner.marker.isEmpty else {
            throw ChatFailure.unavailable("The Multplx runtime could not verify the worker's terminal. Check Workspace settings for runtime updates.")
        }
        return receipt
    }

    private var changed: ChatFailure {
        .unavailable("The selected \(provider.displayName) terminal changed. Reopen its command menu.")
    }

    private func verify() async throws {
        try Task.checkCancellation()
        let current = try await Self.read(route: route, provider: provider, home: home, environment: environment)
        guard current == receipt else { throw changed }
        try Task.checkCancellation()
    }

    @MainActor
    private func activate(_ invocation: SlashInvocation, input: SlashTerminalInput) async throws {
        try await drive(invocation, read: { input.snapshot() }, write: { input.send($0) })
    }

    private func activateTmux(_ invocation: SlashInvocation, tmux: URL, socket: String, pane: String) async throws {
        func run(_ arguments: [String]) async throws -> String {
            String(decoding: try await ChatRuntime.command(tmux, ["-S", socket] + arguments, environment: environment),
                   as: UTF8.self)
        }
        try await drive(invocation, read: {
            let coordinates = try await run(["display-message", "-p", "-t", pane,
                                             "#{pane_id} #{pane_dead} #{pane_in_mode} #{cursor_x} #{cursor_y}"])
            let fields = coordinates.split(whereSeparator: \.isWhitespace)
            guard fields.count == 5, fields[0] == pane, fields[1] == "0", fields[2] == "0",
                  let x = Int(fields[3]), let y = Int(fields[4]) else { return nil }
            let capture = try await run(["capture-pane", "-p", "-t", pane])
            let screen = SlashTerminalScreen(capture, y: y)
            var hasDraft = false
            if screen.isEmptyPrompt(provider: provider, x: x) {
                let row = String(y)
                let styled = try await run(["capture-pane", "-e", "-p", "-t", pane, "-S", row, "-E", row])
                let plain = try await ChatRuntime.command(
                    PortfolioRuntime.defaultExecutable(environment: environment),
                    ["primitive", "composer-strip-ghost"], environment: environment, input: Data(styled.utf8)
                )
                let content = String(decoding: plain, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                hasDraft = !content.isEmpty && content != SlashTerminalScreen.promptMarker(for: provider)
            }
            return (screen, x, hasDraft)
        }, write: { text in
            try await verify()
            if text == "\r" {
                _ = try await run(["send-keys", "-t", pane, "Enter"])
            } else {
                _ = try await run(["send-keys", "-t", pane, "-l", "--", text])
            }
        })
    }

    @MainActor
    private func drive(_ invocation: SlashInvocation, read: () async throws -> SlashTerminalInput.Snapshot?,
                       write: (String) async throws -> Void) async throws {
        let name = provider == .codex && invocation.name == "effort" ? "model" : invocation.name
        guard invocation.name != "effort" || provider != .codex || invocation.arguments.isEmpty else {
            throw ChatFailure.unavailable("Open /effort without an argument to choose Codex reasoning effort.")
        }
        // SwiftTerm starts its client before the backend sends the first live frame.
        for _ in 0..<8 {
            if let start = try await read(), !start.hasDraft,
               start.screen.isEmptyPrompt(provider: provider, x: start.x) { break }
            try await Task.sleep(for: .milliseconds(125))
        }
        try await verify()
        guard let start = try await read(), !start.hasDraft, start.screen.isEmptyPrompt(provider: provider, x: start.x) else {
            throw ChatFailure.unavailable("The provider console is busy or its composer is in use. Finish there, then try the command again.")
        }
        let command = "/" + name
        try await write(command)
        if invocation.isBrowser { return }
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(100))
            if let draft = try await read(), draft.screen.hasDraft(command, provider: provider),
               draft.screen.selects(name, provider: provider) { break }
        }
        try await verify()
        guard let draft = try await read(), draft.screen.hasDraft(command, provider: provider),
              draft.screen.selects(name, provider: provider) else {
            throw ChatFailure.unavailable("The command is in the provider console. Check its live suggestions before submitting it.")
        }
        if !invocation.arguments.isEmpty {
            try await write(" " + invocation.arguments)
            try await Task.sleep(for: .milliseconds(125))
            try await verify()
            guard let draft = try await read(),
                  draft.screen.hasDraft(command + " " + invocation.arguments, provider: provider) else {
                throw ChatFailure.unavailable("Review the command and its arguments in the provider console before submitting.")
            }
        }
        try await write("\r")
    }
}
