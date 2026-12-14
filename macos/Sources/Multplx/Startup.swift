import Darwin
import Foundation

struct WorkspaceCommandResult {
    let output: Data
    let diagnostic: String
    let status: Int32
}

enum WorkspaceCommand {
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                    timeout: Duration, timeoutMessage: String, input: Data? = nil) async throws -> WorkspaceCommandResult {
        let operation = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            // A descendant retaining a descriptor cannot delay reading an exited command's report.
            let output = try captureFile()
            let diagnostic = try captureFile()
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.environment = environment
            if let input {
                // Stage stdin privately so writes cannot block on a full pipe or expose request data in argv.
                let request = try captureFile()
                try request.write(contentsOf: input)
                try request.seek(toOffset: 0)
                process.standardInput = request
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            process.standardOutput = output
            process.standardError = diagnostic
            try await execute(process, timeout: timeout, timeoutMessage: timeoutMessage)

            try output.seek(toOffset: 0)
            try diagnostic.seek(toOffset: 0)
            let data = try output.read(upToCount: 8 * 1024 * 1024) ?? Data()
            let detail = try diagnostic.read(upToCount: 2_000) ?? Data()
            let message = String(decoding: detail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if process.terminationStatus == 2, let command = arguments.first,
               ["models", "usage", "mcp", "skills"].contains(command),
               message.contains("unrecognized subcommand '\(command)'") {
                throw WorkspaceFailure("Update the installed Multplx runtime for this feature. Open Workspace in Settings and choose Review upgrade and cleanup.")
            }
            return WorkspaceCommandResult(output: data, diagnostic: message, status: process.terminationStatus)
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    // Pi requires a TTY for its browser callback. Never feed an answer, record a
    // transcript, parse a CLI-provided URL, or display a credential in Settings.
    static func browserLogin(_ executable: URL, _ arguments: [String], environment: [String: String],
                             timeout: Duration) async throws -> Int32 {
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            throw WorkspaceFailure("Unable to start browser sign-in.")
        }
        defer { Darwin.close(master) }
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        guard fcntl(master, F_SETFL, O_NONBLOCK) == 0, fcntl(master, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(slave, F_SETFD, FD_CLOEXEC) == 0 else {
            throw WorkspaceFailure("Unable to prepare browser sign-in.")
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = environment
        process.standardInput = terminal
        process.standardOutput = terminal
        process.standardError = terminal
        try await execute(process, timeout: timeout, timeoutMessage: "Sign-in expired. Try again.", discard: master)
        return process.terminationStatus
    }

    private static func execute(_ process: Process, timeout: Duration, timeoutMessage: String,
                                discard: Int32? = nil) async throws {
        try Task.checkCancellation()
        try process.run()
        let pid = process.processIdentifier
        let ownsProcessGroup = pid > 1 && getpgid(pid) == pid
        defer {
            if process.isRunning {
                // Signal only this process's group, including blocked descendants.
                if ownsProcessGroup, getpgid(pid) == pid { _ = Darwin.kill(-pid, SIGKILL) }
                else { process.terminate() }
            }
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while process.isRunning {
            if clock.now >= deadline { throw WorkspaceFailure(timeoutMessage) }
            if let discard {
                withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16_384) { bytes in
                    _ = Darwin.read(discard, bytes.baseAddress, bytes.count)
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
    }

    private static func captureFile() throws -> FileHandle {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw WorkspaceFailure("Could not capture the workspace command output.") }
        guard Darwin.unlink(path) == 0 else {
            Darwin.close(descriptor)
            throw WorkspaceFailure("Could not secure the workspace command output.")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}

struct StartupReport: Decodable {
    struct Finding: Decodable {
        let severity: String
        let name: String
        let message: String

        var isPreviousSessionLock: Bool {
            name == "session-lock" && message.hasPrefix("session lock owner ")
                && message.hasSuffix("; retained for owned reconciliation")
        }
    }
    let findings: [Finding]
    var problems: [Finding] { findings.filter { $0.severity == "FAIL" || $0.severity == "WARN" } }
    var hasPreviousSessionLock: Bool { findings.contains(where: \.isPreviousSessionLock) }

    // These checks inspect and reconcile owned state without opening project directories.
    private static let localChecks = ["session-lock", "watcher-lock", "wake-queue-orphans"]

    static func reconcile(launcher: URL, home: URL,
                          environment: [String: String] = PortfolioRuntime.environment) async throws -> Self {
        var findings: [Finding] = []
        for check in localChecks {
            do {
                let report = try await inspect(launcher: launcher, home: home, environment: environment,
                                               check: check, repair: true, timeout: .seconds(8))
                findings += report.findings
            } catch {
                try Task.checkCancellation()
                findings.append(Finding(severity: "WARN", name: check, message: error.localizedDescription))
            }
        }
        return Self(findings: findings)
    }

    static func inspect(launcher: URL, home: URL, environment: [String: String] = PortfolioRuntime.environment,
                        check: String? = nil, repair: Bool = true, timeout: Duration = .seconds(180)) async throws -> Self {
        var environment = environment
        environment["MX_HOME"] = home.path
        let arguments = ["doctor"] + (repair ? ["--fix"] : []) + ["--json"] + (check.map { ["--check", $0] } ?? [])
        let timeoutMessage = check.map { "Startup check \($0) timed out. Use Workspace settings to retry diagnostics." }
            ?? "Workspace diagnostics timed out. If macOS is asking for folder access, respond to the prompt and retry."
        let result = try await WorkspaceCommand.run(launcher, arguments, environment: environment,
                                                    timeout: timeout, timeoutMessage: timeoutMessage)
        // The doctor's nonzero exit can still carry valid findings.
        if let report = try? JSONDecoder().decode(Self.self, from: result.output) { return report }
        throw WorkspaceFailure(result.diagnostic.isEmpty
            ? "Workspace diagnostics returned no report. Open Workspace settings to run them again." : result.diagnostic)
    }
}

enum WorkspaceBootstrap {
    static func install(script: URL, environment: [String: String]) async throws {
        let result = try await WorkspaceCommand.run(URL(fileURLWithPath: "/bin/bash"), [script.path, "install"],
            environment: environment, timeout: .seconds(90),
            timeoutMessage: "Multplx installation timed out. Open Workspace settings to retry.")
        guard result.status == 0 else {
            throw WorkspaceFailure(result.diagnostic.isEmpty ? "The bundled Multplx installer exited with status \(result.status)."
                : result.diagnostic)
        }
    }

    static func locate(launcher: URL, environment: [String: String] = PortfolioRuntime.environment) async throws -> URL {
        let result = try await WorkspaceCommand.run(launcher, ["paths"], environment: environment,
            timeout: .seconds(12), timeoutMessage: "Locating the workspace timed out. Respond to any macOS folder access prompt and retry.")
        guard result.status == 0 else {
            throw WorkspaceFailure(result.diagnostic.isEmpty ? "The installed launcher could not open its workspace." : result.diagnostic)
        }
        guard let line = String(decoding: result.output, as: UTF8.self).split(separator: "\n")
            .first(where: { $0.hasPrefix("home=/") }) else {
            throw WorkspaceFailure("The installed launcher did not identify its workspace.")
        }
        return URL(fileURLWithPath: String(line.dropFirst(5)), isDirectory: true).resolvingSymlinksInPath()
    }
}

extension Workspace {
    func reconcile() async {
        guard !demo, !opening else { return }
        opening = true
        startupError = nil
        defer { opening = false; installing = false }
        do {
            let environment = PortfolioRuntime.environment
            let launcher: URL
            if let installed = try? ChatRuntime.launcherURL(environment: environment) {
                launcher = installed
            } else {
                guard environment["MX_MACOS_EXECUTABLE"] == nil,
                      let script = Bundle.main.url(forResource: "RuntimeSetup", withExtension: "sh") else {
                    throw PortfolioError.runtimeMissing
                }
                installing = true
                try await WorkspaceBootstrap.install(script: script, environment: environment)
                installing = false
                launcher = try ChatRuntime.launcherURL(environment: environment)
            }
            let url = try await WorkspaceBootstrap.locate(launcher: launcher, environment: environment)
            home = url
            chat.configure(home: url)
            startPortfolio()
            Task { await checkWorkspace(full: false) }
        } catch {
            startupError = error.localizedDescription
            if home == nil { sheet = .setup }
        }
    }

    func checkWorkspace(full: Bool) async {
        guard !checking, let home else { return }
        checking = true
        diagnosticsWarning = nil
        defer {
            checking = false
            if chat.primaryProvider != nil && report?.hasPreviousSessionLock == true {
                Task { await refreshPreviousSessionLock() }
            }
        }
        do {
            let launcher = try ChatRuntime.launcherURL()
            if full {
                report = try await StartupReport.inspect(launcher: launcher, home: home, repair: false)
            } else {
                report = try await StartupReport.reconcile(launcher: launcher, home: home)
            }
        } catch { diagnosticsWarning = error.localizedDescription }
    }

    func refreshPreviousSessionLock() async {
        guard !checking, report?.hasPreviousSessionLock == true, let home,
              let launcher = try? ChatRuntime.launcherURL(),
              let current = try? await StartupReport.inspect(launcher: launcher, home: home,
                  check: "session-lock", repair: false, timeout: .seconds(8)),
              let lock = current.findings.first(where: { $0.name == "session-lock" }),
              !checking, self.home == home, let report else { return }
        self.report = StartupReport(findings: report.findings.map {
            $0.isPreviousSessionLock ? lock : $0
        })
    }
}
