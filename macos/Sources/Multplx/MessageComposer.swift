import AppKit
import SwiftUI

private enum ComposerMetrics {
    static let controlSize: CGFloat = 34
    static let controlSpacing: CGFloat = 6
    static let verticalTextInset: CGFloat = 8
}

enum MessageComposerLayout {
    case inline
    case primary(ChatSessionTelemetry?)

    var isPrimary: Bool {
        if case .primary = self { return true }
        return false
    }
}

/// Graph sheets are transient. The graph retains unsent content for its exact recipient.
@Observable final class MessageDraft {
    var text = ""
    var attachments: [ChatAttachment] = []
    var releasedAttachmentIDs: Set<UUID> = []
    var hasContent: Bool { !text.isEmpty || !attachments.isEmpty }
}

struct MessageComposer: View {
    @Environment(\.isEnabled) private var isEnabled
    static let draftChangeMessage = "Send or clear your draft, including attachments, before changing conversations."

    private struct Discovery: Equatable {
        let sourceID: UUID?
        let revision: Int
    }

    let placeholder: String
    let editorID: String
    var sendLabel = "Send"
    var sendActionTitle = "Send message"
    var editorHeight: CGFloat? = nil
    var expandsEditor = false
    var focusOnAppear = false
    var slash: ComposerSlashContext? = nil
    var layout: MessageComposerLayout = .inline
    var canSend: (String, [ChatAttachment]) -> Bool = { _, _ in true }
    var retainedDraft: MessageDraft? = nil
    var onBusyChanged: (Bool) -> Void = { _ in }
    var onCancel: (() -> Void)? = nil
    var onSent: (() -> Void)? = nil
    var onDraftStateChanged: (Bool) -> Void = { _ in }
    let onSend: (String, [ChatAttachment]) async throws -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatTextSize) private var textSize
    @State private var localDraft = MessageDraft()
    private var content: MessageDraft { retainedDraft ?? localDraft }
    private var draft: String {
        get { content.text }
        nonmutating set { content.text = newValue }
    }
    private var attachments: [ChatAttachment] {
        get { content.attachments }
        nonmutating set { content.attachments = newValue }
    }
    private var releasedAttachmentIDs: Set<UUID> {
        get { content.releasedAttachmentIDs }
        nonmutating set { content.releasedAttachmentIDs = newValue }
    }
    @State private var sending = false
    @State private var importing = false
    @State private var queuedImports: [ChatAttachmentSource] = []
    @State private var visible = false
    @State private var error: String?
    @State private var consoleDraft: ConsoleDraft?
    @State private var slashResult: SlashResult?
    @State private var submittedSlashDraft: String?
    @State private var nativeCommands: (discovery: Discovery, capabilities: NativeSlashCapabilities)?
    @State private var consoleCommands: (discovery: Discovery, commands: [SlashSuggestion])?
    @State private var selectedSuggestion: String?
    @State private var hiddenSuggestionsFor: String?
    @State private var focusRequest = 0

    private let store = ChatAttachmentStore()
    private var trimmedText: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var busy: Bool { sending || importing }
    private var isSlash: Bool { SlashInvocation.isCommand(draft) }
    private var showsSlashMenu: Bool {
        slash != nil && isSlash && attachments.isEmpty && hiddenSuggestionsFor != draft
            && !draft.drop(while: \.isWhitespace).contains(where: \.isWhitespace)
    }
    private var discovery: Discovery? {
        guard showsSlashMenu, let slash, slash.capabilities != nil else { return nil }
        return Discovery(sourceID: slash.sourceID, revision: slash.revision)
    }
    private var consoleDiscovery: Discovery? {
        guard showsSlashMenu, let slash, slash.consoleCommands != nil else { return nil }
        return Discovery(sourceID: slash.sourceID, revision: 0)
    }
    private var ready: Bool {
        !busy && (isSlash || ((!trimmedText.isEmpty || !attachments.isEmpty) && canSend(trimmedText, attachments)))
    }
    private var suggestions: [SlashSuggestion] {
        guard let slash, hiddenSuggestionsFor != draft, attachments.isEmpty else { return [] }
        let native = nativeCommands.flatMap { $0.discovery == discovery ? $0.capabilities.commands : nil }
        let console = consoleCommands.flatMap { $0.discovery == consoleDiscovery ? $0.commands : nil }
        if native != nil || console != nil {
            let names = Set((native ?? []).map(\.name))
            return SlashSuggestion.matching((native ?? []) + (console ?? []).filter { !names.contains($0.name) }, input: draft)
        }
        return slash.terminalSuggestions ? HarnessSlashCatalog.suggestions(for: slash.provider, input: draft) : []
    }
    private var cornerRadius: CGFloat { layout.isPrimary ? 20 : 13 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let slash, showsSlashMenu {
                slashMenu(slash.provider)
            }
            VStack(alignment: .leading, spacing: 6) {
                if !attachments.isEmpty {
                    AttachmentRow(attachments: attachments, onRemove: remove)
                        .disabled(busy)
                        .padding(.leading, layout.isPrimary ? 6 : ComposerMetrics.controlSize + ComposerMetrics.controlSpacing)
                        .transition(.opacity.combined(with: .offset(y: 3)))
                }
                inputArea
            }
            .padding(layout.isPrimary ? 13 : 8)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(AstraStyle.card)
                    .shadow(color: .black.opacity(layout.isPrimary ? 0.12 : 0), radius: 5, y: 3)
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(.primary.opacity(0.12))
                    .allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(editorID + "-container")
            .sessionPickerAnchor(primary: layout.isPrimary)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: attachments.map(\.id))

            if let error {
                HStack(spacing: 7) {
                    AstraIcon("circle-alert")
                    Text(error).textSelection(.enabled).accessibilityIdentifier(editorID + "-error")
                }.font(.callout).foregroundStyle(.orange)
            }

            if let onCancel {
                HStack {
                    Text("⇧ Return for a new line")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", role: .cancel) {
                        discardDraftAttachments()
                        onCancel()
                    }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(AstraButtonStyle())
                    .disabled(busy)
                    Button(sendActionTitle, action: submit)
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!ready)
                        .help(sendLabel)
                        .accessibilityLabel(sendLabel)
                        .accessibilityIdentifier(editorID + "-send")
                }
            }
        }
        .consoleDraft($consoleDraft)
        .sheet(item: $slashResult, onDismiss: { focusRequest += 1 }) { result in
            switch result {
            case .console(let request): SlashConsoleView(request: request)
            case .model(let request): CodexSlashModelView(request: request, onApplied: { finishSlash() })
            case .setting(let request): NativeSettingView(request: request, onApplied: { finishSlash(inserting: $0) })
            case .readout(let request): NativeCommandReadoutView(readout: request)
            case .text(let request): NativeTextRequestView(request: request, onApplied: { finishSlash() })
            case .completed: EmptyView()
            }
        }
        .task(id: discovery) {
            guard let discovery, let capabilities = slash?.capabilities else {
                nativeCommands = nil
                return
            }
            do {
                let result = try await capabilities()
                guard !Task.isCancelled else { return }
                nativeCommands = (discovery, result)
            } catch {
                if !Task.isCancelled { nativeCommands = nil }
            }
        }
        .task(id: consoleDiscovery) {
            guard let consoleDiscovery, let discover = slash?.consoleCommands else {
                consoleCommands = nil
                return
            }
            do {
                let commands = try await discover()
                guard !Task.isCancelled else { return }
                consoleCommands = (consoleDiscovery, commands)
            } catch {
                if !Task.isCancelled { consoleCommands = nil }
            }
        }
        .onChange(of: draft) { _, _ in selectedSuggestion = nil }
        .onChange(of: busy) { _, value in onBusyChanged(value) }
        .onChange(of: busy || !draft.isEmpty || !attachments.isEmpty, initial: true) { _, hasDraft in
            onDraftStateChanged(hasDraft)
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            onDraftStateChanged(false)
            queuedImports.removeAll()
            if !sending && retainedDraft == nil { discardDraftAttachments() }
        }
    }

    @ViewBuilder private var inputArea: some View {
        switch layout {
        case .inline:
            HStack(alignment: .top, spacing: ComposerMetrics.controlSpacing) {
                attachButton
                editor
                if onCancel == nil {
                    sendButton
                } else if busy {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(sending ? "Sending" : "Adding attachments")
                }
            }
        case .primary(let telemetry):
            VStack(alignment: .leading, spacing: 13) {
                editor.padding(.horizontal, 6)
                HStack(spacing: ComposerMetrics.controlSpacing) {
                    attachButton
                    Spacer(minLength: 8)
                    if let telemetry {
                        ChatSessionControls(telemetry: telemetry, slash: slash, onSettingClosed: { focusRequest += 1 })
                            .disabled(busy)
                    }
                    sendButton
                }
            }
        }
    }

    private var editor: some View {
        ComposerTextInput(text: Binding(get: { draft }, set: { draft = $0 }), placeholder: placeholder, identifier: editorID,
                          focusOnAppear: focusOnAppear, focusRequest: focusRequest, height: editorHeight, textSize: textSize,
                          onSubmit: submit, onAttachments: importAttachments, onCommand: handleCommand,
                          expands: expandsEditor)
            .overlay(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(placeholder)
                        .font(.system(size: textSize))
                        .foregroundStyle(.secondary)
                        .padding(.top, ComposerMetrics.verticalTextInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxHeight: expandsEditor ? (editorHeight ?? .infinity) : nil)
            .disabled(sending)
    }

    private var attachButton: some View {
        Button(action: pickFiles) {
            AstraIcon("plus", size: 19)
                .frame(width: ComposerMetrics.controlSize, height: ComposerMetrics.controlSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .help("Attach files")
        .accessibilityLabel("Attach files")
        .accessibilityIdentifier(editorID + "-attach")
    }

    @ViewBuilder private var sendButton: some View {
        if busy {
            ProgressView()
                .controlSize(.small)
                .frame(width: ComposerMetrics.controlSize, height: ComposerMetrics.controlSize)
                .accessibilityLabel(sending ? "Sending" : "Adding attachments")
        } else {
            Button(action: submit) {
                AstraIcon("arrow-up", size: layout.isPrimary ? 21 : 17)
            }
            .buttonStyle(ComposerSendStyle(circular: layout.isPrimary))
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!ready)
            .help(sendLabel)
            .accessibilityLabel(sendLabel)
            .accessibilityIdentifier(editorID + "-send")
        }
    }

    private func slashMenu(_ provider: ChatHarness) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(provider.displayName) commands")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
            if !suggestions.isEmpty {
                let listHeight = CGFloat(min(suggestions.count, 6)) * 26
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 1) {
                            ForEach(suggestions) { suggestion in
                                Button { select(suggestion) } label: {
                                    HStack(spacing: 10) {
                                        Text(suggestion.text).font(.system(.callout, design: .monospaced))
                                        Spacer(minLength: 2)
                                        if suggestion.consoleOnly {
                                            AstraIcon("terminal", size: 14).foregroundStyle(.secondary)
                                                .accessibilityLabel("Provider console")
                                        }
                                        if let detail = suggestion.detail ?? suggestion.inputHint {
                                            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                    .padding(.horizontal, 7)
                                    .frame(height: 25)
                                    .contentShape(Rectangle())
                                    .astraSelection(selectedSuggestion == suggestion.id)
                                }
                                .buttonStyle(.plain)
                                .id(suggestion.id)
                                .accessibilityIdentifier(editorID + "-slash-" + suggestion.id)
                            }
                        }
                    }
                    .frame(minHeight: expandsEditor ? 26 : listHeight, idealHeight: listHeight, maxHeight: listHeight)
                    .onChange(of: selectedSuggestion) { _, selection in
                        if let selection { proxy.scrollTo(selection) }
                    }
                }
            }
            Button { submit(command: "/") } label: {
                AstraLabel("Browse all in \(provider.displayName) console", icon: "square-terminal")
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(editorID + "-slash-console")
        }
        .padding(7)
        .astraCard()
        .accessibilityIdentifier(editorID + "-slash-menu")
    }

    private func handleCommand(_ command: Selector) -> Bool {
        let items = suggestions
        guard !items.isEmpty else { return false }
        let selected = items.firstIndex { $0.id == selectedSuggestion }
        switch command {
        case #selector(NSResponder.moveDown(_:)):
            selectedSuggestion = items[min((selected ?? -1) + 1, items.count - 1)].id
        case #selector(NSResponder.moveUp(_:)):
            selectedSuggestion = items[max((selected ?? items.count) - 1, 0)].id
        case #selector(NSResponder.insertTab(_:)):
            draft = items[selected ?? 0].text
        case #selector(NSResponder.cancelOperation(_:)):
            hiddenSuggestionsFor = draft
        default: return false
        }
        return true
    }

    private func submit() {
        if let selectedSuggestion, let suggestion = suggestions.first(where: { $0.id == selectedSuggestion }) {
            select(suggestion)
        } else {
            submit(command: nil)
        }
    }

    private func select(_ suggestion: SlashSuggestion) {
        if suggestion.inputHint != nil {
            draft = suggestion.text + " "
        } else {
            submit(command: suggestion.text)
        }
    }

    private func finishSlash(inserting insertion: String? = nil) {
        guard draft == submittedSlashDraft else { return }
        draft = insertion ?? ""
        submittedSlashDraft = nil
    }

    private func submit(command: String?) {
        guard isEnabled, ready else { return }
        let text = command ?? trimmedText
        let pending = attachments
        sending = true
        error = nil
        Task {
            defer { sending = false }
            do {
                if isSlash {
                    guard pending.isEmpty else {
                        throw ChatFailure.unavailable("Remove the attachments before running a slash command.")
                    }
                    guard let slash else {
                        throw ChatFailure.unavailable(retainedDraft == nil
                            ? "Connect to the selected provider before running a slash command."
                            : "Use Chat to run provider commands.")
                    }
                    let originalDraft = draft
                    let result = try await slash.execute(SlashInvocation(text))
                    submittedSlashDraft = originalDraft
                    if case .completed = result {
                        finishSlash()
                    } else {
                        slashResult = result
                        hiddenSuggestionsFor = originalDraft
                    }
                    return
                }
                try await onSend(text, pending)
                draft = ""
                attachments.removeAll()
                releasedAttachmentIDs.removeAll()
                onSent?()
            } catch {
                consoleDraft = error as? ConsoleDraft
                if consoleDraft != nil {
                    // The console draft contains local paths that can outlive the composer.
                    releasedAttachmentIDs.formUnion(pending.map(\.id))
                }
                self.error = error.localizedDescription
                if !visible && retainedDraft == nil { discardDraftAttachments() }
            }
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.title = "Attach files"
        panel.prompt = "Attach"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let completion: @MainActor (NSApplication.ModalResponse) -> Void = { result in
            if result == .OK { importAttachments(panel.urls.map(ChatAttachmentSource.file)) }
        }
        if let window = NSApp.keyWindow, window.attachedSheet == nil {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func importAttachments(_ sources: [ChatAttachmentSource]) {
        guard visible, !sending, !sources.isEmpty else { return }
        queuedImports.append(contentsOf: sources)
        guard !importing else { return }
        importing = true
        error = nil
        Task {
            var failures: [String] = []
            while !queuedImports.isEmpty {
                let pending = queuedImports
                queuedImports.removeAll()
                let imported = await Task.detached {
                    pending.map { source in Result { try store.importAttachment(source) } }
                }.value
                for result in imported {
                    switch result {
                    case .success(let attachment):
                        if visible || retainedDraft != nil { attachments.append(attachment) } else { store.discard(attachment) }
                    case .failure(let error): failures.append(error.localizedDescription)
                    }
                }
            }
            if let first = failures.first {
                error = failures.count == 1 ? first : "\(failures.count) attachments couldn’t be added. \(first)"
            }
            importing = false
        }
    }

    private func remove(_ attachment: ChatAttachment) {
        guard !busy else { return }
        attachments.removeAll { $0.id == attachment.id }
        if releasedAttachmentIDs.remove(attachment.id) == nil { store.discard(attachment) }
    }

    private func discardDraftAttachments() {
        for attachment in attachments where !releasedAttachmentIDs.contains(attachment.id) {
            store.discard(attachment)
        }
        attachments.removeAll()
        releasedAttachmentIDs.removeAll()
    }
}

private struct ComposerSendStyle: ButtonStyle {
    let circular: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: circular ? ComposerMetrics.controlSize / 2 : 8)
        let fill = isEnabled ? AstraStyle.text : AstraStyle.text.opacity(0.53)
        let ink = AstraStyle.base
        return configuration.label
            .frame(width: ComposerMetrics.controlSize, height: ComposerMetrics.controlSize)
            .foregroundStyle(ink)
            .background(fill, in: shape)
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct AttachmentRow: View {
    let attachments: [ChatAttachment]
    var onRemove: ((ChatAttachment) -> Void)? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            chips.fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal) {
                chips
            }
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(onRemove == nil ? "message-attachments" : "draft-attachments")
    }

    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(attachments) { attachment in
                AttachmentChip(attachment: attachment, onRemove: onRemove)
            }
        }
    }
}

private struct AttachmentChip: View {
    let attachment: ChatAttachment
    let onRemove: ((ChatAttachment) -> Void)?
    @State private var preview: CGImage?
    @State private var showingPreview = false

    var body: some View {
        HStack(spacing: 3) {
            Group {
                if attachment.isImage {
                    Button { showingPreview = true } label: { contents }
                        .buttonStyle(.plain)
                        .astraSelection(false)
                        .help("Preview \(attachment.name)")
                        .accessibilityLabel("Preview \(attachment.name)")
                        .popover(isPresented: $showingPreview, arrowEdge: .bottom) {
                            AttachmentPreview(attachment: attachment)
                        }
                } else {
                    contents.help(attachment.name)
                }
            }
            .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AstraStyle.line).allowsHitTesting(false))
            if let onRemove {
                Button { onRemove(attachment) } label: {
                    AstraIcon("x", size: 14)
                        .frame(width: 24, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).astraSelection(false)
                .foregroundStyle(AstraStyle.muted)
                .help("Remove \(attachment.name)")
                .accessibilityLabel("Remove \(attachment.name)")
            }
        }
        .task(id: attachment.id) {
            guard attachment.isImage else { return }
            preview = await Task.detached(priority: .utility) { attachment.preview(maxPixelSize: 72) }.value
        }
    }

    private var contents: some View {
        HStack(spacing: 8) {
            if let preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFill()
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                AstraIcon(attachment.isImage ? "image" : "file-text")
            }
            Text(attachment.name)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 150, alignment: .leading)
        }
        .foregroundStyle(AstraStyle.text)
        .padding(.horizontal, 10)
        .frame(height: 36)
        .contentShape(Rectangle())
    }
}

private struct AttachmentPreview: View {
    let attachment: ChatAttachment
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                AstraIcon("image", size: 18)
                Text(attachment.name).font(.system(size: 15, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).help(attachment.name).textSelection(.enabled)
                Spacer()
                WorkspaceToolbarButton(symbol: "x", label: "Close preview") { dismiss() }
                    .accessibilityIdentifier("attachment-preview-close")
            }
            Group {
                if let image {
                    Image(image, scale: 1, label: Text(attachment.name))
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .accessibilityIdentifier("attachment-image-preview")
                } else if loading {
                    ProgressView().controlSize(.small)
                } else {
                    HStack {
                        AstraIcon("circle-alert")
                        Text("Preview unavailable")
                    }.foregroundStyle(AstraStyle.muted)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 248)
            .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 10))
            Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file))
                .font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
        }
        .padding(16).frame(width: 440)
        .foregroundStyle(AstraStyle.text).background(AstraStyle.rail)
        .task(id: attachment.id) {
            image = await Task.detached(priority: .utility) { attachment.preview(maxPixelSize: 960) }.value
            loading = false
        }
    }
}

private struct ComposerTextInput: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let identifier: String
    let focusOnAppear: Bool
    let focusRequest: Int
    let height: CGFloat?
    let textSize: CGFloat
    let onSubmit: () -> Void
    let onAttachments: ([ChatAttachmentSource]) -> Void
    let onCommand: (Selector) -> Bool
    let expands: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let initialHeight = expands ? ComposerMetrics.controlSize : height ?? ComposerMetrics.controlSize
        let editor = Editor(frame: NSRect(x: 0, y: 0, width: 180, height: initialHeight))
        editor.isRichText = false
        editor.importsGraphics = false
        editor.drawsBackground = false
        editor.font = .systemFont(ofSize: textSize)
        editor.textColor = .labelColor
        editor.insertionPointColor = .labelColor
        editor.allowsUndo = true
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.minSize = NSSize(width: 0, height: initialHeight)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.autoresizingMask = expands ? [.width, .height] : [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.heightTracksTextView = false
        editor.textContainer?.containerSize = NSSize(width: 180, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = NSSize(width: 0, height: ComposerMetrics.verticalTextInset)
        editor.setAccessibilityLabel(placeholder)
        editor.setAccessibilityIdentifier(identifier)
        editor.delegate = context.coordinator
        editor.focusOnAppear = focusOnAppear
        editor.onAttachments = onAttachments
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        context.coordinator.parent = self
        editor.onAttachments = onAttachments
        editor.isEditable = context.environment.isEnabled
        if !editor.isEditable, let window = editor.window, window.firstResponder === editor {
            window.makeFirstResponder(nil)
        }
        // AppKit's plain text view can report disabled even while accepting keyboard input.
        editor.setAccessibilityEnabled(editor.isEditable)
        scroll.setAccessibilityEnabled(editor.isEditable)
        if editor.font?.pointSize != textSize { editor.font = .systemFont(ofSize: textSize) }
        if editor.string != text {
            editor.string = text
            editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak editor] in
                guard let editor, editor.isEditable, let window = editor.window, window.attachedSheet == nil else { return }
                window.makeFirstResponder(editor)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        if expands, let proposed = proposal.height, proposed.isFinite {
            return CGSize(width: width, height: max(ComposerMetrics.controlSize, min(proposed, height ?? proposed)))
        }
        if let height { return CGSize(width: width, height: height) }
        // Measure using the proposed width so wrapped lines grow the same way as explicit newlines.
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: textSize)]
        let measured = (text + "\u{200B}").boundingRect(
            with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes
        ).height
        let fullHeight = ceil(measured) + ComposerMetrics.verticalTextInset * 2
        return CGSize(width: width, height: min(146, max(ComposerMetrics.controlSize, fullHeight)))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextInput
        var focusRequest: Int
        init(parent: ComposerTextInput) {
            self.parent = parent
            focusRequest = parent.focusRequest
        }

        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { parent.text = editor.string }
        }

        func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard textView.isEditable, !textView.hasMarkedText() else { return false }
            if parent.onCommand(command) { return true }
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            if modifiers.contains(.shift) || modifiers.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.onSubmit()
            }
            return true
        }
    }

    private final class Editor: NSTextView {
        var focusOnAppear = false
        var onAttachments: (([ChatAttachmentSource]) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard focusOnAppear, window != nil else { return }
            focusOnAppear = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEditable else { return }
                window?.makeFirstResponder(self)
            }
        }

        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            let attachments = ChatAttachmentSource.read(from: .general)
            if !attachments.isEmpty, let onAttachments {
                onAttachments(attachments)
            } else {
                super.paste(sender)
            }
        }

        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)), isEditable, ChatAttachmentSource.canRead(from: .general) {
                return true
            }
            return super.validateUserInterfaceItem(item)
        }
    }
}
