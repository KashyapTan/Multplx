import Foundation

// The app and background service forward only these data-only directory hints.
// Keep provider settings, credentials and shell configuration out of the host.
// Rust validates ownership and opens components without following links when
// the user asks to scan, or to recheck an approved origin.
public enum DiscoveryProfiles {
    public static func hints(from environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let paths = [
            "codex": environment["CODEX_HOME"],
            "claude": environment["CLAUDE_CONFIG_DIR"],
            "cursor": environment["CURSOR_CONFIG_DIR"]
        ].compactMapValues { value -> String? in
            guard let value, value.hasPrefix("/"), value.utf8.count < 1_024,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let parts = value.split(separator: "/")
            guard !parts.isEmpty, !parts.contains("."), !parts.contains("..") else { return nil }
            return value
        }
        guard !paths.isEmpty, let data = try? JSONEncoder().encode(paths) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
