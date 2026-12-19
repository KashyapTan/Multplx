import SwiftUI

/// Private settings pipe only. Keep input out of catalog, chat, preferences,
/// pasteboard helpers and restoration state.
struct ServiceCredentials: Encodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let target: NativeTarget
    private let action: Action

    static func valid(_ values: [String: String], required: [String]) -> Bool {
        !required.isEmpty && Set(required) == Set(values.keys) && values.values.allSatisfy { value in
            value.utf8.count <= 8192 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && value.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    init?(target: NativeTarget, item: LibraryItem, values: [String: String]?) {
        guard item.kind == "mcp", item.imported, item.enabled, !item.changed, item.blocked == nil,
              !item.environment.isEmpty else { return nil }
        if let values, !Self.valid(values, required: item.environment) { return nil }
        self.target = target
        action = Action(kind: values == nil ? "library_forget_environment" : "library_environment",
                        id: item.id, revision: item.revision, values: values)
    }

    @MainActor func send(to host: NativeHostStore) async throws {
        guard target == ExtensionSettings.current(host) else { throw NativeHostError.stale }
        let reply: Reply = try await host.request("settings", self)
        guard reply.value.supplied == (action.values != nil) else { throw NativeHostError.invalidFrame }
    }

    var description: String { "[private service credentials]" }
    var debugDescription: String { description }

    private struct Action: Encodable, Sendable {
        let kind: String
        let id, revision: String
        let values: [String: String]?
    }

    private struct Reply: Decodable, Sendable {
        struct Value: Decodable, Sendable { let supplied: Bool }
        let value: Value
    }
}

struct LibraryServiceSecrets: View {
    let workspace: Workspace
    let item: LibraryItem
    let rescan: @MainActor () -> Void

    var body: some View {
        ServiceEntry(host: workspace.host, item: item, rescan: rescan)
            .id(item.revision)
    }
}

private struct ServiceEntry: View {
    let host: NativeHostStore
    let item: LibraryItem
    let rescan: @MainActor () -> Void
    @State private var editing = false
    @State private var busy = false
    @State private var values: [String: String] = [:]
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if editing {
                Text(verbatim: item.detail).textSelection(.enabled)
                Text("This server receives your credentials when listing or using tools. Only continue if you trust it.")
                ForEach(item.environment, id: \.self) { key in
                    LabeledContent {
                        SecureField(key, text: Binding(
                            get: { values[key] ?? "" },
                            set: { values[key] = $0 }
                        )).labelsHidden().privacySensitive()
                        .accessibilityIdentifier("library-credential-" + key)
                    } label: { Text(verbatim: key).font(.system(.callout, design: .monospaced)) }
                }
                HStack {
                    Button("Use for this session") { submit(forget: false) }
                        .disabled(!ServiceCredentials.valid(values, required: item.environment))
                    Button("Cancel") { reset() }
                }
            } else if item.authentication == nil {
                Button("Forget credentials") { submit(forget: true) }
            } else {
                Button("Enter credentials…") { editing = true }
            }
            if editing || item.authentication == nil {
                Text("Credentials stay in memory until you forget them or the host stops. The host can run in the background.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if failed { Text("Change unconfirmed. Rescan before trying again.").foregroundStyle(.orange) }
        }
        .disabled(busy)
        .onDisappear { reset() }
    }

    private func reset() {
        values.removeAll()
        editing = false
        failed = false
    }

    private func submit(forget: Bool) {
        guard !busy, let target = ExtensionSettings.current(host),
              let request = ServiceCredentials(target: target, item: item, values: forget ? nil : values) else {
            reset()
            failed = true
            return
        }
        reset()
        busy = true
        Task {
            defer { busy = false }
            do {
                try await request.send(to: host)
                rescan()
            } catch {
                failed = true
            }
        }
    }
}
