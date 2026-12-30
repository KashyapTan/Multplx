import SwiftUI

struct FollowUpSetting: View {
    @AppStorage private var mode: String

    let queuesInsteadOfSteering: Bool
    let harness: ChatHarness?
    let nativeSteering: Bool

    init(target: NativeTarget, queuesInsteadOfSteering: Bool, harness: ChatHarness? = nil,
         nativeSteering: Bool = false) {
        self.queuesInsteadOfSteering = queuesInsteadOfSteering
        self.harness = harness
        self.nativeSteering = nativeSteering
        _mode = AppStorage(wrappedValue: "queue", BusyFollowUp.preferenceKey(for: target))
    }

    private var steerHelp: String {
        if queuesInsteadOfSteering { return "Steer is unavailable here. Messages will queue without interrupting this turn." }
        if harness == .cursor && !nativeSteering { return BusyFollowUp.cursorSteerDetail }
        if harness == .claude { return BusyFollowUp.claudeSteerDetail }
        return "Steer adds guidance to the current turn where supported."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
            if mode == "steer", queuesInsteadOfSteering {
                Text(verbatim: steerHelp)
                    .font(.astra(.callout)).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(AstraStyle.muted).padding(.bottom, 12)
                    .accessibilityIdentifier("settings-busy-queue-fallback")
            }
        }
    }

    private var controls: some View {
        HStack {
            AstraIcon("clock-3").foregroundStyle(AstraStyle.muted)
            Text("When busy")
            AstraInfoButton("About Queue and Steer") {
                Text("Queue waits for the current turn to finish.")
                Text(verbatim: steerHelp)
                if !queuesInsteadOfSteering {
                    if harness == .cursor && !nativeSteering {
                        Text("If cancellation is unconfirmed, the message stays in the paused queue for review.")
                    }
                    Text("When Steer is unavailable, messages queue without interrupting work.")
                }
            }
            .accessibilityIdentifier("settings-busy-info")
            Spacer()
            HStack(spacing: 1) {
                ForEach(MacPreference.busyModes, id: \.self) { value in
                    AstraSegment(title: value.capitalized, selected: value == (mode == "steer" ? "steer" : "queue")) {
                        mode = value
                    }
                    .help(value == "steer" ? steerHelp : "Wait for this chat’s turn to finish.")
                    .accessibilityIdentifier("settings-busy-\(value)")
                }
            }
            .padding(3).astraCard(radius: 11)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Queue or Steer")
        }.frame(minHeight: SettingsLayout.rowHeight)
    }
}

struct ChatSettings: View {
    let host: NativeHostStore
    let target: NativeTarget?
    let navigate: (SetupSection) -> Void
    @State private var editor: AgentSettings?
    @State private var permissions: AgentSettings?

    var body: some View {
        SettingsPage(.chat) {
            AstraScrollView(gutter: .reserved) {
                VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                    SettingsGroup("Current conversation") {
                        if let snapshot = host.snapshot, let agent = snapshot.settingsAgent(target) {
                            conversation(AgentSettings(agent: agent, snapshot: snapshot))
                        } else {
                            unavailable
                        }
                    }
                    SettingsGroup("Permissions") {
                        if let snapshot = host.snapshot, let agent = snapshot.settingsAgent(target) {
                            currentAccess(AgentSettings(agent: agent, snapshot: snapshot))
                                .settingsTarget("chat.permissions")
                            Divider()
                        }
                        if let snapshot = host.snapshot, snapshot.settingsAgent(target) != nil,
                           let main = snapshot.main, main.preferences != nil {
                            PermissionSettings(host: host, target: main.target)
                                .settingsTarget("chat.defaults")
                        } else {
                            Text("Connect your workspace to check permissions for new sessions.")
                                .frame(minHeight: SettingsLayout.rowHeight)
                                .settingsTarget("chat.defaults")
                        }
                    }
                    if let reviewed = PromptSuggestionPreference(host.snapshot) {
                        SettingsGroup("Workspace") {
                            // Keep pending feedback when a turn ends. The save still
                            // requires the exact target reviewed at the click.
                            PromptSuggestionSettings(host: host, reviewed: reviewed)
                                .id(ChatActionScope(reviewed.target))
                                .settingsTarget("chat.suggestions")
                        }
                    }
                }
            }
        }
        .sheet(item: $permissions) { review in
            ChatPermissionEditor(host: host, review: review)
        }
        .sheet(item: $editor) { review in
            ModelEditor(role: .current, host: host, target: review.id, defaults: ModelDefaults(), review: review) { _ in }
        }
    }

    private var unavailable: some View {
        HStack {
            Text(target == nil ? host.problem?.message ?? "Workspace offline" : NativeHostError.stale.message)
                .textSelection(.enabled)
            Spacer()
            AstraIconButton("Check again", icon: "refresh") { Task { await host.refresh() } }
        }
        .frame(minHeight: SettingsLayout.rowHeight)
    }

    @ViewBuilder private func conversation(_ review: AgentSettings) -> some View {
        let choice = review.choice
        let effort = choice?.effort ?? "default"
        let levels = review.provider.flatMap { choice?.efforts(in: $0) } ?? []
        let supported = !levels.isEmpty && review.preferences != nil
        if target != nil {
            Text(verbatim: review.name).fontWeight(.medium).padding(.top, 12)
                .accessibilityIdentifier("chat-setting-recipient")
        }
        if !host.hasLiveSnapshot {
            Text(host.problem?.message ?? "Read-only · last known state")
                .textSelection(.enabled).padding(.top, 12)
        }
        setting("Model", icon: "coding-agent", value: choice?.modelLabel ?? "Choose model", id: "model", review: review)
            .settingsTarget("chat.model")
        Divider()
        setting("Reasoning effort", icon: "sliders-horizontal",
                value: supported || effort != "default" ? ModelChoice.effortName(effort) : "Unavailable",
                id: "effort", review: review, available: supported)
            .settingsTarget("chat.effort")
        if let choice, let controls = review.provider?.controls[choice.model] {
            ForEach(controls.filter { !$0.isServiceTier }) { control in
                Divider()
                setting(control.name, icon: "sliders-horizontal",
                        value: choice.options?[control.id].map(control.title) ?? control.defaultLabel,
                        id: "option-" + control.id, review: review, available: !control.values.isEmpty)
                    .settingsTarget(SettingsRegistry.chatOptionID(control))
            }
        }
        Divider()
        let queues = BusyFollowUp.effectiveMode(for: review.agent, preference: "steer") == "queue"
        FollowUpSetting(target: review.id, queuesInsteadOfSteering: review.agent.canInterrupt && queues,
                        harness: ChatHarness(rawValue: review.agent.provider), nativeSteering: review.agent.canSteer)
            .id(BusyFollowUp.preferenceKey(for: review.id))
            .disabled(!host.hasLiveSnapshot || review.agent.archived)
            .settingsTarget("chat.busy")
        if let reason = review.restriction ?? review.catalogWarning {
            detail(reason)
        }
        if let actual = review.agent.actualModel, actual != choice?.model {
            detail("Last model used · \(actual)")
        }
        if ProviderAccount(review.provider).status != .connected && host.hasLiveSnapshot {
            Button("Connect a provider…") { navigate(.models) }
                .buttonStyle(AstraButtonStyle(primary: true)).padding(.bottom, 12)
        }
    }

    private func currentAccess(_ review: AgentSettings) -> some View {
        let access = ChatPermissionDraft(review)
        let editable = review.choice != nil && review.catalogWarning == nil &&
            (review.availablePermissions.count > 1 || access.canLimitWorkers)
        return VStack(alignment: .leading, spacing: 0) {
            setting("Current conversation", icon: "shield-check", value: review.permission?.title ?? "Unavailable",
                    id: "permissions", review: review, available: editable)
            if let summary = access.workerSummary {
                detail(summary).accessibilityIdentifier("chat-worker-access")
            }
            if let notice = review.permissionNotice, review.restriction != notice { detail(notice) }
        }
    }

    private func detail(_ text: String) -> some View {
        Text(verbatim: text).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 12)
    }

    private func setting(_ title: String, icon: String, value: String, id: String, review: AgentSettings,
                         available: Bool = true) -> some View {
        let permitted = review.restriction == nil || (id == "permissions" && review.reductionOnly)
        let enabled = available && permitted && host.hasLiveSnapshot
        let label = HStack(spacing: 12) {
            AstraIcon(icon).foregroundStyle(AstraStyle.muted)
            Text(title)
            if id == "permissions" {
                AstraInfoButton("About conversation permissions",
                                detail: review.permission?.detail ?? "Connect your provider to check permissions.")
            }
        }
        let control = Button {
            guard enabled, host.snapshot?.settingsAgent(target)?.target == review.id else { return }
            if id == "permissions" { permissions = review } else { editor = review }
        } label: {
            HStack(spacing: 8) {
                if id == "model", let choice = review.choice {
                    ProviderMark(provider: choice.harness)
                }
                Text(verbatim: value).lineLimit(2).multilineTextAlignment(.trailing)
                AstraIcon("chevron-down", size: 12)
            }
        }
        .buttonStyle(AstraButtonStyle())
        .disabled(!enabled)
        .accessibilityIdentifier("chat-setting-" + id)
        .accessibilityLabel(id == "permissions" ? "Permissions for current conversation" : title)
        .accessibilityValue(value)
        .help(value)
        return ViewThatFits(in: .horizontal) {
            HStack { label.fixedSize(); Spacer(minLength: 12); control.fixedSize() }
            VStack(alignment: .leading, spacing: 8) { label; control }.padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, minHeight: SettingsLayout.rowHeight, alignment: .leading)
    }
}
