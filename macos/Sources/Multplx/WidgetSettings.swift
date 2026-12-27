import SwiftUI

struct WidgetSettings: View {
    @WidgetPreferences private var layout: WidgetLayout
    private let awake: StayAwakeSession

    init(workspace: Workspace) {
        awake = workspace.widgets.awake
        _layout = WidgetPreferences(workspace)
    }

    var body: some View {
        SettingsPage(.widgets) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(WidgetKind.allCases) { kind in
                        if kind != WidgetKind.allCases.first { Divider() }
                        row(layout[kind])
                            .settingsTarget("widgets." + kind.rawValue)
                    }
                }
                .padding(.horizontal, 18)
                .astraCard(radius: 11)
            }
        }
    }

    private func row(_ item: WidgetItem) -> some View {
        let kind = item.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                kind.icon.foregroundStyle(AstraStyle.muted)
                Text(verbatim: kind.title)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(kind.detail)
                Spacer(minLength: 0)
                Toggle(kind.title, isOn: Binding(get: { layout[kind].visible },
                                                set: { layout.enable(kind, $0) }))
                    .labelsHidden().toggleStyle(.switch)
                    .accessibilityLabel(kind.title)
                    .accessibilityHint(kind.detail)
                    .accessibilityIdentifier("widget-enable-" + kind.rawValue)
                    .help((item.visible ? "Turn off " : "Show ") + kind.title)
                AstraMenu("Arrange " + kind.title, icon: "more-horizontal", style: .iconOnly,
                          items: item.actions.map { action in
                              AstraMenuItem(action.rawValue) { layout.apply(action, to: kind) }
                          })
                .help("Options for " + kind.title)
                .accessibilityIdentifier("widget-options-" + kind.rawValue)
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            if kind == .stayAwake {
                if awake.cleanupUnconfirmed {
                    HStack(alignment: .top, spacing: 10) {
                        StayAwakeBadge(session: awake)
                        StayAwakeRecovery(session: awake)
                    }
                    .padding(.bottom, 12)
                } else if item.visible && (awake.duration != nil || awake.transition == .starting) {
                    note("Hiding or turning off Stay Awake stops the timer.")
                }
            } else if kind == .reviewGroups && item.enabled && item.hidden {
                note("Hidden on the graph. Group alerts are still on.")
            }
        }
    }

    private func note(_ message: String) -> some View {
        Text(verbatim: message)
            .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 12)
    }
}
