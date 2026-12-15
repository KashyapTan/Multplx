import AppKit

/// A passive hint from the workspace host. Only adoption can verify a package.
struct ProviderCandidate: Decodable, Equatable, Sendable {
    let origin, path, version: String

    @MainActor static func detectCodex(host: NativeHostStore, target: NativeTarget) async throws -> Self? {
        struct Lookup: Encodable, Sendable {
            struct Action: Encodable, Sendable {
                let kind = "detect_provider"
                let provider = "codex"
            }
            let target: NativeTarget
            let action = Action()
        }
        struct Reply: Decodable, Sendable {
            struct Result: Decodable, Sendable { let candidate: ProviderCandidate? }
            let value: Result
        }
        let reply: Reply = try await host.request("settings", Lookup(target: target))
        guard let candidate = reply.value.candidate else { return nil }
        // Do not offer an arbitrary path, origin or version from an incompatible host.
        guard candidate.origin == "homebrew", ["0.174.0", ProviderDownload.version].contains(candidate.version),
              ["/opt/homebrew", "/usr/local"].contains(where: {
                  candidate.path == $0 + "/Caskroom/codex/\(candidate.version)/bin/codex"
              }) else { throw NativeHostError.invalidFrame }
        return candidate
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
            text += "The optional download is Codex \(ProviderDownload.version) for Apple silicon from OpenAI on GitHub (171 MB).\n\n"
            #endif
        }
        if update { text += "Replacing this copy may require session recovery.\n\n" }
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

    @MainActor static func pickPackage() async -> Consent {
        guard let window = NSApp.keyWindow else { return .cancel }
        let panel = NSOpenPanel()
        panel.title = "Choose Codex"
        panel.message = "Select an official macOS release archive or the codex executable inside its package. Multplx checks the package before connecting."
        panel.prompt = "Verify and Connect"
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return .cancel }
        return .existing(url)
    }
}
