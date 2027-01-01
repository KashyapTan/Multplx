import AppleArchive
import Darwin
import Foundation
import System

enum WidgetSecretArchiveError: Error, Equatable {
    case invalidInput, unavailable, locked, conflict
}

/// Synchronous storage for the vault actor. The caller supplies a trusted app
/// support parent and one private directory per workspace. Only Apple Encrypted
/// Archive bytes reach disk. A revision detects concurrent changes, not rollback
/// across unlocks. The vault verifies any saved permission separately.
struct WidgetSecretArchive: Sendable {
    private typealias Failure = WidgetSecretArchiveError
    private static let filename = "vault.aea"
    private static let payloadLimit = 2 * 1024 * 1024
    private static let envelopeLimit = payloadLimit + 4096
    private static let fileLimit = 3 * 1024 * 1024
    private static let blockSize = 65536

    private struct Envelope: Codable {
        let version: Int
        let home: String
        let payload: Data
    }

    let directory: URL
    private let createCacheRoot: Bool

    init(directory: URL, createCacheRoot: Bool = false) {
        self.directory = directory
        self.createCacheRoot = createCacheRoot
    }

    func exists() throws -> Bool {
        guard let folder = try openDirectory(create: false, exclusive: false) else { return false }
        defer { close(folder) }
        guard let fd = try openFile(in: folder) else { return false }
        defer { close(fd) }
        return true
    }

    func check(revision: Data) throws {
        guard let folder = try openDirectory(create: false, exclusive: false) else { throw Failure.conflict }
        defer { close(folder) }
        try compare(revision, in: folder)
    }

    func read(home: String, password: Data) throws -> (payload: Data, revision: Data) {
        let passphrase = try validate(home: home, password: password)
        guard let folder = try openDirectory(create: false, exclusive: false) else { throw Failure.conflict }
        defer { close(folder) }
        guard let fd = try openFile(in: folder) else { throw Failure.conflict }
        defer { close(fd) }
        let revision = try ciphertext(fd)
        let payload = try decrypt(fd, size: revision.count, home: home, password: passphrase)
        try compare(revision, in: folder)
        return (payload, revision)
    }

    func write(_ payload: Data, home: String, password: Data, replacing revision: Data?) throws -> Data {
        let passphrase = try validate(home: home, password: password)
        guard (1...Self.payloadLimit).contains(payload.count) else { throw Failure.invalidInput }
        guard let folder = try openDirectory(create: revision == nil, exclusive: true) else { throw Failure.conflict }
        defer { close(folder) }
        // A copy of the ciphertext alone is insufficient to authorize replacement.
        if let revision {
            guard let fd = try openFile(in: folder) else { throw Failure.conflict }
            defer { close(fd) }
            guard try ciphertext(fd) == revision else { throw Failure.conflict }
            var previous = try decrypt(fd, size: revision.count, home: home, password: passphrase)
            previous.resetBytes(in: previous.indices)
        } else {
            try compare(nil, in: folder)
        }

        let temporary = UUID().uuidString
        let fd = openat(folder, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd); unlinkat(folder, temporary, 0) }
        try encrypt(Envelope(version: 1, home: home, payload: payload), to: fd, password: passphrase)
        guard fsync(fd) == 0 else { throw Failure.unavailable }
        let next = try ciphertext(fd)
        try compare(revision, in: folder)
        try Task.checkCancellation()
        let flags = revision == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(folder, temporary, folder, Self.filename, flags) == 0 else { throw Failure.unavailable }
        return next
    }

    private func validate(home: String, password: Data) throws -> String {
        guard (1...1024).contains(home.utf8.count), (20...256).contains(password.count),
              !password.contains(0) else { throw Failure.invalidInput }
        let string = String(decoding: password, as: UTF8.self)
        guard string.utf8.elementsEqual(password), !string.allSatisfy(\.isWhitespace) else { throw Failure.invalidInput }
        return string
    }

    private func encrypt(_ envelope: Envelope, to fd: Int32, password: String) throws {
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            var bytes = try encoder.encode(envelope)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard bytes.count <= Self.envelopeLimit else { throw Failure.unavailable }
            let context = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__scrypt__none,
                                                   compressionAlgorithm: .none, compressionBlockSize: Self.blockSize)
            try context.setPassword(password)
            try ArchiveByteStream.withFileStream(fd: FileDescriptor(rawValue: fd), automaticClose: false) { file in
                guard let stream = ArchiveByteStream.encryptionStream(writingTo: file, encryptionContext: context,
                                                                       threadCount: 1) else { throw Failure.unavailable }
                let count = try bytes.withUnsafeBytes { try stream.write(from: $0) }
                try stream.close()
                guard count == bytes.count else { throw Failure.unavailable }
            }
        } catch { throw Failure.unavailable }
    }

    private func decrypt(_ fd: Int32, size: Int, home: String, password: String) throws -> Data {
        do {
            var bytes = try ArchiveByteStream.withFileStream(fd: FileDescriptor(rawValue: fd), automaticClose: false) { file in
                guard let context = ArchiveEncryptionContext(from: file),
                      context.profile == .hkdf_sha256_aesctr_hmac__scrypt__none,
                      context.authData?.isEmpty ?? true else { throw Failure.locked }
                try context.setPassword(password)
                guard context.decryptAttributes(), context.compressionAlgorithm == .none,
                      context.compressionBlockSize == Self.blockSize, context.containerSize == size,
                      (1...Self.envelopeLimit).contains(context.rawSize),
                      let stream = ArchiveByteStream.decryptionStream(readingFrom: file, encryptionContext: context,
                                                                       threadCount: 1) else { throw Failure.locked }
                var result = Data(count: context.rawSize)
                let count = try result.withUnsafeMutableBytes { try stream.read(into: $0) }
                var extra: UInt8 = 0
                let trailing = try withUnsafeMutableBytes(of: &extra) { try stream.read(into: $0) }
                try stream.close()
                guard count == result.count, trailing == 0 else { throw Failure.locked }
                return result
            }
            defer { bytes.resetBytes(in: bytes.indices) }
            let envelope = try PropertyListDecoder().decode(Envelope.self, from: bytes)
            guard envelope.version == 1, envelope.home.utf8.elementsEqual(home.utf8),
                  (1...Self.payloadLimit).contains(envelope.payload.count) else { throw Failure.locked }
            return envelope.payload
        } catch { throw Failure.locked }
    }

    private func trustedRoot(_ fd: Int32) throws -> Int32 {
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    private func openRoot(_ parent: String) throws -> Int32 {
        let flags = O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let root = open(parent, flags)
        guard root < 0, errno == ENOENT, createCacheRoot, parent.hasSuffix("/Caches") else {
            return try trustedRoot(root)
        }
        // A new profile may have no Caches yet. Create just this directory
        // beneath a pinned, trusted Library. Never recreate a missing grant.
        let library = try trustedRoot(open(String(parent.dropLast("/Caches".count)), flags))
        defer { close(library) }
        if mkdirat(library, "Caches", 0o700) != 0, errno != EEXIST { throw Failure.unavailable }
        return try trustedRoot(openat(library, "Caches", O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    // Pin the directory and serialize cooperating app instances across rename.
    private func openDirectory(create: Bool, exclusive: Bool) throws -> Int32? {
        let name = directory.lastPathComponent
        var parent = directory.deletingLastPathComponent().path
        guard directory.isFileURL, parent.hasPrefix("/"), !parent.contains("\0"), !name.isEmpty,
              ![".", ".."].contains(name), !name.contains("/"), !name.contains("\0") else { throw Failure.unavailable }
        if parent.hasPrefix("/tmp/") || parent.hasPrefix("/var/") { parent = "/private" + parent }
        let root = try openRoot(parent)
        defer { close(root) }
        var info = stat()
        if create, mkdirat(root, name, 0o700) != 0, errno != EEXIST { throw Failure.unavailable }
        let folder = openat(root, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if folder < 0, !create, errno == ENOENT { return nil }
        guard folder >= 0 else { throw Failure.unavailable }
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              flock(folder, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            close(folder)
            throw Failure.unavailable
        }
        return folder
    }

    private func openFile(in folder: Int32) throws -> Int32? {
        let fd = openat(folder, Self.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    private func ciphertext(_ fd: Int32) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.unavailable }
        guard (1...Self.fileLimit).contains(Int(info.st_size)) else { throw Failure.locked }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count == data.count else { throw Failure.unavailable }
        return data
    }

    private func compare(_ revision: Data?, in folder: Int32) throws {
        guard let fd = try openFile(in: folder) else {
            guard revision == nil else { throw Failure.conflict }
            return
        }
        defer { close(fd) }
        guard let revision, try ciphertext(fd) == revision else { throw Failure.conflict }
    }
}

extension WidgetSecretArchive {
    /// A recovery control pins the exact unreadable companion seen at unlock.
    /// Only the companion can be moved. A fresh, readable revision, a new
    /// directory or a change to its private-file checks invalidates the control.
    struct DamagedCompanion: Sendable {
        fileprivate let archive: WidgetSecretArchive
        fileprivate let primary: WidgetSecretArchive
        fileprivate let domain: String
        fileprivate let revision: Data
        fileprivate let device: dev_t
        fileprivate let inode: ino_t

        func retire(password: Data, vaultRevision: Data) throws -> WidgetSecretArchive {
            guard let folder = try archive.openDirectory(create: false, exclusive: true) else { throw Failure.conflict }
            defer { close(folder) }
            var info = stat()
            guard fstat(folder, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  let vault = try primary.openDirectory(create: false, exclusive: false) else { throw Failure.conflict }
            defer { close(vault) }
            try primary.compare(vaultRevision, in: vault)
            guard fstat(vault, &info) == 0, info.st_dev != device || info.st_ino != inode,
                  try archive.damagedBytes(in: folder, home: domain, password: password) == revision
            else { throw Failure.conflict }
            // Retain the original bytes under an unused name. Even an archive
            // copied into the wrong location must never be destroyed by reset.
            let retired = "disabled-" + UUID().uuidString + ".aea"
            guard renameatx_np(folder, WidgetSecretArchive.filename, folder, retired, UInt32(RENAME_EXCL)) == 0
            else { throw Failure.unavailable }
            return archive
        }
    }

    static let permissionPrefix = "Multplx.SecretPermissions.v1/"

    static func permissionMarker(_ bytes: Data) -> UUID? {
        guard bytes.count == 36, let marker = UUID(uuidString: String(decoding: bytes, as: UTF8.self)),
              marker.uuidString.utf8.elementsEqual(bytes) else { return nil }
        return marker
    }

    func damagedCompanion(of primary: Self, home: String, password: Data) throws -> DamagedCompanion {
        let parent = directory.deletingLastPathComponent()
        let source = primary.directory.deletingLastPathComponent()
        let name = primary.directory.lastPathComponent
        let sibling = parent == source && directory.lastPathComponent == name + ".permissions"
        let cache = parent.lastPathComponent == "Caches" && source.lastPathComponent == "Application Support"
            && parent.deletingLastPathComponent() == source.deletingLastPathComponent()
            && directory.lastPathComponent == name
        guard sibling || cache, home.hasPrefix(Self.permissionPrefix),
              let folder = try openDirectory(create: false, exclusive: false)
        else { throw Failure.conflict }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0 else { throw Failure.unavailable }
        let bytes = try damagedBytes(in: folder, home: home, password: password)
        return DamagedCompanion(archive: self, primary: primary, domain: home, revision: bytes,
                                device: info.st_dev, inode: info.st_ino)
    }

    private func damagedBytes(in folder: Int32, home: String, password: Data) throws -> Data {
        let passphrase = try validate(home: home, password: password)
        guard let fd = try openFile(in: folder) else { throw Failure.conflict }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.unavailable }
        if info.st_size == 0 { return Data() }
        let bytes = try ciphertext(fd)
        if let payload = try? decrypt(fd, size: bytes.count, home: home, password: passphrase),
           Self.permissionMarker(payload) != nil { throw Failure.conflict }
        try compare(bytes, in: folder)
        return bytes
    }
}
