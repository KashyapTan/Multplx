import AppleArchive
import Darwin
import Foundation
import System
import Testing
@testable import Multplx

struct WidgetSecretArchiveTests {
    private typealias Failure = WidgetSecretArchiveError

    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let home = UUID().uuidString
        let password = Data(UUID().uuidString.utf8)
        let payload = Data(UUID().uuidString.utf8)

        var archive: WidgetSecretArchive { WidgetSecretArchive(directory: root.appending(path: "private")) }
        var file: URL { archive.directory.appending(path: "vault.aea") }

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func create() throws -> Data {
            try archive.write(payload, home: home, password: password, replacing: nil)
        }

        func unchanged() throws -> Bool {
            try archive.read(home: home, password: password).payload == payload
        }
    }

    @Test func savesAndReopensEncryptedContentInFreshInstances() throws {
        let f = try Fixture()
        #expect(try !f.archive.exists())
        #expect(!FileManager.default.fileExists(atPath: f.archive.directory.path))
        let revision = try f.create()
        #expect(try f.archive.exists())
        #expect(try f.unchanged())
        let data = try Data(contentsOf: f.file)
        #expect(data == revision)
        for sensitive in [f.password, f.payload, Data(f.home.utf8)] {
            let absent = data.range(of: sensitive) == nil
            #expect(absent)
        }
        try f.archive.check(revision: revision)
        let replacement = Data(UUID().uuidString.utf8)
        let next = try f.archive.write(replacement, home: f.home, password: f.password, replacing: revision)
        let saved = try f.archive.read(home: f.home, password: f.password)
        #expect(saved.payload == replacement && saved.revision == next && next != revision)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.archive.directory.path) == ["vault.aea"])
        let mode = try FileManager.default.attributesOfItem(atPath: f.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func wrongPasswordAndWrongWorkspaceCannotReadOrReplace() throws {
        let f = try Fixture()
        let revision = try f.create()
        let wrong = UUID().uuidString
        for (home, password) in [(f.home, Data(wrong.utf8)), (wrong, f.password)] {
            #expect(throws: Failure.locked) { try f.archive.read(home: home, password: password) }
            #expect(throws: Failure.locked) {
                try f.archive.write(Data([1]), home: home, password: password, replacing: revision)
            }
        }
        #expect(throws: Failure.conflict) { try f.create() }
        try f.archive.check(revision: revision)
        #expect(try f.unchanged())
    }

    @Test func tamperingTruncationAndTrailingDataFailClosed() throws {
        let f = try Fixture()
        let revision = try f.create()
        var changed = revision
        changed[changed.count / 2] ^= 1
        for malformed in [Data(), Data(repeating: 0, count: 128), revision.dropLast(), changed, revision + Data([0]),
                          Data(repeating: 0, count: 3 * 1024 * 1024 + 1)] {
            try malformed.write(to: f.file)
            #expect(throws: Failure.locked) { try f.archive.read(home: f.home, password: f.password) }
            #expect(throws: Failure.conflict) { try f.create() }
        }
    }

    @Test func rejectsUnsupportedAuthenticatedEnvelopesAndCompression() throws {
        let f = try Fixture()
        _ = try f.create()
        for (version, compression) in [(2, ArchiveCompression.none), (1, .lzfse)] {
            let bytes = try PropertyListSerialization.data(fromPropertyList: [
                "home": f.home, "version": version, "payload": f.payload
            ], format: .binary, options: 0)
            let context = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__scrypt__none,
                                                   compressionAlgorithm: compression, compressionBlockSize: 65536)
            try context.setPassword(String(decoding: f.password, as: UTF8.self))
            try ArchiveByteStream.withFileStream(path: FilePath(f.file.path), mode: .writeOnly, options: [.truncate],
                                                  permissions: FilePermissions(rawValue: 0o600)) { file in
                let stream = try #require(ArchiveByteStream.encryptionStream(writingTo: file,
                    encryptionContext: context, threadCount: 1))
                _ = try bytes.withUnsafeBytes { try stream.write(from: $0) }
                try stream.close()
            }
            #expect(throws: Failure.locked) { try f.archive.read(home: f.home, password: f.password) }
        }
    }

    @Test func unicodePassphrasesRoundTripWithoutTrimming() throws {
        let f = try Fixture()
        let raw = " ·" + UUID().uuidString + "♪ "
        let password = Data(raw.utf8)
        _ = try f.archive.write(f.payload, home: f.home, password: password, replacing: nil)
        let restored = try f.archive.read(home: f.home, password: password).payload
        #expect(restored == f.payload)
        #expect(throws: Failure.locked) {
            try f.archive.read(home: f.home, password: Data(raw.dropLast().utf8))
        }
    }

    @Test func staleOrDeletedFilesRejectUseAndSave() throws {
        let f = try Fixture()
        let first = try f.create()
        let next = try f.archive.write(f.payload, home: f.home, password: f.password, replacing: first)
        #expect(next != first)
        for stale in [first, next] {
            if stale == next { try FileManager.default.removeItem(at: f.file) }
            #expect(throws: Failure.conflict) { try f.archive.check(revision: stale) }
            #expect(throws: Failure.conflict) {
                try f.archive.write(Data([2]), home: f.home, password: f.password, replacing: stale)
            }
        }
        #expect(try !f.archive.exists())
    }

    @Test func cancellationBeforeRenamePreservesOriginalAndCleansUp() async throws {
        let f = try Fixture()
        let revision = try f.create()
        let archive = f.archive, home = f.home, password = f.password
        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try archive.write(Data([1]), home: home, password: password, replacing: revision)
                return false
            } catch { return error is CancellationError }
        }.value
        #expect(cancelled)
        try f.archive.check(revision: revision)
        #expect(try f.unchanged())
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.archive.directory.path) == ["vault.aea"])
    }

    @Test func exclusiveWriterExcludesReadersAndOtherWriters() throws {
        let f = try Fixture()
        let revision = try f.create()
        let fd = open(f.archive.directory.path, O_DIRECTORY | O_CLOEXEC)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(throws: Failure.unavailable) { try f.archive.check(revision: revision) }
        #expect(throws: Failure.unavailable) { try f.archive.read(home: f.home, password: f.password) }
        #expect(throws: Failure.unavailable) {
            try f.archive.write(Data([2]), home: f.home, password: f.password, replacing: revision)
        }
        try #require(flock(fd, LOCK_SH | LOCK_NB) == 0)
        try f.archive.check(revision: revision)
        #expect(throws: Failure.unavailable) { try f.create() }
    }

    @Test func refusesLinksAndNonprivateFilesOrDirectories() throws {
        let f = try Fixture()
        _ = try f.create()
        let other = f.root.appending(path: "copy")
        let fm = FileManager.default
        try fm.linkItem(at: f.file, to: other)
        #expect(throws: Failure.unavailable) { try f.archive.exists() }
        try fm.removeItem(at: f.file)
        try fm.createSymbolicLink(at: f.file, withDestinationURL: other)
        #expect(throws: Failure.unavailable) { try f.archive.exists() }
        try fm.removeItem(at: f.file)
        try fm.moveItem(at: other, to: f.file)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f.file.path)
        #expect(throws: Failure.unavailable) { try f.archive.exists() }
        try fm.removeItem(at: f.file)
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: f.archive.directory.path)
        #expect(throws: Failure.unavailable) { try f.create() }
        try fm.moveItem(at: f.archive.directory, to: other)
        try fm.createSymbolicLink(at: f.archive.directory, withDestinationURL: other)
        #expect(throws: Failure.unavailable) { try f.create() }
    }

    @Test func rejectsInvalidInputsAndRoundTripsMaximumPayload() throws {
        let f = try Fixture()
        for password in [Data(repeating: 65, count: 19), Data(repeating: 65, count: 257),
                         Data(repeating: 32, count: 20), f.password + Data([0]), f.password + Data([255])] {
            #expect(throws: Failure.invalidInput) {
                try f.archive.write(f.payload, home: f.home, password: password, replacing: nil)
            }
        }
        let full = Data(repeating: 1, count: 2 * 1024 * 1024)
        for payload in [Data(), full + Data([0])] {
            #expect(throws: Failure.invalidInput) {
                try f.archive.write(payload, home: f.home, password: f.password, replacing: nil)
            }
        }
        #expect(try !f.archive.exists())
        for count in [20, 256] {
            let password = Data(String(repeating: UUID().uuidString, count: 8).utf8.prefix(count))
            _ = try f.archive.write(full, home: f.home, password: password, replacing: nil)
            let restored = try f.archive.read(home: f.home, password: password).payload
            #expect(restored == full)
            try FileManager.default.removeItem(at: f.file)
        }
    }
}
