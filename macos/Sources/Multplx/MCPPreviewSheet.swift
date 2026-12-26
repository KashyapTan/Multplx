import SwiftUI

struct MCPPreviewSheet<Details: View>: View {
    let row: MCPServerRow?
    let title: String
    @ViewBuilder var details: () -> Details
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let row { MCPIntegrationIcon(row: row) }
                Text(verbatim: title).font(SettingsLayout.sectionFont).lineLimit(2)
                    .truncationMode(.middle).help(title).accessibilityAddTraits(.isHeader)
                Spacer()
                AstraIconButton("Close configuration", icon: "x") { dismiss() }
                    .accessibilityIdentifier("mcp-preview-close")
            }
            .padding(.horizontal, 22).frame(minHeight: 64)
            Divider()
            AstraScrollView(gutter: .reserved) {
                VStack(alignment: .leading, spacing: 18) {
                    if let row {
                        Text(verbatim: row.originLabel)
                            .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                            .accessibilityIdentifier("mcp-preview-origin")
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Configuration").font(SettingsLayout.sectionFont)
                            Text(verbatim: row.configurationJSON)
                                .font(.astra(size: 13)).lineSpacing(5)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                                .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 8))
                                .accessibilityIdentifier("mcp-preview-config")
                        }
                    }
                    details()
                }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("mcp-preview-done")
            }.padding(.horizontal, 22).frame(height: 64)
        }
        .frame(minWidth: 360, idealWidth: 680, maxWidth: 680, minHeight: 300, idealHeight: 510, maxHeight: 640)
        .font(.astra(.body))
        .buttonStyle(AstraButtonStyle()).foregroundStyle(AstraStyle.text).background(AstraStyle.card)
        .astraModalClose()
    }
}

struct MCPIntegrationIcon: View {
    let row: MCPServerRow

    private var name: String {
        if row.server.origin == "plugin" { return "file-code" }
        if row.server.origin == "application" { return "row-link" }
        switch row.server.configuration?.transport.rawValue ?? row.server.transport {
        case "stdio": return "square-terminal"
        case "http", "sse": return "network"
        default: return "server"
        }
    }

    var body: some View {
        AstraIcon(name, size: 15).frame(width: 30, height: 30)
            .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 7))
    }
}

/// Resolve a library selection against the same passive catalog as Settings.
/// Never use a display-name match or load an editable definition for preview.
struct MCPLibraryPreview: View {
    let item: LibraryItem
    let host: NativeHostStore
    @State private var row: MCPServerRow?
    @State private var context: LibraryContext?
    @State private var failed = false

    var body: some View {
        let current = host.hasLiveSnapshot && context == LibraryContext(host)
        MCPPreviewSheet(row: current ? row : nil, title: item.name) {
            if failed || (context != nil && !current) {
                Text("Configuration unavailable. Refresh the Tool library and try again.")
            } else if row == nil {
                ProgressView("Loading configuration…").controlSize(.small)
            } else if row?.server.canEdit == true {
                Text("Edit this server in MCPs & integrations.").foregroundStyle(AstraStyle.muted)
            }
        }
        .task {
            let binding = LibraryContext(host)
            context = binding
            guard let target = binding.target, await host.readySnapshot(for: target) != nil,
                  binding == LibraryContext(host) else { failed = true; return }
            do {
                let inventory = try await Task {
                    try await MCPInventory.read(host: host, target: target, refreshFiles: false)
                }.value
                guard !Task.isCancelled, binding == LibraryContext(host),
                      let server = inventory.servers.first(where: { $0.identity == item.id }),
                      server.name == item.name else { failed = true; return }
                let projects = (host.snapshot?.projects ?? []).map { ($0.id, $0.name) }
                row = MCPServerRow(server: server, projects: Dictionary(projects, uniquingKeysWith: { a, _ in a }))
            } catch { failed = true }
        }
    }
}
