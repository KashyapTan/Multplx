import SwiftUI

struct MCPServerCard: View {
    let row: MCPServerRow
    let expanded: Bool
    let busy: Bool
    let toggle: () -> Void
    let changeCodex: (MCPInventory.Server) -> Void
    let remove: (MCPInventory.Server) -> Void
    var agents: [NativeAgent] = []
    var search = ""
    var stale = false
    var openLibrary: ((String, String?) -> Void)?
    var openProviders: (() -> Void)?
    var edit: (() -> Void)?
    var retry: (() -> Void)?
    var retrying = false

    var body: some View {
        if expanded {
            details
        } else {
            let status = stale ? "Last known" : row.summary
            Button(action: toggle) {
                HStack(spacing: 12) {
                    MCPIntegrationIcon(row: row)
                    Text(verbatim: row.name).font(SettingsLayout.rowFont)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    HStack(spacing: 7) {
                        Circle().frame(width: 5, height: 5)
                        Text(verbatim: status).lineLimit(1).font(SettingsLayout.secondaryFont)
                    }.foregroundStyle(AstraStyle.muted).layoutPriority(1)
                    AstraIcon("chevron-right", size: 12).foregroundStyle(AstraStyle.muted)
                }.frame(minHeight: SettingsLayout.rowHeight).contentShape(Rectangle())
            }
            .astraButtonStyle(.plain).astraSelection(false)
            .help("\(row.name) · \(row.source) · \(status)")
            .accessibilityLabel("\(row.name). \(row.source). \(status)")
            .accessibilityHint("Show configuration")
            .accessibilityIdentifier("mcp-server-" + row.controlID)
        }
    }

    private var details: some View {
        let server = row.server
        return VStack(alignment: .leading, spacing: 10) {
            if stale { Text("These details reflect the last successful refresh.") }
            ViewThatFits(in: .horizontal) {
                HStack { controls }.fixedSize()
                VStack(alignment: .leading) { controls }
            }.disabled(busy)
            ForEach(server.harnesses, id: \.harness) { provider in
                VStack(alignment: .leading, spacing: 3) {
                    let status = server.savedOnly == true ? "Unverified" : MCPServerRow.status(provider.status)
                    HStack(spacing: 7) {
                        if let product = ProviderProduct(source: provider.harness) {
                            ProviderMark(product: product, size: 14)
                        }
                        Text(verbatim: provider.name + " · " + status).fontWeight(.medium)
                    }
                    if !provider.detail.isEmpty && !(provider.harness == "codex" && provider.status == "connected") {
                        ToolNotice(message: provider.detail).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
            if !row.tools.isEmpty {
                let unverified = server.libraryID == nil && server.transport == "native"
                    && ["discovering", "unknown"].contains(server.harnesses.first?.status ?? "")
                MCPToolList(tools: row.tools, search: search, count: server.toolCount, unverified: unverified)
            } else if let hint = row.emptyToolsHint {
                Text(verbatim: hint).foregroundStyle(AstraStyle.muted)
            } else if let count = server.toolCount, count > 0 {
                Text("\(count) tools · Names unavailable").foregroundStyle(AstraStyle.muted)
            }
            if !row.pendingTools.isEmpty {
                MCPToolList(tools: row.pendingTools, search: search, count: server.pendingToolCount, unverified: true)
            }
            if server.effective != nil || server.origin != nil {
                AstraDisclosure("Access & source") { access }
            }
        }.font(.astra(.callout))
    }

    private var access: some View {
        let server = row.server
        return VStack(alignment: .leading, spacing: 6) {
            if row.assignments.isEmpty {
                if let project = row.project { Text("Project · \(project)") }
                else if server.managed || server.origin == "local" || server.origin == "library" { Text("Workspace") }
            } else {
                ForEach(row.assignments) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: entry.label)
                        if let chat = entry.assignment.conversationID {
                            Text("Chat · \(agents.first { $0.id == chat }?.name ?? "No longer listed")")
                        }
                        if let openLibrary, let id = server.libraryID {
                            Button("Manage access…") { openLibrary(id, entry.assignment.projectID) }
                                .astraButtonStyle(.link).disabled(busy)
                                .accessibilityLabel("Manage access · \(entry.label)")
                        }
                    }
                }
            }
            if let providerIDs = server.providers, !providerIDs.isEmpty {
                Text("Providers · \(LibraryAudience.names(providerIDs))")
            }
            if row.assignments.isEmpty, let roles = server.roles, !roles.isEmpty { Text("Roles · \(LibraryAudience.names(roles))") }
            if row.assignments.isEmpty, let chat = server.conversationID {
                Text("Chat · \(agents.first { $0.id == chat }?.name ?? "No longer listed")")
            }
            if let authenticated = server.authenticated {
                Text(authenticated ? "Authenticated" : "Sign-in required")
            }
            if let observed = server.observedAt { Text("Last checked · \(date(observed))") }
            if let used = server.lastUsedAt { Text("Last used · \(date(used))") }
            if server.origin == "organization" {
                Text("Your organization controls this configuration. Contact your administrator to change it.")
            } else if server.managed {
                Text("Workspace changes apply to new sessions.")
            } else if server.origin == "application" || server.origin == "provider" || server.origin == "plugin" {
                Text("Your provider manages this integration. Access doesn’t transfer to other providers.")
            }
            if server.savedOnly != true, let effective = server.effective {
                LibraryAccess(effective: effective, agents: agents, liveChats: server.liveChats)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func date(_ milliseconds: UInt64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000).formatted(date: .abbreviated, time: .shortened)
    }

    @ViewBuilder private var controls: some View {
        let server = row.server
        if server.canEdit, let edit {
            Button("Edit…", action: edit)
                .accessibilityLabel("Edit \(server.name)")
                .accessibilityIdentifier("mcp-edit-" + row.controlID)
        }
        if server.canChangeCodex, let enabled = server.codexEnabled {
            Button(enabled ? "Disable in Codex…" : "Enable in Codex…") { changeCodex(server) }
                .accessibilityLabel("\(enabled ? "Disable" : "Enable") \(server.name) in Codex")
                .accessibilityIdentifier("mcp-change-codex-" + row.controlID)
        }
        if server.canManageSettings {
            AstraIconButton("Remove \(server.name)", icon: "trash") { remove(server) }
        } else {
            if let openLibrary, let id = server.libraryID, let action = row.libraryAction {
                Button(action) { openLibrary(id, server.projectID) }
                    .accessibilityIdentifier("mcp-library-" + row.controlID)
            }
            if let openProviders, server.harnesses.contains(where: { $0.status == "auth_required" }) {
                Button("Models & accounts…", action: openProviders)
            }
            if let retry, let provider = server.discoveryProvider {
                let label = LibraryAudience.label(provider)
                Button("Refresh \(label) tools", action: retry)
                    .disabled(retrying)
                    .help("Check installed tools through \(label). This may start configured servers.")
                    .accessibilityIdentifier("mcp-retry-" + row.controlID)
            }
        }
    }
}

private struct MCPToolList: View {
    let tools: [String]
    let search: String
    let count: Int?
    let unverified: Bool
    @State private var limit = 50

    var body: some View {
        let matches = search.isEmpty ? [] : tools.filter { $0.localizedStandardContains(search) }
        let visible = matches.isEmpty ? tools : matches
        let total = max(count ?? 0, tools.count)
        let title = unverified ? "Unverified tools" : "Tools"
        if !matches.isEmpty {
            Text("\(title) · \(matches.count) of \(total) match").fontWeight(.medium)
            names(visible)
        } else if total <= 3 {
            Text(title).fontWeight(.medium)
            names(visible)
        } else {
            AstraDisclosure("\(title) · \(total)") {
                names(visible)
                if total > tools.count { Text("Some tool names are unavailable.") }
            }
        }
    }

    @ViewBuilder private func names(_ visible: [String]) -> some View {
        Text(verbatim: visible.prefix(limit).joined(separator: "   ·   ")).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .font(.astra(.callout))
        if limit < visible.count {
            Button("Show more tools") { limit += 50 }.astraButtonStyle(.link)
        }
    }
}
