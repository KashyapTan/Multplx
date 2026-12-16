import Foundation
import PowerLease

@MainActor struct StayAwakePowerControl {
    typealias Event = @MainActor @Sendable (LeaseSignal) -> Void
    typealias Close = @MainActor () -> Void
    typealias Completion = @MainActor @Sendable () -> Void
    let directory: URL
    let read: @MainActor () async -> Bool?
    let start: @MainActor (Int, FileHandle, @escaping Event) throws -> Close
    let repair: @MainActor (FileHandle, @escaping Completion) throws -> Close

    static let system = StayAwakePowerControl(
        directory: URL.applicationSupportDirectory.appending(path: "Multplx/StayAwake"),
        read: { await NativeSleepLease.read() },
        start: NativeSleepLease.start, repair: NativeSleepLease.restore
    )

    init(directory: URL, read: @escaping @MainActor () async -> Bool?,
         launch: @escaping (Int, @escaping Event) throws -> Close,
         restore: @escaping (@escaping Completion) throws -> Void) {
        self.init(directory: directory, read: read, start: { try launch($0, $2) }, repair: { try restore($1); return {} })
    }

    private init(directory: URL, read: @escaping @MainActor () async -> Bool?,
                 start: @escaping @MainActor (Int, FileHandle, @escaping Event) throws -> Close,
                 repair: @escaping @MainActor (FileHandle, @escaping Completion) throws -> Close) {
        self.directory = directory
        self.read = read
        self.start = start
        self.repair = repair
    }
}

/// One recovery intent per user across all workspaces. It contains no account,
/// credential or agent data. The process running the prompt inherits the lock.
struct StayAwakeIntent: Codable, Equatable {
    let id: UUID
    let deadline: Date
    let seconds: Int
    let wasDisabled: Bool

    init(seconds: Int) {
        self.id = UUID()
        self.seconds = seconds
        self.deadline = Date.now.addingTimeInterval(Double(seconds))
        self.wasDisabled = false
    }

    enum Failure: Error { case unavailable }

    static func lock(_ directory: URL) throws -> FileHandle {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appending(path: "active.lock").path
        let fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG else { throw Failure.unavailable }
        return handle
    }

    static func read(_ directory: URL) throws -> Self? {
        do {
            let data = try Data(contentsOf: directory.appending(path: "timer.json"))
            let record = try JSONDecoder().decode(Self.self, from: data)
            guard !record.wasDisabled, (1...86_340).contains(record.seconds) else { throw Failure.unavailable }
            return record
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func save(_ directory: URL) throws {
        guard try Self.read(directory) == nil else { throw Failure.unavailable }
        let file = directory.appending(path: "timer.json")
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.synchronize()
        guard try Self.read(directory) == self else { throw Failure.unavailable }
    }

    func clear(_ directory: URL) throws {
        guard try Self.read(directory) == self else { throw Failure.unavailable }
        try FileManager.default.removeItem(at: directory.appending(path: "timer.json"))
    }
}
