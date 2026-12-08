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
        #expect(error.localizedDescription == "Workspace diagnostics returned no report. Open Workspace setup to run them again.")
    }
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
