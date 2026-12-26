import Darwin
import Foundation

// This file is an offline reader, never a source of targets, authority or
// pending work. It cannot restore a provider, prompt, callback URL or token.
actor NativeHostCache {
    private let home: URL
    private let file = "last-workspace.json"
    private let limit = 2 * NativeFrame.byteLimit
    private var saved: (owner: String, cursor: UInt64)?

    private struct Archive: Codable {
        let version: Int
        let home: String
        let snapshot: NativeHostSnapshot
    }

    init(home: URL) { self.home = home }

    private func directory(create: Bool) -> Int32? {
        let folder = home.deletingLastPathComponent().appending(path: "History", directoryHint: .isDirectory)
        if create { _ = mkdir(folder.path, 0o700) }
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    func save(_ snapshot: NativeHostSnapshot) {
        // Actor hops from independent save tasks may arrive out of order.
        guard !snapshot.readOnly, snapshot.service != "recovery",
              snapshot.cursor >= (saved?.cursor ?? 0),
              saved?.owner != snapshot.ownerID || saved?.cursor != snapshot.cursor else { return }
        let archive = Archive(version: 1, home: home.path, snapshot: snapshot.offlineCopy)
        guard let data = try? JSONEncoder().encode(archive), data.count <= limit,
              let dir = directory(create: true) else { return }
        defer { close(dir) }
        let temporary = UUID().uuidString
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd); unlinkat(dir, temporary, 0) }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
            guard renameat(dir, temporary, dir, file) == 0 else { return }
            saved = (snapshot.ownerID, snapshot.cursor)
        } catch { return }
    }

    func load() -> NativeHostSnapshot? {
        guard let dir = directory(create: false) else { return nil }
        defer { close(dir) }
        let fd = openat(dir, file, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size <= limit, info.st_mode & 0o077 == 0,
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1),
              data.count <= limit, let archive = try? JSONDecoder().decode(Archive.self, from: data),
              archive.version == 1, archive.home == home.path,
              (try? archive.snapshot.validate()) != nil else { return nil }
        return archive.snapshot.offlineCopy
    }
}

private extension NativeHostSnapshot {
    var offlineCopy: NativeHostSnapshot {
        // A saved snapshot cannot establish that a provider is still live.
        var offline = agents
        for index in offline.indices where offline[index].turnVerification == "awaiting_exit" {
            offline[index].turnVerification = "unverified"
        }
        return NativeHostSnapshot(ownerID: ownerID, homeID: homeID, cursor: cursor, service: "recovery",
                                  readOnly: true, observedAtMs: observedAtMs, agents: offline, questions: questions,
                                  evidence: evidence, projects: projects, groups: groups,
                                  workspaceSessionID: workspaceSessionID, workspaceSessions: workspaceSessions,
                                  workspaceSessionsBefore: workspaceSessionsBefore,
                                  workspaceBackgroundActiveCount: workspaceBackgroundActiveCount,
                                  workspaceBackgroundPendingCount: workspaceBackgroundPendingCount)
    }
}
