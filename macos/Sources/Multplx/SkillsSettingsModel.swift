import Foundation

struct SkillCatalog: Decodable, Sendable {
    struct Skill: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
        let description: String
        let path: String
        let source: String
        let enabled: Bool
        let available: Bool
        let reason: String
        let providers: [String]
        let nativeProviders: [String]
        let explicitOnly: Bool?
        let project: String?
        let aliases: [String]

        var sourceLabel: String {
            switch source {
            case "builtin": "Built-in"
            case "home": "Workspace"
            case "global": "Global"
            case "custom": "Imported"
            default: ChatHarness(rawValue: source)?.displayName ?? source.capitalized
            }
        }

        var controlID: String { "\(source)-\(name)-\(id)" }

        var providerNames: String { names(providers) }
        var nativeProviderNames: String { names(nativeProviders) }

        private func names(_ values: [String]) -> String {
            values.map { ChatHarness(rawValue: $0)?.displayName ?? $0 }.joined(separator: ", ")
        }

        func matches(_ query: String) -> Bool {
            query.isEmpty || ([name, description, sourceLabel, providerNames, nativeProviderNames, path, reason] + aliases)
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    let skills: [Skill]
    let warnings: [String]
    let notice: String

    var sources: [String] { Set(skills.map(\.sourceLabel)).sorted() }
    var enabledCount: Int { skills.filter { $0.available && $0.enabled }.count }

    /// Resolve namesakes against the full inventory so narrowing the search
    /// never changes the label for an individual skill.
    var checkoutLabels: [String: String] {
        let projects = skills.filter { $0.source == "project" && $0.project != nil }
        let groups = Dictionary(grouping: projects) { skill in
            skill.name + "/" + WorkspaceLocation.label(skill.project ?? "")
        }
        var labels = [String: String]()
        for group in groups.values {
            for skill in group {
                guard let path = skill.project else { continue }
                let leaf = WorkspaceLocation.label(path)
                labels[skill.id] = group.count == 1 ? leaf : WorkspaceLocation.distinguish(leaf, id: skill.id)
            }
        }
        return labels
    }

    enum Action: Equatable {
        case list, add(URL), set(String, Bool)

        var arguments: [String] {
            switch self {
            case .list: ["list"]
            case .add(let url): ["add", url.path]
            case .set(let id, let enabled): [enabled ? "enable" : "disable", id]
            }
        }
    }

    static func load(home: URL, action: Action, environment: [String: String]) async throws -> Self {
        var environment = environment
        environment["MX_HOME"] = home.path
        let executable = try PortfolioRuntime.defaultExecutable(environment: environment)
        let arguments = ["skills"] + action.arguments + ["--json", "--home", home.path]
        let result = try await WorkspaceCommand.run(executable, arguments, environment: environment,
            timeout: .seconds(30), timeoutMessage: "The skills command timed out. Refresh before retrying.")
        guard result.status == 0 else {
            throw WorkspaceFailure(result.diagnostic.isEmpty ? "Could not update skills." : result.diagnostic)
        }
        guard let catalog = try? JSONDecoder().decode(Self.self, from: result.output) else {
            throw WorkspaceFailure("Could not read the skill list. Check the Multplx runtime and refresh.")
        }
        return catalog
    }
}

@MainActor @Observable final class SkillsSettingsModel {
    enum Filter: String, CaseIterable {
        case all = "All skills", enabled = "Enabled", disabled = "Disabled", unavailable = "Unavailable"

        func includes(_ skill: SkillCatalog.Skill) -> Bool {
            switch self {
            case .all: true
            case .enabled: skill.available && skill.enabled
            case .disabled: skill.available && !skill.enabled
            case .unavailable: !skill.available
            }
        }
    }

    private let environment: [String: String]
    private var loadedHome: URL?
    private var request: UUID?
    private(set) var catalog: SkillCatalog? {
        didSet { checkoutLabels = catalog?.checkoutLabels ?? [:] }
    }
    private(set) var error: String?
    private(set) var checkoutLabels = [String: String]()
    var search = ""
    var source: String?
    var filter = Filter.all
    var busy: Bool { request != nil }

    init(environment: [String: String] = PortfolioRuntime.environment) { self.environment = environment }

    var visible: [SkillCatalog.Skill] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (catalog?.skills ?? []).filter {
            (source == nil || source == $0.sourceLabel) && filter.includes($0) && $0.matches(query)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func resetFilters() {
        search = ""
        source = nil
        filter = .all
    }

    func run(home: URL?, action: SkillCatalog.Action = .list) async {
        if loadedHome != home {
            catalog = nil
            request = nil
            loadedHome = home
            resetFilters()
        }
        guard let home else {
            error = "Connect a workspace to manage skills."
            return
        }
        guard !busy else { return }
        guard action == .list || catalog != nil else {
            error = "Refresh skills for this workspace before making changes."
            return
        }
        let token = UUID()
        request = token
        error = nil
        defer { if request == token { request = nil } }
        do {
            let next = try await SkillCatalog.load(home: home, action: action, environment: environment)
            guard request == token else { return }
            catalog = next
            if let source, !next.sources.contains(source) { self.source = nil }
            if case .add = action { resetFilters() }
        } catch {
            guard request == token else { return }
            if action == .list { catalog = nil }
            self.error = error.localizedDescription
        }
    }
}
