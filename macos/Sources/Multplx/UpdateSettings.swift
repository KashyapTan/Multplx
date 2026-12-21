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

    var title: String { component == "app" ? "Multplx" : component.capitalized }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AstraSettingRow(title: "Installed software", detail: summary, icon: "library") {
                AstraIconButton("Check again", icon: "refresh") { Task { await check(.init(kind: "recheck")) } }
            }
            if busy { ProgressView().controlSize(.small) }
            if let message { Text(verbatim: message).textSelection(.enabled) }
            ForEach(components.filter(\.needsAttention)) { item in
                componentRow(item).padding(14).astraCard()
            }
            let other = components.filter { !$0.needsAttention }
            if !other.isEmpty {
                AstraDisclosure("Versions and availability") {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(other) { item in
                            HStack {
                                Text(item.title)
                                Spacer()
                                let fallback = item.state == "missing" ? "No verified installation" : "Unavailable"
                                Text(verbatim: item.version ?? fallback).foregroundStyle(AstraStyle.muted)
                            }
                        }
                    }.padding(.top, 10)
                }
                .accessibilityIdentifier("settings-update-versions")
            }
        }
        .disabled(busy || !host.isReady)
        .task { await check(.init(kind: "status")) }
        .alert(item: $confirm) { action in
            Alert(title: Text("\(action.title) \(action.component?.capitalized ?? "component")?"),
                  message: Text(verbatim: action.confirmation),
                  primaryButton: .default(Text(action.title)) { Task { await check(action.confirmed()) } },
                  secondaryButton: .cancel())
        }
    }

    private var summary: String {
        guard inspected == host.snapshot?.main?.target, !components.isEmpty else {
            return busy ? "Checking versions…" : "Versions unavailable. Refresh to retry."
        }
        return components.contains(where: \.needsAttention)
            ? "Review changes before restoring access."
            : "No changes to review."
    }

    private func componentRow(_ item: UpdateComponent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item.title).fontWeight(.semibold)
                if let version = item.version { Text(verbatim: version) }
                Spacer()
                Text(item.state.capitalized).foregroundStyle(AstraStyle.muted)
            }
            if let candidate = item.candidate { Text("Detected version · \(candidate)") }
            if let reason = item.reason { Text(verbatim: reason).textSelection(.enabled) }
            if !item.actions.isEmpty {
                HStack {
                    ForEach(item.actions) { action in
                        Button(action.title) {
                            if action.kind == "defer" { Task { await check(action) } }
                            else { confirm = action }
                        }
                    }
                }.disabled(inspected != host.snapshot?.main?.target)
            }
        }
    }

    private func check(_ action: UpdateRequest.Action) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            guard host.isReady, let target = host.snapshot?.main?.target,
                  action.component == nil || target == inspected else { throw host.problem ?? NativeHostError.stale }
            if action.kind != "status" {
                let receipt: NativeReceipt = try await host.request("update", UpdateRequest(target: target, action: action))
                guard receipt.status == "saved" else { throw NativeHostError.disconnected }
                message = receipt.message
            }
            let reply: Reply = try await host.request("update", UpdateRequest(target: target, action: .init(kind: "status")))
            inspected = target
            components = reply.value.components
        } catch {
            inspected = nil
            message = error.localizedDescription
        }
    }
}
