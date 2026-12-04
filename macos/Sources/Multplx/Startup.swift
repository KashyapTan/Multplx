import Darwin
import Foundation

struct StartupReport: Decodable {
    struct Finding: Decodable {
        let severity: String
        let name: String
        let message: String
    }
    let findings: [Finding]
    var problems: [Finding] { findings.filter { $0.severity == "FAIL" || $0.severity == "WARN" } }

    static func inspect(launcher: URL, home: URL, environment: [String: String] = PortfolioRuntime.environment,
                        timeout: Duration = .seconds(45)) async throws -> Self {
        let operation = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            // An inherited file descriptor cannot delay reading this output when the doctor exits.
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
            let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else {
                throw WorkspaceFailure("Could not capture workspace diagnostics. Open Workspace setup to run them again.")
            }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            _ = Darwin.unlink(path)
            let process = Process()
            process.executableURL = launcher
            process.arguments = ["doctor", "--fix", "--json"]
            var environment = environment
            environment["MX_HOME"] = home.path
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()

            let pid = process.processIdentifier
            let ownsProcessGroup = pid > 1 && getpgid(pid) == pid
            defer {
                if process.isRunning {
                    // A blocked Git probe can outlive its doctor. Signal only this dedicated process group.
                    if ownsProcessGroup, getpgid(pid) == pid { _ = Darwin.kill(-pid, SIGKILL) }
                    else { process.terminate() }
                }
            }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while process.isRunning {
                if clock.now >= deadline {
                    throw WorkspaceFailure("Workspace diagnostics timed out. Open Workspace setup to run diagnostics again.")
                }
                try await Task.sleep(for: .milliseconds(100))
            }

            // The doctor's nonzero exit can still carry valid findings.
            try output.seek(toOffset: 0)
            guard let data = try output.readToEnd(), let report = try? JSONDecoder().decode(Self.self, from: data) else {
                throw WorkspaceFailure("Workspace diagnostics returned no report. Open Workspace setup to run them again.")
            }
            return report
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }
}

extension Workspace {
    func reconcile() async {
        guard !demo, !checking else { return }
        checking = true
        startupError = nil
        do {
            let launcher = try ChatRuntime.launcherURL()
            let data = try await ChatRuntime.command(launcher, ["paths"], environment: PortfolioRuntime.environment)
            guard let line = String(decoding: data, as: UTF8.self).split(separator: "\n")
                .first(where: { $0.hasPrefix("home=/") }) else {
                throw WorkspaceFailure("The installed launcher did not identify its workspace.")
            }
            let url = URL(fileURLWithPath: String(line.dropFirst(5))).resolvingSymlinksInPath()
            home = url
            chat.configure(home: url)
            diagnosticsWarning = nil
            report = nil
            Task {
                defer { checking = false }
                do { report = try await StartupReport.inspect(launcher: launcher, home: url) }
                catch { diagnosticsWarning = error.localizedDescription }
            }
        } catch {
            startupError = error.localizedDescription
            checking = false
        }
    }
}
