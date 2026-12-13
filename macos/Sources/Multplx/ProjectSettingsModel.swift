import Foundation

struct RegisteredProjects: Decodable, Sendable {
    struct Project: Decodable, Identifiable, Sendable {
        struct Checkout: Decodable, Identifiable, Sendable {
            let checkoutId: String
            let canonicalPath: String
            var id: String { checkoutId }
        }
        let projectId: String
        let displayName: String
        let aliases: [String]
        let checkouts: [Checkout]
        var id: String { projectId }

        func matches(_ query: String) -> Bool {
            query.isEmpty || ([displayName] + aliases + checkouts.map(\.canonicalPath))
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }
    struct Group: Decodable, Identifiable, Sendable {
        let name: String
        let checkoutIds: [String]
        var id: String { name }
    }
    let projects: [Project]
    let groups: [Group]?

    static func load(home: URL, arguments: [String], environment: [String: String]) async throws -> Self {
        var environment = environment
        environment["MX_HOME"] = home.path
        let executable = try PortfolioRuntime.defaultExecutable(environment: environment)
        func run(_ args: [String]) async throws -> Data {
            let result = try await WorkspaceCommand.run(executable, ["project"] + args, environment: environment,
                timeout: .seconds(30), timeoutMessage: "The project command timed out. Refresh before retrying.")
            guard result.status == 0 else {
                throw WorkspaceFailure(result.diagnostic.isEmpty ? "Could not update projects." : result.diagnostic)
            }
            return result.output
        }
        if arguments.first == "register" { _ = try await run(arguments) }
        let data = try await run(arguments.first == "group" ? arguments : ["list"])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Self.self, from: data)
    }
}

@MainActor @Observable final class ProjectSettingsModel {
    enum Edit: Equatable {
        case register, create, rename(String), delete(String), remove(String, String, String)
        var title: String {
            switch self {
            case .register: "Register"
            case .create: "Create"
            case .rename: "Rename"
            case .delete: "Delete group"
            case .remove: "Remove from group"
            }
        }
    }

    private let environment: [String: String]
    private var loadedHome: URL?
    private(set) var catalog: RegisteredProjects?
    private(set) var busy = false
    private(set) var error: String?
    var edit: Edit?
    var input = ""
    var selection: String?
    var search = ""

    init(environment: [String: String] = PortfolioRuntime.environment) { self.environment = environment }
    var groups: [RegisteredProjects.Group] { catalog?.groups ?? [] }
    var selected: RegisteredProjects.Group? { groups.first { $0.name == selection } }
    var visibleProjects: [RegisteredProjects.Project] {
        let members = Set(selected?.checkoutIds ?? [])
        return (catalog?.projects ?? []).filter { $0.matches(search) }.sorted { first, second in
            let firstMember = first.checkouts.contains { members.contains($0.id) }
            let secondMember = second.checkouts.contains { members.contains($0.id) }
            if firstMember != secondMember { return firstMember }
            return first.displayName.localizedStandardCompare(second.displayName) == .orderedAscending
        }
    }

    func checkoutName(_ project: RegisteredProjects.Project, _ checkout: RegisteredProjects.Project.Checkout) -> String {
        let duplicate = catalog?.projects.contains {
            $0.id != project.id && $0.displayName == project.displayName
        } == true
        let name = WorkspaceLocation.label(project.displayName)
        if project.checkouts.count > 1 {
            let leaf = WorkspaceLocation.label(checkout.canonicalPath)
            return WorkspaceLocation.distinguish(leaf == name ? name : name + " · " + leaf, id: checkout.id)
        }
        return duplicate ? WorkspaceLocation.distinguish(name, id: project.id) : name
    }

    func begin(_ edit: Edit?) {
        self.edit = edit
        error = nil
        if case .rename(let name) = edit { input = name } else { input = "" }
    }

    func submit(home: URL?) async {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch edit {
        case .register:
            guard input.hasPrefix("/") else { error = "Choose a local Git folder or enter its absolute path."; return }
            await run(home: home, arguments: ["register", input])
        case .create: await run(home: home, arguments: ["group", "create", value], selecting: value)
        case .rename(let name): await run(home: home, arguments: ["group", "rename", name, value], selecting: value)
        case .delete(let name): await run(home: home, arguments: ["group", "delete", name])
        case .remove(let name, let id, _): await run(home: home, arguments: ["group", "remove", name, id])
        case nil: return
        }
    }

    func run(home: URL?, arguments: [String] = [], selecting name: String? = nil) async {
        guard !busy else { return }
        guard let home else {
            begin(nil)
            loadedHome = nil
            catalog = nil
            error = "Connect a workspace to manage projects."
            return
        }
        if home != loadedHome {
            begin(nil)
            selection = nil
            search = ""
            catalog = nil
            guard arguments.isEmpty else {
                error = "The workspace changed. Refresh before editing projects."
                return
            }
        }
        busy = true
        error = nil
        defer { busy = false }
        do {
            catalog = try await RegisteredProjects.load(home: home, arguments: arguments, environment: environment)
            loadedHome = home
            if let name { selection = name }
            if selected == nil { selection = nil }
            if arguments.first == "register" { search = "" }
            begin(nil)
        } catch {
            if arguments.isEmpty { catalog = nil }
            self.error = error.localizedDescription
        }
    }
}
