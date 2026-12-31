import SwiftUI

struct UserPreferencesSettings: View {
    let workspace: Workspace
    let restoreStatusItem: () -> String
    @Binding var statusItemResult: String?
    @Binding var backgroundIssue: String?
    let openInbox: () -> Void
    @AppStorage private var attention: Bool

    init(workspace: Workspace, restoreStatusItem: @escaping () -> String, statusItemResult: Binding<String?>,
         backgroundIssue: Binding<String?>, openInbox: @escaping () -> Void) {
        self.workspace = workspace
        self.restoreStatusItem = restoreStatusItem
        self.openInbox = openInbox
        _statusItemResult = statusItemResult
        _backgroundIssue = backgroundIssue
        let defaults = workspace.widgetDefaults
        _attention = AppStorage(wrappedValue: true, MacPreference.menuBarAttention.rawValue, store: defaults)
    }

    var body: some View {
        SettingsPage(.preferences) {
            AstraScrollView(gutter: .reserved) {
                VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                    if !workspace.demo {
                        SettingsGroup("Agents") {
                            ConcurrencySettings(host: workspace.host)
                            Divider()
                            ApplicationReview(model: workspace.application)
                        }
                    }
                    SettingsGroup("Notifications") {
                        NotificationOptions(notices: workspace.notices)
                        Divider()
                        PreferenceSwitch(title: "Menu bar attention dot", identifier: "settings-menu-attention",
                                         isOn: $attention)
                            .settingsTarget("preferences.dot")
                    }
                    SettingsGroup("Workspace") {
                        HStack {
                            Text("Menu bar")
                            Spacer(minLength: 8)
                            Button("Restore menu bar item") { statusItemResult = restoreStatusItem() }
                                .accessibilityIdentifier("settings-restore-menu")
                        }.frame(minHeight: SettingsLayout.rowHeight)
                            .settingsTarget("preferences.restore")
                        if let statusItemResult {
                            Text(verbatim: statusItemResult).textSelection(.enabled)
                                .font(SettingsLayout.secondaryFont).padding(.bottom, 12)
                        }
                        if !workspace.demo {
                            Divider()
                            BackgroundSettings(host: workspace.host)
                                .settingsTarget("preferences.background")
                            if let backgroundIssue {
                                Text(verbatim: backgroundIssue).foregroundStyle(.orange).padding(.bottom, 12)
                            }
                            if workspace.application.state != nil {
                                Divider()
                                ApplicationChanges(model: workspace.application)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } actions: {
            if workspace.application.pendingCount > 0 {
                Button("Open Inbox", action: openInbox)
                    .accessibilityIdentifier("settings-open-inbox")
                    .settingsTarget("preferences.inbox")
            }
        }
        .defaultAppStorage(workspace.widgetDefaults)
    }
}

struct PreferenceSwitch: View {
    let title: String
    var detail: String?
    let identifier: String
    @Binding var isOn: Bool
    var blocked = false
    var reason: String?

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 2) {
                    Text(verbatim: title).fixedSize(horizontal: false, vertical: true)
                    if let detail { AstraInfoButton("About " + title, detail: detail) }
                }
                if let reason {
                    Text(verbatim: reason).font(SettingsLayout.secondaryFont)
                        .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch).astraControlHover().labelsHidden().disabled(blocked)
                .accessibilityIdentifier(identifier)
        }
        .padding(.vertical, 8)
        .frame(minHeight: SettingsLayout.rowHeight)
    }
}
