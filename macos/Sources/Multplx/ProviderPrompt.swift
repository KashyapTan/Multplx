import AppKit

/// A passive hint from the workspace host. Only adoption can verify a package.
struct ProviderCandidate: Decodable, Hashable, Sendable {
    let origin, path, version: String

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
        let candidates = reply.value.copies
        let eligible = candidates.filter { $0.matches(harness) }
        guard !eligible.isEmpty || candidates.isEmpty else { throw NativeHostError.invalidFrame }
        return ProviderScan(candidate: eligible.first, alternatives: Array(eligible.dropFirst()),
                            rejected: reply.value.rejected, cliProfile: reply.value.cliProfile)
    }

    func matches(_ harness: ChatHarness) -> Bool {
        guard path.hasPrefix("/"), !path.contains("/../"), !path.contains("/./"), !path.contains("//"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        func packaged(_ file: String) -> Bool {
            origin == "homebrew" && ["/opt/homebrew", "/usr/local"].contains { path == $0 + "/Caskroom/" + file }
        }
        func vendor(_ file: String) -> Bool {
            let suffix = "/.local/share/" + file
            return origin == "vendor" && path.count > suffix.count && path.hasSuffix(suffix)
        }
        if version == "unversioned" {
            return harness == .claude && origin == "path" && path.hasSuffix("/claude")
        }
        guard Self.valid(version, for: harness) else { return false }
        if origin == "path" || origin == "application" {
            switch harness {
            case .codex: return path.hasSuffix("/bin/codex")
            case .claude: return path.hasSuffix("/\(version)/claude") || path.hasSuffix("/versions/\(version)")
            case .cursor:
                return path.hasSuffix("/\(version)/cursor-agent") ||
                    path.hasSuffix("/cursor-cli/\(version)/dist-package/cursor-agent")
            }
        }
        switch harness {
        case .codex:
            return packaged("codex/\(version)/bin/codex")
        case .claude:
            return packaged("claude-code/\(version)/claude") || vendor("claude/versions/\(version)")
        case .cursor:
            return packaged("cursor-agent/\(version)/cursor-agent") ||
                packaged("cursor-cli/\(version)/dist-package/cursor-agent") ||
                vendor("cursor-agent/versions/\(version)/cursor-agent")
        }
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
                case "layout": "Incomplete package"
                case "shim": "Launcher only"
                case "too_old": "Earlier than \(harness.minimumRelease)"
                default: "Unsupported build"
                }
                return location + description
            }
            let issue = switch reason {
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
    enum CodingKeys: String, CodingKey {
        case candidate, alternatives, rejected, cliProfile = "cli_profile"
    }
    var copies: [ProviderCandidate] { [candidate].compactMap { $0 } + (alternatives ?? []) }

    static func location(_ origin: String) -> String {
        switch origin {
        case "vendor": "Local install"
        case "homebrew": "Cask"
        case "application": "Mac app"
        case "path": "Command-line install"
        default: "Local package"
        }
    }
}

struct ProviderPrompt {
    enum Consent: Equatable { case cancel, connect, download, detected, choose, existing(URL) }

    let provider: ChatHarness
    let acquire, update: Bool
    let candidate: ProviderCandidate?
    let lookupFailed: Bool

    var title: String { update ? "Update Codex and reconnect?" : "Connect \(provider.displayName)?" }

    var detail: String {
        var text = ""
        if acquire {
            if lookupFailed { text = "Couldn’t check for a local copy. " }
            if candidate != nil { text = "A local Codex package was detected. " }
            text += "Multplx will verify your choice and keep a private copy for this workspace.\n\n"
            #if arch(arm64)
            text += "The optional download is Codex \(ProviderDownload.version) for Apple silicon from OpenAI on GitHub (176 MB).\n\n"
            #endif
        }
        if update { text += "Replacing this copy may require session recovery.\n\n" }
        if provider == .codex { text += ProviderSetup.privateGuidance + "\n\n" }
        return text + "Multplx checks your private account and models. You can open browser sign-in if needed. Plan limits and charges apply."
    }

    var choices: [(title: String, consent: Consent)] {
        var result: [(String, Consent)] = []
        if acquire {
            if let candidate { result.append(("Use detected Codex \(candidate.version)", .detected)) }
            #if arch(arm64)
            result.append(("Download and Connect", .download))
            #endif
            result.append(("Choose Existing…", .choose))
        } else {
            result.append(("Connect", .connect))
        }
        result.append(("Cancel", .cancel))
        return result
    }

    func choice(for response: NSApplication.ModalResponse) -> Consent {
        let options = choices
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard response.rawValue >= first, options.indices.contains(response.rawValue - first) else { return .cancel }
        return options[response.rawValue - first].consent
    }

    @MainActor func present() async -> Consent {
        guard let window = NSApp.keyWindow else { return .cancel }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        for option in choices {
            let button = alert.addButton(withTitle: option.title)
            if option.consent == .cancel { button.keyEquivalent = "\u{1b}" }
        }
        let response = await alert.beginSheetModal(for: window)
        let choice = choice(for: response)
        guard choice == .choose else { return choice }
        return await Self.pickPackage()
    }

    @MainActor static func pickPackage(_ provider: ChatHarness = .codex) async -> Consent {
        guard let window = NSApp.keyWindow else { return .cancel }
        let panel = NSOpenPanel()
        panel.title = "Choose " + provider.displayName
        panel.message = switch provider {
        case .codex: "Choose bin/codex inside a macOS package (\(provider.minimumRelease) or later). For an official archive, extract it first unless it’s 0.174.0, 0.177.4 or \(ProviderDownload.version)."
        case .claude: "Choose the native Claude Code executable (\(provider.minimumRelease) or later). Multplx verifies its signature and version."
        case .cursor: "Choose cursor-agent inside its version folder (\(provider.minimumRelease) or later). The separate grok CLI is unsupported. Verifying a new release may download about 170 MB from Cursor."
        }
        panel.prompt = "Verify and Connect"
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return .cancel }
        return .existing(url)
    }
}
