import SwiftUI

/// Keep the reviewed workspace and value together. A read never synthesizes
/// a default for an older host or an unrecognized permission.
struct SessionPermission: Sendable, Equatable {
    let target: NativeTarget
    let permission: AgentPermission

    private struct Reply: Decodable, Sendable {
        struct Value: Decodable, Sendable { let permission: String? }
        let value: Value
    }

    private struct Request: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind: String
            var expected: String?
            var permission: String?
        }
        let target: NativeTarget
        let action: Action
    }

    @MainActor static func load(_ host: NativeHostStore, target: NativeTarget) async throws -> Self {
        guard host.snapshot?.main?.target == target else { throw NativeHostError.stale }
        let request = Request(target: target, action: .init(kind: "permissions"))
        let reply: Reply = try await host.request("settings", request)
        guard host.snapshot?.main?.target == target,
              let permission = reply.value.permission.flatMap(AgentPermission.init(rawValue:)) else {
            throw NativeHostError.stale
        }
        return Self(target: target, permission: permission)
    }

    @MainActor func save(_ proposed: AgentPermission, host: NativeHostStore) async throws -> Self {
        guard host.isReady, host.snapshot?.main?.target == target, proposed != permission else {
            throw NativeHostError.stale
        }
        let action = Request.Action(kind: "save_permissions", expected: permission.rawValue, permission: proposed.rawValue)
        let receipt: NativeReceipt = try await host.request("settings", Request(target: target, action: action))
        guard receipt.status == "saved", let confirmed = try? await Self.load(host, target: target) else {
            throw NativeHostError(code: "unconfirmed", message: "Check the saved permission before trying again.")
        }
        guard confirmed.permission == proposed else { throw NativeHostError.stale }
        return confirmed
    }
}

struct PermissionSettings: View {
    let host: NativeHostStore
    let target: NativeTarget
    @State private var reviewed: SessionPermission?
    @State private var proposed: AgentPermission?
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    title.fixedSize()
                    Spacer(minLength: 12)
                    choices.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    title
                    choices
                }
            }
            if let issue {
                Text(issue).fixedSize(horizontal: false, vertical: true)
            } else if let reviewed, let proposed {
                Text(proposed.defaultDetail)
                    .font(.callout).foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if reviewed.permission != proposed {
                    HStack {
                        Text("Saved · \(reviewed.permission.title)").foregroundStyle(AstraStyle.muted)
                        Spacer()
                        Button("Cancel") { self.proposed = reviewed.permission }
                        Button(busy ? "Saving…" : "Save default") { Task { await check(saving: proposed) } }
                            .buttonStyle(AstraButtonStyle(primary: true))
                            .accessibilityIdentifier("settings-save-permissions")
                    }
                }
            }
        }
        .padding(14).astraCard()
        .disabled(busy || !host.isReady)
        .task { await check() }
    }

    private var title: some View {
        AstraLabel("Permissions for new sessions", icon: "shield-check").fontWeight(.medium)
    }

    @ViewBuilder private var choices: some View {
        if issue != nil {
            AstraIconButton("Check again", icon: "retry") { Task { await check() } }
        } else if let proposed {
            HStack(spacing: 1) {
                ForEach(AgentPermission.allCases) { value in
                    AstraSegment(title: value.title, selected: proposed == value) { self.proposed = value }
                        .help(value.defaultDetail)
                        .accessibilityIdentifier("settings-default-" + value.rawValue)
                }
            }
            .padding(3).astraCard(radius: 11)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Permissions for new sessions")
        } else {
            ProgressView().controlSize(.small).accessibilityLabel("Checking permissions")
        }
    }

    private func check(saving proposed: AgentPermission? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result: SessionPermission
            if let proposed, let reviewed {
                result = try await reviewed.save(proposed, host: host)
            } else {
                result = try await SessionPermission.load(host, target: target)
            }
            reviewed = result
            self.proposed = result.permission
            issue = nil
        } catch {
            if proposed == nil {
                issue = "Couldn’t read the default. Check your workspace connection."
            } else if MutationOutcome.afterDispatch(error) == .failed {
                issue = "Couldn’t apply this default. Check the current permissions and try again."
            } else {
                issue = "Change unconfirmed. Check the saved default before trying again."
            }
        }
    }
}
