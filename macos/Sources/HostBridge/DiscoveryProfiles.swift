import Foundation

// Rust validates ownership and opens components without following links when
// the user asks to scan, or to recheck an approved origin.
public enum DiscoveryProfiles {
    static let profileNames = ["codex": "CODEX_HOME", "claude": "CLAUDE_CONFIG_DIR", "cursor": "CURSOR_CONFIG_DIR"]

    public static func hints(from environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let paths = [
            "codex": environment["CODEX_HOME"],
            "claude": environment["CLAUDE_CONFIG_DIR"],
            "cursor": environment["CURSOR_CONFIG_DIR"] ?? environment["XDG_CONFIG_HOME"].map { $0 + "/cursor" }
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

    // Keep proxy, trust, tool and profile settings inert inside the private host.
    // Only the Rust provider launcher restores them, scoped to one approved CLI.
    // Never forward a complete environment, startup scripts, API keys or tokens.
    public static func hostEnvironment(
        from environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        let environment = NativeEnvironment.resolved(environment)
        var result = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                      "TMPDIR": FileManager.default.temporaryDirectory.path, "LANG": "en_US.UTF-8"]
        result["MULTPLX_DISCOVERY_PATH"] = environment["PATH"]
        result["MULTPLX_DISCOVERY_PROFILES"] = hints(from: environment)
        for name in [
            "CODEX_HOME", "CLAUDE_CONFIG_DIR", "CURSOR_CONFIG_DIR",
            "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR",
            "XDG_CONFIG_DIRS", "XDG_DATA_DIRS", "TMPDIR", "CURSOR_DATA_DIR", "AGENT_CLI_CREDENTIAL_STORE",
            "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_USE_SYSTEM_CA", "NODE_USE_ENV_PROXY",
            "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "all_proxy", "no_proxy",
            "OPENAI_BASE_URL", "ANTHROPIC_BASE_URL", "ANTHROPIC_BEDROCK_BASE_URL", "ANTHROPIC_VERTEX_BASE_URL",
            "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
            "AWS_PROFILE", "AWS_REGION", "AWS_DEFAULT_REGION", "AWS_CONFIG_FILE", "AWS_SHARED_CREDENTIALS_FILE",
            "AWS_CA_BUNDLE", "ANTHROPIC_VERTEX_PROJECT_ID", "CLOUD_ML_REGION", "GOOGLE_APPLICATION_CREDENTIALS",
            "ANTHROPIC_FOUNDRY_RESOURCE", "ANTHROPIC_FOUNDRY_BASE_URL"
        ] {
            result["MULTPLX_PROVIDER_" + name] = environment[name]
        }
        if result["MULTPLX_PROVIDER_NODE_EXTRA_CA_CERTS", default: ""].isEmpty,
           let selection = NativeCertificate.verifiedSelection {
            result["MULTPLX_PROVIDER_NODE_EXTRA_CA_CERTS"] = selection.path
            result["MULTPLX_PROVIDER_CA_SHA256"] = selection.digest
        }
        return result
    }
}
