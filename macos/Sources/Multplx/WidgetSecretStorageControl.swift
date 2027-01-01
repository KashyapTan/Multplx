import SwiftUI

extension Notification.Name {
    static let widgetSecretSessionDidLock = Notification.Name("Multplx.WidgetSecretSessionDidLock")
}

enum WidgetSecretStorageAction: Equatable {
    case prompt(SecretVaultPrompt), save(temporary: Bool), unavailable

    init(storage: WidgetSecretStorage, status: WidgetSecretStatus?, temporary: Bool) {
        guard storage != .unavailable, let status else { self = .unavailable; return }
        if temporary { self = .save(temporary: true); return }
        switch status {
        case .needsSetup: self = .prompt(.setup)
        case .locked: self = .prompt(.unlock)
        case .keychain, .unlocked, .session: self = .save(temporary: false)
        case .unavailable: self = .unavailable
        }
    }
}

/// Shared with the composer. Unlocking only makes the permanent store
/// available. Saving an item still requires a separate, explicit gesture.
struct WidgetSecretStorageControl: View {
    let vault: WidgetSecretVault
    let scope: WidgetSecretScope
    let isCurrent: @MainActor () -> Bool
    @Binding var busy: Bool
    @Binding var temporary: Bool
    let actionTitle: String
    let cancel: (() -> Void)?
    let submitRequest: Int
    let onReady: @MainActor (Bool) async -> Void

    @State private var status: WidgetSecretStatus?
    @State private var prompt: SecretVaultPrompt?
    @State private var refresh = UUID()

    init(vault: WidgetSecretVault, scope: WidgetSecretScope, isCurrent: @escaping @MainActor () -> Bool,
         busy: Binding<Bool>, temporary: Binding<Bool>, actionTitle: String = "Save & Attach",
         status: WidgetSecretStatus? = nil, cancel: (() -> Void)? = nil, submitRequest: Int = 0,
         onReady: @escaping @MainActor (Bool) async -> Void) {
        self.vault = vault
        self.scope = scope
        self.isCurrent = isCurrent
        _busy = busy
        _temporary = temporary
        self.actionTitle = actionTitle
        _status = State(initialValue: status)
        self.cancel = cancel
        self.submitRequest = submitRequest
        self.onReady = onReady
    }

    private var action: WidgetSecretStorageAction {
        WidgetSecretStorageAction(storage: vault.storage, status: status, temporary: temporary)
    }

    private var title: String {
        switch action {
        case .prompt(.setup): "Set Up Vault…"
        case .prompt(.unlock): "Unlock…"
        case .unavailable: status == nil ? "Checking…" : "Unavailable"
        case .save where cancel == nil: actionTitle
        case .save where temporary || status == .session: "Save until quit"
        case .save where status == .keychain: "Save in Keychain"
        case .save: actionTitle
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            if vault.storage == .archive || vault.storage == .keychain {
                Toggle("Use until quit", isOn: $temporary).toggleStyle(.checkbox).astraControlHover()
                    .help("Keep only this secret in memory until you quit Multplx.")
                    .accessibilityIdentifier(cancel == nil ? "composer-secret-temporary" : "secret-temporary")
            }
            Spacer()
            if busy && prompt == nil {
                ProgressView().controlSize(.small).accessibilityLabel("Saving secret")
            }
            if let cancel {
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            }
            Button(title, action: submit)
                .buttonStyle(AstraButtonStyle(primary: true))
                .keyboardShortcut(cancel == nil ? KeyboardShortcut("s", modifiers: .command) : nil)
                .accessibilityIdentifier(cancel == nil ? "composer-secret-save" : "secret-confirm")
                .disabled(action == .unavailable)
        }
        .disabled(busy || !isCurrent())
        .onChange(of: submitRequest) { _, _ in submit() }
        .task(id: refresh) { await updateStatus() }
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretVaultDidChange, object: vault)) { _ in
            refresh = UUID()
        }
        .sheet(item: $prompt, onDismiss: {
            busy = false
            refresh = UUID()
        }) { request in
            SecretVaultAccessSheet(vault: vault, scope: scope, request: request, isCurrent: isCurrent)
        }
    }

    private func updateStatus() async {
        guard isCurrent() else { return }
        let current = await vault.status(in: scope)
        if !Task.isCancelled && isCurrent() { status = current }
    }

    private func submit() {
        guard !busy, isCurrent() else { return }
        // Holding the composer shortcut must never approve a second item.
        if let event = NSApp?.currentEvent, event.type == .keyDown, event.isARepeat { return }
        switch action {
        case .prompt(let request):
            busy = true
            prompt = request
        case .save(let temporary):
            busy = true
            Task {
                defer { busy = false }
                guard isCurrent() else { return }
                await onReady(temporary)
                await updateStatus()
            }
        case .unavailable: break
        }
    }
}

enum SecretVaultPrompt: String, Identifiable {
    case setup, unlock
    var id: Self { self }

    @MainActor
    func open(vault: WidgetSecretVault, scope: WidgetSecretScope, password: WidgetSecretInput,
              confirmation: WidgetSecretInput?, isCurrent: @MainActor () -> Bool) async throws {
        defer {
            password.discard()
            confirmation?.discard()
        }
        let expected: WidgetSecretStatus = self == .setup ? .needsSetup : .locked
        guard isCurrent(), await vault.status(in: scope) == expected,
              !Task.isCancelled, isCurrent() else { throw WidgetSecretError.stale }
        switch self {
        case .setup:
            guard let confirmation else { throw WidgetSecretError.mismatch }
            try await vault.setup(password: password, confirmation: confirmation, in: scope)
        case .unlock:
            try await vault.unlock(password: password, in: scope)
        }
        if Task.isCancelled || !isCurrent() {
            await vault.lock()
            throw WidgetSecretError.stale
        }
    }
}

struct SecretVaultAccessSheet: View {
    let vault: WidgetSecretVault
    let scope: WidgetSecretScope
    let request: SecretVaultPrompt
    let isCurrent: @MainActor () -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var password = SecretEntryHandle()
    @State private var confirmation = SecretEntryHandle()
    @State private var byteCount = 0
    @State private var hasConfirmation = false
    @State private var issue: String?
    @State private var operation: Task<Void, Never>?

    private var setup: Bool { request == .setup }
    private var busy: Bool { operation != nil }
    var canSubmit: Bool { isCurrent() && (!setup || ((20...256).contains(byteCount) && hasConfirmation)) }

    static func guidance(for byteCount: Int) -> String {
        switch byteCount {
        case 0: "Aim for at least 20 characters."
        case 1..<19: "\(20 - byteCount) more English letters will reach the minimum."
        case 19: "One more letter will reach the minimum."
        case 20...256: "Long enough."
        default: "Too long. Shorten the passphrase."
        }
    }

    private var lengthHelp: String {
        let count = byteCount == 1 ? "1 byte" : "\(byteCount) bytes"
        return "Current length is \(count). Use 20–256 UTF-8 bytes."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AstraLabel(setup ? "Set up encrypted vault" : "Unlock vault", icon: "credentials")
                .font(.astra(.title3, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if setup {
                Text("Use a few words. If you lose this passphrase, you can’t recover your saved secrets.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            SecretEntry(handle: password, purpose: setup ? .setup : .unlock,
                        lengthChanged: { count in
                            if setup { byteCount = count }
                            issue = nil
                        },
                        submit: setup ? confirmation.focus : submit)
                .frame(height: 20).astraField().privacySensitive()
            if setup {
                AstraLabel(Self.guidance(for: byteCount),
                           icon: (20...256).contains(byteCount) ? "circle-check" : "circle-info")
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                    .help(Text(verbatim: lengthHelp))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: Self.guidance(for: byteCount) + " " + lengthHelp))
                SecretEntry(handle: confirmation, purpose: .confirmation, lengthChanged: { count in
                    hasConfirmation = count > 0
                    issue = nil
                }, submit: submit)
                    .frame(height: 20).astraField().privacySensitive()
            }
            if let issue {
                AstraLabel(issue, icon: "circle-alert").fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                AstraRefreshIndicator(refreshing: busy, label: "Opening vault")
                Spacer()
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(setup ? "Create Vault" : "Unlock", action: submit)
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("secret-open-vault")
            }
        }
        .font(.astra(.body)).padding(22).frame(width: 420, alignment: .leading)
        .astraPanel().buttonStyle(AstraButtonStyle())
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .astraModalClose(disabled: busy, close: cancel)
        .onChange(of: isCurrent()) { _, current in
            if !current { clear(); dismiss() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretSessionDidLock, object: vault)) { _ in
            clear()
            dismiss()
        }
        .onDisappear(perform: clear)
    }

    private func clear() {
        operation?.cancel()
        password.clear()
        confirmation.clear()
        byteCount = 0
        hasConfirmation = false
    }

    private func cancel() {
        guard !busy else { return }
        clear()
        dismiss()
    }

    private func submit() {
        guard !busy, canSubmit, let input = password.takeInput() else { return }
        let repeated = setup ? confirmation.takeInput() : nil
        byteCount = 0
        hasConfirmation = false
        issue = nil
        operation = Task {
            defer { operation = nil }
            do {
                try await request.open(vault: vault, scope: scope, password: input,
                                       confirmation: repeated, isCurrent: isCurrent)
                dismiss()
            } catch {
                issue = (error as? WidgetSecretError)?.errorDescription ?? "Couldn’t open the vault. Try again."
            }
        }
    }
}
