import AppKit

struct HomebrewUpdateCommand: Sendable {
    enum Action { case refresh, upgrade }
    let installation: HomebrewInstallation
    let formula: Data

    var environment: [String: String] {
        // AppKit launches may omit PATH entirely. Do not pass credentials,
        // shell configuration, injected brew paths or auto-upgrade options.
        ["HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(),
         "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:" + installation.prefix.appending(path: "bin").path,
         "LANG": "en_US.UTF-8", "SHELL": "/bin/bash", "GIT_TERMINAL_PROMPT": "0",
         "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1",
         "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1", "HOMEBREW_NO_AUTOREMOVE": "1",
         "HOMEBREW_NO_ANALYTICS": "1"]
    }

    // Synchronous on a dedicated detached task, never the main actor. Never
    // interrupt Homebrew in the middle of committing its own transaction.
    func run(_ action: Action, timeout: DispatchTimeInterval? = nil) throws {
        try installation.current()
        let process = Process()
        process.currentDirectoryURL = installation.prefix
        process.executableURL = installation.brew
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        switch action {
        case .refresh:
            if (try? installation.requireFormula(formula)) != nil { return }
            process.arguments = ["update", "--quiet"]
        case .upgrade:
            try installation.requireFormula(formula)
            process.arguments = ["upgrade", "--formula", HomebrewInstallation.formula]
        }
        let completed = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completed.signal() }
        do { try process.run() }
        catch { throw action == .refresh ? HomebrewUpdateIssue.refresh : HomebrewUpdateIssue.upgrade }
        // Give source builds more time than a metadata refresh. On timeout,
        // Homebrew retains its transaction. Do not reconnect or retry it.
        let limit = timeout ?? .seconds(action == .refresh ? 120 : 1800)
        guard completed.wait(timeout: .now() + limit) == .success else {
            throw action == .refresh ? HomebrewUpdateIssue.refreshing : HomebrewUpdateIssue.upgrading
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw action == .refresh ? HomebrewUpdateIssue.refresh : HomebrewUpdateIssue.upgrade
        }
        if action == .refresh {
            try installation.current()
            try installation.requireFormula(formula)
        }
    }
}

@MainActor
enum HomebrewUpdateInstaller {
    private struct Restart {
        let installation: HomebrewInstallation
        let image: HomebrewImage
        let id: String
    }
    private static var pending: Restart?
    static var canReopen: Bool { pending != nil }

    static func reopen(workspace: Workspace) async throws {
        guard let restart = pending, workspace.host.draining,
              !MacAppUpdateLaunch.installing, !MacAppUpdateLaunch.handingOff else {
            throw HomebrewUpdateIssue.reopen
        }
        MacAppUpdateLaunch.installing = true
        defer { MacAppUpdateLaunch.installing = false }
        let image = try await Task.detached { try HomebrewImage.read(restart.installation, running: false) }.value
        guard image == restart.image else { throw HomebrewUpdateIssue.reopen }
        try await workspace.widgets.handoff.requestUpdate {
            try await MacAppUpdateScope.prepare(workspace, identifier: HomebrewInstallation.identifier)
            try await HomebrewUpdateHandoff.launch(restart.installation, image: image, id: restart.id)
            return MacAppUpdateLaunch.handingOff
        }
    }

    static func install(workspace: Workspace, latest: UInt64,
                        progress: @escaping @MainActor @Sendable (String) -> Void) async throws {
        let host = workspace.host
        guard !workspace.demo, let tap = workspace.updates.tap, tap.isKeg,
              tap == HomebrewUpdateCheck.current,
              let offered = workspace.updates.release, offered.version == latest, latest > tap.installed
        else { throw HomebrewUpdateIssue.unsupported }
        guard !workspace.widgets.quitting, workspace.providerConnections.updates.working == nil,
              !MacAppUpdateLaunch.installing,
              !MacAppUpdateLaunch.handingOff else { throw UpdateIssue.busy }
        progress("Checking installation…")
        let location = try HomebrewInstallation(app: Bundle.main.bundleURL, version: tap.installed)
        let current = try await Task.detached { try HomebrewImage.read(location, running: true) }.value
        let scope = try await MacAppUpdateScope.review(host, label: current.label, identifier: HomebrewInstallation.identifier)
        guard let fetched = try? await tap.fetchFormula() else { throw HomebrewUpdateIssue.refresh }
        guard fetched.release == offered else { throw HomebrewUpdateIssue.stale }

        progress("Checking the Homebrew tap…")
        let command = HomebrewUpdateCommand(installation: location, formula: fetched.data)
        try await Task.detached { try command.run(.refresh) }.value
        try Task.checkCancellation()
        guard workspace.updates.release == offered,
              try await Task.detached(operation: { try HomebrewImage.read(location, running: true) }).value == current,
              try await MacAppUpdateScope.review(host, label: current.label, identifier: HomebrewInstallation.identifier) == scope
        else { throw HomebrewUpdateIssue.changed }
        guard !MacAppUpdateLaunch.installing, !MacAppUpdateLaunch.handingOff else { throw UpdateIssue.busy }
        MacAppUpdateLaunch.installing = true
        defer { MacAppUpdateLaunch.installing = false }
        try await workspace.widgets.handoff.requestUpdate {
            try await MacAppUpdateScope.prepare(workspace, identifier: HomebrewInstallation.identifier)
            try location.current()
            try location.requireFormula(command.formula)
            let key = HomebrewUpdateHandoff.makeID(version: latest)
            progress("Closing the workspace…")
            let receipt = try await host.stopForQuit(target: scope.target, cursor: scope.cursor, id: key, forUpdate: true)
            guard receipt.status == "saved", receipt.cursor > scope.cursor, receipt.id == key,
                  host.background.status.allowsForeground,
                  MacAppUpdateLaunch.onlyCopy(identifier: HomebrewInstallation.identifier)
            else { throw HomebrewUpdateIssue.reopen }

            progress("Upgrading Multplx with Homebrew…")
            let successor: HomebrewInstallation
            let replacement: HomebrewImage
            do {
                let reminder = Task {
                    try await Task.sleep(for: .seconds(60))
                    progress("Still installing… Homebrew may be building Multplx from source.")
                }
                defer { reminder.cancel() }
                (successor, replacement) = try await Task.detached {
                    try command.run(.upgrade)
                    let next = try location.successor(offered)
                    let image = try HomebrewImage.read(next, running: false)
                    return (next, image)
                }.value
            } catch HomebrewUpdateIssue.upgrading {
                throw HomebrewUpdateIssue.upgrading
            } catch {
                // A failed package transaction can still have changed the
                // active keg. Never start a different host from this process.
                if let stillLinked = try? await Task.detached(operation: {
                    try HomebrewImage.read(location, running: true)
                }).value, stillLinked == current,
                   MacAppUpdateLaunch.onlyCopy(identifier: HomebrewInstallation.identifier),
                   host.background.status.allowsForeground,
                   await host.reconnectAfterUpdate(scope.target, through: receipt.cursor) {
                    throw HomebrewUpdateIssue.retry
                }
                throw HomebrewUpdateIssue.upgrade
            }
            pending = Restart(installation: successor, image: replacement, id: key)
            progress("Reopening Multplx…")
            try await HomebrewUpdateHandoff.launch(successor, image: replacement, id: key)
            return MacAppUpdateLaunch.handingOff
        }
    }
}
