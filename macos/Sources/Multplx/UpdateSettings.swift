import SwiftUI

struct UpdateComponent: Decodable, Sendable, Identifiable {
    let component, expected, state: String
    let version, candidate, reason: String?
    let canRecover, canRollback, canDefer: Bool
    var id: String { component }
    enum CodingKeys: String, CodingKey {
        case component, expected, state, version, candidate, reason
        case canRecover = "can_recover", canRollback = "can_rollback", canDefer = "can_defer"
    }

    var title: String {
        if component == "app" { return "Multplx" }
        return ChatHarness(rawValue: component)?.settingsName ?? component.capitalized
    }

    var status: String {
        switch state {
        case "missing": return "No verified installation"
        case "current": return needsAttention ? "Review" : "Ready"
        default: return state.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
    var needsAttention: Bool {
        if candidate != nil || !actions.isEmpty { return true }
        if state == "missing" && ["codex", "claude", "cursor"].contains(component) { return false }
        return state != "current" || reason != nil
    }

    var actions: [UpdateRequest.Action] {
        guard !expected.isEmpty else { return [] }
        var result: [UpdateRequest.Action] = []
        if canDefer { result.append(.init(kind: "defer", component: component, expected: expected)) }
        if canRecover { result.append(.init(kind: "recover", component: component, expected: expected)) }
        if canRollback { result.append(.init(kind: "rollback", component: component, expected: expected)) }
        return result
    }
}

struct UpdateRequest: Encodable, Sendable {
    struct Action: Encodable, Sendable, Identifiable {
        let kind: String
        var component: String?
        var expected: String?
        private(set) var approveCodexHooks: Bool?
        var id: String { kind }
        var isCodexRecovery: Bool { kind == "recover" && component == "codex" }
        var confirmation: String {
            let base = "Multplx checks the installation and saved work. A session check may run provider hooks or connect to tools. Messages stay paused and no prompt is sent."
            guard isCodexRecovery else { return base }
            return base + "\n\nRecovering allows managed Codex hooks. " + ProviderSetup.hookNotice
        }
        func confirmed() -> Self {
            var result = self
            if isCodexRecovery { result.approveCodexHooks = true }
            return result
        }

        var title: String {
            switch kind {
            case "defer": "Later"
            case "rollback": "Roll back"
            case "recover": "Recover"
            default: "Check again"
            }
        }
    }
    let target: NativeTarget
    let action: Action
}

struct UpdatesRecoverySettings<Support: View>: View {
    let workspace: Workspace
    @Binding var chooseUpdate: Bool
    @Binding var inspectLegacy: Bool
    @ViewBuilder let supportTools: () -> Support

    var body: some View {
        SettingsPage(.tools) {
            AstraScrollView(gutter: .reserved) {
                VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                    SettingsGroup("Updates") {
                        MacAppUpdateView(workspace: workspace, requested: $chooseUpdate)
                    }
                    SettingsGroup("Recovery") {
                        UpdateSettings(host: workspace.host)
                            .settingsTarget("tools.recovery")
                    }
                    SettingsGroup("Earlier workspaces") {
                        LegacySettings(host: workspace.host, requested: $inspectLegacy)
                            .settingsTarget("tools.legacy")
                    }
                    supportTools()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .defaultAppStorage(workspace.widgetDefaults)
        .onAppear { MacAppUpdateLaunch.reviewAfterLaunch = false }
    }
}

struct UpdateSettings: View {
    private struct Reply: Decodable, Sendable {
        struct Status: Decodable, Sendable { let components: [UpdateComponent] }
        let value: Status
    }
    let host: NativeHostStore
    @State private var busy = false
    @State private var components: [UpdateComponent] = []
    @State private var inspected: NativeTarget?
    @State private var confirm: UpdateRequest.Action?
    @State private var message: String?

    private var available: Bool {
        host.hasLiveSnapshot && host.snapshot?.readOnly == false && host.snapshot?.main?.archived == false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AstraIcon("folder").foregroundStyle(AstraStyle.muted)
                Text("Workspace")
                Spacer(minLength: 6)
                AstraRefreshIndicator(refreshing: busy, label: "Checking versions")
                Button("Run checks") { Task { await check(.init(kind: "recheck")) } }
                    .accessibilityIdentifier("settings-run-checks")
                    .disabled(busy || !available)
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            if let message {
                Text(verbatim: message).textSelection(.enabled).padding(.bottom, 12)
                    .font(SettingsLayout.secondaryFont)
            }
            if let blocker {
                Text(verbatim: blocker).foregroundStyle(AstraStyle.muted)
                    .font(SettingsLayout.secondaryFont).padding(.bottom, 12)
            }
            ForEach(components) { item in
                Divider()
                componentRow(item)
            }
        }
        .task { await check(.init(kind: "status")) }
        .astraAlert(item: $confirm) { action in
            Alert(title: Text("\(action.title) \(action.component?.capitalized ?? "component")?"),
                  message: Text(verbatim: action.confirmation),
                  primaryButton: .default(Text(action.title)) { Task { await check(action.confirmed()) } },
                  secondaryButton: .cancel())
        }
    }

    private var blocker: String? {
        if !available { return "Reconnect a writable workspace to run checks." }
        if !busy && (components.isEmpty || inspected != host.snapshot?.main?.target) {
            return "Versions unavailable or out of date. Run checks before recovery."
        }
        return nil
    }

    private func componentRow(_ item: UpdateComponent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    componentLabel(item)
                    Spacer(minLength: 6)
                    actions(item)
                }
                VStack(alignment: .leading, spacing: 8) {
                    componentLabel(item)
                    VStack(alignment: .trailing, spacing: 6) { actions(item) }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if let candidate = item.candidate { Text("Detected version · \(candidate)").font(SettingsLayout.secondaryFont) }
            if let reason = item.reason {
                Text(verbatim: reason).textSelection(.enabled).font(SettingsLayout.secondaryFont)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 10)
        .frame(minHeight: SettingsLayout.rowHeight)
    }

    private func componentLabel(_ item: UpdateComponent) -> some View {
        HStack(spacing: 10) {
            Group {
                if let provider = ChatHarness(rawValue: item.component) {
                    ProviderMark(provider: provider)
                } else {
                    AstraIcon(item.component == "app" ? "download" : "library")
                }
            }.foregroundStyle(AstraStyle.muted).accessibilityHidden(true)
            Text(verbatim: item.title)
            if let version = item.version {
                Text(verbatim: version).font(SettingsLayout.secondaryFont)
                    .foregroundStyle(AstraStyle.muted).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func actions(_ item: UpdateComponent) -> some View {
        Text(verbatim: item.status).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
        ForEach(item.actions) { action in
            Button(action.kind == "recover" ? "Recover installation" : action.title) {
                if action.kind == "defer" { Task { await check(action) } }
                else { confirm = action }
            }
            .accessibilityIdentifier("settings-update-" + item.component + "-" + action.kind)
            .disabled(busy || !available || inspected != host.snapshot?.main?.target)
        }
    }

    private func check(_ action: UpdateRequest.Action) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            guard available, let target = host.snapshot?.main?.target,
                  action.component == nil || target == inspected,
                  let snapshot = await host.readySnapshot(for: target), !snapshot.readOnly,
                  snapshot.main?.target == target, snapshot.main?.archived == false else {
                throw host.problem ?? NativeHostError.stale
            }
            if action.kind != "status" {
                let receipt: NativeReceipt = try await host.request("update", UpdateRequest(target: target, action: action))
                guard receipt.status == "saved" else { throw NativeHostError.disconnected }
                message = receipt.message
            }
            let reply: Reply = try await host.request("update", UpdateRequest(target: target, action: .init(kind: "status")))
            guard host.snapshot?.main?.target == target else { throw NativeHostError.stale }
            inspected = target
            components = reply.value.components
        } catch {
            inspected = nil
            message = error.localizedDescription
        }
    }
}
