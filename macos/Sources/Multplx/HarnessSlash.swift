import Foundation

struct SlashInvocation: Equatable {
    let text: String
    let name: String
    let arguments: String

    var isBrowser: Bool { name.isEmpty }

    func opensSettingsPicker(for provider: ChatHarness) -> Bool {
        guard arguments.isEmpty else { return false }
        return name == "model" || name == "effort" || (provider == .pi && name == "thinking")
    }

    static func isCommand(_ input: String) -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return false }
        let token = text.dropFirst().prefix { !$0.isWhitespace }
        return token.isEmpty || validName(String(token))
    }

    init(_ input: String) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isCommand(text), text.utf8.count <= 4_096,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ChatFailure.unavailable("Enter a single slash command without control characters.")
        }
        let name = text.dropFirst().prefix { !$0.isWhitespace }
        self.text = text
        self.name = String(name)
        arguments = text.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty || arguments.isEmpty else {
            throw ChatFailure.unavailable("Start the command name immediately after the slash.")
        }
    }

    private static func validName(_ name: String) -> Bool {
        name != "." && name != ".." && name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "-.:_".unicodeScalars.contains($0)
        }
    }
}

struct SlashSuggestion: Identifiable, Hashable {
    let name: String
    var detail: String? = nil
    var inputHint: String? = nil
    var consoleOnly = false
    var id: String { name }
    var text: String { "/" + name }

    static func matching(_ suggestions: [Self], input: String) -> [Self] {
        let input = input.drop(while: \.isWhitespace)
        guard input.first == "/", !input.contains(where: \.isWhitespace),
              SlashInvocation.isCommand(String(input)) else { return [] }
        let prefix = input.dropFirst().lowercased()
        return suggestions.filter { $0.name.lowercased().hasPrefix(prefix) }
    }
}

enum HarnessSlashCatalog {
    static func suggestions(for provider: ChatHarness, input: String) -> [SlashSuggestion] {
        SlashSuggestion.matching(builtins(provider), input: input)
    }

    private static func builtins(_ provider: ChatHarness) -> [SlashSuggestion] {
        let names: String
        let descriptions: [String: String]
        switch provider {
        case .codex:
            // Codex routes model and effort through the same model picker.
            // rust-v0.174.0 codex-rs/tui/src/slash_command.rs
            names = """
            model effort fast presets daybreak ide permissions keymap vim experimental approve memories skills import hooks
            review rename new archive delete resume fork worktree app init compact config recap plan voice goal agents
            side btw copy export raw tui diff mention status daemon rc remote warnings cd pwd cwd usage debug-config
            title statusline theme pets pet mcp apps plugins logout quit exit feedback rollout ps stop clean clear subagents
            """
            descriptions = ["model": "Choose a model and reasoning effort", "effort": "Choose reasoning effort",
                            "skills": "Browse available skills", "review": "Review code changes",
                            "compact": "Summarize the conversation", "status": "View session configuration"]
        case .claude:
            // https://code.claude.com/docs/en/commands
            names = """
            model effort help access add-dir advisor agents artifact-capabilities artifact-diagramming artifacts
            auto-mode-setup autocompact autofix-pr background batch branch btw bug cd chrome claude-api claude-approvals
            claude-in-chrome clear code-review color compact config context copy cost dataviz debug deep-research design
            design-login design-sync desktop diff doctor exit export fast feedback fewer-permission-prompts focus fork
            goal heapdump hooks ide import init insights install-github-app install-slack-app keybindings list-agents
            login logout loop mcp memory mobile motion output-style passes permissions plan plugin plugin-authoring powerup
            pr-comments privacy-settings radio rate-limit-options recap release-notes reload-plugins reload-skills
            remote-control remote-env rename restart resume review rewind run run-skill-generator sandbox schedule
            scroll-speed security-review setup-bedrock setup-vertex /ship simplify skill-doctor skills slides stats status
            statusline steward stickers stop subtask tasks team-onboarding teleport terminal-setup theme tui ultraplan
            ultrareview update-config upgrade usage usage-credits verify vim voice web-setup whiteboard workflow-authoring workflows
            """
            descriptions = ["model": "Choose a Claude model", "effort": "Set reasoning effort",
                            "help": "Browse Claude Code commands", "skills": "Browse available skills"]
        case .cursor:
            // Cursor Agent 2026.10.01-e373342 registered command names.
            names = """
            model help plan ask goal run-everything auto-review debug logs update max-mode fast rename clear resume fork
            summarize rewind vim zen-mode line-numbers show-thinking status-indicators shell about setup-terminal feedback
            open cursor copy-request-id copy-conversation-id team logout quit exit mcp plugin config copy sandbox bedrock
            add-dir save-workspace load-workspace rule skills btw sync-theme context usage
            """
            descriptions = ["model": "Choose a model and its available options", "plan": "Enter Plan mode",
                            "ask": "Enter Ask mode", "rules": "Manage Cursor rules"]
        case .pi:
            // https://github.com/earendil-works/pi/blob/main/packages/coding-agent/src/core/slash-commands.ts
            names = """
            model thinking settings tree scoped-models export import share bug copy name session changelog hotkeys
            fork clone trust login logout new compact resume reload quit
            """
            descriptions = ["model": "Choose a provider and model", "thinking": "Set the thinking level",
                            "scoped-models": "Choose models to cycle through", "tree": "Navigate session branches"]
        }
        return names.split(whereSeparator: \.isWhitespace).map {
            let name = $0.hasPrefix("/") ? String($0.dropFirst()) : String($0)
            return SlashSuggestion(name: name, detail: descriptions[name])
        }
    }
}

struct SlashConsoleSession {
    let command: ConsoleCommand?
    var activate: (@MainActor (SlashInvocation) async throws -> Void)? = nil
    var activateInTerminal: (@MainActor (SlashInvocation, SlashTerminalInput) async throws -> Void)? = nil
    var openExternal: (() async throws -> Void)? = nil
    var closeOwnedPicker: (@MainActor () async -> Void)? = nil
    var onClose: (() -> Void)? = nil
}

struct SlashTerminalInput {
    typealias Snapshot = (screen: SlashTerminalScreen, x: Int, hasDraft: Bool)

    let snapshot: () -> Snapshot?
    let send: (String) -> Void
}

struct SlashConsoleRequest: Identifiable {
    let id = UUID()
    let invocation: SlashInvocation
    let title: String
    var manualReason: String? = nil
    let resolve: () async throws -> SlashConsoleSession
}

struct ComposerSlashContext {
    let provider: ChatHarness
    var capabilities: (() async throws -> NativeSlashCapabilities)? = nil
    var consoleCommands: (() async throws -> [SlashSuggestion])? = nil
    var terminalSuggestions = true
    var sourceID: UUID? = nil
    var revision = 0
    var supportsPermissions = false
    let execute: (SlashInvocation) async throws -> SlashResult
}

enum SlashResult: Identifiable {
    case console(SlashConsoleRequest)
    case model(CodexModelRequest)
    case setting(NativeSettingRequest)
    case readout(NativeCommandReadout)
    case text(NativeTextRequest)
    case completed(UUID = UUID())

    var id: UUID {
        switch self {
        case .console(let request): request.id
        case .model(let request): request.id
        case .setting(let request): request.id
        case .readout(let request): request.id
        case .text(let request): request.id
        case .completed(let id): id
        }
    }
}

struct CodexModelRequest: Identifiable {
    let id = UUID()
    let models: [CodexSlashModel]
    let currentModel: String?
    let currentEffort: String?
    let effortOnly: Bool
    let apply: (CodexSlashModel, String?) async throws -> Void
}

struct CodexSlashModel: Identifiable, Hashable {
    struct Effort: Identifiable, Hashable {
        let id: String
        let detail: String
        var title: String { id == "xhigh" ? "Extra High" : id.capitalized }
    }

    let id: String
    let title: String
    let description: String
    let defaultEffort: String?
    let efforts: [Effort]

    init?(_ value: ChatObject) {
        guard let model = value["model"] as? String, !model.isEmpty,
              value["hidden"] as? Bool != true else { return nil }
        id = model
        title = value["displayName"] as? String ?? model
        description = value["description"] as? String ?? ""
        defaultEffort = value["defaultReasoningEffort"] as? String
        efforts = (value["supportedReasoningEfforts"] as? [ChatObject] ?? []).compactMap {
            guard let id = $0["reasoningEffort"] as? String, !id.isEmpty else { return nil }
            return Effort(id: id, detail: $0["description"] as? String ?? "")
        }
    }
}
