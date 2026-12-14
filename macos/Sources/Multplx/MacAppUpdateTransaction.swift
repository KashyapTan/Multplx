import Darwin
import Foundation

/// The current app and the complete staged bundle exchange names in one
/// filesystem operation. Only this transaction's private sibling is touched.
struct MacAppUpdateTransaction: Codable, Equatable, Sendable {
    typealias Reader = @Sendable (URL) throws -> MacAppRelease
    let id: UUID
    let app: URL
    let current, candidate: MacAppRelease
    let target: NativeTarget
    let cursor: UInt64
    let parent: pid_t
    var receipt: NativeReceipt?

    static func folder(_ app: URL) -> URL {
        app.deletingLastPathComponent().appending(path: ".\(app.lastPathComponent).pending", directoryHint: .isDirectory)
    }
    var folder: URL { Self.folder(app) }
    var other: URL { folder.appending(path: "Alternate.app", directoryHint: .isDirectory) }
    var archive: URL {
        folder.deletingLastPathComponent().appending(path: ".Multplx-\(id.uuidString)", directoryHint: .isDirectory)
    }
    var ready: URL { folder.appending(path: "ready-\(id.uuidString)") }

    static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 || errno != ENOENT
    }

    private static func validateDirectory(_ url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700,
              st.st_mode & S_IFMT == S_IFDIR, url.path == url.resolvingSymlinksInPath().path else {
            throw UpdateIssue.interrupted
        }
    }

    static func load(_ app: URL, archived id: UUID? = nil) throws -> Self {
        let root = id.map { app.deletingLastPathComponent().appending(path: ".Multplx-\($0.uuidString)") } ?? folder(app)
        try validateDirectory(root)
        let file = root.appending(path: "update.json")
        var st = stat()
        guard lstat(file.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG,
              st.st_size < 65536, let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(Self.self, from: data),
              record.app.path == app.path, record.parent > 1,
              id == nil || id == record.id else { throw UpdateIssue.interrupted }
        return record
    }

    private func save() throws {
        try Self.validateDirectory(folder)
        try JSONEncoder().encode(self).write(to: folder.appending(path: "update.json"), options: .atomic)
    }

    func stage(from source: URL, read: Reader) throws {
        try current.accepts(candidate)
        guard source.path != app.path, !source.path.hasPrefix(app.path + "/"),
              !app.path.hasPrefix(source.path + "/"),
              try read(app) == current, try read(source) == candidate else { throw UpdateIssue.changed }
        guard mkdir(folder.path, 0o700) == 0 else { throw UpdateIssue.interrupted }
        do {
            try save()
            try FileManager.default.copyItem(at: source, to: other)
            try check(installed: false, read: read)
        } catch {
            try? archiveRecord()
            throw error
        }
    }

    func check(installed: Bool, read: Reader) throws {
        guard try Self.load(app) == self,
              try read(app) == (installed ? candidate : current),
              try read(other) == (installed ? current : candidate) else { throw UpdateIssue.changed }
    }

    mutating func confirm(_ result: NativeReceipt) throws {
        guard result.id == id.uuidString, result.status == "saved", result.cursor > cursor, receipt == nil,
              try Self.load(app) == self else { throw UpdateIssue.interrupted }
        receipt = result
        try save()
    }

    /// No commit marker is visible to the replacement until activation.
    /// A failed check cannot turn a changed installation into a rollback target.
    func exchange(rollback: Bool, read: Reader) throws {
        guard let receipt, receipt.status == "saved", receipt.id == id.uuidString,
              receipt.cursor > cursor else { throw UpdateIssue.interrupted }
        try check(installed: rollback, read: read)
        guard renamex_np(app.path, other.path, UInt32(RENAME_SWAP)) == 0 else {
            throw rollback ? UpdateIssue.interrupted : UpdateIssue.reopen
        }
    }

    func archiveRecord() throws {
        guard try Self.load(app) == self,
              renamex_np(folder.path, archive.path, UInt32(RENAME_EXCL)) == 0 else { throw UpdateIssue.interrupted }
    }

    func readyPID() -> pid_t? {
        var st = stat()
        guard lstat(ready.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size < 16,
              let value = try? String(contentsOf: ready, encoding: .utf8),
              let pid = pid_t(value), pid > 1, pid != parent else { return nil }
        return pid
    }

    func activate(pid: pid_t, read: Reader) throws {
        guard readyPID() == pid, receipt != nil else { throw UpdateIssue.interrupted }
        try check(installed: true, read: read)
        try archiveRecord()
    }
}
