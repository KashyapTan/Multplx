import SwiftUI

struct MCPServerCard: View {
    let row: MCPServerRow
    let expanded: Bool
    let busy: Bool
    let toggle: () -> Void
    let changeCodex: (MCPInventory.Server) -> Void
    let remove: (MCPInventory.Server) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ExtensionDisclosure(name: row.name, status: row.summary, attention: row.issue != nil,
                                expanded: expanded, toggle: toggle)
                .accessibilityLabel("\(row.name). \(row.summary)")
                .accessibilityIdentifier("mcp-server-" + row.name)
            if expanded {
                details.padding(.leading, 29).padding(.bottom, 8)
            }
        }.padding(.horizontal, 8).padding(.vertical, 6)
    }

    private var details: some View {
        let server = row.server
        let tools = row.tools
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: row.source).foregroundStyle(AstraStyle.muted)
            ForEach(server.harnesses, id: \.harness) { provider in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: provider.name + " · " + MCPServerRow.status(provider.status))
                        .fontWeight(.medium)
                    if !provider.detail.isEmpty && !(provider.harness == "codex" && provider.status == "connected") {
                        ExtensionDetailText(text: provider.detail, subject: "details").foregroundStyle(AstraStyle.muted)
                    }
                }
            }
            if server.managed && server.revision?.isEmpty == false {
                ViewThatFits(in: .horizontal) {
                    HStack { controls }.fixedSize()
                    VStack(alignment: .leading) { controls }
                }.disabled(busy)
            }
            if !tools.isEmpty {
                let list = Text(verbatim: tools.joined(separator: "   ·   ")).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.system(.callout, design: .monospaced))
                if tools.count <= 3 {
                    Text("Tools").fontWeight(.medium)
                    list
                } else {
                    AstraDisclosure("Tools · \(tools.count)") { list }
                }
            } else if let hint = row.emptyToolsHint {
                Text(verbatim: hint).foregroundStyle(AstraStyle.muted)
            }
        }.font(.callout)
    }

    @ViewBuilder private var controls: some View {
        let server = row.server
        if server.canChangeCodex, let enabled = server.codexEnabled {
            Button(enabled ? "Disable in Codex…" : "Enable in Codex…") { changeCodex(server) }
                .accessibilityLabel("\(enabled ? "Disable" : "Enable") \(server.name) in Codex")
                .accessibilityIdentifier("mcp-change-codex-" + server.name)
        }
        AstraIconButton("Remove \(server.name)", icon: "trash") { remove(server) }
    }
}
