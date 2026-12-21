import Foundation
import Testing
@testable import HostBridge

struct NativeEnvironmentTests {
    private let endpoint = "http://proxy.invalid:8080"
    private let path = "/test profile (work)/$literal"

    @Test func fallbackAppliesOnlyToMissingLoginSessionSettings() throws {
        let proxy = try NativeEnvironment.proxyValues(endpoint, "localhost, .example.invalid, 127.0.0.1")
        let preferences: [String: Any] = [
            "NativeProviderProxy": proxy,
            "NativeProviderFolder.codex": path,
            "NativeProviderFolder.claude": "/chosen",
            "NativeProviderFolder.cursor": "/cursor",
            "NativeProviderFolder.unrelated": "/unused"
        ]
        let inherited = ["XDG_CONFIG_HOME": "/xdg", "CLAUDE_CONFIG_DIR": "/existing"]
        let resolved = NativeEnvironment.applying(preferences, to: inherited)
        #expect(resolved == [
            "CODEX_HOME": path, "CLAUDE_CONFIG_DIR": "/existing", "XDG_CONFIG_HOME": "/xdg",
            "HTTP_PROXY": endpoint, "HTTPS_PROXY": endpoint, "NO_PROXY": "localhost,.example.invalid,127.0.0.1"
        ])
        let hints = try #require(DiscoveryProfiles.hints(from: resolved))
        let paths = try JSONDecoder().decode([String: String].self, from: Data(hints.utf8))
        #expect(paths == ["codex": path, "claude": "/existing", "cursor": "/xdg/cursor"])
        for key in ["ALL_PROXY", "https_proxy", "HTTP_PROXY"] {
            let existing = [key: "http://existing.invalid:81"]
            let result = NativeEnvironment.applying(preferences, to: existing)
            #expect(result[key] == existing[key])
            #expect(result["HTTPS_PROXY"] == nil)
            #expect(result["NO_PROXY"] == nil)
            #expect(result["CURSOR_CONFIG_DIR"] == "/cursor")
        }
        let retained = NativeEnvironment.applying(preferences, to: ["no_proxy": ".mine.invalid"])
        #expect(retained["no_proxy"] == ".mine.invalid")
        #expect(retained["NO_PROXY"] == nil)
        #expect(NativeEnvironment.applying([:], to: inherited) == inherited)
    }

    @Test func proxySettingsRejectCredentialsPathsAndMalformedHosts() throws {
        for invalid in ["https://user:secret@proxy.invalid:1234", "https://proxy.invalid:8080?q=secret",
                        "http://proxy.invalid:8080#fragment", "http://proxy.invalid:8080/secret", "http://a..b:80",
                        "socks5://proxy.invalid:8123", "http://proxy.invalid:0", "http://127.0.0.1:65536",
                        "http://proxy.invalid", "http://proxy.invalid:8080\n"] {
            #expect(throws: (any Error).self) { try NativeEnvironment.proxyValues(invalid, "") }
            let forged = ["NativeProviderProxy": ["endpoint": invalid, "bypass": "localhost"]]
            #expect(NativeEnvironment.applying(forged, to: [:]).isEmpty)
        }
        for invalid in ["http://secret", "user@host", "localhost:30", "example.invalid,,*", "a\nb"] {
            #expect(throws: (any Error).self) { try NativeEnvironment.proxyValues(endpoint, invalid) }
        }
        let valid = try NativeEnvironment.proxyValues("https://127.0.0.1:443", "*.example.invalid")
        #expect(valid["bypass"] == "*.example.invalid")
    }

    @Test func onlyAnOwnedRealDirectoryCanBeChosen() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let target = folder.appending(path: "Profile (test)")
        try manager.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(try NativeEnvironment.profilePath(target) == target.path)
        let link = folder.appending(path: "alias")
        try manager.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: (any Error).self) { try NativeEnvironment.profilePath(link) }
        try manager.setAttributes([.posixPermissions: 0o777], ofItemAtPath: target.path)
        #expect(throws: (any Error).self) { try NativeEnvironment.profilePath(target) }
    }
}
