import Foundation
import Darwin

/// The only launch path. The caller can choose a directory, never a program or command.
struct ShellLaunch {
    let directory: URL
    let home: URL

    var environment: [String] {
        [
            "HOME=\(home.path)", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "SHELL=/bin/zsh",
            "LANG=en_US.UTF-8", "TERM=xterm-256color", "COLORTERM=truecolor",
            "HISTFILE=/dev/null", "SAVEHIST=0"
        ]
    }

    func start(size: winsize) throws -> (pid: pid_t, fd: Int32) {
        guard directory.isFileURL, home.isFileURL,
              !directory.path.utf8.contains(0), !home.path.utf8.contains(0)
        else { throw POSIXError(.EINVAL) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        for fd: Int32 in 0...2 { try check(posix_spawn_file_actions_addinherit_np(&actions, fd)) }
        var defaults = sigset_t()
        sigfillset(&defaults)
        var empty = sigset_t()
        sigemptyset(&empty)
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try check(posix_spawnattr_setsigmask(&attributes, &empty))
        let flags = POSIX_SPAWN_SETEXEC | POSIX_SPAWN_CLOEXEC_DEFAULT |
            POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        // Disable user and global startup scripts. Nothing from the app environment is copied.
        let argv = ["zsh", "-dfi"].map { (arg: String) in strdup(arg) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            for string in argv { free(string) }
            for string in envp { free(string) }
        }
        guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { throw POSIXError(.ENOMEM) }
        var size = size
        var master: Int32 = -1
        // Darwin's spawn SETSID alone doesn't assign a controlling tty. Prepare all
        // memory before forkpty, then replace only the child, inheriting just stdio.
        let pid = directory.path.withCString { path in
            "/bin/zsh".withCString { shell in
                argv.withUnsafeBufferPointer { args in
                    envp.withUnsafeBufferPointer { env in
                        guard let args = args.baseAddress, let env = env.baseAddress else { return pid_t(-1) }
                        let child = forkpty(&master, nil, nil, &size)
                        if child == 0 {
                            if chdir(path) != 0 { _exit(126) }
                            _ = posix_spawn(nil, shell, &actions, &attributes, args, env)
                            _exit(127)
                        }
                        return child
                    }
                }
            }
        }
        guard pid > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fcntl(master, F_SETFD, FD_CLOEXEC) == 0, fcntl(master, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(master)
            kill(pid, SIGKILL)
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            throw POSIXError(.EIO)
        }
        return (pid, master)
    }

    private func check(_ result: Int32) throws {
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    }
}

/// Serialized on the UI queue with bounded, nonblocking reads and writes.
/// One instance owns one unreaped child and one PTY for its entire lifetime.
@MainActor
final class ShellProcess {
    static let inputLimit = 1_048_576
    let pid: pid_t
    private let fd: Int32
    private let reader: DispatchSourceRead
    private let process: DispatchSourceProcess
    private var pending = Data()
    private var retryScheduled = false
    private(set) var closed = false
    var output: ((ArraySlice<UInt8>) -> Void)?
    var ended: ((Int32) -> Void)?

    init(launch: ShellLaunch, columns: Int, rows: Int) throws {
        (pid, fd) = try launch.start(size: Self.size(columns, rows))
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        process = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        reader.setEventHandler { [weak self] in self?.readOutput() }
        reader.setCancelHandler { [fd] in Darwin.close(fd) }
        process.setEventHandler { [weak self, pid, process] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            process.cancel()
            self?.finish(status)
        }
        reader.activate()
        process.activate()
    }

    deinit {
        // The exit source owns reaping even after the tab disappears.
        reader.cancel()
    }

    private static func size(_ columns: Int, _ rows: Int) -> winsize {
        winsize(ws_row: UInt16(clamping: max(1, rows)), ws_col: UInt16(clamping: max(1, columns)),
                ws_xpixel: 0, ws_ypixel: 0)
    }

    func resize(columns: Int, rows: Int) {
        guard !closed, !reader.isCancelled else { return }
        var size = Self.size(columns, rows)
        _ = ioctl(fd, TIOCSWINSZ, &size)
    }

    private func readOutput() {
        guard !closed else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let length = read(fd, &buffer, buffer.count)
        if length > 0 { output?(buffer.prefix(length)) }
        else if length == 0 || (errno != EINTR && errno != EAGAIN) { reader.cancel() }
    }

    @discardableResult
    func send(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard !closed, !reader.isCancelled, bytes.count <= Self.inputLimit - pending.count else { return false }
        pending.append(contentsOf: bytes)
        if !retryScheduled { flush() }
        return true
    }

    private func flush() {
        retryScheduled = false
        guard !closed, !reader.isCancelled, !pending.isEmpty else { return }
        let length = pending.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if length > 0 {
            pending.removeFirst(length)
        } else if errno != EAGAIN && errno != EINTR {
            close()
            return
        }
        if !pending.isEmpty {
            retryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in self?.flush() }
        }
    }

    func close() {
        guard !closed else { return }
        let foreground = reader.isCancelled ? -1 : tcgetpgrp(fd)
        if foreground > 1 && foreground != pid && getsid(foreground) == pid {
            kill(-foreground, SIGHUP)
        }
        kill(pid, SIGHUP)
        finish(SIGHUP)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [pid, process] in
            // This source is canceled by the same serial queue that reaps the PID.
            if !process.isCancelled { kill(pid, SIGKILL) }
        }
    }

    private func finish(_ status: Int32) {
        guard !closed else { return }
        if !reader.isCancelled { readOutput() }
        closed = true
        reader.cancel()
        pending.removeAll()
        output = nil
        ended?(status)
        ended = nil
    }
}
