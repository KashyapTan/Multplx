import AppKit

/// A passive hint from the workspace host. Only adoption can verify a package.
struct ProviderCandidate: Decodable, Equatable, Sendable {
    let origin, path, version: String

    @MainActor static func detect(_ harness: ChatHarness, host: NativeHostStore, target: NativeTarget) async throws -> Self? {
        struct Lookup: Encodable, Sendable {
            struct Action: Encodable, Sendable {
                let kind = "detect_provider"
                let provider: String
            }
            let target: NativeTarget
            let action: Action
        }
        struct Reply: Decodable, Sendable {
            struct Result: Decodable, Sendable { let candidate: ProviderCandidate? }
            let value: Result
        }
        let reply: Reply = try await host.request("settings", Lookup(target: target, action: .init(provider: harness.rawValue)))
        guard let candidate = reply.value.candidate else { return nil }
        // Do not offer an arbitrary path, origin or version from an incompatible host.
        guard candidate.matches(harness) else { throw NativeHostError.invalidFrame }
        return candidate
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
        switch harness {
        case .codex:
            return ["0.174.0", ProviderDownload.version].contains(version) && packaged("codex/\(version)/bin/codex")
        case .claude:
            return version == Self.claudeVersion &&
                (packaged("claude-code/\(version)/claude") || vendor("claude/versions/\(version)"))
        case .cursor:
            return version == Self.cursorVersion && vendor("cursor-agent/versions/\(version)/cursor-agent")
        }
    }

    static let claudeVersion = "2.1.332"
    static let cursorVersion = "2026.10.01-e373342"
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
            text += "The optional download is Codex \(ProviderDownload.version) for Apple silicon from OpenAI on GitHub (171 MB).\n\n"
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
        case .codex: "Select an official macOS release archive or the codex executable inside its package. Multplx checks the package before connecting."
        case .claude: "Choose the installed Claude Code executable, version " + ProviderCandidate.claudeVersion + "."
        case .cursor: "Choose cursor-agent from Cursor Agent " + ProviderCandidate.cursorVersion + "."
        }
        panel.prompt = "Verify and Connect"
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return .cancel }
        return .existing(url)
    }
}
