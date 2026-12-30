import SwiftUI

struct ComposerSecretReview: View {
    let paste: ComposerSecretPaste
    let vault: WidgetSecretVault
    let scope: WidgetSecretScope?
    let isCurrent: @MainActor () -> Bool
    let attach: (ComposerSecretReference) -> Bool
    let finish: () -> Void
    let cancel: () -> Void

    @State private var saving = false
    @State private var temporary = false
    @State private var attached: [ComposerSecretReference] = []
    @State private var problem: String?

    private var canOfferStorage: Bool {
        vault.storage != .unavailable && problem == nil
            && paste.references.indices.contains(attached.count)
    }

    private var location: String {
        if temporary || vault.storage == .session { return "In memory until you quit" }
        return vault.storage == .keychain ? "In Keychain on this Mac" : "In your encrypted vault on this Mac"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                AstraLabel("Paste Secret", icon: "shield-check")
                    .font(.astra(.title2, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if paste.references.count > 1, attached.count < paste.references.count {
                    Text(verbatim: "\(attached.count + 1) of \(paste.references.count)")
                }
            }
            Text(paste.explicit ? "Save all copied text as one private value."
                 : "Only recognized values are protected. Review the rest before sending.")
            if !attached.isEmpty {
                Text(verbatim: "Saved and attached: " + attached.map(\.alias).joined(separator: ", "))
            }
            if let problem {
                Text(verbatim: problem).foregroundStyle(.orange)
            } else if scope != nil && canOfferStorage && isCurrent() {
                Text(verbatim: paste.alias(at: attached.count, temporary: temporary))
                    .font(.astra(.body, weight: .medium))
                Text(verbatim: location)
                Text("Only the name is attached. Sending it grants no access. Manage access in Settings → Secrets.")
                if paste.references.count > 1 {
                    Text("Approve each value separately. If you stop, earlier saves and names stay in place.")
                }
            } else {
                Text("Secret storage is unavailable for this conversation. Check Settings → Secrets.")
                    .foregroundStyle(.secondary)
            }
            if !paste.remainder.isEmpty {
                Text("The remaining text goes into your draft after the last save or when you choose Keep other text.")
            }
            Text("Your clipboard stays unchanged. Files and images are excluded.")
                .font(.astra(.callout)).foregroundStyle(.secondary)
            if let scope, canOfferStorage {
                WidgetSecretStorageControl(vault: vault, scope: scope, isCurrent: isCurrent,
                                           busy: $saving, temporary: $temporary) { useUntilQuit in
                    await save(in: scope, temporary: useUntilQuit)
                }
            }
            HStack {
                Button(attached.isEmpty ? "Cancel" : "Stop", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if !paste.remainder.isEmpty {
                    Button("Keep other text", action: finish)
                        .disabled(!isCurrent())
                        .help("Paste the remaining text without saving any more values.")
                }
            }
            .disabled(saving)
        }
        .buttonStyle(AstraButtonStyle())
        .font(.astra(.body))
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 448)
        .astraPanel()
        .astraModalClose(disabled: saving, close: cancel)
        .interactiveDismissDisabled(saving)
        .onReceive(NotificationCenter.default.publisher(for: .widgetSecretSessionDidLock, object: vault)) { _ in
            cancel()
        }
        .onDisappear { paste.discard() }
    }

    private func save(in scope: WidgetSecretScope, temporary: Bool) async {
        guard canOfferStorage, isCurrent() else { return }
        do {
            let saved = try await paste.save(at: attached.count, in: vault, scope: scope,
                                             temporary: temporary, isCurrent: isCurrent)
            guard attach(saved) else { throw ComposerSecretPaste.SaveError.savedButUnattached(saved) }
            attached.append(saved)
            self.temporary = false
            if attached.count == paste.references.count { finish() }
        } catch ComposerSecretPaste.SaveError.savedButUnattached(let saved) {
            paste.discard()
            problem = "Saved \(saved.alias), but the draft changed. No new name was attached. Check Settings → Secrets."
        } catch {
            // Errors from storage or IPC may contain sensitive details.
            problem = "Couldn’t finish this save. No new name was attached. Check Settings → Secrets before retrying."
        }
    }
}
