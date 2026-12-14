import SwiftUI

struct MCPServerCard: View {
    let row: MCPServerRow
    let expanded: Bool
    let busy: Bool
    let toggle: () -> Void
    let remove: (MCPInventory.Server) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button(action: toggle) {
                HStack(spacing: 12) {
                    AstraIcon(row.server?.transport == "stdio" ? "square-terminal" : "network", size: 19)
                        .frame(width: 34, height: 34).background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.name).fontWeight(.semibold).lineLimit(expanded ? nil : 1)
                            .truncationMode(.middle)
                        Text(verbatim: row.source).lineLimit(expanded ? nil : 2)
                            .font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 4) {
                        HStack(spacing: 6) {
                            AstraIcon(row.live.contains { $0.status == "connected" } ? "circle-check" : "circle-dashed", size: 14)
                            Text(row.summary).fontWeight(.medium)
                        }
                        if !row.tools.isEmpty {
                            Text(row.tools.count == 1 ? "1 tool" : "\(row.tools.count) tools")
                                .foregroundStyle(AstraStyle.muted)
                        }
                    }.font(.system(size: 13)).fixedSize()
                    AstraIcon(expanded ? "chevron-up" : "chevron-down", size: 14)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("mcp-server-" + row.name)
            if expanded {
                Divider()
                ForEach(row.live, id: \.harness) { provider in
                    detail(provider.harness.displayName + " session", MCPServerRow.status(provider.status), provider.detail)
                }
                if let server = row.server {
                    ForEach(server.harnesses, id: \.harness) { provider in
                        detail(provider.name, MCPServerRow.status(provider.status), provider.detail)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tools").fontWeight(.medium)
                    if row.tools.isEmpty {
                        Text("No tool names reported.").foregroundStyle(AstraStyle.muted)
                    } else {
                        Text(verbatim: row.tools.joined(separator: "   ·   "))
                            .font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                    }
                }
                if let server = row.server, server.managed, server.revision != nil {
                    Button("Remove server…") { remove(server) }.disabled(busy)
                        .accessibilityLabel("Remove \(server.name)")
                }
            }
        }.padding(16).astraCard()
    }

    private func detail(_ name: String, _ state: String, _ info: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(name).fontWeight(.medium).frame(width: 115, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(state)
                if !info.isEmpty { Text(verbatim: info).foregroundStyle(AstraStyle.muted) }
            }
        }.font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
    }
}
