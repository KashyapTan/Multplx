import SwiftUI

extension WidgetExtensionItem {
    var statusLabel: String {
        switch state {
        case "pending": "Review access"
        case "staging": "Checking"
        case "failed": active == nil ? "Failed" : "Update failed"
        case "rejected": active == nil ? "Rejected" : "Update rejected"
        default: !enabled ? "Off" : placements.contains("widget") ? "On graph" : "Installed"
        }
    }
}

struct WidgetExtensionSettings: View {
    let item: WidgetExtensionItem
    let workspace: Workspace
    let entry: WidgetBoardEntry?
    let update: (WidgetBoardEntry, Bool) -> Void
    let forget: () -> Void
    let enlarge: () -> Void
    @State private var details = false
    private var registry: WidgetExtensionRegistry { workspace.widgets.extensions }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AstraIcon(item.state == "pending" ? "shield-check" : "layout-grid")
                    .foregroundStyle(AstraStyle.muted)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.name).lineLimit(2).help(Text(verbatim: item.id))
                    HStack(spacing: 6) {
                        if let version = item.version { Text(verbatim: "v" + String(version)).monospacedDigit() }
                        Text(verbatim: item.statusLabel).accessibilityIdentifier("widget-status-" + item.id)
                    }
                    .font(.astra(.caption, weight: .medium)).foregroundStyle(AstraStyle.muted)
                }
                Spacer(minLength: 0)
                if registry.busy.contains(item.id) {
                    ProgressView().controlSize(.small)
                } else if item.active != nil {
                    Toggle(item.name, isOn: Binding(get: { item.enabled }, set: { perform($0 ? .enable : .disable) }))
                        .labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel(Text(verbatim: item.name))
                        .accessibilityIdentifier("widget-enable-extension." + item.id)
                        .disabled(!registry.available)
                }
                AstraIconButton("Manage " + item.name, icon: details ? "chevron-up" : "chevron-down",
                                selected: details) { details.toggle() }
                    .accessibilityValue(details ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("widget-details-" + item.id)
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            if details {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: item.id).foregroundStyle(AstraStyle.muted).textSelection(.enabled)
                    if let error = item.error, !error.isEmpty {
                        Text(verbatim: error).fixedSize(horizontal: false, vertical: true)
                    }
                    if item.state == "pending", let candidate = item.candidate {
                        WidgetCandidateReview(item: item, release: candidate, registry: registry,
                                              projects: projects, perform: perform)
                    }
                    if item.active != nil {
                        placements
                        access
                    }
                    WidgetRevisionControls(item: item, perform: perform)
                }
                // Replace every permission and deletion confirmation on any
                // change to the reviewed revision, even for the same slug.
                .id(item.revision)
                .font(SettingsLayout.secondaryFont)
                .buttonStyle(AstraButtonStyle())
                .padding(.bottom, 16)
                .disabled(!registry.available || registry.busy.contains(item.id))
            }
        }
    }

    private var projects: [NativeProject] { workspace.host.snapshot?.projects ?? [] }

    private var placements: some View {
        HStack(spacing: 8) {
            if item.surfaces.contains("widget") {
                let shown = item.placements.contains("widget")
                Button(shown ? "Hide on graph" : "Show on graph") { perform(item.onBoard(!shown)) }
                    .accessibilityIdentifier("widget-graph-" + item.id)
                if let entry {
                    AstraMenu("Arrange " + item.name, icon: "more-horizontal", style: .iconOnly, items: [
                        AstraMenuItem(entry.collapsed ? "Expand" : "Collapse") {
                            var next = entry
                            next.collapsed.toggle()
                            update(next, false)
                        },
                        AstraMenuItem(entry.placement.right ? "Move to left" : "Move to right") {
                            var next = entry
                            next.placement.right.toggle()
                            update(next, true)
                        },
                        AstraMenuItem("Reset position and size") {
                            var next = entry
                            next.placement = entry.initial
                            update(next, true)
                        }
                    ])
                }
            }
            if item.mounted(on: "expanded") {
                AstraIconButton("Enlarge " + item.name, icon: "maximize", action: enlarge)
            }
            WidgetPlacementMenu(item: item, workspace: workspace)
        }
    }

    @ViewBuilder private var access: some View {
        if let manifest = item.active?.manifest, !manifest.permissions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Current access").fontWeight(.medium)
                ForEach(manifest.permissions, id: \.self) { permission in
                    let granted = item.grants.contains(permission)
                    HStack(alignment: .top, spacing: 8) {
                        AstraIcon(granted ? "check" : "minus", size: 14)
                            .accessibilityHidden(false).accessibilityLabel(granted ? "Granted" : "Revoked")
                        WidgetPermissionLabel(permission: permission, manifest: manifest)
                    }
                    if permission == "jira.assigned", granted {
                        Text("If the Jira connection changes, revoke and restore access.")
                            .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    if permission == "git.changes", let id = item.projectID,
                       let project = projects.first(where: { $0.id == id }) {
                        Text(verbatim: project.name).foregroundStyle(AstraStyle.muted)
                    }
                }
                if let release = item.restorableRelease {
                    AstraDisclosure("Restore access", toggleIdentifier: "widget-restore-" + item.id) {
                        WidgetCandidateReview(item: item, release: release, registry: registry,
                                              projects: projects, perform: perform)
                    }
                }
                if item.grants.contains(where: { $0 != "storage" }) {
                    Button("Revoke access") { perform(.revoke) }
                        .help("Remove all access except this widget’s private storage.")
                }
            }
        }
    }

    private func perform(_ action: WidgetExtensionAction) {
        let home = workspace.host.snapshot?.homeID
        Task {
            let confirmed = await registry.perform(action, on: item)
            if action == .remove, confirmed, registry.available, registry.catalogLoaded,
               home == workspace.host.snapshot?.homeID,
               !registry.items.contains(where: { $0.id == item.id }) { forget() }
        }
    }
}

private struct WidgetRevisionControls: View {
    let item: WidgetExtensionItem
    let perform: (WidgetExtensionAction) -> Void
    @State private var removing = false
    @State private var deleteData = false

    var body: some View {
        Divider()
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Share source with other sessions", isOn: Binding(
                get: { item.shared }, set: { perform(.share($0)) }
            ))
            .toggleStyle(.checkbox)
            Text("Agents in every session can read and edit this code. Their updates can access saved widget data.")
                .foregroundStyle(AstraStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        if removing {
            Text("Removing this widget deletes all versions and saved data. This can’t be undone.")
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Delete saved data", isOn: $deleteData).toggleStyle(.checkbox)
                .accessibilityIdentifier("widget-delete-data-" + item.id)
            HStack {
                Button("Cancel") {
                    removing = false
                    deleteData = false
                }
                Button("Remove widget", role: .destructive) { perform(.remove) }
                    .disabled(!deleteData).accessibilityIdentifier("widget-confirm-remove-" + item.id)
            }
        } else {
            HStack(spacing: 10) {
                if let previous = item.previous, !["staging", "pending"].contains(item.state) {
                    Button("Roll back to v" + String(previous)) { perform(.rollback) }
                        .help("Check the earlier version before switching. Saved data stays in place.")
                }
                Spacer(minLength: 0)
                AstraIconButton("Remove widget", icon: "trash", role: .destructive) { removing = true }
                    .accessibilityIdentifier("widget-remove-" + item.id)
            }
        }
    }
}
