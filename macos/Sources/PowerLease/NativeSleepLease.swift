import Foundation
import notify

public enum LeaseSignal: Sendable { case ready, ended }

/// Only this small target launches macOS tools. The caller cannot choose
/// executable paths, command text, credentials or the process to monitor.
@MainActor public enum NativeSleepLease {
    private enum Failure: Error { case invalid, registration }

    public static func read() async -> Bool? { await SleepReport.read() }

    public static func start(seconds: Int, lock: FileHandle,
                             signal: @escaping @MainActor @Sendable (LeaseSignal) -> Void) throws
        -> @MainActor () -> Void {
        guard (1...86_340).contains(seconds) else { throw Failure.invalid }
        return try run(.start(seconds), lock: lock, signal: signal)
    }

    public static func restore(lock: FileHandle, done: @escaping @MainActor @Sendable () -> Void) throws
        -> @MainActor () -> Void {
        try run(.restore, lock: lock) { signal in
            if case .ended = signal { done() }
        }
    }

    private static func run(_ action: PowerRequest.Action, lock: FileHandle,
                            signal: @escaping @MainActor @Sendable (LeaseSignal) -> Void) throws
        -> @MainActor () -> Void {
        // No polling and no file-system cancellation path. The sole writer is
        // owned by this app. An exit, including a crash, also closes the pipe.
        let pipe = Pipe()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        child.arguments = []
        child.environment = [:]
        child.standardInput = pipe
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let id = UUID()
        let name = "com.kashyaptan.multplx.awake." + id.uuidString
        var registration: Int32 = 0
        guard notify_register_dispatch(name, &registration, .main, { received in
            // A successful notifyutil exit does not prove delivery. The
            // privileged action may wait only after the app acknowledges.
            var state: UInt64 = 0
            guard notify_get_state(received, &state) == NOTIFY_STATUS_OK, state == 1,
                  notify_set_state(received, 2) == NOTIFY_STATUS_OK else { return }
            Task { @MainActor in signal(.ready) }
        }) == NOTIFY_STATUS_OK else {
            try? pipe.fileHandleForWriting.close()
            throw Failure.registration
        }
        let token = registration
        let close: @MainActor () -> Void = {
            notify_set_state(token, 0)
            try? pipe.fileHandleForWriting.close()
        }
        do {
            guard notify_set_state(token, 1) == NOTIFY_STATUS_OK,
                  let source = PowerRequest.make(action, parent: getpid(),
                                                  child: child.processIdentifier, token: id, now: Date())
            else { throw Failure.registration }
            try authorize(source, lock: lock) {
                close()
                notify_cancel(token)
                signal(.ended)
            }
            return close
        } catch {
            close()
            notify_cancel(token)
            throw error
        }
    }

    private static func authorize(_ source: String, lock: FileHandle,
                                  done: @escaping @MainActor @Sendable () -> Void) throws {
        let runner = Process()
        runner.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        runner.arguments = ["-l", "AppleScript"]
        runner.environment = ["LC_ALL": "C"]
        runner.currentDirectoryURL = URL(fileURLWithPath: "/")
        let input = Pipe()
        runner.standardInput = input
        // The inherited locked descriptor also prevents a relaunch from
        // settling a pending prompt before its original runner exits.
        runner.standardOutput = lock
        runner.standardError = FileHandle.nullDevice
        runner.terminationHandler = { _ in Task { @MainActor in done() } }
        try runner.run()
        defer { try? input.fileHandleForWriting.close() }
        // osascript reads all input before execution. If transport fails, EOF
        // still drives termination and the caller must reconcile actual state.
        try? input.fileHandleForWriting.write(contentsOf: Data(source.utf8))
    }
}
