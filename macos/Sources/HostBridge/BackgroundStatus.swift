import Foundation
import ServiceManagement

public struct BackgroundStatus: Sendable {
    public let message: String
    public let allowsForeground: Bool
    public let allowsConnection: Bool
    public let requiresApproval: Bool
    public let canEnable: Bool
    public let canDisable: Bool
    public let canRetryRegistration: Bool

    init(_ message: String, foreground: Bool = false, connect: Bool = false,
         approval: Bool = false, enable: Bool = false, disable: Bool = false, retry: Bool = false) {
        self.message = message
        allowsForeground = foreground
        allowsConnection = connect
        requiresApproval = approval
        canEnable = enable
        canDisable = disable
        canRetryRegistration = retry
    }

    static func resolve(_ state: SMAppService.Status, choice: Choice, verifiedAgent: Bool = false) -> Self {
        // Unknown registrations must never be adopted or unregistered by another copy.
        if choice == .foreign {
            return Self("A different Multplx installation owns background work. Reopen it to turn that off.")
        }
        switch (state, choice) {
        // On macOS 27 a new signed app may have no registration record
        // until the first explicit register(). This grants no connection.
        // The foreground Rust owner still has to acquire its exclusive lease.
        case (.notFound, .off) where verifiedAgent:
            return Self("No background registration found. Runs while Multplx is open.", foreground: true, enable: true)
        case (.notRegistered, .off):
            return Self("Runs while Multplx is open.", foreground: true, enable: true)
        case (.notFound, .on) where verifiedAgent:
            return Self("macOS couldn’t confirm this app’s background registration. Retry to reconnect.", retry: true)
        case (.enabled, .on):
            return Self("macOS allows background work. Check the live connection below.", connect: true, disable: true)
        case (.requiresApproval, .on):
            return Self(BridgeFailure.permission.localizedDescription, approval: true, disable: true)
        case (.notRegistered, .on), (_, .disabling):
            return Self("Background work is paused. Return to running while the app is open.", disable: true)
        default:
            return Self("Couldn’t confirm the background registration. Check the installed app and Login Items.")
        }
    }
}

enum Choice { case off, on, disabling, foreign }

// This lock is only for coordinating register/unregister with a live relay.
// The Rust host independently acquires and verifies the authoritative home lease.
final class ModeLock: Sendable {
    private let fd: Int32

    init(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard directory.path == directory.resolvingSymlinksInPath().path,
              lstat(directory.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw BridgeFailure.identity }
        let lock = open(directory.appending(path: "lock").path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_CREAT, 0o600)
        guard lock >= 0 else { throw BridgeFailure.unavailable }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            throw BridgeFailure.busy
        }
        fd = lock
    }

    deinit { close(fd) }
}

struct Preference: Sendable {
    let directory: URL
    let fingerprint: String
    private var file: URL { directory.appending(path: "choice") }

    init(_ identity: ServiceIdentity) {
        directory = identity.home.deletingLastPathComponent().appending(path: "Background", directoryHint: .isDirectory)
        fingerprint = identity.fingerprint
    }

    var choice: Choice {
        do {
            let value = try String(contentsOf: file, encoding: .utf8)
            if value == fingerprint { return .on }
            if value == "-" + fingerprint { return .disabling }
            return .foreign
        } catch CocoaError.fileReadNoSuchFile {
            return .off
        } catch {
            return .foreign
        }
    }

    func set(_ choice: Choice) throws {
        switch choice {
        case .on: try Data(fingerprint.utf8).write(to: file, options: .atomic)
        case .disabling: try Data(("-" + fingerprint).utf8).write(to: file, options: .atomic)
        case .off: try FileManager.default.removeItem(at: file)
        case .foreign: throw BridgeFailure.identity
        }
    }
}

struct Registration: Sendable {
    let identity: ServiceIdentity
    var preference: Preference { Preference(identity) }
    private var service: SMAppService { .agent(plistName: identity.label + ".plist") }
    var status: BackgroundStatus {
        // ServiceIdentity.load has validated the signed job, team, binaries
        // and stable location. Verify again before registration and hello.
        .resolve(service.status, choice: preference.choice, verifiedAgent: true)
    }

    enum Intent { case enable, retry }

    func enable(_ intent: Intent = .enable) throws {
        let agent = service
        try register(intent, verify: { try identity.verifyInstallation(service: false) },
                     readStatus: { agent.status }, submit: { try agent.register() })
    }

    // Keep the persisted opt-in while submission is uncertain. Only an
    // explicit retry by its verified installation may submit again. Never
    // downgrade an unresolved registration into a new foreground owner.
    func register(_ intent: Intent, verify: () throws -> Void, readStatus: () -> SMAppService.Status,
                  submit: () throws -> Void) throws {
        let lock = try ModeLock(preference.directory)
        defer { withExtendedLifetime(lock) {} }
        try verify()
        let before = BackgroundStatus.resolve(readStatus(), choice: preference.choice, verifiedAgent: true)
        switch intent {
        case .enable:
            guard before.canEnable else { throw BridgeFailure.unavailable }
            try preference.set(.on)
        case .retry:
            guard before.canRetryRegistration else { throw BridgeFailure.unavailable }
        }
        let result = Result { try submit() }
        let updated = BackgroundStatus.resolve(readStatus(), choice: preference.choice, verifiedAgent: true)
        if updated.requiresApproval { throw BridgeFailure.permission }
        if updated.allowsConnection { return } // Authenticated hello still required.
        if case .failure(let failure) = result { throw failure }
        throw BridgeFailure.unavailable
    }

    func disable() async throws {
        let lock = try ModeLock(preference.directory)
        defer { withExtendedLifetime(lock) {} }
        guard status.canDisable else { throw BridgeFailure.unavailable }
        try preference.set(.disabling)
        if service.status != .notRegistered { try await service.unregister() }
        guard service.status == .notRegistered else { throw BridgeFailure.shutdown }
        try preference.set(.off)
    }
}
