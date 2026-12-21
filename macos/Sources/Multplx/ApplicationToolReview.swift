import SwiftUI

/// The host, never the requesting agent, supplies the display metadata for
/// these exact choices. Decline remains available after a stale or partial read.
struct ReviewedTool: Decodable, Identifiable {
    let id, revision, name, source, kind, effect: String
    let providers, roles: [String]
    let projectID, conversationID: String?
    let enabled, remove: Bool
    let native: LibraryNative?
    let fileSource, filePlugin, fileDetail: String?
    let fileWarnings: [String]?
    let localStdio: Bool?
    let scriptCount: Int?

    enum CodingKeys: String, CodingKey {
        case id, revision, name, source, kind, effect, providers, roles, enabled, remove, native
        case projectID = "project_id", conversationID = "conversation_id"
        case fileSource = "file_source", filePlugin = "file_plugin", fileDetail = "file_detail"
        case fileWarnings = "file_warnings", localStdio = "local_stdio", scriptCount = "script_count"
    }

    var serverReview: MCPInventory.Review? {
        guard let fileDetail,
              let review = try? JSONDecoder().decode(MCPInventory.Review.self, from: Data(fileDetail.utf8)) else { return nil }
        let server = MCPInventory.Server(name: name, transport: localStdio == true ? "stdio" : "http",
                                         source: source, managed: true, revision: revision,
                                         harnesses: [], tools: [], codexEnabled: false)
        return review.validates(server) ? review : nil
    }

    private func matches(_ selection: ApplicationValues, operation: String) -> Bool {
        guard (selection["id"] ?? selection["skill_id"] ?? selection["name"]) == .string(id),
              !id.isEmpty, !revision.isEmpty, !name.isEmpty, !source.isEmpty, !effect.isEmpty else { return false }
        if let expected = selection["revision"], expected != .string(revision) { return false }
        if ["library_remove", "remove_skill", "remove_mcp"].contains(operation) { return remove }
        if let expected = selection["enabled"], expected != .boolean(enabled) { return false }
        if operation == "set_mcp_enabled", enabled { return serverReview != nil }
        guard ["library_apply", "library_add_local", "native_apply"].contains(operation) else { return true }
        if operation == "library_add_local", kind != "mcp" || !enabled || localStdio != true { return false }
        if operation != "native_apply", kind == "mcp", enabled {
            guard let fileDetail, !fileDetail.isEmpty else { return false }
            if localStdio == true, ToolCommand(detail: fileDetail) == nil { return false }
        }
        let expectedChat = conversationID.map(ApplicationValue.string) ?? .null
        return (selection["conversation_id"] ?? .null) == expectedChat
            && (selection["remove"] ?? .boolean(false)) == .boolean(remove)
            && selection["roles"] == .list(roles.map(ApplicationValue.string))
            && selection["providers"] == .list(providers.map(ApplicationValue.string))
            && (operation == "native_apply") == (native != nil)
    }

    static func validated(_ proposal: ApplicationState.Proposal) -> [ReviewedTool]? {
        guard let value = proposal.arguments["reviewed_tools"],
              let data = try? JSONEncoder().encode(value),
              let rows = try? JSONDecoder().decode([Self].self, from: data),
              !rows.isEmpty, Set(rows.map(\.id)).count == rows.count else { return nil }
        let choices: [ApplicationValue]
        if ["library_apply", "library_add_local", "native_apply"].contains(proposal.operation) {
            guard case .list(let selection) = proposal.arguments["choices"] else { return nil }
            choices = selection
        } else {
            choices = [.object(proposal.arguments)]
        }
        guard choices.count == rows.count else { return nil }
        if proposal.operation == "library_add_local", choices.count != 1 { return nil }
        for (choice, row) in zip(choices, rows) {
            guard case .object(let selection) = choice, row.matches(selection, operation: proposal.operation) else { return nil }
            if proposal.operation == "native_apply" {
                let scope = row.projectID.map(ApplicationValue.string) ?? .null
                guard (proposal.arguments["project_id"] ?? .null) == scope else { return nil }
            }
        }
        return rows
    }
}

extension ToolArgument {
    static func requested(_ items: [ApplicationValue], at index: Int) -> Self {
        guard case .string(let argument) = items[index] else { return .hidden }
        let prior = index > 0 ? items[index - 1].scalar as? String : nil
        return Self(argument, previous: prior, serverRequest: true)
    }
}

extension ApplicationState.Proposal {
    var hasHiddenServerArguments: Bool {
        guard operation == "add_mcp" || operation == "library_add_local",
              case .object(let server) = arguments["server"], let value = server["args"] else { return false }
        guard case .list(let items) = value else { return true }
        return items.indices.contains { ToolArgument.requested(items, at: $0) == .hidden }
    }

    var needsToolReview: Bool {
        ["library_apply", "library_add_local", "native_apply", "library_remove", "set_skill", "edit_skill", "remove_skill",
         "set_mcp_enabled", "remove_mcp"].contains(operation)
    }
}

struct ApplicationToolReview: View {
    let item: ReviewedTool
    let snapshot: NativeHostSnapshot?

    private var scope: String {
        let projects = snapshot?.projects ?? []
        let project = item.projectID.map { id in
            projects.first { $0.id == id }?.label(in: projects) ?? WorkspaceLocation.label(id)
        } ?? "Workspace"
        let agent = item.conversationID.map { id in
            snapshot?.agents.first { $0.id == id }.map { WorkspaceLocation.label($0.name) + " · " + WorkspaceLocation.label(id) }
                ?? WorkspaceLocation.label(id)
        } ?? "All matching chats"
        return project + " · " + agent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: WorkspaceLocation.label(item.name)).font(.headline)
            Text(verbatim: item.effect).fontWeight(.medium)
            let kind = item.kind == "mcp" ? "MCP" : item.kind.capitalized
            Text(verbatim: kind + " · " + LibraryAudience.label(WorkspaceLocation.label(item.source)))
            if let plugin = item.filePlugin { Text(verbatim: "Plugin · " + WorkspaceLocation.label(plugin)) }
            if let path = item.fileSource {
                HStack {
                    Text("Source file")
                    WorkspacePathButton(path: path, actionLabel: "Copy source path")
                }
            }
            Text(verbatim: scope)
            if !item.roles.isEmpty { Text(verbatim: "Roles · " + LibraryAudience.names(item.roles)) }
            ForEach(item.providers, id: \.self) { provider in
                let account = ProviderAccount(snapshot?.providers.first { $0.id == provider })
                Text(verbatim: LibraryAudience.label(provider) + " · " + account.display).privacySensitive()
            }
            if let native = item.native {
                Text(verbatim: native.status + " · " + native.facts.joined(separator: " · "))
                Text(verbatim: native.control)
                ForEach(Array((native.exclusions ?? []).enumerated()), id: \.offset) { _, exclusion in
                    Text(verbatim: "Current exclusion · " + exclusion.summary)
                }
            } else if item.kind == "mcp" {
                server
            }
            if let count = item.scriptCount, count > 0 {
                Text("This package contains \(count) executable files. Review the source before allowing use.")
            }
            if item.remove && item.native != nil {
                Text("Removing this override may restore inherited access.")
            }
            ForEach(Array((item.fileWarnings ?? []).enumerated()), id: \.offset) { _, warning in
                if let start = warning.range(of: #"(?<!\S)(?:/|~/|\.\.?/)"#, options: .regularExpression)?.lowerBound {
                    HStack {
                        Text(verbatim: String(warning[..<start]))
                        WorkspacePathButton(path: String(warning[start...]), actionLabel: "Copy affected path")
                    }
                } else {
                    ToolNotice(message: warning)
                }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12).astraCard()
        .accessibilityIdentifier("settings-tool-review")
    }

    @ViewBuilder private var server: some View {
        if let review = item.serverReview {
            if let command = review.command { ToolCommandSummary(command: command, arguments: review.args ?? []) }
            if let address = review.url { ToolEndpoint(address: address) }
            if let digest = review.digest {
                AstraDisclosure("Executable SHA-256") {
                    Text(verbatim: digest).textSelection(.enabled).font(.system(.callout, design: .monospaced))
                }
            }
        } else if item.localStdio == true {
            if let command = item.fileDetail.flatMap({ ToolCommand(detail: $0) }) {
                ToolCommandSummary(command: command.executable, arguments: command.arguments)
            }
            Text("Local commands need Full access. Each tool call needs approval.")
        } else if let address = item.fileDetail, !address.isEmpty {
            ToolEndpoint(address: address)
            Text("HTTP servers need Workspace edit or Full access. Each tool call needs approval.")
        }
    }
}
