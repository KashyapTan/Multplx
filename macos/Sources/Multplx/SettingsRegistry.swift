import SwiftUI

/// Keep previous handoff keys decodable even when their controls move.
enum SetupSection: String, CaseIterable, Identifiable, Sendable {
    case chat = "Chat"
    case appearance = "Chat appearance"
    case instructions = "Personal instructions"
    case widgets = "Widgets"
    case projects = "Projects"
    case github = "GitHub"
    case models = "Models & accounts"
    case library = "Tool library"
    case skills = "Skills"
    case mcp = "MCPs & integrations"
    case secrets = "Secrets"
    case usage = "Usage"
    case preferences = "Preferences"
    case tools = "Updates & recovery"

    case workspace = "Workspace"
    case graph = "Graph"
    case tasks = "Tasks"
    case notifications = "Notifications"
    case menuBar = "Menu bar"

    var id: Self { self }
    var label: String { NSLocalizedString(rawValue, comment: "Settings page") }
    var isLink: Bool { self == .tasks }

    static let groups: [(name: String, pages: [Self])] = [
        (String(localized: "General"), [.chat, .appearance, .instructions, .widgets]),
        (String(localized: "Workspace"), [.projects, .github]),
        (String(localized: "Agents & tools"), [.models, .library, .skills, .mcp, .secrets, .usage]),
        (String(localized: "System"), [.preferences, .tools])
    ]
    static let navigation = groups.flatMap(\.pages)

    // Keep credential management local to a person's Settings navigation.
    static let handoffSections = allCases.filter { $0 != .secrets }

    var destination: Self {
        switch self {
        case .workspace, .graph: .tools
        case .notifications, .menuBar: .preferences
        default: self
        }
    }

    var legacyTarget: String? {
        switch self {
        case .workspace: "tools.workspace"
        case .graph: "tools.pause"
        case .notifications: "preferences.notifications"
        case .menuBar: "preferences.dot"
        default: nil
        }
    }

    var identifier: String {
        switch self {
        case .models: "settings-models"
        case .mcp: "settings-mcp"
        case .instructions: "settings-instructions"
        case .appearance: "settings-messages-square"
        case .projects: "settings-folders"
        case .usage, .skills, .chat, .graph, .widgets, .github, .tasks, .secrets: "settings-" + rawValue.lowercased()
        case .library: "settings-library"
        case .preferences: "settings-user-preferences"
        default: "settings-" + icon
        }
    }

    // Keep the established Chat, Projects and Models accelerators. The former
    // Workspace and Graph keys now lead to the pages containing their controls.
    var shortcut: String? {
        switch self {
        case .chat: "1"
        case .preferences: "2"
        case .tools: "3"
        case .projects: "5"
        case .models: "9"
        case .library: "0"
        default: nil
        }
    }

    @MainActor var artwork: some View { AstraIcon(icon, size: 16) }

    var icon: String {
        switch self {
        case .chat: "message-square"
        case .appearance: "settings-appearance"
        case .instructions: "square-pen"
        case .widgets: "layout-grid"
        case .projects: "folder"
        case .github: "settings-github"
        case .models: "settings-models"
        case .library: "settings-library"
        case .skills: "settings-skills"
        case .mcp: "settings-mcp"
        case .secrets: "credentials"
        case .usage: "settings-usage"
        case .preferences: "sliders-horizontal"
        case .tools: "rotate-cw"
        case .graph: "rotate-3d"
        case .tasks: "list-checks"
        case .workspace: "panels-top-left"
        case .notifications: "bell"
        case .menuBar: "panel-top"
        }
    }
}

/// Public presentation metadata only. Neither the current setting value nor
/// document contents, account IDs or filenames are inputs to the index.
struct SettingsEntry: Identifiable, Equatable, Sendable {
    let id: String
    let section: SetupSection
    let label: String
    let location: String
    let aliases: String
    let workspaceOnly: Bool

    init(_ section: SetupSection, _ id: String, _ label: String, _ group: String = "",
         _ aliases: String = "", workspaceOnly: Bool = false) {
        self.section = section
        self.id = id
        self.label = NSLocalizedString(label, comment: "Settings result")
        self.location = [section.label, NSLocalizedString(group, comment: "Settings location")]
            .filter { !$0.isEmpty }.joined(separator: " › ")
        self.aliases = NSLocalizedString(aliases, comment: "Settings search terms")
        self.workspaceOnly = workspaceOnly
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    fileprivate func rank(_ query: String) -> Int? {
        let name = Self.fold(label)
        if query == name { return 0 }
        if name.hasPrefix(query) { return 1 }
        let terms = Self.fold(aliases)
        if terms.split(separator: " ").contains(Substring(query)) { return 2 }
        if name.contains(query) { return 3 }
        if terms.contains(query) { return 4 }
        let all = name + " " + terms + " " + Self.fold(location)
        return query.split(separator: " ").allSatisfy { all.contains($0) } ? 5 : nil
    }

    static func matches(_ query: String, in entries: [Self]) -> [Self] {
        let folded = fold(query)
        guard !folded.isEmpty else { return [] }
        // Swift's stable sort retains sidebar order for equally relevant hits.
        return entries.compactMap { entry in entry.rank(folded).map { ($0, entry) } }
            .sorted { $0.0 < $1.0 }.map(\.1)
    }
}

/// Visibility is a projection of available controls, never their private values.
struct SettingsAvailability {
    let githubConnected: Bool
    let instructionsEditable: Bool
    let importedUsage: Bool
    let canUndo: Bool
    let hasGroups: Bool

    var hidden: Set<String> {
        var result = Set<String>()
        if !githubConnected { result.formUnion(["github.account", "github.repositories"]) }
        if !instructionsEditable {
            result.formUnion(["instructions.editor", "instructions.save", "instructions.revert"])
        }
        if !importedUsage { result.insert("usage.clearImport") }
        if !canUndo { result.insert("preferences.undo") }
        if !hasGroups { result.formUnion(["projects.rename", "projects.delete"]) }
        return result
    }
}

struct SettingsRegistry {
    let entries: [SettingsEntry]

    init(demo: Bool, hidden: Set<String> = [], controls: [SettingsEntry] = controls,
         options: [ModelControl] = [], efforts: [String] = [], widgets: [WidgetExtensionItem] = []) {
        let pages = SetupSection.navigation.map { SettingsEntry($0, $0.identifier, $0.label) }
        let workspacePages: Set<SetupSection> = [.instructions, .models, .skills, .library, .mcp, .secrets, .usage]
        let visible = controls.filter {
            let privatePage = workspacePages.contains($0.section) && $0.id != "library.info"
            return !hidden.contains($0.id) && (!demo || (!$0.workspaceOnly && !privatePage))
        }
        let levels = efforts.filter(Self.publicLabel)
        let base = visible.map { entry in
            if entry.id == "chat.effort", !levels.isEmpty {
                return SettingsEntry(.chat, entry.id, entry.label, "Current conversation",
                                     (["thinking default"] + levels).joined(separator: " "))
            }
            return entry
        }
        let unique = Dictionary(grouping: options, by: \.id)
        let dynamic = options.compactMap { control -> SettingsEntry? in
            guard unique[control.id]?.count == 1, !hidden.contains(Self.chatOptionID(control)) else { return nil }
            return Self.optionEntry(control)
        }
        // Index display names only. Never include diagnostics, permissions,
        // project names, source URLs, stored data or user-generated code.
        let extensions = widgets.compactMap { widget -> SettingsEntry? in
            let id = Self.widgetID(widget.id)
            guard !demo, !hidden.contains(id), Self.publicLabel(widget.name) else { return nil }
            return SettingsEntry(.widgets, id, widget.name, "Custom",
                                 "show hide enable disable permissions access version rollback remove graph")
        }
        entries = pages + base + dynamic + extensions
    }

    static func widgetID(_ id: String) -> String { "widgets.extension." + id }

    static func chatOptionID(_ control: ModelControl) -> String { "chat.option." + control.id }

    /// A selector's visible name and advertised choices are metadata. Never
    /// read the active value, preference overrides, provider account or model ID.
    private static func optionEntry(_ control: ModelControl) -> SettingsEntry? {
        guard !control.isServiceTier, publicLabel(control.id), publicLabel(control.name),
              control.category.map(publicLabel) ?? true else { return nil }
        var aliases = ["model options", "provider default"]
        for choice in control.values where publicLabel(choice) {
            let path = control.groups?[choice] ?? []
            guard path.allSatisfy(publicLabel) else { continue }
            aliases.append(contentsOf: path)
            aliases.append(choice)
        }
        return SettingsEntry(.chat, chatOptionID(control), control.name, "Current conversation",
                             aliases.joined(separator: " "))
    }

    /// Provider protocols also carry opaque identifiers. Limit this index to
    /// short display words. Reject credentials, paths, addresses and payloads.
    static func publicLabel(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 96,
              text.allSatisfy({ $0.isLetter || $0.isNumber || " -_+()".contains($0) }) else { return false }
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard !words.isEmpty, words.allSatisfy({ $0.count <= 24 && $0.filter(\.isNumber).count <= 6 }) else {
            return false
        }
        let compact = words.joined()
        return !["account", "apikey", "accesskey", "auth", "bearer", "cookie", "credential", "email",
                 "header", "login", "password", "passwd", "private", "secret", "sessionid", "token",
                 "username", "ssh", "sklive"].contains(where: compact.contains) &&
            !["sk", "ghp", "gho", "ghs", "githubpat"].contains(String(words[0]))
    }

    func search(_ query: String) -> [SettingsEntry] { SettingsEntry.matches(query, in: entries) }

    static let controls: [SettingsEntry] = {
        let providers = ChatHarness.allCases.map(\.packageName).joined(separator: " ")
        let widgets = WidgetKind.allCases.map {
            SettingsEntry(.widgets, "widgets." + $0.rawValue, $0.title, "Visibility",
                          "show hide enable collapse expand move reset position size " + $0.briefTitle)
        }
        let accounts = ChatHarness.allCases.map {
            SettingsEntry(.models, "models." + $0.rawValue, $0.settingsName, "Providers",
                          "account profile sign in login sign out disconnect verify recover installation " + $0.packageName)
        }
        let diagnostics = ChatHarness.allCases.map {
            SettingsEntry(.tools, "tools.provider." + $0.rawValue, $0.settingsName + " diagnostics", "Support",
                          $0.packageName + " verify authentication initialization test account details validate configuration " +
                            "refresh model catalog tool discovery usage session recovery copy report hooks", workspaceOnly: true)
        }
        let accountControls = accounts + models
        let management = tools(providers) + system + diagnostics
        return general + widgets + workspace + accountControls + management
    }()

    private static let general: [SettingsEntry] = [
        .init(.chat, "chat.model", "Model", "Current conversation", "chat provider switch"),
        .init(.chat, "chat.effort", "Reasoning effort", "Current conversation", "thinking low medium high extra high default"),
        .init(.chat, "chat.busy", "When busy", "Current conversation", "queue steer follow up guidance interrupt"),
        .init(.chat, "chat.permissions", "Permissions for current conversation", "Permissions", "access read only workspace edit full access sandbox approvals chat limit"),
        .init(.chat, "chat.defaults", "Permissions for new sessions", "Permissions", "access read only workspace edit full access sandbox approvals global workspace defaults all providers"),
        .init(.chat, "chat.suggestions", "Prompt suggestions", "Workspace", "follow up autocomplete tab composer"),
        .init(.appearance, "appearance.size", "Text size", "Text & colors", "reset font typography smaller larger"),
        .init(.appearance, "appearance.text", "Text color", "Text & colors", "colour font contrast"),
        .init(.appearance, "appearance.background", "Background", "Text & colors", "color colour contrast"),
        .init(.appearance, "appearance.reset", "Reset colors", "Text & colors", "defaults restore colours"),
        .init(.appearance, "appearance.preview", "Preview", "", "conversation sample"),
        .init(.appearance, "appearance.width", "Conversation width", "", "wide comfortable compact reading"),
        .init(.appearance, "appearance.theme", "Workspace background", "", "theme orbit graphite black light dark"),
        .init(.instructions, "instructions.editor", "Edit instructions", "", "personal prompt custom rules agents.md scope about"),
        .init(.instructions, "instructions.save", "Save instructions"),
        .init(.instructions, "instructions.revert", "Revert instructions", "", "discard undo")
    ]

    private static let workspace: [SettingsEntry] = [
        .init(.projects, "projects.refresh", "Refresh projects"),
        .init(.projects, "projects.add", "Add project", "", "folder directory repository"),
        .init(.projects, "projects.search", "Search projects", "", "find folders"),
        .init(.projects, "projects.filters", "Filters", "", "filter status selected project grouped ungrouped clear all"),
        .init(.projects, "projects.newGroup", "New group", "Filters", "create project folder group"),
        .init(.projects, "projects.rename", "Rename group", "Project groups", "edit group name"),
        .init(.projects, "projects.delete", "Delete group", "Project groups", "remove group"),
        .init(.projects, "projects.groups", "Project groups", "", "collapse expand details edit path remove membership use for new work commit author set alias locate moved folder review access copy path"),
        .init(.github, "github.refresh", "Refresh GitHub", "GitHub CLI", "discover hosts"),
        .init(.github, "github.add", "Add host", "GitHub CLI", "enterprise authenticate sign in login custom app"),
        .init(.github, "github.hosts", "GitHub CLI", "", "hosts enterprise connection disconnect login sign in sign out"),
        .init(.github, "github.account", "Account", "Repositories", "switch identity organization disconnect review revoke access status"),
        .init(.github, "github.pulls", "Pull requests", "", "PR reference open details notifications"),
        .init(.github, "github.repositories", "Repositories", "", "repo access pull requests select enable disable")
    ]

    private static let models: [SettingsEntry] = [
        .init(.models, "models.refresh", "Refresh providers", "Providers", "accounts"),
        .init(.models, "models.current", "Current chat", "Orchestrator", "model conversation"),
        .init(.models, "models.orchestrator", "Orchestrator", "Defaults for new sessions", "main primary model"),
        .init(.models, "models.workers", "Workers", "Defaults for new sessions", "agent implementer model inherit same as orchestrator"),
        .init(.models, "models.researchers", "Researchers", "Defaults for new sessions", "agent model inherit same as workers")
    ]

    private static func tools(_ providers: String) -> [SettingsEntry] {
        let filters = "filter type source provider status local shared native plugin clear all " + providers
        return [
            .init(.library, "library.info", "About tool discovery", "", "load full directory warnings"),
            .init(.library, "library.search", "Search tools", "", "find discovery"),
            .init(.library, "library.filters", "Filters", "", "skill mcp available added include project scope " + filters),
            .init(.library, "library.page", "Page", "", "next previous results"),
            .init(.library, "library.select", "Select all on page", "", "bulk clear selection"),
            .init(.library, "library.results", "Tool details", "", "inspect skills references servers"),
            .init(.library, "library.add", "Add tools", "", "import review apply destination roles"),
            .init(.skills, "skills.search", "Search skills", "", "find"),
            .init(.skills, "skills.filters", "Filters", "", "enabled disabled " + filters),
            .init(.skills, "skills.add", "Add skill", "", "create import"),
            .init(.skills, "skills.page", "Page", "", "next previous results"),
            .init(.skills, "skills.results", "Enable skills", "", "disable viewer skill.md references inspect details"),
            .init(.mcp, "mcp.search", "Search integrations", "", "find servers"),
            .init(.mcp, "mcp.filters", "Filters", "", "connected inherited " + filters),
            .init(.mcp, "mcp.add", "Add server", "", "create custom local mcp"),
            .init(.mcp, "mcp.refresh", "Refresh integrations", "", "scan servers"),
            .init(.mcp, "mcp.results", "Configuration", "", "preview origin server details edit remove connection"),
            .init(.secrets, "secrets.add", "Add secret", "", "save keychain API key token"),
            .init(.secrets, "secrets.list", "Saved secrets", "",
                  "credentials replace rotate delete connect disconnect access revoke agent permissions always ask always allow"),
            .init(.usage, "usage.clearImport", "Clear import", "", "remove Cursor CSV"),
            .init(.usage, "usage.import", "Import Cursor usage CSV", "", "history"),
            .init(.usage, "usage.refresh", "Refresh local usage", "", "history activity tokens"),
            .init(.usage, "usage.period", "Date range", "Total tokens", "period 7 days 14 days 30 days week month"),
            .init(.usage, "usage.tokens", "Total tokens", "", "daily activity chart cost consumption " + providers),
            .init(.usage, "usage.limits", "Account limits", "", "remaining refresh quota rate limit " + providers)
        ]
    }

    private static let system: [SettingsEntry] = [
        .init(.preferences, "preferences.concurrent", "Concurrent agents", "Agents", "concurrency parallel simultaneous workers capacity active turns limit", workspaceOnly: true),
        .init(.preferences, "preferences.workers", "Worker access", "Agents", "permissions ordinary preference changes", workspaceOnly: true),
        .init(.preferences, "preferences.proposals", "Worker MCP proposals", "Agents", "review server approvals", workspaceOnly: true),
        .init(.preferences, "preferences.cli", "Command line access", "Agents", "permissions cli settings changes", workspaceOnly: true),
        .init(.preferences, "preferences.pair", "Connect to CLI", "Agents", "command line pair session one time code disconnect", workspaceOnly: true),
        .init(.preferences, "preferences.inbox", "Open Inbox", "", "pending approvals review requests", workspaceOnly: true),
        .init(.preferences, "preferences.notifications", "Desktop notifications", "Notifications", "alerts banners"),
        .init(.preferences, "preferences.sounds", "Notification sounds", "Notifications", "audio mute"),
        .init(.preferences, "preferences.dot", "Menu bar attention dot", "Notifications", "badge indicator"),
        .init(.preferences, "preferences.restore", "Restore menu bar item", "", "show status icon"),
        .init(.preferences, "preferences.background", "Keep active work running after Quit", "Workspace", "login items background service enable retry connection registration diagnostics", workspaceOnly: true),
        .init(.preferences, "preferences.history", "Change history", "Workspace", "audit", workspaceOnly: true),
        .init(.preferences, "preferences.undo", "Undo", "Change history", "revert preference change", workspaceOnly: true),
        .init(.preferences, "preferences.refresh", "Refresh changes", "Workspace", "sync", workspaceOnly: true),
        .init(.tools, "tools.updates", "Check for updates", "Updates", "multplx version build install choose app"),
        .init(.tools, "tools.automatic", "Automatic checks", "Updates", "automatic updates", workspaceOnly: true),
        .init(.tools, "tools.recovery", "Run checks", "Recovery", "workspace provider recover installation repair reconnect"),
        .init(.tools, "tools.legacy", "Legacy archive", "Recovery", "inspect rollback migration restore"),
        .init(.tools, "tools.workspace", "Workspace status", "Support", "connection refresh check again"),
        .init(.tools, "tools.folder", "Workspace folder", "Support", "home copy path", workspaceOnly: true),
        .init(.tools, "tools.diagnostics", "Export diagnostics", "Support", "version build advanced", workspaceOnly: true),
        .init(.tools, "tools.providers", "Provider diagnostics", "Support", "verify open copy hooks versions authentication configuration model catalog tool discovery session recovery", workspaceOnly: true),
        .init(.tools, "tools.pause", "Pause orbits", "Graph", "reduce motion animation"),
        .init(.tools, "tools.reset", "Reset camera", "Graph", "recenter"),
        .init(.tools, "tools.camera", "Camera controls", "Graph", "rotate tilt pan zoom keyboard shortcuts"),
        .init(.tools, "tools.gallery", "Space gallery", "Graph")
    ]
}
