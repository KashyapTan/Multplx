import SwiftUI

struct WidgetSettings: View {
    @WidgetPreferences private var layout: WidgetLayout

    private let awake: StayAwakeSession

    init(workspace: Workspace) {
        awake = workspace.widgets.awake
        _layout = WidgetPreferences(workspace)
    }

    var body: some View {
        if awake.cleanupUnconfirmed {
            HStack(alignment: .top, spacing: 10) {
                StayAwakeBadge(session: awake)
                StayAwakeRecovery(session: awake)
            }
            .padding(12).background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 12))
        }
        Text("Choose what appears beside the graph. Widgets use recorded activity and local data. They never ask agents for updates.")
            .foregroundStyle(AstraStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
        DisclosureGroup("Arrange widgets") {
            Text("Drag a title to move, or drag any corner to resize. With the title focused, use arrows to move, Shift and arrows to resize, and Option and a horizontal arrow to change sides. Control-click for more options.")
                .padding(.top, 8)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(WidgetKind.allCases) { kind in
            Divider()
            row(layout[kind])
        }
        Divider()
        Button("Reset widget positions and sizes") {
            if layout[.stayAwake].visible { awake.stop() }
            layout.resetPositions()
        }
        .help("Restore the original arrangement and stop Stay Awake")
        .accessibilityIdentifier("widgets-reset")
    }

    private func row(_ item: WidgetItem) -> some View {
        let kind = item.id
        return HStack(alignment: .top, spacing: 12) {
            kind.icon.frame(width: 20, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title).fontWeight(.medium)
                Text(kind.detail).font(.callout).foregroundStyle(AstraStyle.muted)
                if item.enabled {
                    HStack(spacing: 10) {
                        Button(item.hidden ? "Show" : "Hide") { layout[kind].hidden.toggle() }
                            .help((item.hidden ? "Show " : "Hide ") + kind.title)
                            .accessibilityLabel((item.hidden ? "Show " : "Hide ") + kind.title)
                        if !item.hidden {
                            Button(item.collapsed ? "Expand" : "Collapse") { layout[kind].collapsed.toggle() }
                                .help((item.collapsed ? "Expand " : "Collapse ") + kind.title)
                                .accessibilityLabel((item.collapsed ? "Expand " : "Collapse ") + kind.title)
                        }
                        Menu {
                            Button(item.placement.right ? "Move to left" : "Move to right") {
                                var destination = item.placement
                                destination.right.toggle()
                                layout.place(kind, at: destination)
                            }
                            Button("Reset position and size") { layout.place(kind, at: kind.initial) }
                        } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("Move or reset " + kind.title)
                        .accessibilityLabel("Arrange " + kind.title)
                    }
                    .buttonStyle(.link).font(.callout)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Toggle(kind.title, isOn: Binding(get: { layout[kind].enabled },
                                             set: { layout.enable(kind, $0) }))
                .labelsHidden().toggleStyle(.switch)
                .help((item.enabled ? "Disable " : "Enable ") + kind.title)
                .accessibilityLabel(kind.title)
                .accessibilityIdentifier("widget-enable-" + kind.rawValue)
        }
        .padding(.vertical, 3)
    }
}
