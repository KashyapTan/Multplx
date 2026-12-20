import Darwin
import Foundation

/// An explicit desktop selection, never a path supplied by a server. Store
/// identity and change times, without copying or hashing the credential.
struct LibraryValueFile: Codable, Equatable, Sendable {
    enum Issue: Error { case unavailable }

    private let path: String
    private let device: dev_t
    private let inode: ino_t
    private let changed: Int
    private let nanos: Int
    private let size: off_t

    private init(path: String, descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
              (1...8194).contains(info.st_size) else { throw Issue.unavailable }
        self.path = path
        device = info.st_dev
        inode = info.st_ino
        changed = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
        size = info.st_size
    }

    private static func openFile(_ path: String) throws -> FileHandle {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw Issue.unavailable }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Issue.unavailable }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // Foundation can shorten the system's /private/var and /private/tmp
    // prefixes. Restore only these spellings before rejecting every link.
    static func systemPath(_ path: String) -> String {
        path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    init(selected url: URL) throws {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile != true else {
            throw Issue.unavailable
        }
        let path = Self.systemPath(url.path)
        let input = try Self.openFile(path)
        defer { try? input.close() }
        try self.init(path: path, descriptor: input.fileDescriptor)
    }

    func value() throws -> String {
        let input = try Self.openFile(path)
        defer { try? input.close() }
        guard try Self(path: path, descriptor: input.fileDescriptor) == self,
              let data = try input.read(upToCount: Int(size) + 1), data.count == size,
              try Self(path: path, descriptor: input.fileDescriptor) == self,
              var text = String(data: data, encoding: .utf8) else { throw Issue.unavailable }
        if text.hasSuffix("\n") || text.hasSuffix("\r\n") { text.removeLast() }
        guard ServiceCredentials.valid(["file": text], required: ["file"]) else { throw Issue.unavailable }
        return text
    }
}
