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
                            let displayedSave = registry.displayedSaveID
                            HStack {
                                note(error)
                                Spacer()
                                AstraIconButton("Refresh widgets", icon: "refresh") {
                                    Task { await registry.refresh(dismissingSave: displayedSave) }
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
            WidgetSettingsRow(title: kind.title, help: kind.detail, identifier: kind.rawValue,
                              enabled: Binding(get: { layout[kind].enabled }, set: { layout.enable(kind, $0) })) {
                kind.icon
            } options: {
                AstraMenu("Arrange " + kind.title, items: item.actions.compactMap { action in
                    let apply = { layout.apply(action, to: kind) }
                    switch action {
                    case .disable: return nil // The switch owns this action.
                    case .show, .hide:
                        return AstraMenuItem("Home", icon: "layout-grid", selected: item.visible, action: apply)
                    case .collapse, .expand, .left, .right, .reset:
                        return AstraMenuItem(action.rawValue, action: apply)
                    }
                }) { WidgetLayoutLabel() }
                .help("Arrange " + kind.title + " on Home")
                .accessibilityIdentifier("widget-options-" + kind.rawValue)
            }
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

/// Keep the switch in the same trailing column for every kind of widget.
struct WidgetSettingsRow<Icon: View, Options: View>: View {
    let title, help, identifier: String
    @Binding var enabled: Bool
    var available = true
    var issue: String?
    var custom = false
    var getHelp: (() -> Void)?
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let options: () -> Options

    var body: some View {
        HStack(spacing: 12) {
            icon().frame(width: 20).foregroundStyle(AstraStyle.muted)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).lineLimit(2).help(Text(verbatim: custom ? title : help))
                if let issue {
                    let status = Text(verbatim: issue)
                        .accessibilityIdentifier("widget-status-" + identifier)
                    Group {
                        if let getHelp {
                            let help = Button(action: getHelp) {
                                HStack(spacing: 4) {
                                    AstraIcon("circle-help", size: 13)
                                    Text("Get help")
                                }
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(AstraStyle.text)
                            .help("Prepare a message about this widget. You decide whether to send it.")
                            .accessibilityIdentifier("widget-help-" + identifier)
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 10) { status; help }.fixedSize()
                                VStack(alignment: .leading, spacing: 3) { status; help }
                            }
                        } else { status }
                    }
                    .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                }
            }
            Spacer(minLength: 0)
            options().fixedSize()
            Toggle(isOn: $enabled) { Text(verbatim: title) }
                .labelsHidden().toggleStyle(.switch)
                .disabled(!available)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityHint(Text(verbatim: help))
                .accessibilityIdentifier("widget-enable-" + (custom ? "extension." : "") + identifier)
                .help(Text(verbatim: (enabled ? "Turn off " : "Turn on ") + title))
        }
        .frame(minHeight: SettingsLayout.rowHeight)
    }
}

struct WidgetLayoutLabel: View {
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            AstraIcon("panels-top-left", size: 16)
            AstraIcon("chevron-down", size: 12)
        }
        .foregroundStyle(hovering ? AstraStyle.text : AstraStyle.muted)
        .frame(width: 46, height: 28)
        .background(hovering ? AstraStyle.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
