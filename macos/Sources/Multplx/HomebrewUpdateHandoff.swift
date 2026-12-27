import AppKit

/// This launch hint can only request a check. The host owns the durable
/// one-use quit receipt, the app/runtime digests and the actual transition.
struct HomebrewUpdateHandoff: Codable, Equatable, Sendable {
    private static let key = "MULTPLX_HOMEBREW_HANDOFF"
    let id: String
    let parent: pid_t
    let version: UInt64
    let appSHA, runtimeSHA: String

    static func makeID(version: UInt64) -> String {
        "brew-\(version)-\(UUID().uuidString)"
    }

    var environment: [String: String] {
        get throws { [Self.key: try JSONEncoder().encode(self).base64EncodedString()] }
    }

    static func decode(_ environment: [String: String], tap: HomebrewUpdateCheck?) -> Self? {
        guard let tap, tap.isKeg, let value = environment[key], value.utf8.count < 1024,
              let data = Data(base64Encoded: value),
              let record = try? JSONDecoder().decode(Self.self, from: data),
              record.version == tap.installed, record.parent > 1, record.parent != getpid(),
              let nonce = UUID(uuidString: String(record.id.suffix(36))),
              record.id == "brew-\(tap.installed)-\(nonce.uuidString)",
              [record.appSHA, record.runtimeSHA].allSatisfy({ digest in
                  digest.utf8.count == 64 && digest.allSatisfy { $0.isHexDigit && !$0.isUppercase }
              }) else { return nil }
        return record
    }

    @MainActor static func launch(_ linked: HomebrewInstallation, image: HomebrewImage, id: String) async throws {
        let record = Self(id: id, parent: getpid(), version: linked.version,
                          appSHA: image.appSHA, runtimeSHA: image.runtimeSHA)
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.environment = try record.environment
        guard MacAppUpdateLaunch.onlyCopy(identifier: HomebrewInstallation.identifier),
              (try? linked.current()) != nil else { throw HomebrewUpdateIssue.reopen }

        let result = MacAppUpdateLaunch.open(linked.app, config)
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        while result.pid == nil, !result.failed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard !result.failed, let pid = result.pid, pid > 1, pid != getpid(),
              let child = NSRunningApplication(processIdentifier: pid),
              !child.isTerminated, child.bundleIdentifier == HomebrewInstallation.identifier,
              child.bundleURL?.resolvingSymlinksInPath().path == linked.app.path,
              (try? linked.current()) != nil else {
            throw HomebrewUpdateIssue.reopen
        }
        MacAppUpdateLaunch.handingOff = true
        NSApp.terminate(nil)
    }

    @MainActor static let startup = StartupGate(decode(ProcessInfo.processInfo.environment, tap: .current))

    var parentExited: Bool { kill(parent, 0) == -1 && errno == ESRCH }

    /// Launch Services can finish its callback while this task yields the
    /// main actor. A timeout or cancelled wait never consumes the barrier.
    @MainActor final class StartupGate {
        private(set) var pending: HomebrewUpdateHandoff?

        init(_ record: HomebrewUpdateHandoff?) { pending = record }

        func take(timeout: Duration = .seconds(25),
                  exited: (HomebrewUpdateHandoff) -> Bool = { $0.parentExited }) async throws -> HomebrewUpdateHandoff? {
            guard let record = pending else { return nil }
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !exited(record) {
                guard ContinuousClock.now < deadline else { throw HomebrewUpdateIssue.reopen }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
            guard pending == record else { return nil }
            pending = nil
            return record
        }
    }

    struct Confirmation: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind = "confirm_homebrew"
            let expected: String
            let handoffID, appSHA, runtimeSHA: String
            enum CodingKeys: String, CodingKey {
                case kind, expected
                case handoffID = "handoff_id", appSHA = "app_sha256", runtimeSHA = "runtime_sha256"
            }
        }
        let target: NativeTarget
        let action: Action
    }

    func confirmation(rows: [UpdateComponent], image: HomebrewImage) throws -> Confirmation.Action {
        let pair = rows.filter { ["app", "runtime"].contains($0.component) }
        guard image.appSHA == appSHA, image.runtimeSHA == runtimeSHA,
              pair.count == 2, let app = pair.first(where: { $0.component == "app" }),
              pair.contains(where: { $0.component == "runtime" }),
              LegacyAction.valid(app.expected),
              pair.allSatisfy({ $0.expected == app.expected && $0.candidate == image.label }) else {
            throw HomebrewUpdateIssue.review
        }
        return .init(expected: app.expected, handoffID: id, appSHA: appSHA, runtimeSHA: runtimeSHA)
    }

    @MainActor func confirm(_ host: NativeHostStore) async throws {
        guard parentExited,
              MacAppUpdateLaunch.onlyCopy(identifier: HomebrewInstallation.identifier),
              host.background.status.allowsForeground else { throw HomebrewUpdateIssue.review }
        let installation = try HomebrewInstallation(app: Bundle.main.bundleURL, version: version)
        let image = try await Task.detached { try HomebrewImage.read(installation, running: true) }.value
        guard host.isReady, let snapshot = host.snapshot, let main = snapshot.main,
              snapshot.service == "foreground", !snapshot.readOnly, snapshot.permitsIdleTransition,
              main.target.homeID == snapshot.homeID, main.target.ownerID == snapshot.ownerID else {
            throw HomebrewUpdateIssue.review
        }
        let rows = try await MacAppUpdateScope.components(host, target: main.target)
        let action = try confirmation(rows: rows, image: image)
        guard host.isReady, host.snapshot?.cursor == snapshot.cursor,
              host.snapshot?.main?.target == main.target else { throw HomebrewUpdateIssue.review }
        let request = UUID().uuidString
        let receipt: NativeReceipt = try await host.request("update", Confirmation(target: main.target, action: action),
                                                            id: request)
        guard receipt.id == request, receipt.status == "saved", receipt.cursor > snapshot.cursor else {
            throw HomebrewUpdateIssue.review
        }
        _ = try await MacAppUpdateScope.review(host, label: image.label, identifier: HomebrewInstallation.identifier)
    }
}
