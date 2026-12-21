import AppKit

/// A passive hint from the workspace host. Only adoption can verify a package.
struct ProviderCandidate: Decodable, Hashable, Sendable {
    let origin, path, version: String
    var requiresDownload: Bool?

    enum CodingKeys: String, CodingKey {
        case origin, path, version, requiresDownload = "requires_download"
    }

    @MainActor static func detect(_ harness: ChatHarness, host: NativeHostStore, target: NativeTarget) async throws -> ProviderScan {
        struct Lookup: Encodable, Sendable {
            struct Action: Encodable, Sendable {
                let kind = "detect_provider"
                let provider: String
            }
            let target: NativeTarget
            let action: Action
        }
        struct Reply: Decodable, Sendable {
            let value: ProviderScan
        }
        let lookup = Lookup(target: target, action: .init(provider: harness.rawValue))
        let reply: Reply
        do {
            reply = try await host.request("settings", lookup)
        } catch let error as NativeHostError where error.code == "busy" {
            // This passive read can race other settings reads on first launch.
            // Never replay adoption, login or another mutation.
            try await Task.sleep(for: .milliseconds(250))
            reply = try await host.request("settings", lookup)
        }
        // Do not offer an arbitrary path, origin or version from an incompatible host.
        // Never promote an alternative to the active installation silently.
        guard reply.value.candidate?.matches(harness) != false else { throw NativeHostError.invalidFrame }
        var scan = reply.value
        scan.alternatives = scan.alternatives?.filter { $0.matches(harness) }
        return scan
    }

    func matches(_ harness: ChatHarness) -> Bool {
        guard path.hasPrefix("/"), !path.contains("/../"), !path.contains("/./"), !path.contains("//"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        // The host owns authenticity, resolution of links and provenance.
        // A verified path can live outside a conventional package layout.
        guard ["vendor", "homebrew", "application", "path", "npm"].contains(origin),
              !path.hasSuffix("/"), !path.hasSuffix("/.."), !path.hasSuffix("/.") else { return false }
        return version == "unversioned" || Self.valid(version, for: harness)
    }

    // Only check the wire format. The host owns compatibility, provenance and ordering.
    static func valid(_ version: String, for harness: ChatHarness) -> Bool {
        guard version.utf8.count <= 96 else { return false }
        let pattern = harness == .cursor
            ? #"^[0-9]{4}\.[0-9]{2}\.[0-9]{2}-[a-zA-Z0-9-]{1,64}$"#
            : #"^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?(\+[a-zA-Z0-9.-]+)?$"#
        return version.range(of: pattern, options: .regularExpression) == version.startIndex..<version.endIndex
    }

    var build: String? { version == "unversioned" ? nil : version }
    var label: String { (build ?? "Version pending") + " · " + ProviderScan.location(origin) }
}

struct ProviderScan: Decodable, Equatable, Sendable {
    struct Rejection: Decodable, Equatable, Sendable {
        let origin, version, reason: String

        func explanation(for harness: ChatHarness, skipped: Bool = false) -> String {
            let release = ProviderCandidate.valid(version, for: harness) ? " " + version : ""
            let location = ProviderScan.location(origin) + release + " — "
            if skipped {
                let description = switch reason {
                case "grok": "Opens Grok Build"
                case "layout": "Incomplete package"
                case "shim": "Launcher only"
                case "too_old": "Earlier than \(harness.minimumRelease)"
                default: "Unsupported build"
                }
                return location + description
            }
            let issue = switch reason {
            case "grok": "This command opens Grok Build. Choose the separate Cursor Agent CLI."
            case "layout": "Incomplete package. Reinstall from the publisher."
            case "shim": "Launcher only. Choose the original executable."
            case "too_old": "Update to \(harness.minimumRelease) or later."
            default: harness == .cursor
                    ? "Choose the Cursor Agent CLI. The separate grok CLI is unsupported."
                    : "Unsupported build. Try a verified download."
            }
            return location + issue
        }
    }

    let candidate: ProviderCandidate?
    var alternatives: [ProviderCandidate]?
    var rejected: [Rejection]?
    var cliProfile: Bool?
    var homebrew: Bool?
    enum CodingKeys: String, CodingKey {
        case candidate, alternatives, rejected, homebrew, cliProfile = "cli_profile"
    }
    var copies: [ProviderCandidate] { [candidate].compactMap { $0 } + (alternatives ?? []) }

    static func location(_ origin: String) -> String {
        switch origin {
        case "vendor": "Local install"
        case "homebrew": "Homebrew"
        case "npm": "npm"
        case "application": "Mac app"
        case "path": "Command-line install"
        default: "Local package"
        }
    }
}

enum ProviderPrompt {
    @MainActor static func pickPackage(_ provider: ChatHarness) async -> URL? {
        guard let window = NSApp.keyWindow else { return nil }
        let panel = NSOpenPanel()
        panel.title = "Choose " + provider.packageName
        panel.message = "Choose the official CLI executable (\(provider.minimumRelease) or later). Multplx will verify it and check its account before connecting."
        if provider == .cursor {
            panel.message += " Choose Cursor Agent, separate from Grok Build. Verification may download the official release for comparison."
        }
        panel.prompt = "Check CLI"
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.beginSheetModal(for: window) == .OK else { return nil }
        return panel.url
    }
}
