import SwiftUI

/// Close requests can arrive before SwiftUI's next layout pass. Both the
/// sheet and its credential controls read the same flags synchronously.
/// Text and file values remain private to the individual service editors.
@MainActor @Observable final class LibraryDraftProtection {
    var enteringSecrets = false
    var savingSecrets = false
    var hasClientID = false
    var authenticating = false
    var confirmDiscard = false

    var busy: Bool { savingSecrets || authenticating }
    var unsaved: Bool { enteringSecrets || hasClientID }
    var protected: Bool { busy || unsaved }

    func requestClose() -> Bool {
        guard !busy, !confirmDiscard else { return false }
        guard unsaved else { return true }
        confirmDiscard = true
        return false
    }
}

enum LibraryInspectionAnchor: Hashable { case credentials }

struct LibraryCredentialActionsReady: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension LibrarySettings {
    var editorPresented: Binding<Bool> {
        Binding(get: { active && (inspecting != nil || model.reviewing || !model.removals.isEmpty) },
                set: { if !$0 && active { closeEditor() } })
    }

    private func closeEditor() {
        guard !model.busy, protection.requestClose() else { return }
        if model.reviewing || !model.removals.isEmpty { model.back() }
        else { inspecting = nil }
    }

    func editor(width: CGFloat, height: CGFloat) -> some View {
        @Bindable var draft = protection
        let removing = model.removals
        let title = model.reviewing ? "Review tools" : !removing.isEmpty ? "Remove tools?" : inspecting?.name ?? "Tool"
        let disabled = model.busy || protection.busy
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(verbatim: title).font(SettingsLayout.sectionFont).lineLimit(2)
                    .truncationMode(.middle).help(title).accessibilityAddTraits(.isHeader)
                Spacer()
                if model.reviewing {
                    AstraInfoButton("About tool access") {
                        Text("Original files stay in place. Review destinations and roles before applying.")
                        if let notice = model.serverPermissions { Text(verbatim: notice) }
                        Button("Check selected sources") { rescan() }
                            .disabled(!connected || model.scanning)
                            .accessibilityIdentifier("library-check-sources")
                    }.accessibilityIdentifier("library-review-info")
                }
                AstraIconButton("Close", icon: "x", action: closeEditor)
                    .disabled(disabled)
                    .accessibilityValue(protection.unsaved ? "Unsaved credentials" : "")
                    .accessibilityIdentifier("library-close")
            }.padding(.horizontal, 22).frame(minHeight: 62)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                connectionNotice
                if model.reviewing {
                    review
                } else if !removing.isEmpty {
                    removal(removing)
                } else if let item = inspecting {
                    inspection(item)
                }
            }.padding(22)
        }
        .frame(width: min(580, max(344, width)), height: min(610, max(330, height)))
        .font(.astra(.body))
        .background(AstraStyle.card)
        .foregroundStyle(AstraStyle.text)
        .buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(disabled || protection.unsaved)
        .astraAlert("Discard unsaved credentials?", isPresented: $draft.confirmDiscard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard", role: .destructive) {
                guard !protection.busy, !model.busy else { return }
                inspecting = nil
            }
        }
        .onExitCommand { closeEditor() }
        .astraModalClose(disabled: disabled, close: closeEditor)
    }

    private func inspection(_ original: LibraryItem) -> some View {
        let latest = model.item(id: original.id)
        let item = latest ?? original
        let stale = latest == nil || model.catalog?.cachedIDs.contains(item.id) == true
        return VStack(alignment: .leading, spacing: 12) {
            if stale { Text("Showing saved details. Wait for verification before making changes.") }
            ScrollViewReader { reader in
                AstraScrollView {
                    LibraryRow(workspace: workspace, model: model, item: item, scope: scope(item),
                               rescan: rescan, navigate: navigate.map { navigate in
                                   { destination in
                                       inspecting = nil
                                       navigate(destination)
                                   }
                               }, expanded: true, protection: protection)
                        .disabled(stale || model.busy)
                }
                .onPreferenceChange(LibraryCredentialActionsReady.self) { ready in
                    // The original button fits before the form expands. Wait for the new
                    // action row to be laid out, then reveal once without following edits.
                    guard ready, protection.enteringSecrets else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        reader.scrollTo(LibraryInspectionAnchor.credentials, anchor: .top)
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                if !stale && model.canSelect(item) {
                    let selected = model.selected[item.id] != nil
                    Button(selected ? "Deselect tool" : "Select tool") {
                        model.select(item, !selected)
                        closeEditor()
                    }.buttonStyle(AstraButtonStyle(primary: true)).disabled(protection.protected || model.busy)
                }
            }
        }
    }
}
