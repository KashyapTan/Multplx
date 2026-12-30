import Darwin
import Foundation
import os

/// Only this file can construct a sink. No callback, descriptor accessor
/// or buffer is exposed to the caller of the vault authorization.
final class SecretLocalInput: Sendable, WidgetSecretRedacted {
    private let writer: OSAllocatedUnfairLock<Int32?>
    private let child: pid_t
    private let program: SecretLocalProgram

    fileprivate init(writer: Int32, child: pid_t, program: SecretLocalProgram) {
        self.writer = OSAllocatedUnfairLock(initialState: writer)
        self.child = child
        self.program = program
    }

    func deliver(_ bytes: Data) -> Bool {
        writer.withLock { descriptor in
            guard let fd = descriptor else { return false }
            defer { close(fd); descriptor = nil }
            guard (1...4096).contains(bytes.count), !bytes.contains(0),
                  program.matchesSuspendedChild(child), !Task.isCancelled else { return false }
            // A short write fails the action. The child is still suspended
            // and will be killed without ever reading a partial value.
            return bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) == $0.count }
        }
    }

    fileprivate func invalidate() {
        writer.withLock { descriptor in
            if let fd = descriptor { close(fd) }
            descriptor = nil
        }
    }
}

extension SecretLocalProgram {
    /// Entered only after the one-use host claim. The caller refreshes
    /// foreground, account and request authority before launch and handoff.
    func run(authorization: WidgetSecretAuthorization, current: @escaping @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(120)
        guard !Task.isCancelled, await current(), isCurrent,
              await current(), !Task.isCancelled, ContinuousClock.now < deadline,
              let (pid, input) = launchSuspended() else { return false }
        var owned = true
        defer {
            input.invalidate()
            if owned { Self.terminateAndReap(pid) }
        }

        guard matchesSuspendedChild(pid), isCurrent, await current(), !Task.isCancelled,
              ContinuousClock.now < deadline,
              await authorization.deliver(to: input, for: self),
              await current(), matchesSuspendedChild(pid), !Task.isCancelled,
              ContinuousClock.now < deadline, kill(pid, SIGCONT) == 0
        else { return false }

        // No output channels or unbounded wait. Only normal exit zero is
        // success. Keep ownership of the PID until the child is reaped.
        var status: Int32 = 0
        while !Task.isCancelled, ContinuousClock.now < deadline {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                owned = false
                return status == 0 && !Task.isCancelled
            }
            if result == -1 && errno != EINTR {
                if errno == ECHILD { owned = false }
                return false
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    private static func terminateAndReap(_ pid: pid_t) {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == 0 { break }
            if result != -1 || errno != EINTR { return }
        }
        // The group was created exclusively for this invocation. A trusted
        // program can still create independent processes or forward input.
        kill(-pid, SIGKILL)
        kill(pid, SIGKILL)
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    }

    private func launchSuspended() -> (pid_t, SecretLocalInput)? {
        var ends = [Int32](repeating: -1, count: 2)
        guard pipe(&ends) == 0 else { return nil }
        defer {
            close(ends[0])
            if ends[1] >= 0 { close(ends[1]) }
        }
        guard ends.allSatisfy({ $0 > STDERR_FILENO && fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }),
              fcntl(ends[1], F_SETNOSIGPIPE, 1) == 0, fcntl(ends[1], F_SETFL, O_NONBLOCK) == 0
        else { return nil }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let flags = Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, ends[0], STDIN_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, ends[0]) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO) == 0
        else { return nil }
        if #available(macOS 26, *) {
            guard posix_spawn_file_actions_addchdir(&actions, "/") == 0 else { return nil }
        } else {
            guard posix_spawn_file_actions_addchdir_np(&actions, "/") == 0 else { return nil }
        }

        guard let executable = strdup(path) else { return nil }
        defer { free(executable) }
        let arguments: [UnsafeMutablePointer<CChar>?] = [executable, nil]
        let environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attributes, arguments, environment) == 0 else { return nil }
        let input = SecretLocalInput(writer: ends[1], child: pid, program: self)
        ends[1] = -1
        return (pid, input)
    }
}
