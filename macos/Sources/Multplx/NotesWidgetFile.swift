import CryptoKit
import Darwin
import Foundation

/// One private UTF-8 file beside the native workspace, outside host state and chat drafts.
struct NotesWidgetFile: Hashable, Sendable {
    enum Failure: Error { case unavailable, changed, tooLarge }
    static let limit = 4 * 1024 * 1024
    let support: URL
    let name: String

    init(home: URL, homeID: String) {
        support = home.deletingLastPathComponent()
        name = SHA256.hash(data: Data(homeID.utf8)).map { String(format: "%02x", $0) }.joined() + ".txt"
    }

    func read() throws -> Data? {
        guard let directory = try openDirectory(create: false) else { return nil }
        defer { close(directory) }
        return try read(in: directory)
    }

    func save(_ data: Data, replacing previous: Data?) throws {
        guard data.count <= Self.limit else { throw Failure.tooLarge }
        guard let directory = try openDirectory(create: true) else { throw Failure.unavailable }
        defer { close(directory) }
        // Serialize independent windows and app instances across atomic file replacement.
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Failure.unavailable }
        let temporary = UUID().uuidString
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd); unlinkat(directory, temporary, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try file.write(contentsOf: data)
        try file.synchronize()
        guard try read(in: directory) == previous else { throw Failure.changed }
        let flags = previous == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(directory, temporary, directory, name, flags) == 0 else { throw Failure.unavailable }
    }

    private func openDirectory(create: Bool) throws -> Int32? {
        let root = Darwin.open(support.path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Failure.unavailable }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw Failure.unavailable
        }
        if create, mkdirat(root, "Notes", 0o700) != 0, errno != EEXIST { throw Failure.unavailable }
        let fd = openat(root, "Notes", O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, !create, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unavailable }
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    private func read(in directory: Int32) throws -> Data? {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
        guard info.st_size <= Self.limit else { throw Failure.tooLarge }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var data = Data()
        while let block = try file.read(upToCount: 65536), !block.isEmpty {
            data.append(block)
            guard data.count <= Self.limit else { throw Failure.tooLarge }
        }
        return data
    }
}
