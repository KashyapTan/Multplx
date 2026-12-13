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
                AstraLabel(request.title, icon: "square-terminal").font(.system(size: 17, weight: .semibold))
                Text(reason).font(.callout)
                if !request.invocation.isBrowser {
                    Text(request.invocation.text).monospaced().textSelection(.enabled)
                }
                HStack {
                    Button("Back to chat") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Open provider console") { openConsole = true }.buttonStyle(AstraButtonStyle(primary: true))
                }
            } else {
                if request.manualReason != nil, !request.invocation.isBrowser {
                    Text(request.invocation.text).font(.callout.monospaced()).textSelection(.enabled)
                }
                console
            }
        }
        .padding(16)
        .frame(width: request.manualReason != nil && !openConsole ? min(520, size.width) : size.width,
               height: request.manualReason != nil && !openConsole ? nil : size.height)
        .buttonStyle(AstraButtonStyle()).astraPanel()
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
                AstraLabel(error, icon: "circle-info").font(.callout).textSelection(.enabled)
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
                }.buttonStyle(AstraButtonStyle(primary: true)).disabled(activating)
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
                .font(.system(size: 18, weight: .semibold))
            Divider()
            if !request.effortOnly {
                Picker("Model", selection: $selection) {
                    ForEach(request.models) { model in
                        Text(model.title).tag(Optional(model))
                    }
                }
                .padding(10).astraCard()
                .accessibilityIdentifier("slash-model-picker")
            }
            if let selection {
                if !selection.description.isEmpty {
                    Text(selection.description).font(.callout).foregroundStyle(AstraStyle.muted)
                }
                if !selection.efforts.isEmpty {
                    Picker("Reasoning effort", selection: $effort) {
                        ForEach(selection.efforts) { option in
                            Text(option.title).tag(Optional(option.id))
                        }
                    }
                    .padding(10).astraCard()
                    .accessibilityIdentifier("slash-effort-picker")
                    if let detail = selection.efforts.first(where: { $0.id == effort })?.detail, !detail.isEmpty {
                        Text(detail).font(.callout).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
            if let error { AstraLabel(error, icon: "circle-alert").foregroundStyle(AstraStyle.text) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                Button("Apply") { apply() }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(applying || selection == nil)
                    .accessibilityIdentifier("slash-model-apply")
            }
        }
        .padding(23)
        .frame(width: 460)
        .buttonStyle(AstraButtonStyle()).astraPanel()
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
    private static var maximumOptionsHeight: CGFloat {
        min(480, max(120, (NSScreen.main?.visibleFrame.height ?? 720) - 246))
    }

    let request: NativeSettingRequest
    var onApplied: (String?) -> Void = { _ in }
    var onClose: (() -> Void)?
    var onApplying: (Bool) -> Void = { _ in }
    @Environment(\.dismiss) private var dismissSheet
    private func dismiss() {
        if let onClose { onClose() } else { dismissSheet() }
    }

    @State private var confirming: NativeSettingOption?
    @State private var applying = false
    @State private var error: String?
    @State private var optionsHeight = Self.maximumOptionsHeight

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(request.title)
                .font(.system(size: 17, weight: .semibold))
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .accessibilityAddTraits(.isHeader)
            Divider()
            options
            Divider()
            footer
        }
        .frame(width: onClose == nil ? 440 : nil)
        .buttonStyle(AstraButtonStyle()).astraPanel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("native-setting-picker")
        .onChange(of: applying) { _, value in onApplying(value) }
        .interactiveDismissDisabled(applying)
    }

    private var options: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let detail = request.detail {
                    Text(verbatim: detail)
                        .font(.callout)
                        .foregroundStyle(AstraStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                }
                ForEach(request.sections) { section in
                    if section.id != request.sections.first?.id {
                        Divider().padding(.horizontal, 20)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        if let title = section.title {
                            Text(verbatim: title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AstraStyle.muted)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(section.options, content: optionRow)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 11)
                }
            }
            .onGeometryChange(for: CGFloat.self) { [limit = Self.maximumOptionsHeight] geometry in
                min(geometry.size.height, limit)
            } action: { optionsHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealHeight: optionsHeight, maxHeight: optionsHeight)
        .accessibilityIdentifier("native-setting-options")
    }

    private func optionRow(_ option: NativeSettingOption) -> some View {
        Button {
            if option.confirmation != nil { confirming = option }
            else { apply(option) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: option.title)
                        .font(.callout.weight(option.isSelected ? .semibold : .medium))
                        .foregroundStyle(option.isEnabled || option.isSelected ? AstraStyle.text : AstraStyle.muted)
                    if !option.detail.isEmpty {
                        Text(verbatim: option.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(AstraStyle.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if option.isSelected {
                    AstraIcon("check", size: 16).foregroundStyle(AstraStyle.text)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .buttonStyle(NativeSettingRowStyle(selected: option.isSelected))
        .disabled(applying || confirming != nil || !option.isEnabled || option.isSelected)
        .accessibilityValue(option.isSelected ? "Current" : "")
        .accessibilityAddTraits(option.isSelected ? .isSelected : [])
        .accessibilityIdentifier("native-setting-option-" + option.id)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let confirming {
                Text(confirming.confirmation ?? "")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Back") { self.confirming = nil }.keyboardShortcut(.cancelAction).disabled(applying)
                    Button("Confirm change") { apply(confirming) }
                        .buttonStyle(AstraButtonStyle(primary: true))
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
                AstraLabel(error, icon: "circle-alert").font(.callout).foregroundStyle(AstraStyle.text)
                    .accessibilityIdentifier("native-setting-error")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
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

private struct NativeSettingRowStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let highlight = enabled && (hovered || configuration.isPressed)
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? AstraStyle.selection
                          : Color.primary.opacity(highlight ? (configuration.isPressed ? 0.13 : 0.075) : 0))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: highlight)
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct NativeCommandReadoutView: View {
    let readout: NativeCommandReadout
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(readout.title).font(.system(size: 18, weight: .semibold))
            Divider()
            if let detail = readout.detail {
                Text(verbatim: detail).font(.callout).textSelection(.enabled)
            }
            if !readout.fields.isEmpty {
                ScrollView {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                        ForEach(readout.fields) { field in
                            GridRow(alignment: .top) {
                                Text(field.label).foregroundStyle(AstraStyle.muted)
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
        .padding(22)
        .frame(width: 460)
        .buttonStyle(AstraButtonStyle()).astraPanel()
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
            Text(request.title).font(.system(size: 18, weight: .semibold))
            TextField(request.placeholder, text: $text)
                .astraField()
                .focused($focused)
                .disabled(applying)
                .accessibilityIdentifier("native-command-input")
            if let error {
                AstraLabel(error, icon: "circle-alert").font(.callout).foregroundStyle(AstraStyle.text)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                Button("Save") { apply() }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(applying || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 460)
        .buttonStyle(AstraButtonStyle()).astraPanel()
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
