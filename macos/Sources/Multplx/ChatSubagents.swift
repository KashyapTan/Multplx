import SwiftUI

struct ChatChild: Identifiable {
    let id: String
    let title: String
    let model: String
    let status: String
    let avatar: Int
    let open: () -> Void
}

struct ChatSubagents: View {
    let children: [ChatChild]
    @State private var presented = false

    var body: some View {
        if !children.isEmpty {
            Button { presented.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "person.2")
                    Text("Subagents")
                    Text(verbatim: "\(children.count)").monospacedDigit()
                        .padding(.horizontal, 6).background(.primary.opacity(0.08), in: Capsule())
                    AstraIcon("chevron-down", size: 11)
                }.font(.astra(size: 13, weight: .medium))
            }
            .astraButtonStyle(.plain)
            .foregroundStyle(AstraStyle.muted)
            .accessibilityIdentifier("chat-subagents")
            .astraPopover(isPresented: $presented, arrowEdge: .bottom) {
                ChatChildList(children: children) { presented = false }
            }
        }
    }
}

struct ChatChildList: View {
    let children: [ChatChild]
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Subagents").font(.astra(.headline)).padding(.horizontal, 10).padding(.top, 6)
            if children.count > 5 {
                ScrollView { rows }.frame(height: 320)
            } else {
                rows
            }
        }.padding(8).frame(width: 352).astraPanel()
    }

    private var rows: some View {
        VStack(spacing: 2) {
            ForEach(children) { child in
                Button {
                    dismiss()
                    child.open()
                } label: {
                    HStack(spacing: 10) {
                        OrbitAvatar(index: child.avatar, size: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: child.title).font(.astra(size: 14, weight: .medium))
                            Text(verbatim: child.model).font(.astra(size: 12)).foregroundStyle(AstraStyle.muted)
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 6)
                        Text(verbatim: child.status).font(.astra(size: 12)).foregroundStyle(AstraStyle.muted)
                        AstraIcon("chevron-right", size: 13).foregroundStyle(AstraStyle.muted)
                    }
                    .padding(10).contentShape(Rectangle())
                }
                .astraButtonStyle(.plain).astraSelection(false)
                .accessibilityIdentifier("chat-subagent-" + child.id)
                .help("Open \(child.title) in Chat")
            }
        }
    }
}
