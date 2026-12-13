import Foundation

enum ModelRole: String, CaseIterable, Identifiable {
    case primary, worker, researcher

    var id: Self { self }

    var title: String {
        switch self {
        case .primary: "Orchestrator"
        case .worker: "Workers"
        case .researcher: "Researchers"
        }
    }

    var detail: String {
        switch self {
        case .primary: "New conversations in Chat"
        case .worker: "New agent assignments"
        case .researcher: "Research-only tasks"
        }
    }

    var automatic: String {
        switch self {
        case .primary: "Automatic"
        case .worker: "Workspace default"
        case .researcher: "Same as workers"
        }
    }

    var automaticDetail: String {
        switch self {
        case .primary: "Use the last provider available in Chat, or the first one detected."
        case .worker: "Use the workspace’s agent provider or the current provider, with its own model settings."
        case .researcher: "Use the worker settings for research-only tasks."
        }
    }
}

struct ModelChoice: Codable, Equatable, Sendable {
    let harness: ChatHarness
    var model = "default"
    var effort = "default"

    var description: String {
        var parts = [harness.displayName, model == "default" ? "Provider default" : model]
        if effort != "default" { parts.append(Self.effortName(effort)) }
        return parts.joined(separator: " · ")
    }

    static func effortName(_ effort: String) -> String {
        effort == "xhigh" ? "Extra high" : effort.capitalized
    }

    var efforts: [String] {
        switch harness {
        case .codex: ["none", "minimal", "low", "medium", "high", "xhigh"]
        case .claude: ["low", "medium", "high", "xhigh", "max"]
        case .cursor: model == "default" || model.isEmpty || model.contains("[")
            ? [] : ["low", "medium", "high", "xhigh", "max"]
        case .pi: ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
        }
    }

    var validModel: Bool {
        !model.isEmpty && model.utf8.count <= 512 && !model.hasPrefix("-")
            && model.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    }
}

struct ModelDefaults: Codable, Equatable, Sendable {
    var primary: ModelChoice?
    var worker: ModelChoice?
    var researcher: ModelChoice?

    subscript(role: ModelRole) -> ModelChoice? {
        get {
            switch role {
            case .primary: primary
            case .worker: worker
            case .researcher: researcher
            }
        }
        set {
            switch role {
            case .primary: primary = newValue
            case .worker: worker = newValue
            case .researcher: researcher = newValue
            }
        }
    }

    // Match the launcher's preference in Chat even before Settings is opened.
    // All edits go through the CLI, including validation and conflict detection.
    static func primary(in home: URL) -> ModelChoice? {
        guard let data = ChatRuntime.readRegular(home.appendingPathComponent("config/models.json"), limit: 16_384)
        else { return nil }
        return (try? JSONDecoder().decode(Self.self, from: data))?.primary
    }

    static func load(home: URL, environment: [String: String]) async throws -> Self {
        try await run(["get"], home: home, environment: environment)
    }

    func saving(_ choice: ModelChoice?, for role: ModelRole, home: URL, environment: [String: String]) async throws -> Self {
        var next = self
        next[role] = choice
        func json(_ defaults: Self) throws -> String {
            String(decoding: try JSONEncoder().encode(defaults), as: UTF8.self)
        }
        let confirmed = try await Self.run(["set", json(next), "--expected", json(self)],
                                           home: home, environment: environment)
        guard confirmed == next else {
            throw WorkspaceFailure("Multplx didn’t confirm this change. Reopen Models to check the saved settings.")
        }
        return confirmed
    }

    private static func run(_ args: [String], home: URL, environment: [String: String]) async throws -> Self {
        var environment = environment
        // The Chat launcher reads this exact workspace even if Finder inherited
        // an override from an unrelated command-line session.
        environment["MX_HOME"] = home.path
        environment["MX_CONFIG_OVERRIDE"] = home.appendingPathComponent("config").path
        let mx = try PortfolioRuntime.defaultExecutable(environment: environment)
        let result = try await WorkspaceCommand.run(mx, ["models"] + args, environment: environment,
            timeout: .seconds(8), timeoutMessage: "The model settings request timed out. Refresh to check what was saved.")
        guard result.status == 0 else {
            throw WorkspaceFailure(result.diagnostic.isEmpty ? "Couldn’t open model settings. Check your Multplx version." : result.diagnostic)
        }
        return try JSONDecoder().decode(Self.self, from: result.output)
    }
}
