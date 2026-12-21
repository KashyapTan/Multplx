import Foundation
import Observation

struct MCPInventory: Decodable, Equatable, Sendable {
    struct Provider: Decodable, Equatable, Sendable {
        let harness, status, detail: String
        var name: String { ChatHarness(rawValue: harness)?.displayName ?? harness }
    }

    struct Server: Decodable, Equatable, Sendable {
        let name, transport, source: String
        let managed: Bool
        let revision: String?
        let harnesses: [Provider]
        let tools: [String]
        let codexEnabled: Bool?

        var canChangeCodex: Bool {
            guard managed, revision?.isEmpty == false, let codexEnabled else { return false }
            return codexEnabled || harnesses.contains { $0.harness == "codex" && $0.status == "configured" }
        }
    }

    struct Review: Decodable, Sendable {
        let revision: String
        let command, url, digest: String?
        let args: [String]?

        enum CodingKeys: String, CodingKey {
            case revision, command, url, args, digest = "executable_sha256"
        }

        func validates(_ server: Server) -> Bool {
            guard let original = server.revision else { return false }
            switch server.transport {
            case "stdio":
                guard let digest, digest.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else { return false }
                return revision == original + "." + digest && command?.hasPrefix("/") == true && url == nil
            case "http":
                return revision == original + ".http" && url?.isEmpty == false && command == nil
            default: return false
            }
        }
    }

    let servers: [Server]
    let warnings: [String]

    var rows: [MCPServerRow] { servers.map(MCPServerRow.init) }
}

struct MCPServerRow {
    let server: MCPInventory.Server

    // The host samples active turns at refresh. Enablement alone says nothing about connectivity.
    var name: String { server.name }
    var tools: [String] { Set(server.tools.filter(MCPDraft.identifier)).sorted() }
    var source: String {
        let transport = switch server.transport {
        case "stdio": "Local command"
        case "http": "Remote URL"
        default: "MCP server"
        }
        return transport + " · " + server.source
    }

    var issue: String? {
        let states = server.harnesses.map(\.status)
        if states.contains("auth_required") { return "Sign-in required" }
        if states.contains(where: { ["failed", "conflict", "missing"].contains($0) }) { return "Needs attention" }
        if states.contains("unknown") { return "Unverified" }
        return nil
    }

    var summary: String {
        if let issue { return issue }
        if server.codexEnabled == true { return "Enabled" }
        if server.codexEnabled == false { return "Off in Codex" }
        if server.harnesses.contains(where: { $0.status == "configured" }) { return "Configured" }
        return Self.status(server.harnesses.first?.status ?? "unknown")
    }

    var emptyToolsHint: String? {
        guard server.managed, server.codexEnabled == true, tools.isEmpty,
              let codex = server.harnesses.first(where: { $0.harness == "codex" }) else { return nil }
        switch codex.status {
        case "configured": return "Refresh during a Codex turn to see available tools."
        case "connected": return "No tool names to display."
        default: return nil
        }
    }

    static func status(_ raw: String) -> String {
        switch raw {
        case "connected": "Connected at refresh"
        case "auth_required": "Sign-in required"
        case "not_started": "Not started"
        case "unknown", "unsupported": "Unavailable"
        case "configured", "disabled", "missing", "conflict", "failed": raw.capitalized
        default: "Unavailable"
        }
    }

    func matches(_ search: String) -> Bool {
        search.isEmpty || ([name, source, summary] + tools + server.harnesses.map(\.name))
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
    var enableCodex = false
    var workspaceSettings = false
    var cwd = ""
    var environment = ""
    var audience = LibraryAudience()
    var autostart = false

    var usesLibrary: Bool { !remote && !workspaceSettings }

    var providers: [ChatHarness] { ChatHarness.allCases.filter { targets.contains($0) } }

    static func identifier(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count), value != ".", value != "..",
              value.utf8.allSatisfy({ byte in
                  switch byte {
                  case 45, 46, 48...57, 65...90, 95, 97...122: true
                  default: false
                  }
              }) else { return false }
        let lower = value.lowercased()
        return !["sk-", "ghp_", "github_pat_", "xoxb-", "xoxp-", "akia", "eyj"].contains(where: lower.hasPrefix)
    }

    struct Server: Encodable, Sendable {
        let name, transport: String
        let targets: [String]
        let url, command: String?
        let args: [String]?
        let enableCodex: Bool?
    }

    func request(existing names: [String]) throws -> Server {
        func key(_ value: String) -> String { value.lowercased().replacingOccurrences(of: "-", with: "_") }
        guard name.wholeMatch(of: #/[a-zA-Z0-9_-]{1,64}/#) != nil, Self.identifier(name),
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
            guard command.hasPrefix("/"), command.utf8.count <= 1024 else {
                throw WorkspaceFailure("Choose an executable by absolute path. Add each argument separately.")
            }
            guard args.count <= 64, ([command] + args).allSatisfy({ value in
                !value.isEmpty && value.utf8.count <= 4096 && value.rangeOfCharacter(from: .controlCharacters) == nil
                    && !value.hasPrefix("~/") && !value.contains("$") && !value.contains("`")
            }) else {
                throw WorkspaceFailure("Use up to 64 literal arguments without empty values, expansions or control characters.")
            }
        }
        let server = Server(name: name, transport: remote ? "http" : "stdio",
            targets: providers.map(\.rawValue), url: remote ? address : nil,
            command: remote ? nil : command, args: remote ? nil : args,
            enableCodex: enableCodex && targets.contains(.codex) ? true : nil)
        guard try JSONEncoder().encode(server).count <= 65_536 else { throw WorkspaceFailure("Shorten the server arguments and try again.") }
        return server
    }
}

@MainActor @Observable final class MCPSettingsModel {
    enum Screen {
        case list, add, confirmAdd(MCPDraft), confirmLocal(MCPLocalReview)
        case remove(MCPInventory.Server), changeCodex(MCPInventory.Server, MCPInventory.Review?)
    }

    private(set) var target: NativeTarget?
    private(set) var inventory: MCPInventory?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var result: String?
    private(set) var screen = Screen.list
    var approveEnvironment = false
    var draft = MCPDraft()
    var search = ""
    var expanded: Int?

    func show(_ screen: Screen) {
        guard !busy else { return }
        self.screen = screen
        approveEnvironment = false
        error = nil
        result = nil
        if case .list = screen { draft = MCPDraft() }
    }

    private func server(_ draft: MCPDraft) throws -> MCPDraft.Server {
        let providers = Set(draft.providers.map(\.rawValue))
        let configured = inventory?.servers.filter { server in
            server.managed || server.harnesses.contains { providers.contains($0.harness) }
        } ?? []
        return try draft.request(existing: configured.map(\.name))
    }

    func reviewLocal(host: NativeHostStore) async {
        guard !busy, case .add = screen, draft.usesLibrary else { return }
        busy = true
        defer { busy = false }
        error = nil
        approveEnvironment = false
        do {
            guard let target, target == ExtensionSettings.current(host) else { throw NativeHostError.stale }
            screen = .confirmLocal(try await MCPLocalReview.preview(draft, host: host, target: target))
        } catch {
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func review() {
        guard !busy, case .add = screen, !draft.usesLibrary else { return }
        do {
            _ = try server(draft)
            show(.confirmAdd(draft))
        } catch {
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func refresh(host: NativeHostStore) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // Invalidate a pending confirmation when its original execution has
        // changed. Keep the form for the user to review again.
        screen = .list
        error = nil
        result = nil
        await load(host: host)
    }

    private func load(host: NativeHostStore) async {
        target = nil
        expanded = nil
        guard let current = ExtensionSettings.current(host) else {
            inventory = nil
            error = "Reconnect to the workspace to refresh MCP settings."
            return
        }
        do {
            inventory = try await ExtensionSettings.read(.mcp, host: host, target: current)
            target = current
        } catch {
            inventory = nil
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func reviewCodex(_ server: MCPInventory.Server, host: NativeHostStore) async {
        guard !busy, case .list = screen, server.canChangeCodex else { return }
        busy = true
        defer { busy = false }
        result = nil
        error = nil
        do {
            guard let target, target == ExtensionSettings.current(host),
                  inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
            if server.codexEnabled == true {
                screen = .changeCodex(server, nil)
            } else {
                let review: MCPInventory.Review = try await ExtensionSettings.read(.mcp, host: host, target: target, review: server)
                guard review.validates(server) else { throw NativeHostError.invalidFrame }
                screen = .changeCodex(server, review)
            }
        } catch {
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func confirm(host: NativeHostStore) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            guard let target, target == ExtensionSettings.current(host) else { throw NativeHostError.stale }
            let change: ExtensionSettings.Change?
            let notice: String
            var addedName: String?
            switch screen {
            case .list, .add: return
            case .confirmLocal(let review):
                guard !review.item.requiresApproval || approveEnvironment else { return }
                let message = try await review.add(host: host, target: target, approved: approveEnvironment)
                change = nil
                notice = "Added \(review.server.name) to Tool library." + (message.map { " " + $0 } ?? "")
            case .confirmAdd(let draft):
                change = .addMCP(try server(draft))
                addedName = draft.name
                notice = "Added \(draft.name)."
            case .changeCodex(let server, let review):
                guard server.canChangeCodex, let revision = server.revision, let wasEnabled = server.codexEnabled,
                      inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
                if wasEnabled {
                    change = .setMCPEnabled(server.name, revision, false)
                } else {
                    // Consent binds the precise executable inspected by the host.
                    guard let review, review.validates(server) else { throw NativeHostError.stale }
                    change = .setMCPEnabled(server.name, review.revision, true)
                }
                notice = wasEnabled ? "Disabled \(server.name) in Codex." : "Enabled \(server.name) in Codex."
            case .remove(let server):
                guard server.managed, let revision = server.revision, !revision.isEmpty,
                      inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
                change = .removeMCP(server.name, revision)
                notice = "Removed \(server.name)."
            }
            if let change { try await ExtensionSettings.save(change, host: host, target: target) }
            // A receipt settles the edit even if the catalog read below fails.
            screen = .list
            draft = MCPDraft()
            search = ""
            result = notice
            await load(host: host)
            expanded = inventory?.servers.firstIndex { $0.managed && $0.name == addedName }
        } catch {
            // Unknown delivery must never leave a second confirmation armed.
            // Retain input for explicit review after a fresh catalog read.
            screen = .list
            inventory = nil
            target = nil
            self.error = ExtensionSettings.message(error, writing: true)
        }
    }
}
