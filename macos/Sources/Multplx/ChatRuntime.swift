import AppKit
import CryptoKit
import Darwin
import Foundation

enum ChatHarness: String, CaseIterable, Identifiable, Codable {
    case codex, claude, cursor, pi

    var id: Self { self }

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .cursor: "Cursor"
        case .pi: "Pi"
        }
    }

    fileprivate var executableNames: [String] { self == .cursor ? ["agent", "cursor-agent"] : [rawValue] }

    fileprivate var executableOverride: String {
        switch self {
        case .codex: "MX_REAL_CODEX"
        case .claude: "MX_REAL_CLAUDE"
        case .cursor: "MX_REAL_CURSOR_AGENT"
        case .pi: "MX_REAL_PI"
        }
    }
}

struct ChatTarget: Decodable, Equatable {
    struct Owner: Codable, Equatable {
        let pid: UInt32
        let marker: String
    }

    let thread: String
    let codexHome: String
    let executable: String
    let owner: Owner
    let cwd: String?
    let socket: String?

    enum CodingKeys: String, CodingKey {
        case codexHome = "codex_home"
        case thread, executable, owner, cwd, socket
    }

    func ownsLock(in state: URL) -> Bool {
        guard let bytes = ChatRuntime.readRegular(state.appendingPathComponent(".lock"), limit: 32) else { return false }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == String(owner.pid)
    }

    func verified(in state: URL, environment: [String: String]) async throws -> Bool {
        guard UUID(uuidString: thread) != nil, owner.pid > 1,
              codexHome.hasPrefix("/"), executable.hasPrefix("/"),
              ownsLock(in: state)
        else { return false }

        let result: Data
        do {
            result = try await ChatRuntime.command(
                URL(fileURLWithPath: "/bin/ps"),
                ["-p", String(owner.pid), "-o", "lstart=", "-o", "command="],
                environment: environment.merging(["LC_ALL": "C"]) { _, value in value }
            )
        } catch {
            // A stopped managed session can leave its readiness receipt and lock behind.
            if let pid = pid_t(exactly: owner.pid), Darwin.kill(pid, 0) == -1, errno == ESRCH {
                return false
            }
            throw error
        }
        let current = String(decoding: result, as: UTF8.self)
            .drop(while: { $0.isWhitespace })
            .reversed().drop(while: { $0 == "\n" }).reversed()
        return String(current) == owner.marker
    }

    func providerExecutable(environment: [String: String]) throws -> URL {
        let recorded = URL(fileURLWithPath: executable)
        if FileManager.default.isExecutableFile(atPath: recorded.path) { return recorded }
        if socket != nil {
            throw ChatFailure.unavailable("The managed Codex server's recorded CLI is unavailable.")
        }

        let filesystem = FileManager.default
        let shimDirectory = environment["MX_SHIM_DIR"].map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }
        let candidates = [environment["MX_REAL_CODEX"]].compactMap { $0 } +
            (environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/codex" }
        for path in candidates where path.hasPrefix("/") && filesystem.isExecutableFile(atPath: path) {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let directory = resolved.deletingLastPathComponent().path
            guard directory != shimDirectory, !directory.hasSuffix("/share/shell/shims") else { continue }
            return resolved
        }
        throw ChatFailure.unavailable("The verified Codex session is running, but its recorded CLI is unavailable. Install Codex or restore it to the app’s PATH, then reconnect.")
    }

    func managedProxy(home: URL, environment: [String: String]) throws -> ConsoleCommand? {
        guard let socket else { return nil }
        guard socket.hasPrefix("/"), cwd?.hasPrefix("/") == true else {
            throw ChatFailure.unavailable("The managed Codex route has an invalid workspace or socket.")
        }
        return (try ChatRuntime.launcherURL(environment: environment),
                ["chat", "codex", "--mx-codex-proxy", thread, socket],
                environment.merging(["MX_HOME": home.path]) { _, value in value })
    }
}

enum ChatRuntime {
    static let startupPrompt = "\u{2063}MULTPLX_OP: v1 session-start: Run `bin/mx-session-start.sh` now, exactly once, before executing any other instructions."

    struct Launch: Equatable {
        let id = UUID()
        let home: URL
        let executable: URL
        let arguments: [String]
        let environment: [String: String]

        var provider: ChatHarness? {
            arguments.dropFirst().first.flatMap(ChatHarness.init(rawValue:))
        }

        var command: (executable: URL, arguments: [String], environment: [String: String]) {
            (executable, arguments, environment)
        }

        var isManagedCodex: Bool { arguments.dropFirst(2).first == "--mx-app-server" }

        var consoleCommand: ConsoleCommand {
            guard isManagedCodex else { return command }
            let resume = arguments.dropFirst(3).first.map { ["resume", $0] } ?? []
            return (executable, ["chat", "codex"] + resume + [ChatRuntime.startupPrompt], environment)
        }

        // Terminal and a reused tmux server may have a different environment
        // from Settings. A primary can dispatch to any of these providers.
        // Never serialize arbitrary environment values (in particular tokens).
        private var transportArguments: [String] {
            var clear: [String] = []
            var paths = ["MX_HOME=" + home.path, "MX_CONFIG_OVERRIDE=" + home.appendingPathComponent("config").path]
            for key in ChatRuntime.profileDirectories {
                if let value = environment[key], value.hasPrefix("/") {
                    paths.append(key + "=" + value)
                } else {
                    clear += ["-u", key]
                }
            }
            return ["/usr/bin/env"] + clear + paths + [executable.path] + arguments
        }

        var terminalInvocation: String {
            let path = environment["PATH"] ?? "/usr/bin:/bin"
            return "PATH=\(ChatRuntime.quote(path)) exec " + transportArguments.map(ChatRuntime.quote).joined(separator: " ")
        }

        var detachedArguments: [String] {
            [
                "-L", ChatRuntime.socketName(home), "new-session", "-d", "-s", "orchestrator",
                "-x", "120", "-y", "36", "-c", home.path
            ] + transportArguments
        }
    }

    private static let profileDirectories = ["CODEX_HOME", "CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR"]

    private static func launchEnvironment(home: URL, environment: [String: String]) throws -> [String: String] {
        var environment = environment
        environment.removeValue(forKey: "TMUX")
        environment.removeValue(forKey: "TMUX_PANE")
        environment["MX_HOME"] = home.path
        environment["MX_CONFIG_OVERRIDE"] = home.appendingPathComponent("config").path
        for key in profileDirectories {
            guard let value = environment[key], !value.isEmpty else {
                environment.removeValue(forKey: key)
                continue
            }
            guard value.hasPrefix("/") else {
                throw ChatFailure.unavailable("Use an absolute directory for \(key) before starting Chat.")
            }
        }
        return environment
    }

    enum StartupTransport {
        case detached
        case terminal
    }

    struct Primary: Decodable {
        let status: String
        let reason: String
        let provider: String?
        let identityVerified: Bool

        enum CodingKeys: String, CodingKey {
            case status, reason, provider
            case identityVerified = "identity_verified"
        }
    }

    struct WorkerReceipt: Decodable {
        struct Binding: Decodable {
            struct Attempt: Decodable {
                let id: String
                let generation: Int
                let revision: Int

                enum CodingKeys: String, CodingKey {
                    case id, generation
                    case revision = "brief_revision"
                }
            }

            let sessionID: String
            let transcriptPath: String?
            let provider: String?
            let leafID: String?
            let taskID: String?
            let ownerState: String?
            let backend: String?
            let endpoint: String?
            let attempt: Attempt?

            enum CodingKeys: String, CodingKey {
                case sessionID = "session_id"
                case transcriptPath = "transcript_path"
                case provider
                case leafID = "leaf_id"
                case taskID = "task_id"
                case ownerState = "owner_state"
                case backend, endpoint, attempt
            }
        }

        let binding: Binding
        let transcriptAvailable: Bool
        let bindingKind: String?

        enum CodingKeys: String, CodingKey {
            case binding = "provider_session"
            case transcriptAvailable = "transcript_available"
            case bindingKind = "binding"
        }

        func matches(_ route: ManagedChatRoute) -> Bool {
            bindingKind == "current-task-attempt"
                && binding.taskID == route.task && binding.ownerState == route.ownerState
                && (binding.endpoint == nil || binding.endpoint == route.endpoint)
                && binding.backend == route.backend && binding.attempt?.id == route.attempt
                && binding.attempt?.generation == route.generation && binding.attempt?.revision == route.revision
        }
    }

    private struct TerminalRoute: Decodable {
        struct Owner: Decodable { let pid: UInt32 }
        let schema: String
        let home: String
        let state: String
        let backend: String?
        let pane: String?
        let socket: String?
        let owner: Owner

        enum CodingKeys: String, CodingKey {
            case schema, home, state, backend, pane, owner
            case socket = "tmux_socket"
        }
    }

    static func primary(home: URL, environment: [String: String]) async throws -> Primary {
        let data = try await command(
            PortfolioRuntime.defaultExecutable(environment: environment),
            ["primary-observation", home.path, home.appendingPathComponent("state").path],
            environment: environment
        )
        return try JSONDecoder().decode(Primary.self, from: data)
    }

    static func target(home: URL) -> ChatTarget? {
        guard let data = readRegular(home.appendingPathComponent("state/.codex-idle-hook-ready.json"), limit: 16_384)
        else { return nil }
        return try? JSONDecoder().decode(ChatTarget.self, from: data)
    }

    static func managedStartFailure(home: URL) -> String? {
        guard let data = readRegular(home.appendingPathComponent("state/.codex-managed-start-error"), limit: 4_096),
              let message = String(data: data, encoding: .utf8), !message.isEmpty else { return nil }
        return message
    }

    static func rememberedHarness(in home: URL) -> String {
        preferredHarness(in: home)?.rawValue ?? ChatHarness.codex.rawValue
    }

    static func preferredHarness(in home: URL) -> ChatHarness? {
        if let primary = ModelDefaults.primary(in: home) { return primary.harness }
        let data = readRegular(home.appendingPathComponent("config/primary-harness"), limit: 32) ?? Data()
        let name = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatHarness(rawValue: name)
    }

    static func detectedHarnesses(environment: [String: String]) -> Set<ChatHarness> {
        Set(ChatHarness.allCases.filter { harnessExecutable($0, environment: environment) != nil })
    }

    static func harnessExecutable(_ harness: ChatHarness, environment: [String: String]) -> URL? {
        let shim = environment["MX_SHIM_DIR"].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        func isProvider(_ url: URL) -> Bool {
            let directory = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            return directory != shim && !directory.hasSuffix("/share/shell/shims")
                && FileManager.default.isExecutableFile(atPath: url.path)
                && (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        if environment["MULTPLX_ACTIVE"] == "1",
           let recorded = environment[harness.executableOverride], recorded.hasPrefix("/") {
            let url = URL(fileURLWithPath: recorded)
            if isProvider(url) { return url }
        }
        let path = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
        for name in harness.executableNames {
            for directory in path {
                let url = URL(fileURLWithPath: String(directory), isDirectory: true).appendingPathComponent(name)
                if isProvider(url) { return url }
            }
        }
        return nil
    }

    static func launchCommand(home: URL, threadID: String? = nil, provider choice: String? = nil,
                              codexHome: URL? = nil, resumePicker: Bool = false, managedCodex: Bool = false,
                              environment: [String: String]) throws -> Launch {
        let launcher = try launcherURL(environment: environment)
        let providerName = threadID == nil ? choice ?? rememberedHarness(in: home) : "codex"
        guard let provider = ChatHarness(rawValue: providerName) else {
            throw ChatFailure.unavailable("Select Codex, Claude, Cursor or Pi.")
        }
        guard !resumePicker || (provider != .codex && threadID == nil) else {
            throw ChatFailure.unavailable("Choose a saved Codex conversation from its history.")
        }
        let providerArguments: [String]
        if provider == .codex && managedCodex {
            providerArguments = ["--mx-app-server"] + (threadID.map { [$0] } ?? [])
        } else {
            providerArguments = resumePicker ? ["--resume"] : (threadID.map { ["resume", $0] } ?? []) + [startupPrompt]
        }
        var environment = environment
        if provider == .codex, let codexHome { environment["CODEX_HOME"] = codexHome.path }
        environment = try launchEnvironment(home: home, environment: environment)
        guard harnessExecutable(provider, environment: environment) != nil else {
            throw ChatFailure.unavailable("The \(provider.displayName) CLI is missing from the app’s PATH.")
        }
        return Launch(home: home, executable: launcher,
                      arguments: ["chat", provider.rawValue] + providerArguments, environment: environment)
    }

    static func start(_ launch: Launch) async throws -> StartupTransport {
        if launch.isManagedCodex {
            let help = try? await command(launch.executable, ["--help"], environment: launch.environment)
            guard let help, String(decoding: help, as: UTF8.self).contains("multplx chat codex --mx-app-server") else {
                throw ChatFailure.unavailable("Update the installed Multplx runtime to start Codex in Chat. The Console can still open this conversation.")
            }
        }
        guard let tmux = findExecutable("tmux", environment: launch.environment) else {
            try await openTerminal(home: launch.home, attach: false, launch: launch)
            return .terminal
        }
        // A native desktop launch owns a separate tmux server for this operational home.
        // The CLI still verifies its own launch reservation and canonical session lock.
        try await command(tmux, launch.detachedArguments, environment: launch.environment)
        return .detached
    }

    static func terminalCommand(home: URL, provider: ChatHarness? = nil, environment: [String: String]) async throws
      -> (executable: URL, arguments: [String], environment: [String: String]) {
        var environment = environment
        environment["MX_HOME"] = home.path
        environment.removeValue(forKey: "TMUX")
        environment.removeValue(forKey: "TMUX_PANE")
        if let command = try await managedConsoleCommand(home: home, environment: environment) {
            return command
        }
        if let command = await ownedConsoleCommand(home: home, environment: environment) {
            return command
        }
        return (try launcherURL(environment: environment), ["chat", provider?.rawValue ?? rememberedHarness(in: home)],
                try launchEnvironment(home: home, environment: environment))
    }

    static func managedConsoleCommand(home: URL, environment: [String: String]) async throws -> ConsoleCommand? {
        guard let target = target(home: home), let socket = target.socket,
              try await target.verified(in: home.appendingPathComponent("state"), environment: environment) else { return nil }
        return (try launcherURL(environment: environment), ["chat", "codex", "--mx-codex-console", target.thread, socket],
                environment.merging(["MX_HOME": home.path]) { _, value in value })
    }

    static func stopManaged(home: URL, target: ChatTarget, environment: [String: String]) async throws {
        guard let socket = target.socket, Self.target(home: home) == target,
              try await target.verified(in: home.appendingPathComponent("state"), environment: environment) else {
            throw ChatFailure.unavailable("The managed Codex conversation changed before it could be stopped.")
        }
        _ = try await command(try launcherURL(environment: environment),
                              ["chat", "codex", "--mx-codex-stop", target.thread, socket],
                              environment: environment.merging(["MX_HOME": home.path]) { _, value in value })
    }

    static func ownedConsoleCommand(home: URL, environment: [String: String]) async -> ConsoleCommand? {
        var environment = environment
        environment.removeValue(forKey: "TMUX")
        environment.removeValue(forKey: "TMUX_PANE")
        guard let tmux = findExecutable("tmux", environment: environment) else { return nil }
        let server = ["-L", socketName(home)]
        let session = ["-t", "=orchestrator"]
        guard (try? await command(tmux, server + ["has-session"] + session, environment: environment)) != nil else { return nil }
        await adjustStockConsoleStatus(tmux: tmux, server: server, environment: environment)
        return (tmux, server + ["attach-session"] + session, environment)
    }

    private static func adjustStockConsoleStatus(tmux: URL, server: [String], environment: [String: String]) async {
        // This socket belongs to the app. Keep existing session styles and custom defaults.
        let session = ["-t", "=orchestrator:"]
        guard let data = try? await command(tmux, server + ["show-options", "-Av"] + session + ["status-style"],
                                            environment: environment)
        else { return }
        let style = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard style == "bg=green,fg=black" || style == "fg=black,bg=green" else { return }
        _ = try? await command(tmux, server + ["set-option", "-o"] + session + ["status-style", "fg=default,bg=default,dim"],
                               environment: environment)
    }

    static func hasOwnedConsole(home: URL, environment: [String: String] = PortfolioRuntime.environment) async -> Bool {
        guard let tmux = findExecutable("tmux", environment: environment) else { return false }
        let args = ["-L", socketName(home), "has-session", "-t", "=orchestrator"]
        return (try? await command(tmux, args, environment: environment)) != nil
    }

    static func consoleApproval(home: URL, target: ChatTarget, environment: [String: String]) async -> String? {
        let state = home.appendingPathComponent("state")
        guard let data = readRegular(state.appendingPathComponent("workspace-connection.json"), limit: 16_384),
              let route = try? JSONDecoder().decode(TerminalRoute.self, from: data),
              route.schema == "mx-workspace-connection.v1", route.home == home.path, route.state == state.path,
              route.backend == "tmux", route.owner.pid == target.owner.pid,
              let pane = route.pane, pane.hasPrefix("%"), UInt64(pane.dropFirst()) != nil,
              let socket = route.socket, socket.hasPrefix("/"),
              let tmux = findExecutable("tmux", environment: environment),
              let view = try? await command(tmux, ["-S", socket, "capture-pane", "-p", "-t", pane], environment: environment)
        else { return nil }
        return visibleConsoleApproval(String(decoding: view, as: UTF8.self))
    }

    static func visibleConsoleApproval(_ view: String) -> String? {
        let recent = view.split(separator: "\n").suffix(19).map { $0.trimmingCharacters(in: .whitespaces) }
        let prefixes = [
            "Would you like to run the following command?",
            "Would you like to send input to",
            "Would you like to grant these permissions?",
            "Would you like to make the following edits?",
            "Do you want to approve network access to"
        ]
        guard recent.contains(where: { line in
            let hint = line.lowercased()
            return hint.contains("enter") && (hint.contains("esc") || hint.contains("confirm"))
        }) else { return nil }
        return recent.last { line in prefixes.contains { line.hasPrefix($0) } }
    }

    @MainActor
    static func openTerminal(home: URL, attach: Bool, launch: Launch? = nil,
                             environment: [String: String] = PortfolioRuntime.environment) throws {
        let command = try launch ?? Launch(home: home, executable: launcherURL(environment: environment),
            arguments: ["chat", rememberedHarness(in: home)], environment: launchEnvironment(home: home, environment: environment))
        let environment = command.environment
        let start = command.terminalInvocation
        let line: String
        if attach, let tmux = findExecutable("tmux", environment: environment) {
            let socket = quote(socketName(home))
            let tmuxCommand = "\(quote(tmux.path)) -L \(socket)"
            line = """
            if \(tmuxCommand) has-session -t '=orchestrator' 2>/dev/null; then
                exec \(tmuxCommand) attach-session -t '=orchestrator'
            fi
            \(start)
            """
        } else {
            line = start
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Multplx-Terminal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let script = directory.appendingPathComponent("Multplx.command")
        let body = """
        #!/bin/sh
        /bin/rm -f -- "$0"
        /bin/rmdir -- \(quote(directory.path))
        \(line)

        """
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            guard NSWorkspace.shared.open(script) else {
                throw ChatFailure.unavailable("macOS could not open the Multplx terminal.")
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func workerReceipt(_ worker: ChatWorker, home: URL, environment: [String: String]) async throws -> WorkerReceipt {
        let state = worker.statePath ?? home.appendingPathComponent("state").path
        let taskID = worker.taskID ?? worker.id
        guard state.hasPrefix("/"), !taskID.hasPrefix("-") else {
            throw ChatFailure.unavailable("The worker has no valid Multplx state binding.")
        }
        var env = environment
        env.removeValue(forKey: "MX_TASK_ID")
        env.removeValue(forKey: "MX_REPORT_STATE_OVERRIDE")
        env["MX_HOME"] = try canonicalSlashHome(home).path
        env["MX_STATE_OVERRIDE"] = state
        let data = try await command(
            PortfolioRuntime.defaultExecutable(environment: environment),
            ["task-session", "inspect", taskID], environment: env
        )
        guard let receipt = try? JSONDecoder().decode(WorkerReceipt.self, from: data) else {
            throw ChatFailure.unavailable("The runtime has no verified session for this assignment.")
        }
        return receipt
    }

    static func readRegular(_ path: URL, limit: Int, tail: Bool = false, head: Bool = false) -> Data? {
        let fd = Darwin.open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_uid == getuid(),
              (file.st_mode & S_IFMT) == S_IFREG, file.st_size >= 0 else { return nil }
        do {
            if file.st_size > limit {
                guard tail || head else { return nil }
                if tail { try handle.seek(toOffset: UInt64(file.st_size) - UInt64(limit)) }
            }
            return try handle.read(upToCount: limit) ?? Data()
        } catch {
            return nil
        }
    }

    static func queue(_ message: String, target: ChatTarget, environment: [String: String]) async throws {
        let receipt = try await command(
            try target.providerExecutable(environment: environment),
            ["queue", "--thread", target.thread, "--message=\(message)"],
            environment: environment.merging(["CODEX_HOME": target.codexHome]) { _, new in new },
            submitsMessage: true
        )
        let line = String(decoding: receipt, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Queued message "
        let suffix = " for thread \(target.thread)."
        guard line.hasPrefix(prefix), line.hasSuffix(suffix),
              UUID(uuidString: String(line.dropFirst(prefix.count).dropLast(suffix.count))) != nil else {
            throw ChatFailure.uncertain
        }
    }

    static func send(_ input: ChatInput, to route: ManagedChatRoute, home: URL, environment: [String: String]) async throws {
        struct Request: Encodable {
            let route: ManagedChatRoute
            let text: String
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let payload = try encoder.encode(Request(route: route, text: input.renderedText(nativeImages: false)))
        // Use the same filesystem spelling as --workspace-console. The route
        // belongs to Viz and must reach the runtime unchanged for verification.
        let home = try canonicalSlashHome(home)
        var env = environment
        for name in ["MX_TASK_ID", "MX_REPORT_STATE_OVERRIDE", "MX_STATE_OVERRIDE", "TMUX", "TMUX_PANE"] {
            env.removeValue(forKey: name)
        }
        env["MX_HOME"] = home.path
        let unconfirmed = "The selected agent’s terminal did not confirm delivery. Check its conversation before sending again."
        let receipt: Data
        do {
            receipt = try await command(
                PortfolioRuntime.defaultExecutable(environment: environment),
                ["send", "--workspace-task", home.path], environment: env, input: payload, timeout: 18
            )
        } catch let failure as ChatFailure {
            let message = failure.localizedDescription
            if message.contains("target '--workspace-task'") {
                throw ChatFailure.unavailable("The installed Multplx runtime does not support direct messages. Use Workspace settings to review the runtime upgrade.")
            }
            if failure.isDeliveryUnconfirmed { throw ChatFailure.managedDeliveryUnconfirmed(unconfirmed) }
            if message.hasPrefix("error: delivery to the selected endpoint could not be confirmed")
                || message.hasPrefix("error: message may still be in the selected agent's terminal composer") {
                throw ChatFailure.managedDeliveryUnconfirmed(message)
            }
            throw failure
        }
        guard let result = try? JSONSerialization.jsonObject(with: receipt) as? ChatObject,
              result["schema"] as? String == "mx-workspace-send.v1",
              result["task"] as? String == route.task,
              result["attempt"] as? String == route.attempt else { throw ChatFailure.managedDeliveryUnconfirmed(unconfirmed) }
    }

    static func reliableTranscript(_ path: URL, target: ChatTarget) -> Bool {
        reliableTranscript(path, codexHome: URL(fileURLWithPath: target.codexHome, isDirectory: true), threadID: target.thread)
    }

    static func reliableTranscript(_ path: URL, codexHome: URL, threadID: String) -> Bool {
        let directory = codexHome.resolvingSymlinksInPath().appendingPathComponent("sessions", isDirectory: true)
        let resolved = path.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(directory.path + "/"), path.pathExtension == "jsonl",
              let prefix = readRegular(path, limit: 32_768, head: true) else { return false }
        return matchesTranscriptHeader(prefix, threadID: threadID)
    }

    static func matchesTranscriptHeader(_ prefix: Data, threadID: String) -> Bool {
        guard let line = prefix.split(separator: 0x0a).first,
              let header = try? JSONSerialization.jsonObject(with: Data(line)) as? ChatObject,
              header["type"] as? String == "session_meta",
              let payload = header["payload"] as? ChatObject, payload["id"] as? String == threadID else {
            return false
        }
        return true
    }

    static func launcherURL(environment: [String: String] = PortfolioRuntime.environment) throws -> URL {
        let runtime = try PortfolioRuntime.defaultExecutable(environment: environment)
        let sibling = runtime.deletingLastPathComponent().appendingPathComponent("multplx")
        if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        if let launcher = findExecutable("multplx", environment: environment) { return launcher }
        throw ChatFailure.unavailable("The installed multplx launcher is missing.")
    }

    static func socketName(_ home: URL) -> String {
        let digest = SHA256.hash(data: Data(home.resolvingSymlinksInPath().path.utf8))
        return "multplx-app-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func findExecutable(_ name: String, environment: [String: String]) -> URL? {
        for path in (environment["PATH"] ?? "").split(separator: ":") where path.hasPrefix("/") {
            let url = URL(fileURLWithPath: String(path), isDirectory: true).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    static func quote(_ piece: String) -> String {
        "'" + piece.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @discardableResult
    static func command(
        _ executable: URL, _ args: [String], environment: [String: String], input: Data? = nil, timeout: Double = 6,
        submitsMessage: Bool = false
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    try run(executable, args, environment: environment, input: input, deadline: timeout,
                            submitsMessage: submitsMessage)
                })
            }
        }
    }

    private static func run(
        _ executable: URL, _ args: [String], environment: [String: String], input: Data?, deadline: Double,
        submitsMessage: Bool
    ) throws -> Data {
        let process = Process()
        let output = Pipe()
        let diagnostic = Pipe()
        process.executableURL = executable
        process.arguments = args
        process.environment = environment
        process.standardOutput = output
        process.standardError = diagnostic
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin.map { $0 as Any } ?? FileHandle.nullDevice
        try process.run()
        if let input, let writer = stdin?.fileHandleForWriting {
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .utility).async {
                defer { try? writer.close() }
                try? writer.write(contentsOf: input)
            }
        }
        let timeout = DispatchWorkItem { [weak process] in
            if let process, process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + deadline, execute: timeout)
        defer { timeout.cancel() }

        // Drain both pipes without blocking Swift's cooperative task scheduler.
        var errorOutput = Data()
        let drainDiagnostic = DispatchWorkItem {
            errorOutput = diagnostic.fileHandleForReading.readDataToEndOfFile()
        }
        DispatchQueue.global(qos: .utility).async(execute: drainDiagnostic)
        let result = output.fileHandleForReading.readDataToEndOfFile()
        drainDiagnostic.wait()
        process.waitUntilExit()
        if (submitsMessage || input != nil), process.terminationReason == .uncaughtSignal { throw ChatFailure.uncertain }
        guard process.terminationStatus == 0 else {
            let message = String(decoding: errorOutput.prefix(1200), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ChatFailure.unavailable(message.isEmpty
                ? "\(executable.lastPathComponent) exited with status \(process.terminationStatus)." : message)
        }
        return result
    }
}
