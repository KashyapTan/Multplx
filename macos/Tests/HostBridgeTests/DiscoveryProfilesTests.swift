import Foundation
import Testing
@testable import HostBridge

struct DiscoveryProfilesTests {
    @Test func onlyAbsoluteProfileDirectoriesReachDiscovery() throws {
        let paths = [
            "CODEX_HOME": "/Users/example/My Codex",
            "CLAUDE_CONFIG_DIR": "/Users/example/.alternate-claude",
            "CURSOR_CONFIG_DIR": "/Users/example/.cursor",
            "HOME": "/Users/example", "PATH": "/Applications", "FAKE_TOKEN": "sensitive",
            "MULTPLX_DISCOVERY_PROFILES": "forged"
        ]
        let hints = try #require(DiscoveryProfiles.hints(from: paths))
        let actual = try JSONDecoder().decode([String: String].self, from: Data(hints.utf8))
        #expect(actual == [
            "codex": "/Users/example/My Codex",
            "claude": "/Users/example/.alternate-claude",
            "cursor": "/Users/example/.cursor"
        ])
    }

    @Test(arguments: ["", "/", "//", "~/.codex", "relative", "/a/../b", "/./b",
                      "/bad\npath", "/" + String(repeating: "x", count: 1_024)])
    func malformedHintsAreOmitted(path: String) {
        #expect(DiscoveryProfiles.hints(from: ["CODEX_HOME": path]) == nil)
    }
}
