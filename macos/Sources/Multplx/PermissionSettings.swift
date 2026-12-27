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
        guard await host.readySnapshot(for: target)?.main?.target == target else { throw NativeHostError.stale }
        let request = Request(target: target, action: .init(kind: "permissions"))
        let reply: Reply = try await host.request("settings", request)
        guard host.snapshot?.main?.target == target,
              let permission = reply.value.permission.flatMap(AgentPermission.init(rawValue:)) else {
            throw NativeHostError.stale
        }
        return Self(target: target, permission: permission)
    }

    @MainActor func save(_ proposed: AgentPermission, host: NativeHostStore) async throws -> Self {
        guard proposed != permission, await host.readySnapshot(for: target)?.main?.target == target else {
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

/// Keep a draft distinct from the verified permission through receipt and readback.
@MainActor @Observable
final class SessionPermissionEditor {
    private(set) var reviewed: SessionPermission?
    private(set) var proposed: AgentPermission?
    private(set) var busy = false
    private(set) var issue: String?

    func select(_ value: AgentPermission) {
        guard !busy, reviewed != nil, issue == nil else { return }
        proposed = value
    }

    func check(host: NativeHostStore, target: NativeTarget, saving proposed: AgentPermission? = nil) async {
        guard !busy else { return }
        if let proposed {
            guard let reviewed, reviewed.target == target, reviewed.permission != proposed,
                  self.proposed == proposed, issue == nil else { return }
        }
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

struct PermissionSettings: View {
    let host: NativeHostStore
    let target: NativeTarget
    @State var editor = SessionPermissionEditor()
    @State private var hovering = false

    private var proposed: AgentPermission? {
        editor.reviewed?.target == target && editor.issue == nil ? editor.proposed : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { title.fixedSize(); Spacer(minLength: 12); choices.fixedSize() }
                VStack(alignment: .leading, spacing: 8) { title; choices }.padding(.vertical, 10)
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            if let issue = editor.issue {
                Text(issue).fixedSize(horizontal: false, vertical: true).padding(.bottom, 12)
            } else if let reviewed = editor.reviewed, reviewed.target != target && !editor.busy {
                Text("The workspace changed. Check the default again.").padding(.bottom, 12)
            } else if let reviewed = editor.reviewed, let proposed, reviewed.permission != proposed {
                Text(proposed.defaultDetail)
                    .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("Proposed · \(proposed.title)").foregroundStyle(AstraStyle.muted)
                    Spacer()
                    Button("Cancel") { editor.select(reviewed.permission) }
                        .accessibilityIdentifier("settings-cancel-permissions")
                    Button("Save default") {
                        Task { await editor.check(host: host, target: target, saving: proposed) }
                    }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(reviewed.target != target || !host.hasLiveSnapshot)
                    .accessibilityValue(editor.busy ? "Awaiting confirmation" : "")
                    .accessibilityIdentifier("settings-save-permissions")
                }
                .padding(.vertical, 12)
                .disabled(editor.busy)
            }
        }
        .task(id: target) { await editor.check(host: host, target: target) }
    }

    private var title: some View {
        HStack(spacing: 12) {
            AstraIcon("shield-check").foregroundStyle(AstraStyle.muted)
            Text("New sessions")
            AstraInfoButton("About workspace permissions") {
                Text("Workspace default for new sessions across all providers. Existing conversations keep their permissions.")
                if let proposed { Text(proposed.defaultDetail) }
            }
        }
    }

    @ViewBuilder private var choices: some View {
        if editor.issue != nil || (editor.reviewed != nil && editor.reviewed?.target != target && !editor.busy) {
            AstraIconButton("Check again", icon: "retry") {
                Task { await editor.check(host: host, target: target) }
            }
            .disabled(editor.busy || !host.hasLiveSnapshot)
        } else {
            AstraMenu("Permissions for new sessions", value: permissionValue, items: AgentPermission.allCases.map { value in
                AstraMenuItem(value.title, selected: value == proposed, id: "settings-default-" + value.rawValue) {
                    editor.select(value)
                }
            }) {
                let shape = RoundedRectangle(cornerRadius: 9)
                HStack(spacing: 8) {
                    ZStack {
                        ForEach(AgentPermission.allCases) { value in
                            Text(value.title).hidden().accessibilityHidden(true)
                        }
                        Text(proposed?.title ?? "—")
                    }
                    AstraIcon("chevron-down", size: 14).foregroundStyle(AstraStyle.muted)
                }
                .font(.astra(size: 13, weight: .medium)).padding(.horizontal, 10).frame(minHeight: 32)
                .background(hovering && !editor.busy && host.hasLiveSnapshot ? AstraStyle.selection : AstraStyle.card, in: shape)
                .overlay(shape.strokeBorder(AstraStyle.line).allowsHitTesting(false))
                .onHover { hovering = $0 }
            }
            .fixedSize()
            .disabled(editor.busy || !host.hasLiveSnapshot || proposed == nil)
            .accessibilityIdentifier(proposed == nil ? "settings-check-permissions" : "settings-default-permissions")
        }
    }

    private var permissionValue: String {
        guard let proposed else { return "Checking permissions" }
        return proposed == editor.reviewed?.permission ? proposed.title : "Proposed · \(proposed.title)"
    }
}
