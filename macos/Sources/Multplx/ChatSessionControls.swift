import SwiftUI

struct ChatSessionControls: View {
    let telemetry: ChatSessionTelemetry
    let slash: ComposerSlashContext?
    var onSettingClosed: () -> Void = {}
    @Environment(\.sessionSetting) private var openSetting
    @State private var pickerClosing = false
    @State private var contextHovered = false
    @State private var detailsHovered = false
    @State private var contextPinned = false
    @State private var contextPresented = false

    private var contextFraction: Double? {
        guard let used = telemetry.contextUsed, let limit = telemetry.contextLimit, limit > 0 else { return nil }
        return Double(used) / Double(limit)
    }

    private var contextPercent: String? {
        contextFraction.map { $0.formatted(.percent.precision(.fractionLength(0))) }
    }

    var body: some View {
        HStack(spacing: 2) {
            contextButton
            settingButton(.model, label: telemetry.model ?? "Model")
            settingButton(.effort, label: telemetry.effort.map(ChatSessionSetting.effortLabel) ?? "Effort")
            if slash?.supportsPermissions == true { settingButton(.permissions, label: "Permissions") }
        }
        .font(.system(size: 12, weight: .medium))
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-session-controls")
        .onDisappear { openSetting.wrappedValue = nil }
        .onChange(of: slash?.sourceID) { _, _ in openSetting.wrappedValue = nil }
        .onChange(of: openSetting.wrappedValue) { previous, current in
            if previous != nil && current == nil { onSettingClosed() }
        }
    }

    private var contextButton: some View {
        Button {
            contextPinned = !contextPinned
        } label: {
            AstraIcon("chart-pie", size: 16)
                .foregroundStyle(AstraStyle.muted)
            .frame(width: 29, height: 30)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Context window")
        .accessibilityValue(contextPercent.map { "\($0) used" } ?? "Usage unavailable")
        .accessibilityIdentifier("chat-session-context")
        .onHover { contextHovered = $0 }
        .task(id: contextHovered || detailsHovered || contextPinned) {
            let show = contextHovered || detailsHovered || contextPinned
            if !show {
                do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            }
            contextPresented = show && openSetting.wrappedValue == nil
        }
        .popover(isPresented: $contextPresented, arrowEdge: .bottom) {
            contextDetails.onHover { detailsHovered = $0 }
        }
        .onChange(of: contextPresented) { _, visible in
            if !visible {
                contextPinned = false
                detailsHovered = false
            }
        }
    }

    private var contextDetails: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Context window").font(.system(size: 13, weight: .semibold))
            if let contextPercent {
                Text("\(contextPercent) used")
                if let contextFraction {
                    ProgressView(value: min(max(contextFraction, 0), 1)).tint(AstraStyle.text)
                        .frame(width: 192).accessibilityHidden(true)
                }
            }
            if let used = telemetry.contextUsed, let limit = telemetry.contextLimit {
                Text("\(used.formatted()) / \(limit.formatted()) tokens")
            } else if let used = telemetry.contextUsed {
                Text("\(used.formatted()) tokens used")
            } else if let limit = telemetry.contextLimit {
                Text("\(limit.formatted()) token limit")
                Text("Usage unavailable").foregroundStyle(.secondary)
            } else {
                Text("Usage unavailable").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .padding(16)
        .fixedSize()
        .astraPanel()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-context-details")
    }

    private func settingButton(_ setting: ChatSessionSetting, label: String) -> some View {
        Button {
            contextPinned = false
            contextPresented = false
            openSetting.wrappedValue = setting
        } label: {
            HStack(spacing: 5) {
                if setting == .permissions { AstraIcon("shield-check", size: 16) }
                Text(verbatim: label).lineLimit(1)
                if setting != .permissions { AstraIcon("chevron-down", size: 12) }
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 7)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
            .foregroundStyle(AstraStyle.muted)
        }
        .disabled(slash == nil || pickerClosing)
        .accessibilityLabel(setting.title)
        .accessibilityValue(label)
        .accessibilityIdentifier("chat-session-" + setting.rawValue)
        .help(setting.title)
        .anchorPreference(key: SessionPickerAnchor.self, value: .bounds) { bounds in
            guard openSetting.wrappedValue == setting, let slash else { return nil }
            return SessionPickerAnchor(button: bounds, slash: slash, onPickerClosing: { pickerClosing = $0 })
        }
    }
}

private enum ChatSessionSetting: String {
    case model, effort, permissions

    var title: String {
        switch self {
        case .model: "Model"
        case .effort: "Reasoning effort"
        case .permissions: "Permissions"
        }
    }
    var invocation: String { "/" + rawValue }

    static func effortLabel(_ value: String) -> String {
        value == "xhigh" ? "Extra High" : value.capitalized
    }
}

private struct SessionSettingKey: EnvironmentKey {
    static let defaultValue: Binding<ChatSessionSetting?> = .constant(nil)
}

private extension EnvironmentValues {
    var sessionSetting: Binding<ChatSessionSetting?> {
        get { self[SessionSettingKey.self] }
        set { self[SessionSettingKey.self] = newValue }
    }
}

private struct SessionPickerAnchor: PreferenceKey {
    let button: Anchor<CGRect>
    var composer: Anchor<CGRect>?
    let slash: ComposerSlashContext
    let onPickerClosing: (Bool) -> Void

    static var defaultValue: SessionPickerAnchor? { nil }
    static func reduce(value: inout SessionPickerAnchor?, nextValue: () -> SessionPickerAnchor?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    func sessionPickerAnchor(primary: Bool) -> some View {
        transformAnchorPreference(key: SessionPickerAnchor.self, value: .bounds) { value, bounds in
            if primary { value?.composer = bounds }
        }
    }
}

/// Keep the bottom edge fixed above the draft as the provider's response replaces
/// the loading indicator. Both anchors and available space are in Chat's coordinates.
struct SessionPickerPlacement {
    let area: CGRect

    init(viewport: CGRect, composer: CGRect, button: CGRect, width: CGFloat) {
        let margin: CGFloat = 10
        let width = min(width, max(0, viewport.width - 2 * margin))
        let x = max(viewport.minX + margin, min(button.midX - width / 2, viewport.maxX - margin - width))
        let y = viewport.minY + margin
        let bottom = min(composer.minY, viewport.maxY) - margin
        area = CGRect(x: x, y: y, width: width, height: max(0, bottom - y))
    }
}

struct ChatSessionPickerHost: ViewModifier {
    let active: Bool
    @State private var setting: ChatSessionSetting?
    @State private var applying = false

    func body(content: Content) -> some View {
        content
            .disabled(setting != nil)
            .environment(\.sessionSetting, $setting)
            .overlayPreferenceValue(SessionPickerAnchor.self) { anchor in
                if let setting, let anchor, let composer = anchor.composer {
                    GeometryReader { geometry in
                        let area = SessionPickerPlacement(
                            viewport: CGRect(origin: .zero, size: geometry.size),
                            composer: geometry[composer], button: geometry[anchor.button],
                            width: setting == .permissions ? 440 : 310
                        ).area
                        Button { self.setting = nil } label: {
                            Color.clear.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(applying)
                        .accessibilityHidden(true)
                        .focusable(false)
                        ChatSessionPicker(setting: setting, slash: anchor.slash, onProviderPickerClosing: anchor.onPickerClosing,
                                          dismiss: { self.setting = nil }, applying: $applying)
                            .frame(width: area.width)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AstraStyle.line).allowsHitTesting(false))
                            .shadow(color: .black.opacity(0.22), radius: 9, y: 3)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("chat-session-picker")
                            .frame(height: area.height, alignment: .bottom)
                            .offset(x: area.minX, y: area.minY)
                            .id(setting)
                    }
                }
            }
            .onChange(of: active) { _, active in if !active { setting = nil } }
            .onChange(of: setting) { _, setting in if setting == nil { applying = false } }
    }
}

private struct ChatSessionPicker: View {
    let setting: ChatSessionSetting
    let slash: ComposerSlashContext
    let onProviderPickerClosing: (Bool) -> Void
    let dismiss: () -> Void
    @Binding var applying: Bool
    @State private var result: SlashResult?
    @State private var fallback: SlashResult?
    @State private var failure: String?
    @State private var optionHeight: CGFloat = 294

    var body: some View {
        Group {
            switch result {
            case .model(let request):
                options(request)
            case .setting(let request):
                NativeSettingView(request: request, onClose: dismiss, onApplying: { applying = $0 })
            default:
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    if let failure {
                        ScrollView { Text(failure).font(.callout).foregroundStyle(.secondary) }
                            .frame(maxHeight: 140)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(14)
            }
        }
        .astraPanel()
        .sheet(item: $fallback, onDismiss: dismiss) { result in
            switch result {
            case .console(let request):
                SlashConsoleView(request: request, compact: true, onPickerClosing: onProviderPickerClosing)
            case .readout(let request):
                NativeCommandReadoutView(readout: request)
            case .text(let request):
                NativeTextRequestView(request: request)
            default: EmptyView()
            }
        }
        .task {
            do {
                let response = try await slash.execute(SlashInvocation(setting.invocation))
                guard !Task.isCancelled else { return }
                switch response {
                case .model, .setting: result = response
                case .completed: dismiss()
                default: fallback = response
                }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    private var heading: some View {
        HStack {
            Text(setting.title).font(.headline)
            Spacer()
            Button(action: dismiss) { AstraIcon("x") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("picker-close")
                .keyboardShortcut(.cancelAction)
        }
    }

    private func options(_ request: CodexModelRequest) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            heading
            ScrollView {
                VStack(spacing: 2) {
                    if request.effortOnly, let model = request.models.first {
                        ForEach(model.efforts) { effort in
                            option(title: effort.title, detail: effort.detail,
                                   selected: request.currentEffort == effort.id, id: "effort-" + effort.id) {
                                apply(request, model: model, effort: effort.id)
                            }
                        }
                    } else {
                        ForEach(request.models) { model in
                            option(title: model.title, detail: model.description,
                                   selected: request.currentModel == model.id, id: "model-" + model.id) {
                                let effort = model.efforts.first { $0.id == request.currentEffort }?.id ?? model.defaultEffort
                                apply(request, model: model, effort: effort)
                            }
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { min($0.size.height, 294) } action: { optionHeight = $0 }
            }
            .frame(idealHeight: optionHeight, maxHeight: optionHeight)
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(13)
        .disabled(applying)
    }

    private func option(title: String, detail: String, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button {
            if selected { dismiss() } else { action() }
        } label: {
            HStack(alignment: .top, spacing: 9) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.system(size: 13, weight: .medium))
                    if !detail.isEmpty {
                        Text(verbatim: detail).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if selected { AstraIcon("check", size: 15) }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .astraSelection(selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("chat-session-option-" + id)
    }

    private func apply(_ request: CodexModelRequest, model: CodexSlashModel, effort: String?) {
        guard !applying else { return }
        applying = true
        failure = nil
        Task {
            defer { applying = false }
            do { try await request.apply(model, effort); dismiss() }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
