import Foundation

struct TaskDraftArchive: Codable, Sendable {
    var draft: TaskCreationBatch?
    var pending: [TaskCreationBatch] = []
}

/// One baseline per viewer. After opening, only disk accesses previous.
/// The main actor stages at most one replacement per viewer while disk is busy.
final class TaskDraftWriter: @unchecked Sendable {
    private static let disk = DispatchQueue(label: "multplx.task-drafts", qos: .userInitiated)
    private let file: URL
    private var previous: Data?

    init(file: URL, previous: Data?) {
        self.file = file
        self.previous = previous
    }

    private struct Write: Sendable {
        let writer: TaskDraftWriter
        let archive: TaskDraftArchive
        let complete: @MainActor @Sendable (String?) -> Void
    }

    @MainActor private static var waiting: [Write] = []
    @MainActor private static var scheduled = false

    @MainActor func stage(_ archive: TaskDraftArchive, complete: @escaping @MainActor @Sendable (String?) -> Void) {
        let write = Write(writer: self, archive: archive, complete: complete)
        if let index = Self.waiting.firstIndex(where: { $0.writer === self }) {
            Self.waiting[index] = write
        } else {
            Self.waiting.append(write)
        }
        guard !Self.scheduled else { return }
        Self.scheduled = true
        Task {
            while !Self.waiting.isEmpty {
                try? await Task.sleep(for: .milliseconds(100))
                let writes = Self.takeWaiting()
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    Self.disk.async {
                        Self.save(writes)
                        done.resume()
                    }
                }
            }
            Self.scheduled = false
        }
    }

    @MainActor private static func takeWaiting() -> [Write] {
        defer { waiting = [] }
        return waiting
    }

    private static func save(_ writes: [Write]) {
        for write in writes {
            let problem = write.writer.commit(write.archive)
            DispatchQueue.main.async { write.complete(problem) }
        }
    }

    /// A submit or close never waits for the timer. Respect the order of
    /// edits in competing windows before comparing the submission baseline.
    @MainActor func persist(_ archive: TaskDraftArchive) async -> String? {
        let writes = Self.takeWaiting()
        return await withCheckedContinuation { done in
            Self.disk.async {
                Self.save(writes)
                done.resume(returning: self.commit(archive))
            }
        }
    }

    @MainActor static func flushPendingWrites() {
        let writes = takeWaiting()
        disk.sync { save(writes) }
    }

    private static func directory(for file: URL) throws -> Int32 {
        let fd = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return fd
    }

    static func read(_ file: URL) throws -> Data? {
        let dir = try directory(for: file)
        defer { close(dir) }
        return try read(file.lastPathComponent, in: dir)
    }

    private static func read(_ name: String, in dir: Int32) throws -> Data? {
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    private func commit(_ archive: TaskDraftArchive) -> String? {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(archive)
            let dir = try Self.directory(for: file)
            defer { close(dir) }
            // Lock the containing directory, since rename replaces the file.
            // A suspended peer must not block other work indefinitely.
            let deadline = ContinuousClock.now + .milliseconds(100)
            while flock(dir, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else {
                    throw CocoaError(.fileWriteUnknown)
                }
                usleep(1_000)
            }
            let name = file.lastPathComponent
            guard try Self.read(name, in: dir) == previous else {
                return "These drafts changed in another window. Copy your text before closing."
            }
            guard data != previous else { return nil }
            let temporary = UUID().uuidString
            let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { close(fd); unlinkat(dir, temporary, 0) }
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
            guard fsync(fd) == 0, renameat(dir, temporary, dir, name) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
            previous = data
            return nil
        } catch {
            return "Couldn’t save the draft. Check storage and try again."
        }
    }
}
