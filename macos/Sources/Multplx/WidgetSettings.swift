import SwiftUI

struct WidgetSettings: View {
    @WidgetPreferences private var layout: WidgetLayout
    private let workspace: Workspace
    @Environment(\.settingsPageActive) private var active
    @State private var enlarged: String?
    private var registry: WidgetExtensionRegistry { workspace.widgets.extensions }
    private var awake: StayAwakeSession { workspace.widgets.awake }

    init(workspace: Workspace) {
        self.workspace = workspace
        _layout = WidgetPreferences(workspace)
    }

    var body: some View {
        SettingsPage(.widgets) {
            if let enlarged, active, workspace.widgetSurfacesAvailable,
               let item = registry.items.first(where: { $0.id == enlarged && $0.mounted(on: "expanded") }) {
                expanded(item)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                        if let error = registry.error {
                            HStack {
                                note(error)
                                Spacer()
                                AstraIconButton("Refresh widgets", icon: "refresh") {
                                    Task { await registry.refresh() }
                                }
                                .accessibilityIdentifier("widget-refresh")
                            }
                        }
                        if !registry.items.isEmpty {
                            let board = layout.board(registry.items)
                            SettingsGroup("Custom") {
                                ForEach(registry.items) { item in
                                    if item.id != registry.items.first?.id { Divider() }
                                    WidgetExtensionSettings(
                                        item: item, workspace: workspace,
                                        entry: board.first { $0.id == .custom(item.id) },
                                        update: { layout.update($0, priority: $1) },
                                        forget: { layout.custom.remove(item.id) },
                                        enlarge: { enlarged = item.id }
                                    )
                                    .id(workspace.host.snapshot?.homeID)
                                    .settingsTarget(SettingsRegistry.widgetID(item.id))
                                }
                            }
                            Text("Built-in").font(SettingsLayout.sectionFont).accessibilityAddTraits(.isHeader)
                                .padding(.bottom, 14 - SettingsLayout.sectionSpacing)
                        }
                        builtIns
                    }
                }
            }
        }
        .onChange(of: active) { if !active { enlarged = nil } }
        .onChange(of: registry.items.filter { $0.mounted(on: "expanded") }.map(\.id)) { _, ids in
            if let enlarged, !ids.contains(enlarged) { self.enlarged = nil }
        }
        .onChange(of: workspace.host.snapshot?.homeID) { enlarged = nil }
    }

    private var builtIns: some View {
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

    private func expanded(_ item: WidgetExtensionItem) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text(verbatim: item.name).font(SettingsLayout.sectionFont).lineLimit(1)
                Spacer()
                AstraIconButton("Close enlarged widget", icon: "x") { enlarged = nil }
            }
            GeometryReader { proxy in
                let slot = WidgetExtensionSlot(id: item.id, frame: CGRect(origin: .zero, size: proxy.size),
                                               placement: "expanded")
                WidgetExtensionCanvas(registry: registry, slots: [slot])
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .padding(14).astraCard(radius: 11)
        .onExitCommand { enlarged = nil }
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
