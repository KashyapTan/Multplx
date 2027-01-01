import SwiftUI

struct SecretReviewSheet: View {
    let model: SecretsSettingsModel
    let opened: SecretsSettingsModel.PresentedReview
    private var request: SecretReview { opened.request }
    private var current: SecretsSettingsModel.PresentedReview? {
        guard model.isCurrent, let review = model.review, review.id == opened.id else { return nil }
        return review
    }
    @State private var entry = SecretEntryHandle()
    @State private var alias: String
    @State private var nameEntry = SecretEntryHandle()
    @State private var typedName = SecretNameDraft()
    private static let custom = "__custom__"
    @State private var source: WidgetSecretSource?
    @State private var validation: String?
    @State private var temporary = false
    @State private var preparing = false
    @State private var submitRequest = 0

    init(model: SecretsSettingsModel, opened: SecretsSettingsModel.PresentedReview) {
        self.model = model
        self.opened = opened
        _alias = State(initialValue: model.names.first ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: title).font(.astra(.title3, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            content
            if let message = typedName.issue ?? validation ?? model.issue {
                AstraLabel(message, icon: "circle-alert").fixedSize(horizontal: false, vertical: true)
            }
            if request == .add {
                WidgetSecretStorageControl(vault: model.vault, scope: model.scope,
                    isCurrent: { current == opened },
                    busy: $preparing, temporary: $temporary, actionTitle: "Save",
                    status: model.status, cancel: cancel, submitRequest: submitRequest) { useTemporary in
                    let name = alias == Self.custom ? typedName.text : alias
                    guard current == opened, typedName.issue == nil else { return }
                    guard alias != Self.custom || WidgetSecretVault.validCustomAlias(name) else {
                        validation = "Choose a different short name using one or two words."
                        return
                    }
                    guard model.nameAvailable(name, temporary: useTemporary) else {
                        validation = "That name is in use. Choose another."
                        return
                    }
                    guard let input = entry.takeInput() else { return }
                    validation = nil
                    await model.apply(opened, alias: name, input: input, temporary: useTemporary)
                }
            } else {
                HStack(spacing: 10) {
                    if let current, current.binding != nil, request.record?.binding == nil {
                        Button("Back") { model.back(current) }
                    }
                    AstraRefreshIndicator(refreshing: model.saving, label: "Updating secrets")
                    Spacer()
                    Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                    confirm
                }
            }
        }
        .font(SettingsLayout.rowFont)
        .padding(22).frame(width: 464, alignment: .leading)
        .astraPanel().buttonStyle(AstraButtonStyle())
        .disabled(model.saving)
        .interactiveDismissDisabled(model.saving || preparing)
        .astraModalClose(disabled: model.saving || preparing, close: cancel)
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretSessionDidLock, object: model.vault)) { _ in
            clearInputs()
        }
        .onDisappear(perform: clearInputs)
    }

    private var title: String {
        switch request {
        case .add: "Add secret"
        case .repair: "Reset agent permissions for this vault?"
        case .replace(let item): "Replace \(item.alias)"
        case .authorize(let item): item.binding == nil ? "Connect \(item.alias)" : "Reconnect \(item.alias)"
        case .revoke(let item): "Disconnect \(item.alias)?"
        case .delete(let item): "Delete \(item.alias)?"
        }
    }

    @ViewBuilder private var content: some View {
        switch request {
        case .repair:
            Text("Repair clears agent permissions for every permanent secret in this vault, across all accounts and sessions.")
                .fixedSize(horizontal: false, vertical: true)
            note("Saved values, widget connections and temporary secrets stay in place. Review new requests in Inbox.")
        case .add:
            namePicker
            field(destination: false)
            note("Chat sees only the name.")
        case .replace(let item):
            field(destination: false)
            note(item.binding == nil ? "Replacing this value clears agent permissions in every session. The name stays the same."
                                     : "Replacing this value disconnects its widget and clears agent permissions in every session.")
        case .authorize:
            grant
        case .revoke(let item):
            if let binding = item.binding { summary(binding) }
            note("The widget loses access. The secret stays saved.")
        case .delete:
            note("This removes the value, widget access and agent permissions in every session. You can’t undo this.")
        }
    }

    private func displayed(_ name: String) -> String {
        temporary ? WidgetSecretVault.temporaryAlias(name) : name
    }

    @ViewBuilder private var namePicker: some View {
        let names = model.names(temporary: temporary)
        let custom = typedName.text.isEmpty ? "Custom…" : displayed(typedName.text)
        HStack {
            Text("Name")
            Spacer()
            AstraPicker("Secret name", selection: $alias,
                        options: names.map { AstraChoice($0, displayed($0)) } + [AstraChoice(Self.custom, custom)])
                .accessibilityIdentifier("secret-name")
        }
        .onChange(of: names) { _, names in
            if alias != Self.custom, !names.contains(alias) { alias = names.first ?? "" }
        }
        .onChange(of: alias) { _, _ in
            nameEntry.clear()
            typedName.clear()
            validation = nil
        }
        if alias == Self.custom {
            VStack(alignment: .leading, spacing: 6) {
                SecretEntry(handle: nameEntry, purpose: .name, nameDraft: typedName, submit: entry.focus)
                    .frame(height: 20).astraField().privacySensitive()
                note("Use 4–20 lowercase letters. Join two words with a hyphen. Each word needs 2–10 letters.")
            }
            .onChange(of: typedName.text) { _, _ in validation = nil }
        }
    }

    private func field(destination: Bool) -> some View {
        SecretEntry(handle: entry, purpose: destination ? .destination : .token,
                    lengthChanged: destination ? { _ in validation = nil } : nil,
                    submit: destination ? reviewAddress : submit)
            .frame(height: 20).astraField().privacySensitive()
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var grant: some View {
        if let reviewed = current?.binding {
            summary(reviewed)
            if model.available(reviewed.source) {
                note("Each request sends the bearer token to this address. Only the listed numbers and true/false values go to this widget for the current account and session.")
            } else {
                note("This request has changed. Cancel and review the latest widget.")
            }
        } else if request.record?.binding != nil {
            note("Close this review and check the current widget request.")
        } else if model.scope.principal == nil {
            note("Connect an account and open a workspace session to allow access.")
        } else if model.availableOptions.isEmpty {
            note("No requests are available. Enable a widget with an approved private request, or revoke its previous access.")
        } else {
            AstraPicker("Widget request", selection: $source, options: model.availableOptions.map {
                AstraChoice(Optional($0.source), $0.settingsTitle + " · " + $0.source.name)
            }, placeholder: "Choose a widget request…")
            .accessibilityIdentifier("secret-request")
            .onChange(of: source) { validation = nil }
            if let source, model.available(source) {
                field(destination: true).id(source)
                note("Get the address directly from the service. No signed links, queries or sign-in details. The address stays hidden until review.")
            }
        }
    }

    private func summary(_ binding: WidgetSecretBinding) -> some View {
        let count = binding.source.fields.count
        let label = count > 4 ? "Fields (\(count))" : "Fields"
        let fields = Text(verbatim: label + "  " + binding.source.fields.joined(separator: ", "))
            .font(SettingsLayout.secondaryFont)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: binding.source.requestLabel).fontWeight(.medium)
            Text(verbatim: "GET " + binding.destination).monospaced()
                .accessibilityIdentifier("secret-reviewed-address")
            // Even at maximum field lengths the exact recipient stays visible.
            ViewThatFits(in: .vertical) {
                fields
                AstraScrollView(gutter: .reserved) { fields }.frame(height: 84)
                    .accessibilityLabel("All \(count) fields")
            }
            .frame(maxHeight: 84)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.layoutDirection, .leftToRight)
        .padding(14).astraCard()
    }

    @ViewBuilder private var confirm: some View {
        switch request {
        case .repair:
            action("Reset permissions", destructive: true)
        case .add:
            EmptyView()
        case .replace:
            action("Replace")
        case .authorize:
            if let current, let reviewed = current.binding {
                Button("Allow") {
                    Task { await model.apply(current, confirming: reviewed) }
                }
                .buttonStyle(AstraButtonStyle(primary: true))
                .accessibilityIdentifier("secret-confirm")
                .disabled(!model.ready() || !model.available(reviewed.source))
            } else if let source, model.available(source) {
                Button("Review", action: reviewAddress)
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(!model.ready())
                    .accessibilityIdentifier("secret-review")
            }
        case .revoke:
            action("Disconnect", destructive: true)
        case .delete:
            action("Delete", destructive: true)
        }
    }

    private func action(_ title: String, destructive: Bool = false) -> some View {
        Button(title, role: destructive ? .destructive : nil, action: submit)
            .buttonStyle(AstraButtonStyle(primary: true))
            .accessibilityIdentifier("secret-confirm")
    }

    private func cancel() {
        guard !model.saving, !preparing else { return }
        clearInputs()
        model.cancel(opened)
    }

    private func clearInputs() {
        entry.clear()
        nameEntry.clear()
        typedName.clear()
    }

    // The field's Return action can only reach review. A distinct button
    // after the editor has gone away is required to authorize the request.
    private func reviewAddress() {
        guard !model.saving, model.ready(), let current, current.binding == nil,
              let source, model.available(source) else { return }
        guard let destination = entry.takeDestination() else {
            validation = "Enter a direct HTTPS address with a public domain and a plain path."
            entry.focus()
            return
        }
        validation = nil
        model.reviewConnection(WidgetSecretBinding(source: source, destination: destination), in: current)
    }

    private func submit() {
        guard !model.saving, current == opened else { return }
        validation = nil
        switch request {
        case .add:
            if !preparing { submitRequest &+= 1 }
        case .replace:
            guard let input = entry.takeInput() else { return }
            let name = alias
            Task { await model.apply(opened, alias: name, input: input) }
        case .authorize: return
        case .revoke, .delete, .repair:
            if let event = NSApp?.currentEvent, event.type == .keyDown, event.isARepeat { return }
            Task { await model.apply(opened) }
        }
    }
}
