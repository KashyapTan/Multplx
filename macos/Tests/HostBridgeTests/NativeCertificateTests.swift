import Foundation
import Testing
@testable import HostBridge

struct NativeCertificateTests {
    @Test func validatesPublicPEMAndRejectsSubstitution() throws {
        // Synthetic public certificate. The key was discarded at generation.
        let publicPEM = """
        -----BEGIN CERTIFICATE-----
        MIIBijCCAS+gAwIBAgIUQyd2OJQmXtOYvoBH7SBqYDAjJw0wCgYIKoZIzj0EAwIw
        GjEYMBYGA1UEAwwPZml4dHVyZS5pbnZhbGlkMB4XDTI2MTIyMTAyMTI1OFoXDTI2
        MTIyMjAyMTI1OFowGjEYMBYGA1UEAwwPZml4dHVyZS5pbnZhbGlkMFkwEwYHKoZI
        zj0CAQYIKoZIzj0DAQcDQgAE17YfVeQ12fJ63x530kizucKjF6Xj93zfPehVBj1V
        0JIcsFXSXKOjiHX2O0WZGH58Dem1csnIMsKRkfdE2NQqNqNTMFEwHQYDVR0OBBYE
        FIzw7Xuxq83HR10Ky2fZhveIREYtMB8GA1UdIwQYMBaAFIzw7Xuxq83HR10Ky2fZ
        hveIREYtMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDSQAwRgIhANdjKa6t
        TIpe3wOXLGcKZhGzzu+uK0SbDLZNVIPNn0N6AiEA4A9FLrU4+yb4NPOOEZ3EpW3n
        w9bffmqj7+2wartYxS0=
        -----END CERTIFICATE-----
        """
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "Public CA.pem")
        try Data(publicPEM.utf8).write(to: file)
        let digest = try NativeCertificate.fingerprint(file)
        let alias = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        #expect(throws: (any Error).self) { try NativeCertificate.fingerprint(alias) }
        try Data((publicPEM + "\n" + publicPEM).utf8).write(to: file)
        #expect(try NativeCertificate.fingerprint(file) != digest)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try NativeCertificate.fingerprint(file) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        for invalid in ["", "invalid", publicPEM + "\nsecret", "-----BEGIN CERTIFICATE-----\nYQ==\n-----END CERTIFICATE-----"] {
            try Data(invalid.utf8).write(to: file)
            #expect(throws: (any Error).self) { try NativeCertificate.fingerprint(file) }
        }
    }
}
