import Foundation
import Observation

struct MCPInventory: Decodable {
    struct Provider: Decodable {
        let harness, status, detail: String
        var name: String { ChatHarness(rawValue: harness)?.displayName ?? harness }
    }

    struct Server: Decodable {
        let name, transport, source: String
        let managed: Bool
        let revision: String?
        let harnesses: [Provider]
        let tools: [String]
    }

    let servers: [Server]
    let warnings: [String]

    // A live name alone cannot identify a configuration across providers or scopes.
    func rows(live: MCPLiveSnapshot) -> [MCPServerRow] {
        var rows = servers.map { MCPServerRow(server: $0, live: []) }
        for observation in live.servers {
            let matches = servers.indices.filter { index in
                let server = servers[index]
                return server.name == observation.name && server.harnesses.contains {
                    $0.harness == observation.harness.rawValue && ["configured", "disabled"].contains($0.status)
                }
            }
            if live.matchesProfile, matches.count == 1, let index = matches.first {
                rows[index].live.append(observation)
            } else {
                rows.append(MCPServerRow(server: nil, live: [observation]))
            }
        }
        return rows
    }

    static func run(_ verb: String, input: Data?, home: URL, environment: [String: String]) async throws -> Self {
        struct Failure: Decodable { let error: String }
        var environment = environment
        environment["MX_HOME"] = home.path
        let executable = try PortfolioRuntime.defaultExecutable(environment: environment)
        let result = try await WorkspaceCommand.run(executable, ["mcp", verb, "--json"], environment: environment,
            timeout: .seconds(30), timeoutMessage: "MCP settings timed out. Refresh before retrying.", input: input)
        let decoder = JSONDecoder()
        guard result.status == 0 else {
            // Raw diagnostics may contain executable paths, credentials or configuration contents.
            let message = try? decoder.decode(Failure.self, from: result.output)
            throw WorkspaceFailure(message?.error ?? "Check the installed Multplx runtime and refresh MCP settings.")
        }
        return try decoder.decode(Self.self, from: result.output)
    }
}

struct MCPServerRow {
    let server: MCPInventory.Server?
    var live: [MCPLiveServer]

    var name: String { server?.name ?? live.first?.name ?? "" }
    var tools: [String] { Set((server?.tools ?? []) + live.flatMap(\.tools)).sorted() }
    var source: String {
        guard let server else { return (live.first?.harness.displayName ?? "Provider") + " session" }
        let transport = switch server.transport {
        case "stdio": "Local command"
        case "http": "Remote URL"
        default: "MCP server"
        }
        return transport + " · " + server.source
    }

    var summary: String {
        if let connected = live.first(where: { $0.status == "connected" }) {
            return "Connected · " + connected.harness.displayName
        }
        if let provider = live.first {
            if provider.harness == .pi, provider.status == "unknown", !provider.tools.isEmpty {
                return "Registered · Pi"
            }
            return Self.status(provider.status)
        }
        let states = server?.harnesses.map(\.status) ?? []
        if states.contains("conflict") || states.contains("missing") { return "Needs attention" }
        if states.contains("configured") { return "Configured" }
        return Self.status(states.first ?? "unknown")
    }

    static func status(_ raw: String) -> String {
        switch raw {
        case "auth_required": "Sign-in required"
        case "not_started": "Not started"
        case "unknown", "unsupported": "Unavailable"
        default: raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    func matches(_ search: String) -> Bool {
        search.isEmpty || ([name, source, summary] + tools + (server?.harnesses.map(\.name) ?? []))
            .contains { $0.localizedCaseInsensitiveContains(search) }
    }
}

struct MCPDraft {
    struct Argument: Identifiable {
        let id = UUID()
        var value: String
        init(_ value: String = "") { self.value = value }
    }

    var name = ""
    var remote = true
    var address = ""
    var command = ""
    var arguments: [Argument] = []
    var targets = Set(ChatHarness.allCases)

    var providers: [ChatHarness] { ChatHarness.allCases.filter { targets.contains($0) } }

    func request(existing names: [String]) throws -> Data {
        struct Add: Encodable {
            let name, transport: String
            let targets: [String]
            let url, command: String?
            let args: [String]?
        }
        func key(_ value: String) -> String { value.lowercased().replacingOccurrences(of: "-", with: "_") }
        guard name.wholeMatch(of: #/[a-zA-Z0-9_-]{1,64}/#) != nil, MCPLiveServer.identifier(name),
              !["multplx_status", "__proto__", "prototype", "constructor"].contains(key(name)) else {
            throw WorkspaceFailure("Choose an unreserved name with 1–64 ASCII letters, numbers, hyphens or underscores.")
        }
        guard !names.contains(where: { key($0) == key(name) }) else {
            throw WorkspaceFailure("A server already uses this name. Choose a different one.")
        }
        guard !targets.isEmpty else { throw WorkspaceFailure("Choose at least one provider.") }
        let args = arguments.map(\.value)
        if remote {
            guard address.utf8.count <= 2048, let url = URLComponents(string: address, encodingInvalidCharacters: false),
                  let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, url.scheme == "https" ||
                    (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)) else {
                throw WorkspaceFailure("Enter an HTTPS URL without credentials, a query or a fragment. Localhost also supports HTTP.")
            }
        } else {
            guard !command.isEmpty, command.utf8.count <= 1024,
                  command.hasPrefix("/") || command.wholeMatch(of: #/[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}/#) != nil else {
                throw WorkspaceFailure("Enter an executable name or an absolute path. Add each argument separately.")
            }
            guard args.count <= 64, ([command] + args).allSatisfy({ value in
                !value.isEmpty && value.utf8.count <= 4096 && value.rangeOfCharacter(from: .controlCharacters) == nil
                    && !value.hasPrefix("~/") && !value.contains("$") && !value.contains("`")
            }) else {
                throw WorkspaceFailure("Use up to 64 literal arguments without empty values, expansions or control characters.")
            }
        }
        let data = try JSONEncoder().encode(Add(name: name, transport: remote ? "http" : "stdio",
            targets: providers.map(\.rawValue), url: remote ? address : nil,
            command: remote ? nil : command, args: remote ? nil : args))
        guard data.count <= 65_536 else { throw WorkspaceFailure("Shorten the server arguments and try again.") }
        return data
    }
}

struct MCPRefresh {
    var reloadCodex = false
    var piAdd: [String: String]?
    var piRemove: [String: String]?
}

@MainActor @Observable final class MCPSettingsModel {
    enum Screen {
        case list, add, confirmAdd(MCPDraft), remove(MCPInventory.Server), reload
    }
    private let environment: [String: String]
    private var loadedHome: URL?
    private(set) var inventory: MCPInventory?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var result: String?
    private(set) var screen = Screen.list
    var draft = MCPDraft()
    var search = ""
    var expanded: Int?

    init(environment: [String: String] = PortfolioRuntime.environment) { self.environment = environment }

    func show(_ screen: Screen) {
        guard !busy else { return }
        self.screen = screen
        error = nil
        result = nil
        if case .list = screen { draft = MCPDraft() }
    }

    private func addRequest(_ draft: MCPDraft, live: MCPLiveSnapshot) throws -> Data {
        let targets = Set(draft.providers.map(\.rawValue))
        let configured = inventory?.servers.filter { server in
            server.managed || server.harnesses.contains { targets.contains($0.harness) }
        } ?? []
        let active = live.servers.filter { draft.targets.contains($0.harness) }
        return try draft.request(existing: configured.map(\.name) + active.map(\.name))
    }

    func submit(home: URL?, live: MCPLiveSnapshot, refresh: @MainActor (MCPRefresh) async -> Void) async {
        struct Remove: Encodable { let name, revision: String }
        guard !busy, let home else { return }
        busy = true
        error = nil
        result = nil
        defer { busy = false }
        do {
            let verb: String
            var input: Data?
            var change = MCPRefresh()
            var notice: String?
            var addedName: String?
            switch screen {
            case .list: verb = "list"
            case .add:
                _ = try addRequest(draft, live: live)
                screen = .confirmAdd(draft)
                return
            case .confirmAdd(let draft):
                verb = "add"
                input = try addRequest(draft, live: live)
                addedName = draft.name
                change.reloadCodex = draft.targets.contains(.codex)
                notice = "Added \(draft.name)."
            case .remove(let server):
                guard server.managed, let revision = server.revision else { return }
                verb = "remove"
                input = try JSONEncoder().encode(Remove(name: server.name, revision: revision))
                change.reloadCodex = server.harnesses.contains { $0.harness == "codex" }
                if server.harnesses.contains(where: { $0.harness == "pi" }) {
                    change.piRemove = ["name": server.name, "revision": revision]
                }
                notice = "Removed \(server.name)."
            case .reload:
                verb = "list"
                change.reloadCodex = true
            }
            guard input == nil || home == loadedHome else {
                throw WorkspaceFailure("The workspace changed. Refresh MCP settings before editing.")
            }
            inventory = try await MCPInventory.run(verb, input: input, home: home, environment: environment)
            loadedHome = home
            if input != nil { search = "" }
            expanded = inventory?.servers.firstIndex { $0.managed && $0.name == addedName }
            if let expanded, let server = inventory?.servers[expanded], let revision = server.revision,
               server.harnesses.contains(where: { $0.harness == "pi" && $0.status == "configured" }) {
                change.piAdd = ["name": server.name, "revision": revision]
            }
            draft = MCPDraft()
            screen = .list
            result = notice
            await refresh(change)
        } catch {
            self.error = (error as? WorkspaceFailure)?.errorDescription
                ?? "MCP settings are unavailable. Check your runtime and refresh before retrying."
            if case .list = screen {
                inventory = nil
                loadedHome = nil
                await refresh(MCPRefresh())
            }
        }
    }
}
