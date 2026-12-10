import SwiftUI
import SwiftTerm

struct SlashConsoleView: View {
    let request: SlashConsoleRequest
    var compact = false
    var onPickerClosing: (Bool) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var session: SlashConsoleSession?
    @State private var error: String?
    @State private var terminalReady = false
    @State private var terminal: LocalProcessTerminalView?
    @State private var activating = false
    @State private var activated = false
    @State private var activationTask: Task<Void, Never>?
    @State private var openConsole = false

    var body: some View {
        let available = NSScreen.main?.visibleFrame.size
        let size = compact
            ? CGSize(width: min(688, (available?.width ?? 720) - 40), height: min(384, (available?.height ?? 420) - 40))
            : ConsoleSheetLayout.size(on: available)
        VStack(alignment: .leading, spacing: 9) {
            if let reason = request.manualReason, !openConsole {
                Text(reason).font(.callout)
                if !request.invocation.isBrowser {
                    Text(request.invocation.text).monospaced().textSelection(.enabled)
                }
                HStack {
                    Button("Back to chat") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Open provider console") { openConsole = true }
                }
            } else {
                if request.manualReason != nil, !request.invocation.isBrowser {
                    Text(request.invocation.text).font(.callout.monospaced()).textSelection(.enabled)
                }
                console
            }
        }
        .padding(16)
        .frame(width: size.width, height: request.manualReason != nil && !openConsole ? 155 : size.height)
        .accessibilityIdentifier("slash-console")
        .task(id: openConsole) {
            guard request.manualReason == nil || openConsole else { return }
            do { session = try await request.resolve() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onChange(of: terminalReady) { _, ready in
            if ready { activate() }
        }
        .onDisappear {
            session?.onClose?()
            guard compact, let close = session?.closeOwnedPicker, let activationTask else {
                activationTask?.cancel()
                return
            }
            onPickerClosing(true)
            Task {
                await activationTask.value
                await close()
                onPickerClosing(false)
            }
        }
    }

    @ViewBuilder private var console: some View {
        if let error, session != nil {
            HStack {
                Label(error, systemImage: "info.circle").font(.callout).textSelection(.enabled)
                Spacer()
                if !activated, session?.command != nil {
                    Button("Try Command Again") { activate() }.disabled(activating)
                }
            }
        }
        if let open = session?.openExternal {
            Text("Continue in the selected cmux terminal. Enter the command when the provider is ready.")
            if request.manualReason == nil {
                Text(request.invocation.text).monospaced().textSelection(.enabled)
            }
            HStack {
                Button("Back to chat") { dismiss() }
                Button("Open cmux") {
                    activationTask = Task {
                        activating = true
                        defer { activating = false }
                        do { try await open(); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(activating)
            }
        } else {
            ConsolePane(command: session?.command, error: error, close: { dismiss() },
                        title: request.title, onReady: { terminal = $0; terminalReady = true })
        }
    }

    private func activate() {
        guard let session, !activating, !activated else { return }
        activating = true
        error = nil
        activationTask = Task {
            defer { activating = false }
            do {
                // The transport checks the live recipient and composer again before sending keys.
                if let activate = session.activateInTerminal, let terminal {
                    try await activate(request.invocation, SlashTerminalInput(terminal: terminal))
                } else if let activate = session.activate {
                    try await activate(request.invocation)
                }
                activated = true
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

extension SlashTerminalInput {
    @MainActor
    init(terminal: LocalProcessTerminalView) {
        self.init(snapshot: { [weak terminal] in
            guard let terminal, terminal.process.running,
                  let snapshot = terminal.terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)),
                  let row = snapshot.rows.firstIndex(where: { $0.absoluteRow == snapshot.cursorRow }) else { return nil }
            let screen = SlashTerminalScreen(snapshot.rows.map(\.text).joined(separator: "\n"), y: row)
            let draft = snapshot.rows[row].cells.dropFirst(snapshot.cursorColumn).contains { cell in
                !cell.isBlank && !cell.text.trimmingCharacters(in: .whitespaces).isEmpty && !cell.isSlashPlaceholder
            }
            return (screen, snapshot.cursorColumn, draft)
        }, send: { [weak terminal] text in terminal?.send(txt: text) })
    }
}

private extension TerminalCellSnapshot {
    var isSlashPlaceholder: Bool {
        if attribute.style.contains(.dim) { return true }
        switch attribute.fg {
        case .ansi256(let code): return code == 8 || (232...243).contains(code)
        case .trueColor(let red, let green, let blue):
            return (Int(red) * 299 + Int(green) * 587 + Int(blue) * 114) / 1000 <= 128
        default: return false
        }
    }
}

struct CodexSlashModelView: View {
    let request: CodexModelRequest
    var onApplied: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var selection: CodexSlashModel?
    @State private var effort: String?
    @State private var applying = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.effortOnly ? "Reasoning effort" : "Model and reasoning effort")
                .font(.title2.weight(.semibold))
            if !request.effortOnly {
                Picker("Model", selection: $selection) {
                    ForEach(request.models) { model in
                        Text(model.title).tag(Optional(model))
                    }
                }
                .accessibilityIdentifier("slash-model-picker")
            }
            if let selection {
                if !selection.description.isEmpty {
                    Text(selection.description).font(.callout).foregroundStyle(.secondary)
                }
                if !selection.efforts.isEmpty {
                    Picker("Reasoning effort", selection: $effort) {
                        ForEach(selection.efforts) { option in
                            Text(option.title).tag(Optional(option.id))
                        }
                    }
                    .accessibilityIdentifier("slash-effort-picker")
                    if let detail = selection.efforts.first(where: { $0.id == effort })?.detail, !detail.isEmpty {
                        Text(detail).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                Button("Apply") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(applying || selection == nil)
                    .accessibilityIdentifier("slash-model-apply")
            }
        }
        .padding(23)
        .frame(width: 430)
        .interactiveDismissDisabled(applying)
        .onAppear {
            selection = request.models.first { $0.id == request.currentModel } ?? request.models.first
            effort = initialEffort(selection)
        }
        .onChange(of: selection) { _, model in effort = initialEffort(model) }
    }

    private func initialEffort(_ model: CodexSlashModel?) -> String? {
        guard let model else { return nil }
        if model.id == request.currentModel, let current = request.currentEffort,
           model.efforts.contains(where: { $0.id == current }) { return current }
        return model.efforts.first(where: { $0.id == model.defaultEffort })?.id ?? model.efforts.first?.id
    }

    private func apply() {
        guard let selection, !applying else { return }
        applying = true
        error = nil
        Task {
            defer { applying = false }
            do {
                try await request.apply(selection, effort)
                onApplied()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct NativeSettingView: View {
    let request: NativeSettingRequest
    var onApplied: (String?) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var confirming: NativeSettingOption?
    @State private var applying = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.title).font(.headline)
            if let detail = request.detail {
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(request.sections) { section in
                        VStack(alignment: .leading, spacing: 3) {
                            if let title = section.title { Text(title).font(.subheadline.weight(.medium)) }
                            ForEach(section.options) { option in
                                Button {
                                    if option.confirmation != nil { confirming = option }
                                    else { apply(option) }
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(verbatim: option.title).font(.callout.weight(.medium))
                                            if !option.detail.isEmpty {
                                                Text(verbatim: option.detail).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        if option.isSelected {
                                            Image(systemName: "checkmark").foregroundStyle(.tint)
                                                .accessibilityLabel("Current")
                                        }
                                    }
                                    .padding(5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(applying || confirming != nil || !option.isEnabled || option.isSelected)
                                .accessibilityIdentifier("native-setting-option-" + option.id)
                            }
                        }
                    }
                }
            }
            .frame(idealHeight: min(CGFloat(request.sections.reduce(0) { $0 + $1.options.count }) * 50, 330),
                   maxHeight: 330)
            if let confirming {
                Divider()
                Text(confirming.confirmation ?? "").font(.callout)
                HStack {
                    Spacer()
                    Button("Back") { self.confirming = nil }.keyboardShortcut(.cancelAction).disabled(applying)
                    Button("Confirm change") { apply(confirming) }
                        .disabled(applying)
                        .accessibilityIdentifier("native-setting-confirm")
                }
            } else {
                HStack {
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("native-setting-error")
            }
        }
        .padding(16)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("native-setting-picker")
        .interactiveDismissDisabled(applying)
    }

    private func apply(_ option: NativeSettingOption) {
        guard !applying, option.isEnabled else { return }
        applying = true
        error = nil
        Task {
            defer { applying = false }
            do {
                try await request.apply(option.id)
                onApplied(option.draftInsertion)
                dismiss()
            } catch {
                confirming = nil
                self.error = error.localizedDescription
            }
        }
    }
}

struct NativeCommandReadoutView: View {
    let readout: NativeCommandReadout
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(readout.title).font(.headline)
            if let detail = readout.detail {
                Text(verbatim: detail).font(.callout).textSelection(.enabled)
            }
            if !readout.fields.isEmpty {
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                        ForEach(readout.fields) { field in
                            GridRow(alignment: .top) {
                                Text(field.label).foregroundStyle(.secondary)
                                Text(verbatim: field.value).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(idealHeight: min(CGFloat(readout.fields.count) * 32, 280), maxHeight: 280)
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("native-command-readout")
    }
}

struct NativeTextRequestView: View {
    let request: NativeTextRequest
    var onApplied: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var text = ""
    @State private var applying = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(.headline)
            TextField(request.placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .disabled(applying)
                .accessibilityIdentifier("native-command-input")
            if let error {
                Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                Button("Save") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(applying || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 390)
        .interactiveDismissDisabled(applying)
        .onAppear {
            text = request.initialValue
            focused = true
        }
    }

    private func apply() {
        guard !applying else { return }
        applying = true
        error = nil
        Task {
            defer { applying = false }
            do {
                try await request.apply(text)
                onApplied()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
