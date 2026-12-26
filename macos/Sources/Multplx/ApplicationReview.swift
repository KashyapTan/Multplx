import SwiftUI

struct ApplicationReview: View {
    let model: ApplicationPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let state = model.state, let host = model.host {
                let workers = state.values["application.worker_access"] == .boolean(true)
                access("Worker access", detail: "Let workers change ordinary preferences. Sensitive changes require your review in Inbox. Turning this off also stops new server proposals and cancels pending worker requests.",
                       key: "application.worker_access", identifier: "settings-worker-access", state: state)
                    .settingsTarget("preferences.workers")
                Divider()
                access("Worker MCP proposals",
                       detail: "Workers can suggest new servers. Review each request in Inbox. Listing tools can start an approved local command. Turning this off cancels pending worker server requests.",
                       key: "application.worker_mcp_proposals", identifier: "settings-worker-mcp-proposals", state: state,
                       blocked: !workers, reason: workers ? nil : "Turn on Worker access first.")
                    .settingsTarget("preferences.proposals")
                Divider()
                access("Command line access", detail: "Let a paired local CLI inspect settings and request changes. Review each change in Inbox. Shell permissions stay unchanged.",
                       key: "application.cli_access", identifier: "settings-cli-access", state: state)
                    .settingsTarget("preferences.cli")
                if state.values["application.cli_access"] == .boolean(true) {
                    ApplicationCLISettings(host: host).padding(.bottom, 14)
                        .settingsTarget("preferences.pair")
                }
            }
            if model.state == nil || model.issue != nil || model.host?.hasLiveSnapshot != true {
                HStack {
                    Text(verbatim: model.issue ?? (model.host?.hasLiveSnapshot != true
                        ? "Reconnect to manage worker access." : model.busy
                        ? "Loading access settings…" : "Access settings unavailable. Refresh to retry."))
                        .font(SettingsLayout.secondaryFont).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if model.state == nil {
                        AstraRefreshIndicator(refreshing: model.busy, label: "Syncing changes")
                        AstraIconButton("Refresh changes", icon: "refresh") { model.refresh() }
                            .disabled(model.busy || !model.available || model.host?.hasLiveSnapshot != true)
                            .settingsTarget("preferences.refresh")
                    }
                }.frame(minHeight: SettingsLayout.rowHeight)
            }
        }
        .font(SettingsLayout.rowFont)
    }

    private func access(_ title: String, detail: String, key: String, identifier: String,
                        state: ApplicationState, blocked: Bool = false, reason: String? = nil) -> some View {
        let value = state.values[key]
        let known = value == .boolean(true) || value == .boolean(false)
        return PreferenceSwitch(title: title, detail: detail, identifier: identifier,
                                isOn: Binding(get: { value == .boolean(true) }, set: { model.access(key, enabled: $0) }),
                                blocked: blocked || !known || !model.canSubmit,
                                reason: known ? reason : "Unavailable. Refresh to retry.")
    }
}

struct ApplicationChanges: View {
    let model: ApplicationPreferences
    @Environment(\.settingsReveal) private var reveal
    @State private var showHistory = false

    var body: some View {
        if let state = model.state {
            let firstUndoable = state.history.first { $0.undoable }?.id
            HStack(alignment: .top) {
                VStack(alignment: .leading) {
                    if state.history.isEmpty {
                        Text("No preference changes yet.").foregroundStyle(AstraStyle.muted)
                    } else {
                        AstraDisclosure("Change history", isExpanded: $showHistory) {
                            ForEach(state.history) { entry in
                                Divider()
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: entry.operation == "set" ? "Preferences" :
                                            entry.operation.replacingOccurrences(of: "_", with: " ").capitalized)
                                        let date = Date(timeIntervalSince1970: Double(entry.timeMS) / 1000)
                                        Text(verbatim: entry.actor + " · " + entry.status + " · " + date.formatted())
                                            .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                                        if let after = entry.after, !after.isEmpty {
                                            ApplicationFields(fields: after, previous: entry.before ?? [:])
                                        }
                                    }
                                    Spacer()
                                    if entry.undoable {
                                        Button("Undo") { model.undo(entry) }
                                            .disabled(!model.canSubmit)
                                            .accessibilityIdentifier("settings-undo-change")
                                            .settingsTarget("preferences.undo", when: entry.id == firstUndoable)
                                    }
                                }
                            }
                        }.accessibilityIdentifier("settings-change-history")
                    }
                }
                .settingsTarget("preferences.history")
                .onChange(of: reveal, initial: true) { _, request in
                    if request?.target == "preferences.undo" { showHistory = true }
                }
                Spacer(minLength: 6)
                AstraRefreshIndicator(refreshing: model.busy, label: "Syncing changes")
                AstraIconButton("Refresh changes", icon: "refresh") { model.refresh() }
                    .disabled(model.busy || !model.available || model.host?.hasLiveSnapshot != true)
                    .settingsTarget("preferences.refresh")
            }
            .font(SettingsLayout.rowFont)
            .padding(.vertical, 14)
                .frame(minHeight: SettingsLayout.rowHeight)
        }
    }
}

/// Only mounted inside the Inbox detail for this exact application event.
/// Pin the reviewed account and arguments until the user collapses the row.
struct ApplicationProposalReview: View {
    let model: ApplicationPreferences
    let proposal: ApplicationState.Proposal
    let validation: String?
    let validate: (Bool) -> Bool
    let completion: (ApplicationHandoff?, String?) -> Void
    @State private var reviewed: ApplicationHandoff?
    @State private var original: ApplicationState.Proposal?
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if proposal.operation == "set" {
                ForEach(proposal.arguments.keys.sorted(), id: \.self) { key in
                    if let detail = model.reviewDetail(for: key) {
                        Text(verbatim: detail).font(.astra(.callout))
                    }
                }
            }
            let tools = ReviewedTool.validated(proposal)
            let missingReview = proposal.needsToolReview && tools == nil
            let hiddenArguments = proposal.hasHiddenServerArguments
            if hiddenArguments {
                Text("Some server arguments are private. Decline this request and configure the server in Settings without credentials in its arguments.")
            } else if proposal.needsToolReview {
                if let tools {
                    ForEach(tools) { item in
                        ApplicationToolReview(item: item, snapshot: model.host?.snapshot)
                    }
                    if case .string(let instructions) = proposal.arguments["instructions"] {
                        Text("Replacement instructions").font(.astra(.headline))
                        Text(verbatim: instructions).textSelection(.enabled).privacySensitive()
                    }
                    AstraDisclosure("Request details") {
                        ApplicationFields(fields: proposal.arguments.filter { !["reviewed_tools", "instructions"].contains($0.key) },
                                          previous: [:])
                    }
                } else {
                    Text("Tool details are missing or have changed. Decline this request and ask for a new review.")
                }
            } else {
                ApplicationFields(fields: proposal.arguments, previous: model.state?.values ?? [:])
            }
            let stale = reviewed == .unavailable || reviewed != model.handoff(proposal)
            if stale {
                Text("This request is unavailable or the account has changed. Review it again or decline.")
            } else if case .githubDisconnect(let connection) = reviewed {
                Text(verbatim: "Disconnect @" + connection.identity.user.login + " on " + connection.account.registration.site.host)
                    .font(.astra(.body, weight: .medium)).privacySensitive()
            }
            if case .githubRefresh(let connection) = reviewed {
                Text(verbatim: "Refresh @" + connection.identity.user.login + " on " + connection.account.registration.site.host)
                    .font(.astra(.body, weight: .medium)).privacySensitive()
            }
            if let validation {
                Text(verbatim: validation).textSelection(.enabled).foregroundStyle(.orange)
            }
            if original != nil && original != proposal {
                Text("The proposed change has been updated. Close and reopen it to review the new details.")
            }
            HStack {
                Button("Allow once") { decide(true) }
                    .disabled(stale || missingReview || hiddenArguments || validation != nil)
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .accessibilityIdentifier("orbit-inbox-allow-change")
                Button("Decline") { decide(false) }
                    .buttonStyle(AstraButtonStyle())
                    .accessibilityIdentifier("orbit-inbox-deny-change")
                AstraRefreshIndicator(refreshing: sending, label: "Submitting…")
            }
            .disabled(!model.canSubmit || sending || original != proposal || model.unconfirmed == proposal.id)
            if model.unconfirmed == proposal.id {
                Button("Check decision") { model.refresh() }.disabled(model.busy)
            }
        }
        .font(.astra(.body))
        .onAppear {
            guard original == nil else { return }
            original = proposal
            reviewed = model.handoff(proposal)
        }
    }

    private func decide(_ allow: Bool) {
        guard !sending, original == proposal, (!allow || validation == nil), validate(allow) else {
            completion(nil, "Activity is updating. Check this request before trying again.")
            return
        }
        sending = true
        model.decide(proposal, allow: allow, reviewed: reviewed) { message in
            sending = false
            completion(allow && message == nil ? reviewed : nil, message)
        }
    }
}

/// Preserve nested argument names and array order, even for newer host actions.
/// File locations use the standard explicit path inspector and copy action.
struct ApplicationFields: View {
    let fields: ApplicationValues
    let previous: ApplicationValues

    struct Row: Equatable {
        let name, text: String
        let path: Bool
        var inspect = false
    }

    static func rows(_ value: ApplicationValue, name: String = "", previous: ApplicationValues = [:]) -> [Row] {
        switch value {
        case .object(let fields) where !fields.isEmpty:
            return fields.keys.sorted().flatMap { key -> [Row] in
                guard let field = fields[key] else { return [] }
                return rows(field, name: name.isEmpty || name == "values" ? key : name + "." + key, previous: previous)
            }
        case .list(let items) where !items.isEmpty:
            return items.enumerated().flatMap { index, item -> [Row] in
                let field = name + "[\(index)]"
                if name == "server.args", case .string(let argument) = item {
                    switch ToolArgument.requested(items, at: index) {
                    case .path(let option, let path):
                        let label = option.isEmpty ? field : field + " " + option + "="
                        return [Row(name: label, text: path, path: true)]
                    case .hidden:
                        return [Row(name: field, text: "Private value · Check the source", path: false)]
                    case .literal:
                        // A fragment, URL or package name is not a single copyable path.
                        if argument.contains("/"), !argument.hasPrefix("file://"), !argument.hasPrefix("projects/") {
                            return [Row(name: field, text: argument, path: false, inspect: true)]
                        }
                    }
                }
                return rows(item, name: field)
            }
        case .string(let text) where name == "path" || name == "server.cwd" || name == "server.command"
            || WorkspaceLocation.label(text) != text:
            return [Row(name: name, text: text, path: true)]
        default:
            func render(_ item: ApplicationValue) -> String {
                guard let data = try? JSONEncoder().encode(item) else { return "Unavailable" }
                return String(decoding: data, as: UTF8.self)
            }
            let prior = previous[name].map { render($0) + " → " } ?? ""
            return [Row(name: name, text: prior + render(value), path: false)]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(Self.rows(.object(fields), previous: previous).enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: row.name).foregroundStyle(AstraStyle.muted)
                    if row.path {
                        WorkspacePathButton(path: row.text, showsReviewButton: true)
                    } else if row.inspect {
                        AstraDisclosure("Inspect argument") {
                            Text(verbatim: row.text).textSelection(.enabled)
                        }
                    } else {
                        Text(verbatim: row.text).textSelection(.enabled)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }.font(.astra(.callout)).privacySensitive()
    }
}
