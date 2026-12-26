import SwiftUI

extension LibrarySettings {
    var review: some View {
        let entries = model.review
        let common = model.commonAccess
        let conflicts = model.conflicts
        return ScrollViewReader { reader in
            VStack(alignment: .leading, spacing: 12) {
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        heldItems
                        ForEach(entries, id: \.item.id) { item, choice in
                            reviewCard(item, choice: choice, shared: common != nil, conflict: conflicts[item.id])
                                .id(item.id)
                        }
                    }.scrollTargetLayout().font(.astra(.callout)).padding(.trailing, 4)
                }.scrollPosition(id: Binding(get: { model.reviewAnchor }, set: { model.reviewAnchor = $0 }))
                if !model.held.isEmpty { Text("\(model.held.count) set aside. Only reviewed tools will be saved.").font(.astra(.callout)) }
                if let common {
                    AstraDisclosure(common.accessSummary) {
                        accessDetails(common)
                    }.accessibilityIdentifier("library-common-access")
                }
                if !entries.isEmpty {
                    LibraryReviewAccess(model: model, entries: entries)
                }
                if let issue = model.selectionLimit {
                    Text(issue).font(.astra(.callout))
                } else if let first = entries.first(where: { conflicts[$0.item.id] != nil }) {
                    Button("Resolve conflict for \(first.item.name)") {
                        reader.scrollTo(first.item.id, anchor: .top)
                    }.buttonStyle(.link)
                } else if let pending = model.pendingApproval {
                    Button("Review permissions for \(pending.name)") {
                        reader.scrollTo(pending.id, anchor: .bottom)
                    }.buttonStyle(.link)
                }
                Divider()
                HStack {
                    Spacer()
                    Button("Cancel") { model.back() }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("library-cancel")
                    Button(!model.held.isEmpty ? "Apply \(entries.count)" : "Apply") {
                        Task { await model.apply(host: host) }
                    }.buttonStyle(AstraButtonStyle(primary: true)).disabled(!connected || !model.canApply)
                        .accessibilityIdentifier("library-apply")
                }
            }
        }.disabled(!editable)
    }

    private func reviewCard(_ item: LibraryItem, choice: LibraryChoice, shared: Bool, conflict: String?) -> some View {
        let identity = model.index.controlIdentity(item, projectID: model.projectID)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                LibraryToolMark(item: item)
                Text(verbatim: item.name).font(SettingsLayout.rowFont).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                LibrarySource(item: item)
            }
            if let conflict {
                Text(verbatim: conflict).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
            }
            if model.projectID != nil || item.projectID != nil || !choice.enabled {
                Text(scope(item) + (choice.enabled ? "" : " · Keep off")).foregroundStyle(AstraStyle.muted)
            }
            if let native = item.native {
                if let notice = item.replacementNotice(choice, project: model.projectID) {
                    Text(verbatim: notice)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("library-replacement-" + identity.suffix)
                }
                if native.excludable == true {
                    Toggle("Exclude on future turns for the selected agents", isOn: Binding(
                        get: { model.exclusions.contains(item.id) },
                        set: { if $0 { model.exclusions.insert(item.id) } else { model.exclusions.remove(item.id) } }
                    )).toggleStyle(.checkbox).accessibilityIdentifier("library-exclude-" + identity.suffix)
                }
            }
            if let audience = model.selected[item.id] {
                let menus = LibraryMenus(audience: audience, item: item) { model.customize($0, item: item) }
                if choice.providers.isEmpty || choice.roles.isEmpty {
                    menus
                } else if !shared {
                    AstraDisclosure(choice.accessSummary, isExpanded: model.disclosure(item.id, review: true)) {
                        accessDetails(choice)
                        LibraryRecipient(item: item, model: model, agents: host.snapshot?.agents ?? [])
                        if model.selected.count > 1 { menus }
                    }
                }
                AstraDisclosure("Details") {
                    if shared {
                        LibraryRecipient(item: item, model: model, agents: host.snapshot?.agents ?? [])
                        menus
                    }
                    LibraryDetails(item: item)
                }.accessibilityIdentifier("library-review-details-" + identity.suffix)
            }
            if choice.enabled && item.kind == "mcp" && item.native == nil {
                serverOptions(item, identity: identity)
            }
            Divider()
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain).accessibilityLabel(Text(verbatim: identity.label))
    }

    @ViewBuilder private func serverOptions(_ item: LibraryItem, identity: LibraryIndex.ControlIdentity) -> some View {
        if item.savedEnabled && (!item.environment.isEmpty || item.serviceAuth == "connected") {
            Text("Applying changes clears this server’s saved credentials and file links. Original files stay on your Mac.")
                .foregroundStyle(AstraStyle.muted)
        }
        if let path = item.envFile {
            LibraryFileApproval(item: item, path: path, model: model)
        }
        if item.requiresApproval {
            Toggle(item.approvalLabel, isOn: Binding(
                get: { model.approvals.contains(item.id) },
                set: { if $0 { model.approvals.insert(item.id) } else { model.approvals.remove(item.id) } }
            )).toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library-environment-" + identity.suffix)
            if !item.environment.isEmpty {
                Text("After saving, enter missing values or link a file for each one.")
                    .foregroundStyle(AstraStyle.muted)
            }
        }
        if item.allowsAutostart {
            Toggle("Start now and when Multplx opens", isOn: Binding(
                get: { model.startup.contains(item.id) },
                set: { if $0 { model.startup.insert(item.id) } else { model.startup.remove(item.id) } }
            )).toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
                .help("Leave off to start only when an agent needs the server")
                .accessibilityLabel("Start \(identity.label) now and when Multplx opens")
                .accessibilityIdentifier("library-autostart-" + identity.suffix)
            Text("Runs as you. Leave off to start on demand.")
                .foregroundStyle(AstraStyle.muted)
        } else if item.isLocal {
            Text("Runs as you on demand.").foregroundStyle(AstraStyle.muted)
        }
    }

    @ViewBuilder private func accessDetails(_ choice: LibraryChoice) -> some View {
        Text("For \(LibraryAudience.names(choice.providers))").fontWeight(.medium)
        Text(LibraryAudience.names(choice.roles)).foregroundStyle(AstraStyle.muted)
    }

    func removal(_ items: [LibraryItem]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove these assignments from Multplx? Original files, provider integrations and CLI settings stay in place.")
            if items.contains(where: { $0.source == "multplx" }) {
                Text("This also deletes the selected servers created in this workspace.")
            }
            if items.contains(where: { !$0.environment.isEmpty || $0.serviceAuth == "connected" }) {
                Text("Multplx clears saved server credentials and file links.").foregroundStyle(AstraStyle.muted)
            }
            if model.projectID != nil && items.contains(where: { $0.native != nil }) {
                Text("Removing a project override restores the workspace assignment.")
            }
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { item in
                        Text("\(item.name) · \(item.originLabel) · \(scope(item))")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { model.back() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("library-cancel")
                Spacer()
                Button("Remove", role: .destructive) { Task { await model.remove(host: host) } }
                    .buttonStyle(AstraButtonStyle(primary: true)).accessibilityIdentifier("library-confirm-remove")
                    .disabled(!connected || model.scanning)
            }
        }.padding(14).astraCard().disabled(!editable)
    }
}

/// The displayed value is computed from the actual choices (including
/// saved assignments), never the default audience for newly selected tools.
private struct LibraryReviewAccess: View {
    let model: LibraryModel
    let entries: [(item: LibraryItem, choice: LibraryChoice)]

    var body: some View {
        VStack(spacing: 8) {
            menu("Destination", id: "destinations", options: LibraryAudience.providers,
                 all: "All compatible", field: \.destinations, values: entries.map(\.choice.providers))
            Divider()
            menu("Roles", id: "roles", options: LibraryAudience.roles,
                 all: "All roles", field: \.recipients, values: entries.map(\.choice.roles))
        }
    }

    private func menu(_ title: String, id: String, options: [String], all: String,
                      field: WritableKeyPath<LibraryAudience, Set<String>>, values: [[String]]) -> some View {
        let first = values.first ?? []
        let mixed = values.contains { $0 != first }
        let common = values.dropFirst().reduce(Set(first)) { $0.intersection($1) }
        let summary = mixed ? "Mixed" : first == options ? all :
            first.isEmpty ? "Choose…" : first.count == 1 ? LibraryAudience.names(first) : "\(first.count) selected"
        return HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 0)
            Menu {
                Button(all) { set(field, to: Set(options)) }
                Divider()
                ForEach(options, id: \.self) { key in
                    Toggle(LibraryAudience.label(key), isOn: Binding(get: { common.contains(key) }, set: { checked in
                        for (item, _) in entries {
                            guard var audience = model.selected[item.id] else { continue }
                            if checked { audience[keyPath: field].insert(key) }
                            else { audience[keyPath: field].remove(key) }
                            model.customize(audience, item: item)
                        }
                    }))
                }
            } label: {
                HStack(spacing: 8) {
                    Text(verbatim: summary).lineLimit(1)
                    AstraIcon("chevron-down", size: 12).accessibilityHidden(true)
                }
            }
            .menuStyle(.button).buttonStyle(AstraButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .font(SettingsLayout.secondaryFont)
            .accessibilityLabel(title)
            .accessibilityValue(summary)
            .accessibilityIdentifier("library-" + id)
        }
        .frame(minHeight: 34)
    }

    private func set(_ field: WritableKeyPath<LibraryAudience, Set<String>>, to values: Set<String>) {
        for (item, _) in entries {
            guard var audience = model.selected[item.id] else { continue }
            audience[keyPath: field] = values
            model.customize(audience, item: item)
        }
    }
}
