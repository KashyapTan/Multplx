import SwiftUI

struct ChatSessionControls: View {
    let telemetry: ChatSessionTelemetry
    let slash: ComposerSlashContext?
    var onSettingClosed: () -> Void = {}
    @State private var openSetting: ChatSessionSetting?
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
        .onChange(of: openSetting) { previous, current in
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
            if !contextPinned {
                do { try await Task.sleep(for: .milliseconds(show ? 180 : 240)) } catch { return }
            }
            contextPresented = show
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
        let presented = Binding<Bool>(get: { openSetting == setting }, set: { visible in
            if !visible, openSetting == setting { openSetting = nil }
        })
        return Button {
            contextPinned = false
            contextPresented = false
            openSetting = setting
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
        .popover(isPresented: presented, arrowEdge: .bottom) {
            if let slash {
                ChatSessionPicker(setting: setting, slash: slash, onProviderPickerClosing: { pickerClosing = $0 })
            }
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

private struct ChatSessionPicker: View {
    let setting: ChatSessionSetting
    let slash: ComposerSlashContext
    let onProviderPickerClosing: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var result: SlashResult?
    @State private var failure: String?
    @State private var applying = false

    var body: some View {
        Group {
            switch result {
            case .model(let request):
                options(request)
            case .console(let request):
                SlashConsoleView(request: request, compact: true, onPickerClosing: onProviderPickerClosing)
            case .setting(let request):
                NativeSettingView(request: request)
            case .readout(let request):
                NativeCommandReadoutView(readout: request)
            case .text(let request):
                NativeTextRequestView(request: request)
            case .completed, nil:
                VStack(alignment: .leading, spacing: 8) {
                    Text(setting.title).font(.headline)
                    if let failure {
                        Text(failure).font(.callout).foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(14)
                .frame(width: 265, alignment: .leading)
            }
        }
        .astraPanel()
        .task {
            do { result = try await slash.execute(SlashInvocation(setting.invocation)) }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    private func options(_ request: CodexModelRequest) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(setting.title).font(.headline)
            ScrollView {
                LazyVStack(spacing: 2) {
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
            }
            .frame(idealHeight: min(CGFloat(request.effortOnly ? request.models.first?.efforts.count ?? 1 : request.models.count) * 52, 294),
                   maxHeight: 294)
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(13)
        .frame(width: 310)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(applying)
        .accessibilityIdentifier("chat-session-picker")
    }

    private func option(title: String, detail: String, selected: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button {
            if selected { dismiss() } else { action() }
        } label: {
            HStack(alignment: .top, spacing: 9) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.system(size: 13, weight: .medium))
                    if !detail.isEmpty {
                        Text(verbatim: detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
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
