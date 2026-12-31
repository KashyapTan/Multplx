import SwiftUI

@MainActor struct ReviewGroupsWidget: View {
    let context: WidgetContext
    private var store: ReviewGroupsStore { context.workspace.reviewGroups }

    var body: some View {
        let ready = store.groups.filter { store.displayedStatus($0)?.ready == true }.count
        let offline = context.stale || store.storageKey == nil
        let summary = store.damaged ? "Unavailable" : (offline ? "Offline" : "\(ready) of \(store.groups.count) ready")
        Group {
            if context.collapsed {
                let compact = context.size.width < 68 && !offline && !store.damaged
                Text(compact ? "\(ready)/\(store.groups.count)" : summary)
                    .lineLimit(1)
                    .help("Review groups, \(summary)")
                    .accessibilityLabel("Review groups, \(summary)")
            } else if store.damaged {
                Text("Saved groups unavailable. Normal result alerts are on.")
            } else if offline {
                Text("Reconnect to check results.").foregroundStyle(.secondary)
            } else {
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if store.groups.isEmpty {
                            Text("Get one alert when all results arrive.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(store.groups) { group in
                            groupRow(group, progress: store.displayedStatus(group))
                        }
                        Button { inspect(nil) } label: {
                            HStack(spacing: 5) {
                                WidgetSymbol(.plus, label: "Create a review group")
                                Text("New group")
                            }.frame(minHeight: 22)
                        }
                        .help("Select tasks to review together")
                        .accessibilityLabel("Create a review group")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .widgetCount(offline || store.damaged || store.groups.count < 2 ? 0 : store.groups.count, label: "Review groups")
    }

    @ViewBuilder private func groupRow(_ group: ReviewGroup, progress: ReviewProgress?) -> some View {
        let tasks = names(group)
        let action = progress?.previewAction ?? "Checking results…"
        let ready = progress?.ready == true
        let comparison = context.size.width >= 400 && context.size.height >= 180 && progress != nil
        Button { inspect(group) } label: {
            VStack(alignment: .leading, spacing: 6) {
                if !comparison {
                    Text(verbatim: tasks).fontWeight(.medium).lineLimit(2)
                }
                HStack(spacing: 6) {
                    WidgetSymbol(ready ? .review : (progress?.unavailable == true ? .warning : .pending), label: action)
                    Text(action).font(.astra(.callout))
                }
                .padding(.horizontal, ready ? 8 : 0)
                .frame(minHeight: 26)
                .background(.primary.opacity(ready ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 6))
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .help("Open review group \(group.code) to compare results or change tasks")
        .accessibilityLabel(Text(verbatim: "Review group \(group.code), \(tasks)"))
        .accessibilityValue(Text(verbatim: action))
        .accessibilityHint("Compare results and edit this group")
        if comparison, let progress {
            ReviewComparison(workspace: context.workspace, group: group, progress: progress, preview: true)
        }
    }

    private func names(_ group: ReviewGroup) -> String {
        guard let current = context.workspace.host.snapshot else { return "Review group" }
        return group.pins.map { $0.match(in: current)?.name ?? $0.taskID }.formatted(.list(type: .and))
    }

    private func inspect(_ group: ReviewGroup?) {
        guard let key = store.storageKey else { return }
        let workspace = context.workspace
        context.showInspector { close in
            ReviewInspector(workspace: workspace, key: key, group: group, close: close)
                .id(group?.id.uuidString ?? key)
        }
    }
}

@MainActor struct ReviewInspector: View {
    let workspace: Workspace
    let key: String
    let group: ReviewGroup?
    let close: () -> Void
    var noticeRoute: String? = nil
    @State private var editing = false
    @State private var selection = Set<ReviewPin>()
    @State private var problem = false
    @State private var updating = false
    @State private var search = ""
    private var store: ReviewGroupsStore { workspace.reviewGroups }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(group.map { "Review group " + $0.code } ?? "New review group").font(.astra(.headline))
                Spacer()
                AstraIconButton("Close review group", icon: "x", action: close)
            }
            AstraScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if store.storageKey != key || !store.isEnabled || !workspace.store.hasLiveProjection {
                        Text("Reconnect to the original workspace.")
                    } else if let snapshot = workspace.host.snapshot {
                        if let group, !store.groups.contains(where: { $0.id == group.id && $0.pins == group.pins }) {
                            changed
                        } else if let group, let noticeRoute, store.status(group) != nil,
                                  store.destination(for: noticeRoute)?.id != group.id {
                            changed
                        } else if let group, !editing {
                            if let progress = store.displayedStatus(group) {
                                Text(progress.label).fontWeight(.semibold)
                                ReviewComparison(workspace: workspace, group: group, progress: progress, preview: false)
                                Text("Delivery is recorded per task. Test the results together to check integration.")
                                    .foregroundStyle(.secondary)
                            } else { Text("Checking deliveries…") }
                            Divider()
                            HStack(spacing: 8) {
                                Button("Change tasks") {
                                    selection = Set(group.pins)
                                    editing = true
                                }
                                AstraIconButton("Refresh group delivery status", icon: "refresh") { store.refresh() }
                                AstraIconButton("Open Inbox", icon: "inbox") { close(); workspace.showInbox() }
                            }
                            Button("Remove group", role: .destructive) {
                                guard !workspace.store.isStale else { updating = true; return }
                                store.remove(group)
                                close()
                            }
                                .help("Remove the group and keep its tasks")
                                .accessibilityLabel("Remove review group \(group.code)")
                        } else {
                            picker(snapshot)
                        }
                        if updating { Text("Activity is updating. Review the group and try again.") }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .astraButtonStyle(.bordered)
        .padding()
    }

    private var changed: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("This group or its delivered results changed. Check the originals in Inbox.")
            Button("Open Inbox") {
                close()
                if !workspace.inbox.route(noticeRoute, in: workspace) { workspace.showInbox() }
            }
        }
    }

    @ViewBuilder private func picker(_ snapshot: NativeHostSnapshot) -> some View {
        let reserved = Set(store.groups.filter { $0.id != group?.id }.flatMap(\.pins).map(\.conversationID))
        let options = snapshot.agents.filter { ReviewMember.selectable($0, in: snapshot) && !reserved.contains($0.id) }
        let valid = selection.intersection(options.map { ReviewPin($0.target) })
        HStack(spacing: 6) {
            Text("Select at least two tasks.")
            AstraInfoButton("About review groups",
                            detail: "Each task can be in one group. Questions, approvals and failures stay separate.")
        }
        if valid != selection || problem {
            Text("The selection changed. Check the current revisions and select again.")
        }
        if valid != selection {
            Button("Remove unavailable selections") { selection = valid }
        }
        Button("Save group (\(valid.count))") {
            guard !workspace.store.isStale else { updating = true; return }
            updating = false
            let selected = options.map { ReviewPin($0.target) }.filter(valid.contains)
            if store.save(selected, replacing: group, in: key) { close() }
            else { problem = true }
        }.disabled(valid.count < 2 || valid != selection)
        TextField("Find a task", text: $search).astraCompactField()
        if options.count < 2 { Text("Two available tasks are needed.").foregroundStyle(.secondary) }
        ForEach(options.filter {
            search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
                || $0.target.taskID.localizedCaseInsensitiveContains(search)
        }) { agent in
            let pin = ReviewPin(agent.target)
            Toggle(isOn: Binding(get: { selection.contains(pin) }, set: { active in
                if active { selection.insert(pin) } else { selection.remove(pin) }
                problem = false
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: agent.name)
                    Text(verbatim: "\(agent.id) · r\(pin.revision) · \(agent.portfolioLabel)").foregroundStyle(.secondary)
                }
            }.toggleStyle(.checkbox).astraControlHover()
            .help(selection.contains(pin) ? "Remove this task from the selection" : "Select this task for review")
            .accessibilityLabel(Text(verbatim: "\(agent.name), \(agent.id), revision \(pin.revision), \(agent.portfolioLabel)"))
        }
    }
}

@MainActor private struct ReviewComparison: View {
    let workspace: Workspace
    let group: ReviewGroup
    let progress: ReviewProgress
    let preview: Bool

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 182), spacing: 12, alignment: .topLeading)], spacing: 12) {
            ForEach(Array(group.pins.enumerated()), id: \.element) { index, pin in
                let member = progress.members[index]
                let agent = workspace.host.snapshot.flatMap { pin.match(in: $0) }
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: agent?.name ?? pin.taskID).fontWeight(.semibold)
                    if !preview {
                        Text(verbatim: "\(pin.conversationID) · r\(pin.revision)").foregroundStyle(.secondary)
                    }
                    if !preview || !member.ready { Text(member.status) }
                    if let result = member.result {
                        Text(verbatim: result.text).lineLimit(preview ? 3 : nil).textSelection(.enabled)
                        if !preview {
                            Text(result.read ? "Read" : "Unread").foregroundStyle(.secondary)
                            Text(verbatim: result.evidenceID ?? "").textSelection(.enabled)
                                .font(.astra(.caption)).foregroundStyle(.secondary)
                        }
                    }
                    if let agent {
                        Button("Open original") {
                            guard workspace.host.isReady, !workspace.store.isStale,
                                  workspace.host.snapshot?.agents.contains(where: { $0.target == agent.target }) == true
                            else { return }
                            _ = workspace.showAgent(agent.target)
                        }
                        .help(Text(verbatim: "Open \(agent.name), revision \(pin.revision)"))
                        .accessibilityLabel("Open original task for \(agent.name), revision \(pin.revision)")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
