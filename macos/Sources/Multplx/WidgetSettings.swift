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
        AstraDisclosure("Arrange widgets") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Drag a title to move a widget or a corner to resize it. Control-click for more options.")
                Text("Focus a title and use the arrow keys to move. Hold Shift to resize or Option with Left or Right to switch sides.")
                Text("Widgets use recorded activity and local data. They never ask agents for updates.")
            }
            .font(.callout).foregroundStyle(AstraStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("widgets-arrange")
        VStack(spacing: 0) {
            ForEach(WidgetKind.allCases) { kind in
                Divider()
                row(layout[kind])
                if kind == .stayAwake && layout[kind].visible && (awake.duration != nil || awake.transition == .starting) {
                    Text("Hiding Stay Awake, turning it off or resetting the layout stops the timer.")
                        .font(.callout).foregroundStyle(AstraStyle.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 8)
                }
            }
            Divider()
        }
        Button {
            if layout[.stayAwake].visible { awake.stop() }
            layout.resetPositions()
        } label: {
            AstraLabel("Reset positions and sizes", icon: "reset")
        }
        .help("Restore the original arrangement and stop Stay Awake")
        .accessibilityLabel("Reset widget positions and sizes")
        .accessibilityIdentifier("widgets-reset")
    }

    private func row(_ item: WidgetItem) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                title(item).fixedSize()
                Spacer(minLength: 0)
                controls(item)
            }
            VStack(alignment: .leading, spacing: 4) {
                title(item)
                controls(item)
            }
        }
        .padding(.vertical, 7)
    }

    private func title(_ item: WidgetItem) -> some View {
        let kind = item.id
        return HStack(spacing: 6) {
            kind.icon.frame(width: 20, height: 20)
            Text(kind.title).fontWeight(.medium).help(kind.detail)
            AstraInfoButton("About " + kind.title, detail: kind.detail)
                .accessibilityIdentifier("widget-about-" + kind.rawValue)
        }
    }

    private func controls(_ item: WidgetItem) -> some View {
        let kind = item.id
        return HStack(spacing: 4) {
            if item.enabled {
                if item.hidden || item.collapsed {
                    Text(item.hidden ? "Hidden" : "Collapsed").font(.caption).foregroundStyle(AstraStyle.muted)
                }
                AstraIconButton((item.hidden ? "Show " : "Hide ") + kind.title,
                                icon: item.hidden ? "eye" : "eye-off") {
                    layout[kind].hidden.toggle()
                }
                if !item.hidden {
                    AstraIconButton((item.collapsed ? "Expand " : "Collapse ") + kind.title,
                                    icon: item.collapsed ? "chevron-down" : "chevron-up") {
                        layout[kind].collapsed.toggle()
                    }
                }
                Menu {
                    Button(item.placement.right ? "Move to left" : "Move to right") {
                        var destination = item.placement
                        destination.right.toggle()
                        layout.place(kind, at: destination)
                    }
                    Button("Reset position and size") { layout.place(kind, at: kind.initial) }
                } label: {
                    Image(systemName: "ellipsis").accessibilityLabel("Arrange " + kind.title)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 28, height: 28).contentShape(Rectangle())
                .help("Move or reset " + kind.title)
                .accessibilityLabel("Arrange " + kind.title)
            }
            Toggle(kind.title, isOn: Binding(get: { layout[kind].enabled },
                                             set: { layout.enable(kind, $0) }))
                .labelsHidden().toggleStyle(.switch)
                .help((item.enabled ? "Disable " : "Enable ") + kind.title)
                .accessibilityLabel(kind.title)
                .accessibilityIdentifier("widget-enable-" + kind.rawValue)
        }
    }
}
