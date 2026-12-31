import ScrollChrome
import SwiftUI

extension WidgetExtensionItem {
    var settingsIssue: String? {
        guard state == "failed" else { return nil }
        return active == nil ? "Failed" : "Update failed"
    }

    var canRollBack: Bool { previous != nil && state != "staging" && state != "pending" }

    func needsProject(_ projects: [NativeProject], bindingMissing: Bool = false) -> Bool {
        enabled && active?.manifest.permissions.contains("git.changes") == true &&
            (bindingMissing || !grants.contains("git.changes") || !projects.contains(where: { $0.id == projectID }))
    }
}

struct WidgetExtensionSettings: View {
    let item: WidgetExtensionItem
    let workspace: Workspace
    let entry: WidgetBoardEntry?
    let update: (WidgetBoardEntry, Bool) -> Void
    let forget: () -> Void
    let enlarge: () -> Void

    @Environment(\.openWindow) private var open
    @State private var presented = false
    @State private var chatUnavailable = false

    private var registry: WidgetExtensionRegistry { workspace.widgets.extensions }
    private var ready: Bool { registry.catalogLoaded && !registry.busy.contains(item.id) }

    var body: some View {
        let reason = item.enabled ? registry.data.problem(for: item) : nil
        let issue = chatUnavailable && reason != nil ? "Chat isn’t ready for a new draft." : reason ?? item.settingsIssue
        WidgetSettingsRow(
            title: item.name, help: "Turn this widget on or off in all its locations.", identifier: item.id,
            enabled: Binding(get: { item.enabled && item.active != nil }, set: { perform($0 ? .enable : .disable) }),
            available: ready && item.active != nil, issue: issue, custom: true,
            getHelp: reason == nil ? nil : { chatUnavailable = !workspace.prepareWidgetHelp(item) }
        ) {
            AstraIcon("widget-custom", size: 19)
        } options: {
            Button { presented.toggle() } label: { WidgetLayoutLabel() }
                .astraButtonStyle(.plain)
                .focusable().astraKeyboardFocus()
                .disabled(!ready)
                .help("Choose locations and manage " + item.name)
                .accessibilityLabel(Text(verbatim: "Manage " + item.name))
                .accessibilityHint("Choose locations, adjust layout or restore this widget.")
                .accessibilityIdentifier("widget-details-" + item.id)
                .astraPopover(isPresented: $presented) {
                    WidgetSettingsPanel(item: item, workspace: workspace, entry: entry,
                                        choose: choose, update: update, perform: perform,
                                        enlarge: enlarge, dismiss: { presented = false })
                        .id(item.revision)
                }
        }
        .onChange(of: reason) { chatUnavailable = false }
        .onChange(of: item) { presented = false; chatUnavailable = false }
        .onChange(of: registry.binding) { presented = false }
        .onChange(of: ready) { if !ready { presented = false } }
    }

    private func choose(_ location: WidgetLocation) {
        presented = false
        if location == .widget { perform(item.onBoard(!item.placements.contains("widget"))) }
        else if let placement = location.placement {
            workspace.selectWidgetPlacement(placement, for: item, open: open)
        }
    }

    private func perform(_ action: WidgetExtensionAction) {
        presented = false
        guard let binding = registry.binding, ready else { return }
        Task {
            guard registry.binding == binding, registry.catalogLoaded else { return }
            let confirmed = await registry.perform(action, on: item)
            if action == .remove, confirmed, registry.binding == binding, registry.catalogLoaded,
               !registry.items.contains(where: { $0.id == item.id }) { forget() }
        }
    }
}

private struct WidgetSettingsPanel: View {
    let item: WidgetExtensionItem
    let workspace: Workspace
    let entry: WidgetBoardEntry?
    let choose: (WidgetLocation) -> Void
    let update: (WidgetBoardEntry, Bool) -> Void
    let perform: (WidgetExtensionAction) -> Void
    let enlarge: () -> Void
    let dismiss: () -> Void

    private enum Page { case locations, manage, remove, rollback }
    @State private var page = Page.locations

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            switch page {
            case .locations:
                if WidgetLocation.supported(by: item).isEmpty { management }
                else { WidgetLocationList(item: item, choose: choose) { page = .manage } }
            case .manage:
                WidgetMenuButton(label: "Locations", icon: "chevron-left", hint: "Back to locations",
                                 id: "widget-back-" + item.id) { page = .locations }
                Divider().padding(.vertical, 5)
                management
            case .remove:
                confirmation("Remove " + item.name + "?", detail: "All versions and saved data will be deleted. This can’t be undone.",
                             button: "Remove widget", id: "remove", action: .remove)
            case .rollback:
                confirmation("Restore the previous version?", detail: "Your saved data stays in place.",
                             button: "Restore", id: "rollback", action: .rollback)
            }
        }
        .font(SettingsLayout.secondaryFont)
        .foregroundStyle(AstraStyle.text)
        .padding(7)
        // The native popover can keep its left edge when switching pages.
        // Reserve the Manage width before it chooses a position on screen.
        .frame(width: 264)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: item.name))
        .accessibilityIdentifier("widget-settings-" + item.id)
    }

    @ViewBuilder private var management: some View {
        if let failure = item.error, !failure.isEmpty {
            Text(verbatim: failure).lineLimit(3).padding(9).help(Text(verbatim: failure))
        }
        if item.mounted(on: "expanded") {
            WidgetMenuButton(label: "Settings preview", icon: "maximize", hint: "Open a large view in Settings.",
                             id: "widget-preview-" + item.id) {
                dismiss()
                enlarge()
            }
        }
        if let entry { arrangement(entry) }
        if item.active != nil { recovery }
        if item.canRollBack {
            WidgetMenuButton(label: "Restore previous version", icon: "history", hint: "Keep your saved data.",
                             id: "widget-rollback-" + item.id) { page = .rollback }
        }
        WidgetMenuButton(label: "Remove widget", icon: "trash", hint: "Remove the widget and its saved data.",
                         id: "widget-remove-" + item.id) { page = .remove }
    }

    private func arrangement(_ entry: WidgetBoardEntry) -> some View {
        Group {
            WidgetMenuButton(label: entry.collapsed ? "Expand" : "Collapse", icon: "fold-vertical",
                             hint: "Change the height of the widget on Home.", id: "widget-fold-" + item.id) {
                var next = entry
                next.collapsed.toggle()
                dismiss()
                update(next, false)
            }
            WidgetMenuButton(label: entry.placement.right ? "Move to left" : "Move to right", icon: "panel-left",
                             hint: "Move to the other side of Home.", id: "widget-side-" + item.id) {
                var next = entry
                next.placement.right.toggle()
                dismiss()
                update(next, true)
            }
            WidgetMenuButton(label: "Reset position and size", icon: "reset", hint: "Restore the original layout.",
                             id: "widget-reset-" + item.id) {
                var next = entry
                next.placement = entry.initial
                dismiss()
                update(next, true)
            }
        }
    }

    @ViewBuilder private var recovery: some View {
        let projects = workspace.host.snapshot?.projects ?? []
        // Locating a moved checkout can retain its ID while invalidating the live binding.
        let missing = workspace.widgets.extensions.data.projectMissing(for: item)
        if item.needsProject(projects, bindingMissing: missing) {
            if projects.isEmpty {
                WidgetMenuButton(label: "Add a project", icon: "folder-plus", hint: "Open Projects in Settings.",
                                 id: "widget-projects-" + item.id) {
                    dismiss()
                    workspace.showApprovedSettings(.section(.projects))
                }
            } else {
                AstraMenu("Choose project", icon: "folder", style: .plain, items: projects.map { project in
                    AstraMenuItem(project.name + " · " + project.path, id: "widget-project-" + project.id) {
                        perform(.selectProject(project))
                    }
                })
                .help("Choose the project for staged change counts.")
                .accessibilityIdentifier("widget-projects-" + item.id)
            }
        }
        if item.revoked == true {
            WidgetMenuButton(label: "Restore access", icon: "retry", hint: "Restore access previously turned off.",
                             id: "widget-restore-" + item.id) { perform(.restore) }
        }
    }

    private func confirmation(_ title: String, detail: String, button: String, id: String,
                              action: WidgetExtensionAction) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).fontWeight(.semibold)
            Text(verbatim: detail).foregroundStyle(AstraStyle.muted)
            HStack {
                Spacer(minLength: 0)
                Button("Cancel") { dismiss() }
                Button(button, role: action == .remove ? .destructive : nil) { perform(action) }
                    .accessibilityIdentifier("widget-confirm-" + id + "-" + item.id)
            }
            .buttonStyle(AstraButtonStyle())
        }
        .padding(8)
    }
}
