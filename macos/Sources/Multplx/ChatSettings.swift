import SwiftUI

struct FollowUpSetting: View {
    @AppStorage private var mode: String

    init(target: NativeTarget) {
        _mode = AppStorage(wrappedValue: "queue", BusyFollowUp.preferenceKey(for: target))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
            if mode == "steer" {
                Text("Steer stops this chat’s current turn before sending.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.bottom, 12)
                    .accessibilityIdentifier("settings-busy-interruption")
            }
        }
    }

    private var controls: some View {
        HStack {
            AstraIcon("clock-3").foregroundStyle(AstraStyle.muted)
            Text("When busy").fontWeight(.medium)
            AstraInfoButton("About Queue and Steer",
                            detail: "Queue waits for this turn to finish. Steer stops it before sending. Other agents keep running.")
                .accessibilityIdentifier("settings-busy-info")
            Spacer()
            HStack(spacing: 1) {
                ForEach(MacPreference.busyModes, id: \.self) { value in
                    AstraSegment(title: value.capitalized, selected: value == (mode == "steer" ? "steer" : "queue")) {
                        mode = value
                    }
                    .help(value == "steer" ? "Interrupt this chat’s turn before sending." : "Wait for this chat’s turn to finish.")
                    .accessibilityIdentifier("settings-busy-\(value)")
                }
            }
            .padding(3).astraCard(radius: 11)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Queue or Steer")
        }.padding(.horizontal, 14).frame(minHeight: 52)
    }
}

struct ChatSettings: View {
    let host: NativeHostStore
    let target: NativeTarget?
    var gitHubConnected = false
    let navigate: (SetupSection) -> Void
    @State private var editor: AgentSettings?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let snapshot = host.snapshot, let agent = snapshot.settingsAgent(target) {
                let review = AgentSettings(agent: agent, snapshot: snapshot)
                let access = ChatPermissionDraft(review)
                let account = ProviderAccount(review.provider)
                HStack {
                    Text(verbatim: review.name).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if account.status == .connected, host.hasLiveSnapshot {
                        Text(verbatim: account.display).font(.callout).foregroundStyle(AstraStyle.muted)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if !host.hasLiveSnapshot {
                    Text(host.problem?.message ?? "Read-only · last known state").textSelection(.enabled)
                }
                VStack(spacing: 0) {
                    setting("Model", icon: "coding-agent", value: review.choice?.model ?? "Choose model", id: "model", review: review)
                    Divider().padding(.leading, 14)
                    let effort = review.choice?.effort ?? "default"
                    let levels = review.provider.flatMap { review.choice?.efforts(in: $0) } ?? []
                    let supported = !levels.isEmpty && review.preferences != nil
                    setting("Reasoning effort", icon: "sliders-horizontal",
                            value: supported || effort != "default" ? ModelChoice.effortName(effort) : "Unavailable",
                            id: "effort", review: review, available: supported)
                    if let choice = review.choice, let controls = review.provider?.controls[choice.model] {
                        ForEach(controls) { control in
                            Divider().padding(.leading, 14)
                            setting(control.name, icon: "sliders-horizontal",
                                    value: choice.options?[control.id].map(control.title) ?? control.defaultLabel,
                                    id: "option-" + control.id, review: review, available: !control.values.isEmpty)
                        }
                    }
                    Divider().padding(.leading, 14)
                    setting("Permissions", icon: "shield-check", value: review.permission?.title ?? "Unavailable",
                            id: "permissions", review: review,
                            available: review.availablePermissions.count > 1 || access.canLimitWorkers)
                    if let summary = access.workerSummary {
                        Text(verbatim: summary).font(.callout).foregroundStyle(AstraStyle.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.bottom, 12)
                            .accessibilityIdentifier("chat-worker-access")
                    }
                    Divider().padding(.leading, 14)
                    FollowUpSetting(target: review.id).id(review.id).disabled(!host.isReady || agent.archived)
                }.astraCard()
                if let reason = review.restriction ?? review.catalogWarning ?? review.permissionNotice {
                    Text(verbatim: reason).textSelection(.enabled).foregroundStyle(AstraStyle.muted)
                }
                if let actual = agent.actualModel, actual != review.choice?.model {
                    Text("Last model used · \(actual)").foregroundStyle(AstraStyle.muted)
                }
                if account.status != .connected && host.hasLiveSnapshot {
                    Button("Connect a provider…") { navigate(.models) }.buttonStyle(AstraButtonStyle(primary: true))
                }
            } else {
                Text(target == nil ? host.problem?.message ?? "Workspace offline" : NativeHostError.stale.message)
                    .textSelection(.enabled)
                if target == nil { AstraIconButton("Check again", icon: "refresh") { Task { await host.refresh() } } }
            }
            Text("Workspace").font(.headline).padding(.top, 10)
            if target == nil, let main = host.snapshot?.main, main.preferences != nil {
                PermissionSettings(host: host, target: main.target).id(main.target)
            }
            VStack(spacing: 0) {
                ForEach([SetupSection.models, .library, .skills, .mcp, .github, .usage]) { section in
                    if section != .models { Divider().padding(.leading, 14) }
                    Button { navigate(section) } label: {
                        HStack(spacing: 12) {
                            section.artwork.frame(width: 18).accessibilityHidden(true)
                            Text(section.label).fontWeight(.medium)
                            Spacer()
                            if let detail = summary(section) {
                                Text(verbatim: detail).font(.callout).foregroundStyle(AstraStyle.muted)
                                    .multilineTextAlignment(.trailing).lineLimit(2)
                            }
                            AstraIcon(section.isLink ? "open-external" : "chevron-right", size: 14)
                                .foregroundStyle(AstraStyle.muted)
                        }
                        .padding(.horizontal, 14).frame(minHeight: 46).contentShape(Rectangle())
                    }.buttonStyle(.plain).astraSelection(false)
                    .accessibilityIdentifier("chat-open-" + section.identifier)
                }
            }.astraCard()
        }
        .sheet(item: $editor) { review in
            ModelEditor(role: .current, host: host, target: review.id, defaults: ModelDefaults(), review: review) { _ in }
        }
    }

    private func summary(_ section: SetupSection) -> String? {
        switch section {
        case .github: return gitHubConnected ? "Connected" : "Not connected"
        case .models:
            guard let snapshot = host.snapshot, host.hasLiveSnapshot, let agent = snapshot.settingsAgent(target),
                  let provider = snapshot.providers.first(where: { $0.id == agent.provider }),
                  let harness = ChatHarness(rawValue: provider.id) else { return nil }
            return harness.displayName + " · " + ProviderAccount(provider).status.label
        case .library: return "Import tools"
        default: return nil
        }
    }

    @ViewBuilder private func setting(_ title: String, icon: String, value: String, id: String, review: AgentSettings,
                         available: Bool = true) -> some View {
        let permitted = review.restriction == nil || (id == "permissions" && review.reductionOnly)
        let enabled = available && permitted && host.hasLiveSnapshot
        let row = HStack(spacing: 10) {
            AstraIcon(icon).foregroundStyle(AstraStyle.muted)
            Text(title).fontWeight(.medium)
            Spacer(minLength: 0)
            Text(verbatim: value).foregroundStyle(AstraStyle.muted).lineLimit(2).multilineTextAlignment(.trailing)
            if enabled { AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted) }
        }
        .padding(.horizontal, 14).frame(minHeight: 50).contentShape(Rectangle())
        if enabled {
            Button { editor = review } label: { row }
                .buttonStyle(.plain).astraSelection(false)
                .accessibilityIdentifier("chat-setting-" + id).accessibilityLabel(title).accessibilityValue(value)
        } else {
            row.accessibilityElement(children: .combine).accessibilityIdentifier("chat-setting-" + id)
        }
    }
}
