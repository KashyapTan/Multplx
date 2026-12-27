import AppKit
import Darwin

@MainActor
enum MacAppUpdateLaunch {
    private static let key = "MULTPLX_UPDATE_ID"
    static var installing = false
    static var handingOff = false
    static var reviewAfterLaunch = false

    static func onlyCopy(identifier: String = MacAppRelease.product) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { !$0.isTerminated }.map(\.processIdentifier) == [getpid()]
    }

    /// The old app owns rollback. The newly opened copy signals readiness
    /// before connecting to a workspace and waits for the parent's decision.
    static func launch(_ record: MacAppUpdateTransaction) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.environment = [key: record.id.uuidString]
        config.activates = false
        let result = open(record.app, config)
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        while ContinuousClock.now < deadline {
            if result.failed { throw UpdateIssue.restored }
            if let pid = record.readyPID(), let child = NSRunningApplication(processIdentifier: pid),
               child.bundleIdentifier == MacAppRelease.product, child.bundleURL?.path == record.app.path,
               !child.isTerminated, result.pid == nil || result.pid == pid {
                try record.activate(pid: pid) { try MacAppRelease.read($0) }
                handingOff = true
                child.activate(options: [])
                NSApp.terminate(nil)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw UpdateIssue.interrupted
    }

    static func open(_ url: URL, _ config: NSWorkspace.OpenConfiguration) -> LaunchResult {
        let result = LaunchResult()
        NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
            let pid = app?.processIdentifier
            let failed = error != nil
            Task { @MainActor in
                result.failed = failed
                result.pid = pid
            }
        }
        return result
    }

    @MainActor final class LaunchResult {
        var pid: pid_t?
        var failed = false
    }

    /// Called before workspace.start, including Finder launches following
    /// interruption. No environment value supplies a path or authorizes a swap.
    static func mayOpenWorkspace() -> Bool {
        let app = Bundle.main.bundleURL
        let supplied = ProcessInfo.processInfo.environment[key]
        guard Bundle.main.bundleIdentifier == MacAppRelease.product else { return true }
        guard MacAppUpdateTransaction.exists(MacAppUpdateTransaction.folder(app)) else { return supplied == nil }
        do {
            let record = try MacAppUpdateTransaction.load(app)
            let release = try MacAppRelease.validated(app, running: true)
            if let supplied {
                guard supplied == record.id.uuidString, record.parent != getpid(), record.receipt != nil,
                      release == record.candidate, kill(record.parent, 0) == 0 else { return false }
                try Data(String(getpid()).utf8).write(to: record.ready, options: .withoutOverwriting)
                let end = ContinuousClock.now.advanced(by: .seconds(30))
                while ContinuousClock.now < end {
                    if kill(record.parent, 0) == -1, errno == ESRCH {
                        guard try MacAppUpdateTransaction.load(app, archived: record.id) == record,
                              try MacAppRelease.read(app) == record.candidate else { return false }
                        reviewAfterLaunch = true
                        return true
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                return false
            }
            guard kill(record.parent, 0) == -1, errno == ESRCH, onlyCopy(),
                  release == record.current || (release == record.candidate && record.receipt != nil)
            else { throw UpdateIssue.interrupted }
            // Explicitly retain both generations. There is no blind rollback
            // or resumed installation after a crash or a lost receipt.
            let prompt = NSAlert()
            prompt.messageText = "An app update was interrupted"
            prompt.informativeText = "Open the verified build \(release.label) and keep the update files for review? Check the workspace and component status before continuing."
            prompt.addButton(withTitle: "Quit")
            prompt.addButton(withTitle: "Open Verified Build")
            prompt.applyAstraTypography()
            guard prompt.runModal() == .alertSecondButtonReturn else { return false }
            try record.archiveRecord()
            reviewAfterLaunch = true
            return true
        } catch {
            guard supplied == nil else { return false }
            let prompt = NSAlert()
            prompt.messageText = "Cannot confirm this update"
            prompt.informativeText = "No workspace was opened. Check for another running copy. The update files have been retained."
            prompt.addButton(withTitle: "Quit")
            prompt.addButton(withTitle: "Show in Finder")
            prompt.applyAstraTypography()
            if prompt.runModal() == .alertSecondButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([MacAppUpdateTransaction.folder(app)])
            }
            return false
        }
    }
}
