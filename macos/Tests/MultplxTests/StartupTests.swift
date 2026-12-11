import Darwin
import Foundation
import Testing
@testable import Multplx

@Test func startupRecognizesThePreviousOwnerWithoutMarkingUnreadableLocksAsRecoverable() {
    let previous = StartupReport.Finding(severity: "FAIL", name: "session-lock",
        message: "session lock owner 99468 is dead or not a verified harness; retained for owned reconciliation")
    let unreadable = StartupReport.Finding(severity: "FAIL", name: "session-lock",
        message: "session lock is unreadable; ownership remains unknown")
    #expect(StartupReport(findings: [previous]).hasPreviousSessionLock)
    #expect(!StartupReport(findings: [unreadable]).hasPreviousSessionLock)
}

@Test func startupOnlyRunsOwnedLocalChecks() async throws {
    let fixture = try ChatProviderFixture()
    let report = try await StartupReport.reconcile(launcher: fixture.launcher, home: fixture.home,
                                                  environment: fixture.environment)
    let checks = ["session-lock", "watcher-lock", "wake-queue-orphans"]
    #expect(report.findings.map(\.name) == checks)
    #expect(fixture.calls("doctor").compactMap { $0["check"] as? String } == checks)
    #expect(fixture.calls("doctor").allSatisfy { $0["home"] as? String == fixture.home.path })
    #expect(fixture.calls("doctor").allSatisfy { $0["repair"] as? Bool == true })
}

@Test func startupDiagnosticsPreserveFindingsOnUnhealthyExit() async throws {
    let fixture = try ChatProviderFixture()
    let report = try await StartupReport.inspect(launcher: fixture.launcher, home: fixture.home,
                                                 environment: fixture.environment, repair: false)
    #expect(report.findings.map(\.severity) == ["PASS", "WARN", "FAIL"])
    #expect(report.problems.map(\.name) == ["warn", "fail"])
    #expect(report.problems.map(\.message) == ["Fixture WARN", "Fixture FAIL"])
    #expect(fixture.calls("doctor").first?["home"] as? String == fixture.home.path)
    #expect(fixture.calls("doctor").first?["repair"] as? Bool == false)
    try fixture.mark("doctor-invalid")
    do {
        _ = try await StartupReport.inspect(launcher: fixture.launcher, home: fixture.home, environment: fixture.environment)
        Issue.record("Invalid diagnostics should fail with a recovery message.")
    } catch {
        #expect(error.localizedDescription == "Workspace diagnostics returned no report. Open Workspace settings to run them again.")
    }
}

@Test func managedCodexLaunchKeepsExactSavedIDAndForegroundSetupFallback() throws {
    let fixture = try ChatProviderFixture()
    let thread = ChatProviderFixture.thread
    let managed = try ChatRuntime.launchCommand(home: fixture.home, threadID: thread, codexHome: fixture.codexHome,
                                               managedCodex: true, environment: fixture.environment)
    #expect(managed.isManagedCodex)
    #expect(managed.arguments == ["chat", "codex", "--mx-app-server", thread])
    #expect(managed.consoleCommand.arguments == ["chat", "codex", "resume", thread, ChatRuntime.startupPrompt])
    #expect(managed.consoleCommand.environment["CODEX_HOME"] == fixture.codexHome.path)

    let terminal = try ChatRuntime.launchCommand(home: fixture.home, threadID: thread, environment: fixture.environment)
    #expect(!terminal.isManagedCodex)
    #expect(terminal.arguments == managed.consoleCommand.arguments)

    let claude = try ChatRuntime.launchCommand(home: fixture.home, provider: "claude", managedCodex: true,
                                              environment: fixture.environment)
    #expect(!claude.isManagedCodex)
    #expect(claude.arguments == ["chat", "claude", ChatRuntime.startupPrompt])
}

@Test func managedCodexProxyUsesTheLauncherAndExactSocket() throws {
    let fixture = try ChatProviderFixture()
    let thread = ChatProviderFixture.thread
    let socket = fixture.root.appendingPathComponent("control.sock").path
    let fields: [String: Any] = [
        "thread": thread, "owner": ["pid": 123, "marker": "fixture"],
        "executable": fixture.executable.path, "codex_home": fixture.codexHome.path,
        "cwd": fixture.home.path, "socket": socket
    ]
    let target = try JSONDecoder().decode(ChatTarget.self, from: JSONSerialization.data(withJSONObject: fields))
    let managedProxy = try target.managedProxy(home: fixture.home, environment: fixture.environment)
    let proxy = try #require(managedProxy)
    #expect(proxy.executable == fixture.launcher)
    #expect(proxy.arguments == ["chat", "codex", "--mx-codex-proxy", thread, socket])

    var legacy = fields
    legacy.removeValue(forKey: "cwd")
    legacy.removeValue(forKey: "socket")
    let oldTarget = try JSONDecoder().decode(ChatTarget.self, from: JSONSerialization.data(withJSONObject: legacy))
    let oldProxy = try oldTarget.managedProxy(home: fixture.home, environment: fixture.environment)
    #expect(oldProxy == nil)
}

@Test func managedCodexStartupRejectsAnOlderLauncherBeforeStartingItsTransport() async throws {
    let fixture = try ChatProviderFixture()
    let older = fixture.root.appendingPathComponent("older-multplx")
    try "#!/bin/sh\nprintf '%s\\n' 'Usage: multplx chat codex [args...]'\n"
        .write(to: older, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: older.path)
    let launch = ChatRuntime.Launch(home: fixture.home, executable: older,
                                   arguments: ["chat", "codex", "--mx-app-server"], environment: fixture.environment)
    do {
        _ = try await ChatRuntime.start(launch)
        Issue.record("An older launcher must use the foreground Console route.")
    } catch {
        #expect(error.localizedDescription.contains("Update the installed Multplx runtime"))
    }
    #expect(fixture.calls("tmux").isEmpty)
}

@Test @MainActor func startupDiagnosticsCleanUpTheDoctorOnTimeoutAndCancellation() async throws {
    let fixture = try ChatProviderFixture()
    let doctor = fixture.root.appendingPathComponent("blocked-doctor")
    let pidFile = fixture.root.appendingPathComponent("doctor.pid")
    let script = """
        #!/bin/sh
        /bin/sleep 60 &
        printf '%s %s\\n' "$$" "$!" >> "$MX_TEST_CHAT_ROOT/doctor.pid"
        wait
        """
    try script.write(to: doctor, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: doctor.path)
    func processGroups() -> [[Int32]] {
        let content = (try? String(contentsOf: pidFile, encoding: .utf8)) ?? ""
        return content.split(separator: "\n").map { line in line.split(separator: " ").compactMap { Int32($0) } }
    }
    defer {
        // Keep an assertion failure from leaving the fixture's child behind.
        for group in processGroups() where group.count == 2 {
            let leader = group[0]
            if leader > 1, getpgid(group[1]) == leader { _ = kill(-leader, SIGKILL) }
        }
    }
    do {
        _ = try await StartupReport.inspect(launcher: doctor, home: fixture.home,
                                            environment: fixture.environment, timeout: .seconds(2))
        Issue.record("A blocked doctor should time out.")
    } catch {
        #expect(error.localizedDescription == "Workspace diagnostics timed out. If macOS is asking for folder access, respond to the prompt and retry.")
    }
    let timedOut = try #require(processGroups().first)
    try #require(timedOut.count == 2)
    try #require(await chatEventually { timedOut.allSatisfy { kill($0, 0) == -1 && errno == ESRCH } })

    let running = Task {
        try await StartupReport.inspect(launcher: doctor, home: fixture.home, environment: fixture.environment)
    }
    defer { running.cancel() }
    try #require(await chatEventually { processGroups().count == 2 })
    let cancelled = try #require(processGroups().last)
    try #require(cancelled.count == 2)
    #expect(getpgid(cancelled[1]) == cancelled[0])
    running.cancel()
    do {
        _ = try await running.value
        Issue.record("Cancelling diagnostics should stop the doctor.")
    } catch { #expect(error is CancellationError) }
    try #require(await chatEventually { cancelled.allSatisfy { kill($0, 0) == -1 && errno == ESRCH } })
}
