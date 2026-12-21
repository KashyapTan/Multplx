import Foundation

// The app and its service independently load the same per-installation
// preferences on host startup. Never accept a profile or network change from
// an agent, the workspace, a project or a process argument.
public enum NativeEnvironment {
    static var domain: String? {
        #if MULTPLX_UI_TESTS
        return nil
        #else
        let main = Bundle.main.bundleURL
        let app = main.pathExtension == "app" ? main : main.deletingLastPathComponent().deletingLastPathComponent()
        guard let id = Bundle(url: app)?.bundleIdentifier,
              [ServiceIdentity.development, ServiceIdentity.production, ServiceIdentity.production + ".brew"].contains(id)
        else { return nil }
        return id
        #endif
    }

    private static let proxyKey = "NativeProviderProxy"
    private static let endpointNames = ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"]
    private static func profileKey(_ provider: String) -> String { "NativeProviderFolder." + provider }

    private static var saved: [String: Any] {
        guard let domain else { return [:] }
        return UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
    }

    public static var available: Bool { domain != nil }
    public static func profile(for provider: String) -> URL? {
        guard DiscoveryProfiles.profileNames[provider] != nil,
              let path = saved[profileKey(provider)] as? String else { return nil }
        return URL(fileURLWithPath: path)
    }

    public static func profileInherited(for provider: String) -> Bool {
        inheritedProfile(provider, ProcessInfo.processInfo.environment)
    }

    private static func inheritedProfile(_ provider: String, _ env: [String: String]) -> Bool {
        guard let key = DiscoveryProfiles.profileNames[provider] else { return true }
        return !env[key, default: ""].isEmpty
            || provider == "cursor" && !env["XDG_CONFIG_HOME", default: ""].isEmpty
    }

    static func profilePath(_ url: URL) throws -> String {
        let path = url.path
        var info = stat()
        guard url.isFileURL, path.hasPrefix("/"), path != "/", path.utf8.count < 1_024,
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              url.resolvingSymlinksInPath().path == path, lstat(path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw BridgeFailure.invalid }
        return path
    }

    public static func setProfile(_ url: URL?, for provider: String) throws {
        guard let domain, let defaults = UserDefaults(suiteName: domain),
              DiscoveryProfiles.profileNames[provider] != nil, url == nil || !profileInherited(for: provider)
        else { throw BridgeFailure.unavailable }
        if let url {
            defaults.set(try profilePath(url), forKey: profileKey(provider))
        } else {
            defaults.removeObject(forKey: profileKey(provider))
        }
    }

    public static var proxyInherited: Bool {
        inheritedProxy(ProcessInfo.processInfo.environment)
    }

    private static func inheritedProxy(_ env: [String: String]) -> Bool {
        endpointNames.contains { !env[$0, default: ""].isEmpty }
    }

    // Store only a plain proxy endpoint and host exclusions. Credentials
    // must remain in the user's own CLI or login-session configuration.
    static func proxyValues(_ endpoint: String, _ bypass: String) throws -> [String: String] {
        func host(_ value: String) -> Bool {
            value.utf8.count <= 253 && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
                (1...63).contains(part.utf8.count) && part.first != "-" && part.last != "-"
                    && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
        }
        guard endpoint.utf8.count <= 512, bypass.utf8.count <= 4_096, !endpoint.contains("%"),
              let url = URLComponents(string: endpoint), let scheme = url.scheme, ["http", "https"].contains(scheme),
              let name = url.host, host(name), let port = url.port, (1...65_535).contains(port),
              endpoint == "\(scheme)://\(name):\(port)" else { throw BridgeFailure.invalid }
        var exceptions: [String] = []
        if !bypass.isEmpty {
            for part in bypass.split(separator: ",", omittingEmptySubsequences: false) {
                let value = part.trimmingCharacters(in: .whitespaces)
                let bare = value.hasPrefix("*.") ? String(value.dropFirst(2))
                    : value.hasPrefix(".") ? String(value.dropFirst()) : value
                guard value == "*" || host(bare) else { throw BridgeFailure.invalid }
                exceptions.append(value)
            }
        }
        return ["endpoint": endpoint, "bypass": exceptions.joined(separator: ",")]
    }

    public static var bypassInherited: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["NO_PROXY"] != nil || env["no_proxy"] != nil
    }

    private static func validatedProxy(_ settings: [String: Any]) -> [String: String]? {
        guard let values = settings[proxyKey] as? [String: String],
              let endpoint = values["endpoint"], let bypass = values["bypass"] else { return nil }
        return try? proxyValues(endpoint, bypass)
    }

    public static var proxy: String { validatedProxy(saved)?["endpoint"] ?? "" }
    public static var bypass: String { validatedProxy(saved)?["bypass"] ?? "" }

    public static func setProxy(_ endpoint: String, bypass: String) throws {
        guard let domain, let defaults = UserDefaults(suiteName: domain) else { throw BridgeFailure.unavailable }
        if endpoint.isEmpty && bypass.isEmpty {
            defaults.removeObject(forKey: proxyKey)
        } else {
            guard !proxyInherited else { throw BridgeFailure.unavailable }
            defaults.set(try proxyValues(endpoint, bypass), forKey: proxyKey)
        }
    }

    static func resolved(_ environment: [String: String]) -> [String: String] {
        applying(saved, to: environment)
    }

    static func applying(_ settings: [String: Any], to environment: [String: String]) -> [String: String] {
        var result = environment
        for (provider, name) in DiscoveryProfiles.profileNames where !inheritedProfile(provider, environment) {
            if let path = settings[profileKey(provider)] as? String {
                // Keep the selected path even if missing. Rust rechecks the
                // profile and account pin instead of reverting to a default.
                result[name] = path
            }
        }
        if !inheritedProxy(environment), let validated = validatedProxy(settings),
           let endpoint = validated["endpoint"], let bypass = validated["bypass"] {
            result["HTTP_PROXY"] = endpoint
            result["HTTPS_PROXY"] = endpoint
            if !bypass.isEmpty && environment["NO_PROXY"] == nil && environment["no_proxy"] == nil {
                result["NO_PROXY"] = bypass
            }
        }
        return result
    }
}
