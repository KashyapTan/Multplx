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
        guard await host.readySnapshot(for: target) != nil, target == ExtensionSettings.current(host) else { throw NativeHostError.stale }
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
    var model: LibraryModel? = nil
    let protection: LibraryDraftProtection

    var body: some View {
        ServiceEntry(host: workspace.host, item: item, rescan: rescan, model: model, protection: protection)
            .id(item.revision)
    }
}

private struct ServiceEntry: View {
    let host: NativeHostStore
    let item: LibraryItem
    let rescan: @MainActor () -> Void
    let model: LibraryModel?
    let protection: LibraryDraftProtection
    @State private var values: [String: String] = [:]
    @State private var automatic: Set<String> = []
    @State private var files: [String: LibraryValueFile] = [:]
    @State private var failure: String?

    private var required: [String] { item.environment.filter { !automatic.contains($0) && files[$0] == nil } }
    private var source: String? {
        guard let home = host.snapshot?.homeID else { return nil }
        return LibraryBindings.shared.source(home: home, item: item)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if protection.enteringSecrets {
                VStack(alignment: .leading, spacing: 8) {
                    ToolDetail(item: item)
                    Text("Only continue if you trust this server. It receives the values when it starts or connects.")
                        .accessibilityIdentifier("library-credential-trust-" + item.name)
                }
                .id(LibraryInspectionAnchor.credentials)
                ForEach(item.environment, id: \.self) { key in
                    LabeledContent {
                        if let file = files[key] {
                            VStack(alignment: .leading) {
                                HStack(spacing: 6) {
                                    Text("Linked file")
                                    WorkspacePathButton(path: file.path, actionLabel: "Copy linked file path", showsReviewButton: true)
                                }
                                HStack {
                                    Button("Choose again…") { chooseFile(for: key) }
                                    Button("Unlink") { files[key] = nil }
                                }
                            }
                        } else if automatic.contains(key) {
                            Text("App environment")
                            Button("Enter manually") { automatic.remove(key) }
                        } else {
                            SecureField(key, text: Binding(
                                get: { values[key] ?? "" },
                                set: { values[key] = $0 }
                            ), prompt: Text("Enter value")).labelsHidden().privacySensitive()
                            .accessibilityLabel(Text(verbatim: key))
                            .accessibilityIdentifier("library-credential-" + key)
                            Button("Choose file…") { chooseFile(for: key) }
                                .accessibilityIdentifier("library-file-" + key)
                        }
                    } label: { Text(verbatim: key).font(.astra(.callout)) }
                }
                if let key = required.first(where: { key in
                    guard let value = values[key], !value.isEmpty else { return false }
                    return !ServiceCredentials.valid([key: value], required: [key])
                }) {
                    Text("Enter a nonempty single line of up to 8192 bytes for \(key).").foregroundStyle(.orange)
                }
                HStack {
                    Button(files.isEmpty ? "Use for this session" : "Link and use") { submit(forget: false) }
                        .accessibilityIdentifier("library-session-" + item.name)
                        .disabled(!required.isEmpty && !ServiceCredentials.valid(values, required: required))
                    if LibraryKeychain.available {
                        Button("Save in Keychain") { submit(forget: false, remember: true) }
                            .disabled(!ServiceCredentials.valid(values, required: required))
                    }
                    Button("Cancel") { reset() }
                        .accessibilityIdentifier("library-credential-cancel-" + item.name)
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: LibraryCredentialActionsReady.self,
                                               value: geometry.size.width > 0 && geometry.size.height > 0)
                    }
                }
                if !files.isEmpty {
                    Text("Multplx remembers the selected file paths for this server. If a file changes, choose it again.")
                        .font(.astra(.callout)).foregroundStyle(.secondary)
                }
                Text(LibraryKeychain.available
                    ? "A session lasts until the host stops. Keychain saves only the values you type for this approval on this Mac."
                    : "This build can use approved app variables. Typed values stay in memory until you forget them or the host stops.")
                    .font(.astra(.callout)).foregroundStyle(.secondary)
            } else {
                if item.authentication == nil {
                    Text(source.map { "Using \($0)." } ?? "Using credentials for this session.")
                    Button("Forget credentials") { submit(forget: true) }
                        .accessibilityIdentifier("library-forget-" + item.name)
                } else {
                    if let source {
                        Text("Check \(source) or enter the missing values.")
                        Button("Retry saved inputs") { retry() }
                        Button("Forget credentials") { submit(forget: true) }
                            .accessibilityIdentifier("library-forget-" + item.name)
                    }
                    Button("Enter credentials…") {
                        if let home = host.snapshot?.homeID {
                            files = LibraryBindings.shared.files(home: home, item: item)
                        }
                        automatic = Set(LibraryBindings.environment(item, excluding: Set(files.keys)).keys)
                        protection.enteringSecrets = true
                    }
                    .accessibilityIdentifier("library-credentials-" + item.name)
                }
                if source != nil {
                    Text("Forgetting credentials, editing access or disabling this server clears its Keychain values and unlinks files. Your original files stay in place.")
                        .font(.astra(.callout)).foregroundStyle(.secondary)
                }
            }
            if protection.savingSecrets { ProgressView("Updating service access…").controlSize(.small) }
            if let failure { Text(failure).foregroundStyle(.orange) }
        }
        .font(.astra(.body))
        .disabled(protection.savingSecrets)
        .onDisappear { reset() }
    }

    private func reset() {
        values.removeAll()
        automatic.removeAll()
        files.removeAll()
        protection.enteringSecrets = false
        failure = nil
    }

    private func chooseFile(for key: String) {
        let panel = NSOpenPanel()
        panel.message = "Choose a private file you own with one UTF-8 line for " + key + ". This server will receive its contents."
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            files[key] = try LibraryValueFile(selected: url)
            values[key] = nil
            failure = nil
        } catch {
            failure = "Choose a private file you own with no links or access for other users, up to 8192 bytes plus a newline."
        }
    }

    private func retry() {
        guard !protection.savingSecrets, let target = ExtensionSettings.liveTarget(host) else { return }
        protection.savingSecrets = true
        Task {
            defer { protection.savingSecrets = false }
            if await host.readySnapshot(for: target) != nil, (try? await LibraryBindings.shared.restore(host: host, target: target, item: item)) == true {
                rescan()
            } else {
                failure = "Check the requested variables and unlock your Mac. If a linked file changed or is unavailable, choose it again."
            }
        }
    }

    private func submit(forget: Bool, remember: Bool = false) {
        let typed = values
        let linked = files
        let inputs: [String: String]?
        do { inputs = forget ? nil : try LibraryBindings.resolve(item, typed: typed, files: linked) }
        catch {
            failure = "A linked file changed or is unavailable. Choose a private file with a single UTF-8 line again."
            return
        }
        guard !protection.savingSecrets, let target = ExtensionSettings.liveTarget(host),
              let request = ServiceCredentials(target: target, item: item, values: inputs) else {
            reset()
            failure = "Check the requested variables and rescan before trying again."
            return
        }
        protection.savingSecrets = true
        Task {
            defer { protection.savingSecrets = false }
            guard await host.readySnapshot(for: target) != nil, target == ExtensionSettings.current(host),
                  model?.current(host) != false else {
                failure = "Check the connection and try again."
                return
            }
            reset()
            let store = LibraryBindings.shared
            do {
                // Withdraw automatic access before the service request. A
                // pending Keychain lookup must not rebind after Forget.
                if forget {
                    var removalError: Error?
                    do { try await store.remove(home: target.homeID, id: item.id, revision: item.revision) }
                    catch { removalError = error }
                    try await request.send(to: host)
                    if let removalError { throw removalError }
                } else {
                    try await request.send(to: host)
                    try await store.remove(home: target.homeID, id: item.id, revision: item.revision)
                }
                if !forget && (remember || !linked.isEmpty) {
                    try await store.remember(home: target.homeID, item: item, values: remember ? typed : [:], files: linked)
                }
                model?.notifyChange(host)
                rescan()
            } catch is LibraryKeychain.Failure {
                let notice = forget
                    ? "Automatic access stopped. Unlock your Mac and check Keychain for the previous entry."
                    : "Using this session only. Check app signing and unlock your Mac to use Keychain."
                if let model {
                    await model.scan(host: host, project: model.projectID, serviceNotice: notice)
                } else { failure = notice + " Rescan to check the service." }
            } catch {
                failure = "Change unconfirmed. Rescan before trying again."
            }
        }
    }
}
