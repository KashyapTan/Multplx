import ScrollChrome
import AppKit
import SwiftUI

enum ComposerMetrics {
    static let homeWidth: CGFloat = 424
    static let minimumEditorHeight: CGFloat = 32
    static let editorTopInset: CGFloat = 8
    static let verticalTextInset: CGFloat = 6

    // Size the footer in layout points so fonts, artwork and hit targets
    // share the same metrics at every workspace zoom and backing scale.
    static func footer(_ points: CGFloat) -> CGFloat { points * 1.15 }
    static let controlSize = footer(24)
    static let footerHeight = footer(18)
    static let controlSpacing = footer(4)
    static let iconTargetWidth: CGFloat = 24
    static let iconSpacing: CGFloat = 1.5
    static let selectorSpacing = footer(3)
    // A 24pt context target includes ~6pt on each side of the artwork.
    // Give the adjacent text selectors the same visible clearance.
    static let selectorClearance = (iconTargetWidth - 12) / 2
    static let footerGap = footer(2)
    static let footerInset = footer(8)
    static let bottomInset = footer(6)
    // Match the ~12pt ink height of @. The plus and Send vectors
    // have more whitespace around their paths than the other icons.
    static let iconSize = footer(12)
    static let plusSize = footer(13.5)
    static let sendSize = footer(13)
    static let providerSize = footer(9.75)
    static let chevronSize = footer(7.5)
    static let stopDiameter = footer(14.25)
    static let progressDiameter = footer(16)
    static let controlFontSize = footer(8.25)
    @MainActor static var controlFont: Font { .astra(size: controlFontSize, weight: .medium) }
    static let minimumHeight = editorTopInset + minimumEditorHeight + footerGap + footerHeight + bottomInset

    static func fillOpacity(reduceTransparency: Bool, increasedContrast: Bool) -> Double {
        reduceTransparency || increasedContrast ? 1 : 0.42
    }
    // Keep the placeholder legible even where bright stars cross the surface.
    static func hintColor(_ scheme: ColorScheme) -> Color {
        Color(white: scheme == .dark ? 200 / 255 : 84 / 255)
    }
}

/// Only the surface is translucent. Keep text and controls above it opaque.
struct ComposerBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let tint = ComposerMetrics.fillOpacity(reduceTransparency: reduceTransparency,
                                                increasedContrast: contrast == .increased)
        RoundedRectangle(cornerRadius: 16)
            .fill(LinearGradient(colors: [AstraStyle.card, AstraStyle.base],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .opacity(tint)
            .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
    }
}

/// State follows the original recipient when switching chats during an operation.
@Observable final class MessageDraft {
    var text = "" {
        didSet {
            isWidgetDraft = false
            if oldValue != text { clearImportWarning() }
            changed?()
        }
    }
    var attachments: [ChatAttachment] = [] {
        didSet {
            clearImportWarning()
            checkAttachmentError()
            changed?()
        }
    }
    var chatReferences: [ChatReference] = [] { didSet { changed?() } }
    var secretReferences: [ComposerSecretReference] = [] { didSet { changed?() } }
    var submissionText: String { ComposerSecretReference.message(text, references: secretReferences) }
    var deliveryID: String? { didSet { changed?() } }
    var missingAttachment = false { didSet { changed?() } }
    var unconfirmed: Bool { deliveryID != nil || missingAttachment }
    var sending = false
    var changingSettings = false
    var importing = false
    private var failure: ChatFailure?
    var error: String? {
        get { failure?.localizedDescription }
        set { failure = newValue.map(ChatFailure.unavailable) }
    }

    func showSendError(_ error: Error) {
        failure = (error as? ChatFailure) ?? .unavailable(error.localizedDescription)
    }

    // Rejected files never became chips. Describe the failed import only
    // until the next edit, independently of errors about a retained file.
    func showImportWarnings(_ failures: [String]) {
        guard let first = failures.first else { return }
        failure = .rejectedImport(failures.count == 1 ? first : "\(failures.count) attachments couldn’t be added. \(first)")
    }

    private func clearImportWarning() {
        if case .rejectedImport = failure { failure = nil }
    }

    func checkAttachmentError(provider: String? = nil) {
        guard case .attachment(let id, _, let supportedBy) = failure else { return }
        if !attachments.contains(where: { $0.id == id }) || (provider != nil && provider == supportedBy) {
            failure = nil
        }
    }

    // Approval may happen while the editor is behind a sheet or unmounted.
    // The next edit, send or replacement ends the widget's undo scope.
    private(set) var isWidgetDraft = false
    func insertWidgetDraft(_ value: String) {
        text = value
        isWidgetDraft = true
    }
    var busy: Bool { sending || importing }
    var hasReferences: Bool { !chatReferences.isEmpty || !secretReferences.isEmpty }
    var hasContent: Bool { !text.isEmpty || !attachments.isEmpty || hasReferences }
    @ObservationIgnored var changed: (() -> Void)?
    @ObservationIgnored fileprivate weak var chatEditor: ComposerTextInput.Editor?

    @MainActor func appendSideReply(_ quote: String) throws {
        // A programmatic binding replacement clears the editor's undo history.
        // Let the mounted parent own this edit, just like an accepted suggestion.
        guard let editor = chatEditor, let window = editor.window, !editor.isHiddenOrHasHiddenAncestor,
              let coordinator = editor.delegate as? ComposerTextInput.Coordinator,
              coordinator.parent.draftOwner === self else {
            text += quote
            return
        }
        guard editor.isEditable, !editor.hasMarkedText(), editor.string == text,
              window.attachedSheet == nil, window.makeFirstResponder(editor) else {
            throw WorkspaceFailure("Finish the current edit before adding this reply.")
        }
        editor.breakUndoCoalescing()
        editor.insertText(quote, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        editor.breakUndoCoalescing()
    }
    @ObservationIgnored var archiveVersion: UUID? = UUID()
    // A saved draft releases staged files only after its archive transaction.
    @ObservationIgnored var archived = false

    func discardAttachments(using store: ChatAttachmentStore) {
        if !archived {
            for attachment in attachments { store.discard(attachment) }
        }
        attachments.removeAll()
        chatReferences.removeAll()
        if !secretReferences.isEmpty { secretReferences.removeAll() }
    }
}

@MainActor private final class ComposerEditor {
    weak var view: ComposerTextInput.Editor?

    func clear() {
        view?.replaceDraft(with: "")
    }
}

struct ComposerStop {
    let target: NativeTarget
    let enabled: Bool
    let perform: () -> Void
}

struct ComposerPasteTarget {
    let target: NativeTarget?
    let source: SideChats.Source?

    func matches(_ current: Self) -> Bool {
        guard source == current.source else { return false }
        if target == current.target { return true }
        // An unsent first Side Chat question belongs to the source, not
        // the parent's live turn. Settlement clears only its turn ID.
        // Keep the execution, provider session and host fences intact.
        guard source != nil, let old = target, let next = current.target,
              old.turnID != nil, next.turnID == nil else { return false }
        return ChatActionScope(old) == ChatActionScope(next) &&
            old.executionID == next.executionID && old.sessionID == next.sessionID
    }
}

struct MessageComposer: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    static let draftChangeMessage = "Send or clear your draft, including attachments, before changing conversations."

    let placeholder: String
    let editorID: String
    var sendLabel = "Send"
    var sendHelp: String? = nil
    var sendActionTitle = "Send message"
    var editorHeight: CGFloat? = nil
    var expandsEditor = false
    var focusOnAppear = false
    var onEscape: (() -> Void)? = nil
    var onFocusedEscape: (() -> Void)? = nil
    var stop: ComposerStop? = nil
    var canSend: (String, [ChatAttachment]) -> Bool = { _, _ in true }
    var retainedDraft: MessageDraft? = nil
    var recipient: NativeAgent? = nil
    var sideChat: NativeAgent?
    var sideDraftSource: SideChats.Source? = nil
    var compact = false
    var threadSuggestions: ThreadSuggestions?
    @State private var expiredOffer: ComposerPromptSuggestion.Execution?
    @State private var dismissedPrompt: ComposerPromptSuggestion.Execution?
    var canSuggest: () -> Bool = { false }
    var settingsWritable = true
    var onBusyChanged: (Bool) -> Void = { _ in }
    var onCancel: (() -> Void)? = nil
    var onSent: (() -> Void)? = nil
    var onQueue: ((String, [ChatAttachment]) throws -> Void)? = nil
    var onCheckDelivery: (() -> Void)? = nil
    var onDraftStateChanged: (Bool) -> Void = { _ in }
    var secretVault: () -> WidgetSecretVault = { .shared }
    let onSend: (String, [ChatAttachment]) async throws -> Void

    @Environment(\.chatTextSize) private var chatTextSize
    private var textSize: CGFloat { max(12, chatTextSize - 3) }
    @State private var editorControl = ComposerEditor()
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
    @State private var queuedImports: [ChatAttachmentSource] = []
    @State private var visible = false
    @State private var focusRequest = 0

    @Environment(NativeHostStore.self) private var host: NativeHostStore?
    private var store: ChatAttachmentStore { host.map { ChatAttachmentStore(home: $0.home) } ?? ChatAttachmentStore() }
    private var trimmedText: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var busy: Bool { content.busy }
    // Reserve extra space only when a separate follow-up action is present.
    private var footerSpacing: CGFloat {
        stop != nil && (busy || content.hasContent) ? ComposerMetrics.controlSpacing : ComposerMetrics.iconSpacing
    }
    private var containsSkill: Bool { attachments.contains(where: \.isSkill) }
    private var inputHint: String { containsSkill ? "Describe what you want this skill to do" : placeholder }
    // Return can still reach the text view while a popover owns the selection.
    @State private var modelEditor: AgentSettings?
    @State private var widgetPresented = false
    @State private var reviewing: PrivatePaste?
    @Environment(Workspace.self) private var workspace: Workspace?
    private var ready: Bool {
        reviewing == nil && !widgetPresented && modelEditor == nil && tools.chatFilter == nil && !busy
            && !content.changingSettings && !content.unconfirmed
            && (!trimmedText.isEmpty || ((!attachments.isEmpty || !content.secretReferences.isEmpty) && !containsSkill))
            && canSend(content.submissionText, attachments)
    }
    @Environment(\.sideChatPresented) private var sideChatPresented
    @State private var focused = false
    // When both editors are mounted, only the focused editor may submit
    // or interrupt its own conversation from a keyboard shortcut.
    private var acceptsShortcut: Bool { reviewing == nil && !widgetPresented && (focused || (!sideChatPresented && sideChat == nil)) }
    @State private var tools = ComposerTools()
    @State private var referenceSelection: NSRange?
    @Environment(\.presentsChatReferences) private var presentsChatReferences

    private struct ToolRequest: Equatable {
        let target: NativeTarget
        let provider, role: String
        let projectID, permission: String?
        let context: LibraryContext?
        let presented: Bool
        let refresh: UUID?
        let nativeRevision, applicationRevision: UInt64?
    }

    private var chatSearch: ChatReferencePage.Search? {
        guard isEnabled, !tools.presented else { return nil }
        return ChatReferencePage.Search(host: host, agent: recipient, token: tools.token,
                                        anchors: tools.chatAnchors, filter: tools.chatFilter)
    }

    private var request: ToolRequest? {
        guard tools.open, tools.chatFilter == nil, !tools.presented || tools.tab != .history, let recipient else { return nil }
        return ToolRequest(target: recipient.target, provider: recipient.provider, role: recipient.role,
                           projectID: recipient.projectID, permission: recipient.preferences?.permission,
                           context: host.map { LibraryContext($0) }, presented: tools.presented, refresh: tools.refresh,
                           nativeRevision: host?.snapshot?.nativeRevision,
                           applicationRevision: host?.snapshot?.applicationRevision)
    }

    var body: some View {
        let popup = presentsChatReferences && tools.showingChats && isEnabled
            ? ComposerSuggestions(tools: tools, draft: content, inline: true, select: select, compact: compact) : nil
        let sectionSpacing: CGFloat = 10
        VStack(alignment: .leading, spacing: sectionSpacing) {
            if (tools.token != nil || tools.chatFilter != nil) && popup == nil && isEnabled {
                ComposerSuggestions(tools: tools, draft: content, inline: true, select: select, compact: compact)
                    .padding(8)
                    .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 12))
            } else if tools.token == nil, tools.chatFilter == nil, let recipient, let active = ComposerToolHistory.active(recipient) {
                Button { tools.show(); tools.tab = .history } label: {
                    AstraLabel("This turn · " + active, icon: "skill").lineLimit(1)
                }
                .astraButtonStyle(.plain).font(.astra(.caption))
                .accessibilityIdentifier(editorID + "-active-skill")
            }
            if recipient?.provider == "claude" {
                claudeNotice
            }
            if !attachments.isEmpty || content.hasReferences {
                AttachmentRow(attachments: attachments, onRemove: remove, chats: content.chatReferences,
                              onRemoveChat: removeChat, secrets: content.secretReferences, onRemoveSecret: removeSecret)
                    .disabled(busy || content.unconfirmed)
                    .padding(.horizontal, 6)
                    // The 18pt bezel already has 3pt of clearance inside the
                    // target. Abut the hit regions without overlapping the editor.
                    .padding(.bottom, -sectionSpacing)
                    .transition(.identity)
            }

            VStack(spacing: ComposerMetrics.footerGap) {
                editor.padding(.horizontal, 14)
                HStack(spacing: footerSpacing) {
                    if let sideChat {
                        secretButton
                        SideChatSettings(agent: sideChat)
                    } else if let recipient {
                        HStack(spacing: ComposerMetrics.iconSpacing) {
                            attachButton
                            referenceButton
                            toolsButton
                                .astraPopover(isPresented: Binding(get: { tools.presented }, set: { tools.presented = $0 }),
                                              arrowEdge: .bottom) {
                                    ComposerToolBrowser(tools: tools, agent: recipient, draft: content, select: select)
                                }
                            secretButton
                        }
                        if let host {
                            ComposerSessionFooter(host: host, recipient: recipient, draft: content,
                                                  editorID: editorID, writable: settingsWritable,
                                                  modelEditor: $modelEditor)
                        } else { Spacer(minLength: 0) }
                    } else {
                        attachButton
                        secretButton
                        Spacer(minLength: 0)
                    }
                    if let workspace, retainedDraft != nil, recipient != nil || sideChat != nil {
                        WidgetComposerControl(workspace: workspace, editorID: editorID, presented: $widgetPresented)
                            .disabled(modelEditor != nil || tools.open || busy || content.unconfirmed)
                    }
                    if onCancel == nil { sendButton }
                    else if busy { sendingProgress }
                }
                .frame(height: ComposerMetrics.footerHeight)
                .padding(.horizontal, ComposerMetrics.footerInset)
            }
            .padding(.top, ComposerMetrics.editorTopInset)
            .padding(.bottom, ComposerMetrics.bottomInset)
            .background { ComposerBackdrop() }
            .background {
                if isEnabled, let onFocusedEscape {
                    AstraModalAnchor(.overlay, focusedEditor: { [editorControl] in editorControl.view }, close: onFocusedEscape)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(.primary.opacity(focused ? 0.36 : 0.14))
                    .allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(editorID + "-container")
            if let error = content.error {
                HStack(spacing: 7) {
                    AstraIcon("circle-alert")
                    Text(error).textSelection(.enabled).accessibilityIdentifier(editorID + "-error")
                }.font(.astra(.callout)).foregroundStyle(.orange)
            }

            if content.unconfirmed && !content.busy {
                HStack {
                    VStack(alignment: .leading) {
                        if content.deliveryID != nil {
                            Text("Check delivery before sending again.")
                        } else {
                            Text("Review the draft for missing attachments.")
                        }
                    }
                    Spacer()
                    if content.deliveryID != nil, let onCheckDelivery {
                        Button("Check delivery", action: onCheckDelivery)
                            .accessibilityIdentifier(editorID + "-check-delivery")
                    } else {
                        Button("I’ve checked") {
                            content.deliveryID = nil
                            content.missingAttachment = false
                            content.error = nil
                        }
                        .accessibilityIdentifier(editorID + "-acknowledge")
                    }
                }
                .font(.astra(.callout))
            }

            if let onCancel {
                HStack {
                    Text("⇧ Return for a new line")
                        .font(.astra(.caption))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", role: .cancel) {
                        content.discardAttachments(using: store)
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
        .font(.astra(.body))
        .sheet(item: $reviewing) { request in
            ComposerSecretReview(paste: request.paste, vault: secretVault(), scope: request.scope,
                                isCurrent: { isCurrent(request) },
                                attach: { attach($0, to: request) },
                                finish: { finish(request) },
                                cancel: { cancel(request) })
        }
        .anchorPreference(key: ChatReferenceAnchor.self, value: .bounds) { bounds in
            popup.map { ChatReferenceAnchor.Item(bounds: bounds, menu: $0) }
        }
        .onChange(of: busy) { _, value in onBusyChanged(value) }
        .onChange(of: recipient?.provider, initial: true) { _, provider in
            content.checkAttachmentError(provider: provider)
        }
        .onChange(of: isEnabled) { _, enabled in if !enabled { tools.update(nil) } }
        .onChange(of: tools.chatFilter != nil) { _, open in
            guard !open else { return }
            defer { referenceSelection = nil }
            guard visible, isEnabled, !tools.presented, modelEditor == nil, let editor = editorControl.view,
                  editor.isEditable, !editor.hasMarkedText(), editor.window?.firstResponder !== editor else { return }
            if let selection = referenceSelection, Range(selection, in: editor.string) != nil {
                editor.setSelectedRange(selection)
            }
            focusRequest += 1
        }
        .onChange(of: busy || content.hasContent, initial: true) { _, hasDraft in
            onDraftStateChanged(hasDraft)
        }
        .task(id: request) { await tools.load(host: host, agent: recipient, draft: content) }
        .task(id: chatSearch) { [chatSearch] in
            await tools.findChats(chatSearch, host: host, agent: recipient)
        }
        .dropDestination(for: ChatReferenceDrop.self, action: { items, _ in
            items.count == 1 && dropReference(items[0])
        })
        .onAppear { visible = true }
        .onDisappear {
            if let reviewing { cancel(reviewing) }
            visible = false
            tools.presented = false
            tools.update(nil)
            onDraftStateChanged(false)
            if retainedDraft == nil {
                queuedImports.removeAll()
                if !content.sending { content.discardAttachments(using: store) }
            }
        }
    }

    @ViewBuilder private var claudeNotice: some View {
        let converted = draft.hasPrefix(ComposerInvocation.claudeRequest)
        if converted || (!attachments.isEmpty && ComposerInvocation.leadingCommand(draft)?.first == "/") {
            HStack {
                Text(converted ? "Claude will receive a text request. Skill use is up to the agent."
                     : "Claude treats slash commands with attachments as text. You can ask the agent to use the skill with these files.")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(converted ? Color.secondary : Color.orange)
                    .accessibilityIdentifier(editorID + "-command-notice")
                Button(converted ? "Undo" : "Ask with files") {
                    ComposerInvocation.toggleClaudeRequest(content)
                    focusRequest += 1
                }
                .fixedSize().disabled(busy || content.unconfirmed)
                .accessibilityIdentifier(editorID + "-command-convert")
            }
            .font(.astra(.caption))
        }
    }

    private var prompt: ComposerPromptSuggestion? {
        guard visible, isEnabled, settingsWritable, modelEditor == nil, !tools.open, onCancel == nil,
              reviewing == nil, !widgetPresented,
              !content.hasContent, !content.unconfirmed, !content.busy, !content.changingSettings,
              content.error == nil, let recipient = recipient ?? sideChat, canSuggest(),
              let host, host.hasLiveSnapshot, let snapshot = host.snapshot,
              let hint = ComposerPromptSuggestion(agent: recipient, snapshot: snapshot,
                  prediction: ThreadSuggestions.Key(recipient, snapshot: snapshot).flatMap { threadSuggestions?.values[$0] }),
              threadSuggestions?.isDismissed(hint) != true, expiredOffer != ComposerPromptSuggestion.Execution(hint.target),
              dismissedPrompt != ComposerPromptSuggestion.Execution(hint.target), canSend(hint.text, []) else { return nil }
        return hint
    }

    private func editDraft(_ text: String) {
        draft = text
    }

    private func dropReference(_ item: ChatReferenceDrop) -> Bool {
        guard let chat = item.resolve(host: host, recipient: recipient),
              visible, isEnabled, modelEditor == nil, !tools.open, !busy, !content.unconfirmed else { return false }
        do {
            try ComposerInvocation.chat(chat).apply(to: content)
            focusRequest += 1
            return true
        } catch {
            content.error = error.localizedDescription
            return false
        }
    }

    private var editor: some View {
        let rendered = prompt
        let acceptChat: ((ChatReferenceDrop) -> Bool)? = recipient == nil ? nil : { dropReference($0) }
        return ComposerTextInput(text: Binding(get: { draft }, set: { editDraft($0) }), focused: $focused, control: editorControl,
                          draftOwner: compact ? nil : content, isWidgetDraft: content.isWidgetDraft,
                          placeholder: inputHint, identifier: editorID,
                          focusOnAppear: focusOnAppear, focusRequest: focusRequest, height: editorHeight, textSize: textSize,
                          onSubmit: submit, onAttachments: importAttachments,
                          onSecret: review, onPasteProblem: { content.error = $0 }, onEscape: onEscape,
                          onStop: stop?.enabled == true ? stop?.perform : nil, expands: expandsEditor,
                          currentToken: { tools.token },
                          onToken: { token in
                              guard recipient != nil else { return }
                              if token?.chatPhrase == true, host?.snapshot?.workspaceSessionID == nil {
                                  tools.update(nil)
                              } else { tools.update(token) }
                          },
                          onCompletion: { tools.handle($0, select: select) },
                          suggestion: rendered, consume: { insert in
                              guard host?.isReady == true, let rendered, rendered == prompt else { return false }
                              if !insert {
                                  if let threadSuggestions { threadSuggestions.dismiss(rendered) }
                                  else { dismissedPrompt = ComposerPromptSuggestion.Execution(rendered.target) }
                              }
                              return true
                          }, onReference: acceptChat)
            .task(id: rendered) {
                guard let rendered, let deadline = rendered.expiresAt else { return }
                do {
                    try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow) + 0.001))
                    expiredOffer = .init(rendered.target)
                } catch {}
            }
            .overlay(alignment: .topLeading) {
                if let rendered {
                    ComposerPromptHint(suggestion: rendered, size: textSize) {
                        _ = editorControl.view?.handlePrompt(insert: true, clicked: rendered)
                    }
                } else if draft.isEmpty {
                    Text(inputHint)
                        .font(.astra(size: textSize))
                        .foregroundStyle(ComposerMetrics.hintColor(scheme))
                        .lineLimit(1)
                        .padding(.top, ComposerMetrics.verticalTextInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxHeight: expandsEditor ? (editorHeight ?? .infinity) : nil)
            .disabled(content.sending || content.unconfirmed || sideChat?.sideSourceUnavailable == true)
    }

    @ViewBuilder private var referenceButton: some View {
        if let host, let recipient, let state = host.snapshot, state.workspaceSessionID != nil,
           !state.readOnly, !recipient.archived, recipient.reportingBlocker == nil {
            AstraIconButton("Reference a chat", icon: "at-sign", size: ComposerMetrics.iconSize,
                            minimumTarget: ComposerMetrics.controlSize, targetWidth: ComposerMetrics.iconTargetWidth,
                            selected: tools.showingChats, help: "Reference a chat") {
                guard isEnabled, visible, !busy, !content.unconfirmed, modelEditor == nil,
                      !tools.presented, let editor = editorControl.view, !editor.hasMarkedText(),
                      ChatReferencePage.Search(host: host, agent: recipient, token: nil, anchors: [], filter: "") != nil
                else { return }
                if tools.showingChats { tools.update(nil); return }
                referenceSelection = editor.selectedRange()
                tools.update(nil)
                tools.chatFilter = ""
            }
            .foregroundStyle(AstraStyle.text)
            .disabled(!host.hasLiveSnapshot || busy || content.unconfirmed || content.changingSettings)
            .accessibilityIdentifier(editorID + "-reference")
        }
    }

    private var toolsButton: some View {
        AstraIconButton("Skills and tools", icon: "skill", size: ComposerMetrics.iconSize,
                        minimumTarget: ComposerMetrics.controlSize, targetWidth: ComposerMetrics.iconTargetWidth,
                        help: "Find skills, tools and history. Type / or @ in chat.", action: tools.show)
            .foregroundStyle(AstraStyle.text)
            .disabled(busy || content.unconfirmed)
            .accessibilityIdentifier(editorID + "-tools")
    }

    private var attachButton: some View {
        AstraIconButton("Attach files", icon: "plus", size: ComposerMetrics.plusSize,
                        minimumTarget: ComposerMetrics.controlSize, targetWidth: ComposerMetrics.iconTargetWidth,
                        action: pickFiles)
            .foregroundStyle(AstraStyle.text)
            .disabled(busy || content.unconfirmed)
            .accessibilityIdentifier(editorID + "-attach")
    }

    private var secretButton: some View {
        AstraIconButton("Paste Secret", icon: "shield-check", size: ComposerMetrics.iconSize,
                        minimumTarget: ComposerMetrics.controlSize, targetWidth: ComposerMetrics.iconTargetWidth,
                        help: "Paste Secret (⌃⌘V). Protect any copied value, including ones ordinary paste may miss.") {
            editorControl.view?.pasteSecret(nil)
        }
        .foregroundStyle(AstraStyle.text)
        .disabled(busy || content.unconfirmed || reviewing != nil || sideChat?.sideSourceUnavailable == true)
        .accessibilityIdentifier(editorID + "-paste-secret")
    }

    private final class PrivatePaste: Identifiable {
        let id = UUID()
        let paste: ComposerSecretPaste
        let range: NSRange
        let draft: ObjectIdentifier
        let originalText: String
        var version: UUID?
        let target: ComposerPasteTarget
        let scope: WidgetSecretScope?

        init(paste: ComposerSecretPaste, range: NSRange, draft: MessageDraft,
             target: ComposerPasteTarget, scope: WidgetSecretScope?) {
            self.paste = paste
            self.range = range
            self.draft = ObjectIdentifier(draft)
            originalText = draft.text
            version = draft.archiveVersion
            self.target = target
            self.scope = scope
        }
    }

    private var pasteTarget: ComposerPasteTarget {
        ComposerPasteTarget(target: (recipient ?? sideChat)?.target, source: sideDraftSource)
    }

    private var secretScope: WidgetSecretScope? {
        guard let workspace, !workspace.demo, let host, workspace.host === host, workspace.home == host.home,
              !workspace.chat.workspaceSelection.switching, let agent = recipient ?? sideChat, !agent.archived,
              host.snapshot?.hasEditor(agent.target, provider: agent.provider) == true
        else { return nil }
        return host.widgetSecretScope
    }

    private func review(_ paste: ComposerSecretPaste, at range: NSRange) {
        guard isEnabled, visible, reviewing == nil, !busy, !content.unconfirmed,
              let editor = editorControl.view, editor.isEditable, !editor.hasMarkedText(),
              editor.string == content.text, Range(range, in: content.text) != nil else {
            paste.discard()
            content.error = "Private paste blocked. Finish editing and paste again."
            return
        }
        tools.update(nil)
        content.error = nil
        reviewing = PrivatePaste(paste: paste, range: range, draft: content,
                                 target: pasteTarget, scope: secretScope)
    }

    private func isCurrent(_ request: PrivatePaste) -> Bool {
        reviewing?.id == request.id && isEnabled && visible && !busy && !content.unconfirmed
            && request.draft == ObjectIdentifier(content) && request.version == content.archiveVersion
            && request.originalText == content.text
            && request.target.matches(pasteTarget) && request.scope == secretScope
            && editorControl.view?.isEditable == true && editorControl.view?.string == content.text
            && Range(request.range, in: content.text) != nil
    }

    private func cancel(_ request: PrivatePaste) {
        request.paste.discard()
        guard reviewing?.id == request.id else { return }
        reviewing = nil
        focusRequest += 1
    }

    private func attach(_ name: ComposerSecretReference, to request: PrivatePaste) -> Bool {
        guard isCurrent(request) else { return false }
        if !content.secretReferences.contains(name) { content.secretReferences.append(name) }
        // Only our own approved change may advance the draft under this sheet.
        request.version = content.archiveVersion
        return true
    }

    private func finish(_ request: PrivatePaste) {
        guard isCurrent(request), let editor = editorControl.view else { return }
        editor.insertRemainder(of: request.paste, at: request.range)
        cancel(request)
    }

    private func removeSecret(_ reference: ComposerSecretReference) {
        guard !busy, !content.unconfirmed else { return }
        content.secretReferences.removeAll { $0.id == reference.id }
        content.error = nil
        focusRequest += 1
    }

    private var sendingProgress: some View {
        ComposerProgress(label: content.sending ? "Sending" : "Adding attachments")
            .frame(width: ComposerMetrics.progressDiameter, height: ComposerMetrics.progressDiameter)
            .composerActionFrame()
    }

    @ViewBuilder private var sendButton: some View {
        if let stop {
            // Never change the action under the pointer when text arrives.
            // A separate, explicit Queue/Steer or Save edit action shares
            // Return's submit path. Stop never reads or clears the draft.
            if busy {
                sendingProgress
            } else if content.hasContent {
                Button(action: submit) {
                    Text(verbatim: sendLabel)
                        .font(ComposerMetrics.controlFont)
                        .fixedSize()
                        .padding(.horizontal, ComposerMetrics.controlSpacing)
                        .frame(height: ComposerMetrics.controlSize)
                        .contentShape(Rectangle())
                }
                .astraButtonStyle(.plain)
                .astraSelection(false)
                .keyboardShortcut(acceptsShortcut ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .disabled(!ready)
                .help(sendHelp ?? sendLabel + " (Return)")
                .accessibilityIdentifier(sideChat == nil ? editorID + "-send" : "side-chat-send")
            }
            Button {
                guard isEnabled, stop.enabled else { return }
                if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
                stop.perform()
            } label: {
                Circle()
                    .frame(width: ComposerMetrics.stopDiameter, height: ComposerMetrics.stopDiameter)
                    .overlay {
                        RoundedRectangle(cornerRadius: ComposerMetrics.footer(1))
                            .foregroundStyle(AstraStyle.base)
                            .frame(width: ComposerMetrics.footer(6), height: ComposerMetrics.footer(6))
                    }
            }
            .buttonStyle(ComposerActionStyle())
            .disabled(!stop.enabled)
            .keyboardShortcut(acceptsShortcut ? KeyboardShortcut(".", modifiers: .command) : nil)
            .help("Stop this turn and pause this conversation’s queue (⌘.). Other agents continue.")
            .accessibilityLabel("Stop turn")
            .accessibilityIdentifier(sideChat == nil ? "chat-stop" : "side-chat-stop")
            .id(stop.target)
        } else if busy {
            sendingProgress
        } else {
            Button(action: submit) {
                AstraIcon("composer-send", size: ComposerMetrics.sendSize)
            }
            .buttonStyle(ComposerActionStyle())
            .keyboardShortcut(acceptsShortcut ? KeyboardShortcut(.return, modifiers: .command) : nil)
            .disabled(!ready)
            .help(sendLabel)
            .accessibilityLabel(sendLabel)
            .accessibilityIdentifier(sideChat == nil ? editorID + "-send" : "side-chat-send")
        }
    }

    private func select(_ choice: ComposerChoice) {
        guard isEnabled, visible, choice.enabled, let action = choice.invocation,
              let recipient, let host, host.hasLiveSnapshot,
              host.snapshot?.composerRecipients.contains(where: {
                  $0.target == recipient.target && $0.provider == recipient.provider && $0.role == recipient.role
                      && $0.projectID == recipient.projectID && $0.preferences?.permission == recipient.preferences?.permission
              }) == true, tools.results.contains(choice) else { return }
        do {
            if let chat = choice.chat {
                guard let search = chatSearch, tools.chatSearch == search, let editor = editorControl.view,
                      !editor.hasMarkedText(), editor.string == content.text else { throw NativeHostError.stale }
                try ChatReference.validate([chat], for: recipient)
                if let token = search.token {
                    guard token.contains(editor.selectedRange()), token.valid(in: editor.string) else {
                        throw NativeHostError.stale
                    }
                    try action.apply(to: content, replacing: token)
                    // Preserve surrounding prose and the original insertion point.
                    editor.breakUndoCoalescing()
                    editor.insertText("", replacementRange: token.range)
                    editor.breakUndoCoalescing()
                } else {
                    try action.apply(to: content)
                }
            } else {
                guard recipient.target == tools.target, tools.context == LibraryContext(host) else { return }
                try action.apply(to: content, replacing: tools.replacement)
            }
        } catch {
            content.error = error.localizedDescription
        }
        tools.presented = false
        tools.update(nil)
        focusRequest += 1
    }

    private func submit() {
        guard isEnabled, ready else { return }
        tools.update(nil)
        let text = content.submissionText
        let draft = content
        let pending = draft.attachments
        if let onQueue {
            do {
                try onQueue(text, pending)
                if draft.text.isEmpty { editorControl.clear() }
                if !focused { focusRequest += 1 }
            } catch {
                draft.showSendError(error)
            }
            return
        }
        draft.sending = true
        draft.error = nil
        // Save the uncertainty marker before the first possible host effect.
        draft.deliveryID = UUID().uuidString
        Task {
            defer {
                draft.sending = false
                if visible { focusRequest += 1 }
            }
            do {
                try await onSend(text, pending)
                draft.text = ""
                draft.discardAttachments(using: store)
                draft.deliveryID = nil
                onSent?()
            } catch {
                if (error as? ChatFailure)?.isDeliveryUnconfirmed != true { draft.deliveryID = nil }
                draft.showSendError(error)
                if !visible && retainedDraft == nil { draft.discardAttachments(using: store) }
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
        guard visible, !content.sending, !content.unconfirmed, !sources.isEmpty else { return }
        guard sideChat == nil else {
            content.error = "Side Chat accepts text only."
            return
        }
        queuedImports.append(contentsOf: sources)
        guard !content.importing else { return }
        let store = store
        content.importing = true
        content.error = nil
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
                        if attachments.count >= 8 || attachments.reduce(attachment.byteCount, { $0 + $1.byteCount }) > 512 * 1024 {
                            failures.append(ChatAttachmentError.limit.localizedDescription)
                            store.discard(attachment)
                        } else if visible || retainedDraft != nil {
                            attachments.append(attachment)
                        } else {
                            store.discard(attachment)
                        }
                    case .failure(let error): failures.append(error.localizedDescription)
                    }
                }
            }
            content.showImportWarnings(failures)
            content.importing = false
        }
    }

    private func removeChat(_ chat: ChatReference) {
        guard !busy, !content.unconfirmed else { return }
        content.chatReferences.removeAll { $0.id == chat.id }
        content.error = nil
        focusRequest += 1
    }

    private func remove(_ attachment: ChatAttachment) {
        guard !busy else { return }
        attachments.removeAll { $0.id == attachment.id }
        if attachment.isSkill {
            content.error = nil
            focusRequest += 1
        } else if !content.archived {
            store.discard(attachment)
        }
    }
}

// SwiftUI's small ProgressView keeps a fixed 16 pt spinner inside a larger
// frame. Give the native indicator the footer's actual drawing dimensions.
private struct ComposerProgress: NSViewRepresentable {
    let label: String

    func makeNSView(context: Context) -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = .small
        indicator.isIndeterminate = true
        indicator.startAnimation(nil)
        return indicator
    }

    func updateNSView(_ indicator: NSProgressIndicator, context: Context) {
        indicator.setAccessibilityLabel(label)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSProgressIndicator, context: Context) -> CGSize? {
        CGSize(width: ComposerMetrics.progressDiameter, height: ComposerMetrics.progressDiameter)
    }

    static func dismantleNSView(_ indicator: NSProgressIndicator, coordinator: ()) {
        indicator.stopAnimation(nil)
    }
}

private extension View {
    // Keep the artwork and the hit target stationary across Send, progress and Stop.
    func composerActionFrame() -> some View {
        frame(width: ComposerMetrics.controlSize, height: ComposerMetrics.controlSize)
            .frame(width: ComposerMetrics.iconTargetWidth, alignment: .trailing)
    }
}

private struct ComposerActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(AstraStyle.text.opacity(isEnabled ? 1 : 0.53))
            .composerActionFrame()
            .contentShape(Rectangle())
            .astraControlHover()
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Keep both actions inside the bezel's width. The gaps are never hit targets.
private enum DraftChipMetrics {
    static let bezel = CGSize(width: 92, height: 18)
    static let icon: CGFloat = 13
    static let removeColumn: CGFloat = 14
    static let target: CGFloat = 24
    static let gap: CGFloat = 3
    static let labelWidth = bezel.width - target
    static let textWidth = labelWidth - icon - 3 - 2 // leading inset and icon spacing
}

private struct DraftChip<Label: View>: View {
    let removeLabel: String
    let removeID: String
    let remove: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 0) {
            label()
            Button(action: remove) {
                AstraIcon("x", size: 9).frame(width: DraftChipMetrics.removeColumn)
                    .frame(width: DraftChipMetrics.target, height: DraftChipMetrics.target, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
            .astraSelection(false)
            .focusable(enabled).astraKeyboardFocus()
            .onKeyPress(keys: [.space, .return], phases: .down) { key in
                guard enabled, key.modifiers.isEmpty else { return .ignored }
                remove()
                return .handled
            }
            .accessibilityLabel(Text(verbatim: removeLabel))
            .accessibilityIdentifier(removeID)
            .help(Text(verbatim: removeLabel))
        }
        .foregroundStyle(AstraStyle.text)
        .background(alignment: .leading) {
            RoundedRectangle(cornerRadius: 5)
                .fill(AstraStyle.rail)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AstraStyle.line))
                .frame(width: DraftChipMetrics.bezel.width, height: DraftChipMetrics.bezel.height)
                .allowsHitTesting(false)
        }
    }
}

private struct DraftChipLabel<Icon: View>: View {
    let name: String
    var truncation: Text.TruncationMode = .middle
    @ViewBuilder let icon: (CGFloat) -> Icon

    var body: some View {
        HStack(spacing: 2) {
            icon(DraftChipMetrics.icon)
            Text(verbatim: name)
                .font(.astra(size: 9, weight: .medium))
                .lineLimit(1).truncationMode(truncation)
                .minimumScaleFactor(truncation == .head ? 0.93 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 3)
        .frame(width: DraftChipMetrics.labelWidth, height: DraftChipMetrics.target)
        .contentShape(Rectangle())
    }
}

/// Mounted only when the draft overflows. AppKit owns clipping, focus and
/// the responder chain, with no scroller controls even in legacy mode.
private struct DraftChipScroll<Content: View>: NSViewRepresentable {
    let count: Int
    let content: (@escaping (Int) -> Void) -> Content

    func makeNSView(context: Context) -> Clip {
        let clip = Clip()
        clip.drawsBackground = false
        clip.hasHorizontalScroller = false
        clip.hasVerticalScroller = false
        return clip
    }

    func updateNSView(_ clip: Clip, context: Context) {
        let row = content { [weak clip] index in clip?.reveal(index) }
        let root = AnyView(row.fixedSize().environment(\.self, context.environment))
        let document: NSHostingView<AnyView>
        if let current = clip.documentView as? NSHostingView<AnyView> {
            document = current
            document.rootView = root
        } else {
            document = NSHostingView(rootView: root)
            document.sizingOptions = []
            clip.documentView = document
        }
        let width = CGFloat(count) * DraftChipMetrics.bezel.width + CGFloat(count - 1) * DraftChipMetrics.gap
        document.setFrameSize(NSSize(width: width, height: DraftChipMetrics.target))
    }

    final class Clip: NSScrollView {
        private var focusObservation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusObservation = window?.observe(\.firstResponder) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.revealFocusedChip() }
            }
        }

        private func revealFocusedChip() {
            guard let documentView, let button = window?.firstResponder as? NSView,
                  button !== documentView, button.isDescendant(of: documentView) else { return }
            let target = button.convert(button.bounds, to: documentView)
            if contentView.bounds.width < DraftChipMetrics.bezel.width {
                documentView.scrollToVisible(target)
            } else {
                let pitch = DraftChipMetrics.bezel.width + DraftChipMetrics.gap
                reveal(Int(target.midX / pitch))
            }
        }

        func reveal(_ index: Int) {
            guard let documentView, let button = window?.firstResponder as? NSView,
                  button.isDescendant(of: documentView) else { return }
            let width = DraftChipMetrics.bezel.width
            let x = CGFloat(index) * (width + DraftChipMetrics.gap)
            let chip = NSRect(x: x, y: 0, width: width, height: DraftChipMetrics.target)
            documentView.scrollToVisible(chip)
        }

        override func scrollWheel(with event: NSEvent) {
            let x = event.scrollingDeltaX, y = event.scrollingDeltaY
            let delta = abs(x) > abs(y) ? x : y
            let origin = contentView.bounds.origin
            let limit = max(0, (documentView?.frame.width ?? 0) - contentView.bounds.width)
            let step = event.hasPreciseScrollingDeltas ? 1 : horizontalLineScroll
            let destination = min(limit, max(0, origin.x - delta * step))
            // Keep the system's signed deltas, including momentum. At either
            // end the next wheel tick can scroll the enclosing conversation.
            guard destination != origin.x else {
                nextResponder?.scrollWheel(with: event)
                return
            }
            contentView.scroll(to: NSPoint(x: destination, y: origin.y))
            reflectScrolledClipView(contentView)
        }
    }
}

/// AppKit moves focus immediately but its responder can retain the previous
/// frame through SwiftUI layout. Recheck the actual focused slot only when
/// focus or its position changes, so manual scrolling stays independent.
private struct DraftChipFocus: ViewModifier {
    let index: Int
    let reveal: ((Int) -> Void)?
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        if let reveal {
            content.focused($focused)
                .onChange(of: focused ? index : nil) { _, current in
                    if let current { reveal(current) }
                }
        } else {
            content
        }
    }
}

struct AttachmentRow: View {
    @Environment(Workspace.self) private var workspace: Workspace?
    let attachments: [ChatAttachment]
    var onRemove: ((ChatAttachment) -> Void)? = nil
    var chats: [ChatReference] = []
    var onRemoveChat: ((ChatReference) -> Void)? = nil
    var secrets: [ComposerSecretReference] = []
    var onRemoveSecret: ((ComposerSecretReference) -> Void)? = nil
    var sentRow: (target: NativeTarget, id: String)?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            chips().fixedSize(horizontal: true, vertical: false)
            if onRemove != nil {
                DraftChipScroll(count: chats.count + attachments.count + secrets.count) { reveal in chips(reveal: reveal) }
                    .frame(height: DraftChipMetrics.target)
            } else {
                ScrollView(.horizontal) {
                    chips()
                }
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(onRemove == nil ? "message-attachments" : "draft-attachments")
    }

    private func skillChip(_ attachment: ChatAttachment) -> some View {
        HStack(spacing: 5) {
            AstraIcon("skill", size: 15)
            Text(verbatim: attachment.name)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 155, alignment: .leading)
                .accessibilityLabel("Skill \(attachment.name)")
                .accessibilityIdentifier("chat-skill")
        }
        .font(.astra(size: 13, weight: .medium))
        .padding(.horizontal, 9)
        .frame(height: 28)
        .foregroundStyle(AstraStyle.text)
        .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AstraStyle.line).allowsHitTesting(false))
        .help("Skill · \(attachment.name)")
    }

    private func chips(reveal: ((Int) -> Void)? = nil) -> some View {
        let labels = chats.map { $0.displayed(in: workspace?.store.snapshot) }
        let titles = ChatReference.chipTitles(labels, width: onRemoveChat == nil ? 150 : DraftChipMetrics.textWidth,
                                              font: .astra(ofSize: onRemoveChat == nil ? 11 : 9, weight: .medium))
        return HStack(spacing: onRemove == nil ? 6 : DraftChipMetrics.gap) {
            ForEach(Array(labels.enumerated()), id: \.element.id) { index, chat in
                if let onRemoveChat {
                    DraftChip(removeLabel: "Remove chat reference \(chat.title), \(chat.context)",
                              removeID: "chat-reference-remove", remove: { onRemoveChat(chats[index]) }) {
                        DraftChipLabel(name: titles[index], truncation: chat.threadSuffix == nil ? .tail : .middle) {
                            ChatReferenceAvatar(chat: chat, size: $0)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Referenced chat \(chat.title), \(chat.context)")
                        .accessibilityIdentifier("chat-reference")
                        .help(chat.help)
                    }
                    .modifier(DraftChipFocus(index: index, reveal: reveal))
                } else {
                    ChatReferenceChip(chat: chat, title: titles[index])
                }
            }
            ForEach(Array(attachments.enumerated()), id: \.element.id) { index, attachment in
                if attachment.isSkill, let onRemove {
                    DraftChip(removeLabel: "Remove skill \(attachment.name)", removeID: "chat-skill-remove",
                              remove: { onRemove(attachment) }) {
                        DraftChipLabel(name: attachment.name) { AstraIcon("skill", size: $0) }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Skill \(attachment.name)")
                            .accessibilityIdentifier("chat-skill")
                            .help("Skill · \(attachment.name)")
                    }
                    .modifier(DraftChipFocus(index: chats.count + index, reveal: reveal))
                } else if attachment.isSkill {
                    skillChip(attachment)
                } else {
                    let sent = sentRow.flatMap { SentAttachment(target: $0.target, messageID: $0.id, file: attachment) }
                    AttachmentChip(attachment: attachment, chip: AttachmentChipLabel(attachments, at: index),
                                   sent: sent, onRemove: onRemove)
                        .modifier(DraftChipFocus(index: chats.count + index, reveal: reveal))
                }
            }
            ForEach(Array(secrets.enumerated()), id: \.element.id) { index, secret in
                if let onRemoveSecret {
                    DraftChip(removeLabel: "Remove secret reference \(secret.alias)", removeID: "chat-secret-remove",
                              remove: { onRemoveSecret(secret) }) {
                        DraftChipLabel(name: secret.alias, truncation: .head) { AstraIcon("shield-check", size: $0) }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Secret reference \(secret.alias)")
                            .accessibilityIdentifier("chat-secret")
                            .help("Secret name \(secret.alias). Removing this reference leaves the saved secret in Settings.")
                    }
                    .modifier(DraftChipFocus(index: chats.count + attachments.count + index, reveal: reveal))
                } else {
                    AstraLabel(secret.alias, icon: "shield-check")
                        .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                        .accessibilityLabel("Secret reference \(secret.alias)")
                        .accessibilityIdentifier("chat-secret-reference")
                }
            }
        }
    }
}

/// Only staged files have a local name. Keep saved handles opaque and
/// number files in send order, excluding skills and chat references.
struct AttachmentChipLabel {
    let name: String
    let action: String
    let preferSuffix: Bool

    init(_ attachments: [ChatAttachment], at index: Int) {
        let attachment = attachments[index]
        if attachment.url == nil {
            let files = attachments.indices.filter { !attachments[$0].isSkill }
            name = files.count > 1 ? "File \(files.prefix { $0 < index }.count + 1)" : "File"
            action = "\(name) · Preview unavailable"
            preferSuffix = false
        } else {
            name = attachment.name
            action = "Preview \(attachment.name)"
            // For similarly prefixed revisions, keep the end of the stem
            // and extension together. Preserve distinct starts otherwise.
            preferSuffix = attachments.contains { other in
                guard other.url != nil, other.id != attachment.id else { return false }
                let prefix = zip(attachment.name, other.name).prefix { $0 == $1 }
                let suffix = zip(attachment.name.reversed(), other.name.reversed()).prefix { $0 == $1 }
                return prefix.count > suffix.count
            }
        }
    }
}

private struct AttachmentChip: View {
    let attachment: ChatAttachment
    let chip: AttachmentChipLabel
    let sent: SentAttachment?
    @Environment(NativeHostStore.self) private var host: NativeHostStore?
    let onRemove: ((ChatAttachment) -> Void)?
    @State private var preview: CGImage?
    @Environment(FilePreviewNavigation.self) private var previews: FilePreviewNavigation?

    var body: some View {
        Group {
            if let onRemove {
                DraftChip(removeLabel: "Remove \(chip.name)", removeID: "draft-file-remove",
                          remove: { onRemove(attachment) }) {
                    previewButton {
                        DraftChipLabel(name: chip.name, truncation: chip.preferSuffix ? .head : .middle) { size in
                            if let preview {
                                Image(decorative: preview, scale: 1).resizable().scaledToFill()
                                    .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 3))
                            } else {
                                AstraIcon(attachment.isImage ? "image" : "file-text", size: size)
                            }
                        }
                    }
                }
            } else {
                previewButton { contents }
                    .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AstraStyle.line).allowsHitTesting(false))
            }
        }
        .task(id: attachment.id) {
            guard attachment.isImage else { return }
            preview = await Task.detached(priority: .utility) { attachment.preview(maxPixelSize: 72) }.value
        }
    }

    @ViewBuilder private func previewButton<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        if attachment.url != nil || (sent != nil && host?.canRead(sent) == true && previews != nil) {
            let action = sent == nil ? chip.action : "Preview \(chip.name)"
            Button {
                if let sent {
                    guard host?.canRead(sent) == true else { return }
                    previews?.open(FilePreviewRequest(sent: sent, name: chip.name))
                } else {
                    previews?.open(FilePreviewRequest(attachment: attachment))
                }
            } label: { label() }
            .astraButtonStyle(.plain)
            .astraSelection(false)
            .disabled(previews == nil)
            .help(Text(verbatim: action))
            .accessibilityLabel(Text(verbatim: action))
        } else {
            label()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: chip.action))
                .help(Text(verbatim: chip.action))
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
            Text(verbatim: chip.name)
                .font(.astra(size: 13, weight: .medium))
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

/// Answer, replay and handoff editors can send plain text to a provider, but
/// cannot attach a secret. Use the same pre-edit checks and explain a refusal
/// without adding text to a pending decision or changing its recipient.
struct ComposerReplyInput: View {
    @Binding var text: String
    let placeholder: String
    let identifier: String
    var textSize: CGFloat = 13
    var height: CGFloat?
    var focusOnAppear = false
    var lines: ClosedRange<Int> = 1...6
    @State private var focused = false
    @State private var control = ComposerEditor()
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ComposerTextInput(text: $text, focused: $focused, control: control, placeholder: placeholder,
                              identifier: identifier, focusOnAppear: focusOnAppear, focusRequest: 0,
                              height: height, textSize: textSize, onSubmit: nil, onAttachments: nil,
                              onSecret: nil, onPasteProblem: { problem = $0 }, onEscape: nil, onStop: nil,
                              expands: false, currentToken: { nil }, onToken: { _ in },
                              onCompletion: { _ in false }, suggestion: nil, consume: { _ in false }, lines: lines)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(verbatim: placeholder)
                            .font(.astra(size: textSize))
                            .foregroundStyle(.secondary)
                            .padding(.top, ComposerMetrics.verticalTextInset)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 8)
                .astraCard(radius: 6)
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.36)).allowsHitTesting(false)
                    }
                }
            if let problem {
                Text(problem).font(.astra(.caption)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: text) { _, _ in problem = nil }
    }
}

private struct ComposerTextInput: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let control: ComposerEditor
    var draftOwner: MessageDraft? = nil
    var isWidgetDraft = false
    let placeholder: String
    let identifier: String
    let focusOnAppear: Bool
    let focusRequest: Int
    let height: CGFloat?
    let textSize: CGFloat
    let onSubmit: (() -> Void)?
    let onAttachments: (([ChatAttachmentSource]) -> Void)?
    let onSecret: ((ComposerSecretPaste, NSRange) -> Void)?
    let onPasteProblem: (String) -> Void
    let onEscape: (() -> Void)?
    let onStop: (() -> Void)?
    let expands: Bool
    let currentToken: () -> ComposerToken?
    let onToken: (ComposerToken?) -> Void
    let onCompletion: (Selector) -> Bool
    let suggestion: ComposerPromptSuggestion?
    let consume: (Bool) -> Bool
    var onReference: ((ChatReferenceDrop) -> Bool)?
    var lines: ClosedRange<Int>?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.focusRingType = .none
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.installAstraScrollers()
        scroll.borderType = .noBorder

        let initialHeight = expands ? ComposerMetrics.minimumEditorHeight : height ?? ComposerMetrics.minimumEditorHeight
        let initialWidth = scroll.contentView.bounds.width
        let editor = Editor(frame: NSRect(x: 0, y: 0, width: initialWidth, height: initialHeight))
        editor.focusRingType = .none
        editor.isRichText = false
        // Preserve literal quotes and command-line flags in prompts.
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.importsGraphics = false
        editor.drawsBackground = false
        editor.font = .astra(ofSize: textSize)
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
        editor.textContainer?.containerSize = NSSize(width: initialWidth, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainerInset = NSSize(width: 0, height: ComposerMetrics.verticalTextInset)
        editor.setAccessibilityLabel(placeholder)
        editor.setAccessibilityIdentifier(identifier)
        control.view = editor
        editor.delegate = context.coordinator
        editor.observeHistory()
        editor.focusOnAppear = focusOnAppear
        editor.onAttachments = onAttachments
        editor.onSecret = onSecret
        editor.onPasteProblem = onPasteProblem
        scroll.documentView = editor
        editor.registerChatDrop()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        let newWidgetDraft = isWidgetDraft && !context.coordinator.parent.isWidgetDraft
        context.coordinator.parent = self
        if draftOwner?.chatEditor !== editor { draftOwner?.chatEditor = editor }
        editor.onAttachments = onAttachments
        editor.onSecret = onSecret
        editor.onPasteProblem = onPasteProblem
        editor.onStop = onStop
        editor.setAccessibilityHelp(suggestion?.help)
        editor.setAccessibilityLabel(placeholder)
        if editor.isEditable != context.environment.isEnabled {
            editor.isEditable = context.environment.isEnabled
            if editor.isEditable { editor.registerChatDrop() }
        }
        if !editor.isEditable, let window = editor.window, window.firstResponder === editor {
            window.makeFirstResponder(nil)
        }
        // AppKit's plain text view can report disabled even while accepting keyboard input.
        editor.setAccessibilityEnabled(editor.isEditable)
        scroll.setAccessibilityEnabled(editor.isEditable)
        if editor.font?.pointSize != textSize { editor.font = .astra(ofSize: textSize) }
        if editor.string != text {
            editor.replaceDraft(with: text, widget: isWidgetDraft)
        }
        if newWidgetDraft { editor.focusApprovedDraft() }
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
            return CGSize(width: width, height: max(ComposerMetrics.minimumEditorHeight, min(proposed, height ?? proposed)))
        }
        if let height { return CGSize(width: width, height: height) }
        // Measure using the proposed width so wrapped lines grow the same way as explicit newlines.
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.astra(ofSize: textSize)]
        let hint = text.isEmpty ? suggestion?.text : nil
        let measured = ((hint ?? text) + "\u{200B}").boundingRect(
            with: CGSize(width: max(1, width - (hint == nil ? 0 : 80)), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes
        ).height
        let fullHeight = ceil(measured) + ComposerMetrics.verticalTextInset * 2
        if let lines {
            let font = NSFont.astra(ofSize: textSize)
            let step = ceil(font.ascender - font.descender + font.leading)
            let inset = ComposerMetrics.verticalTextInset * 2
            let low = max(ComposerMetrics.minimumEditorHeight, step * CGFloat(lines.lowerBound) + inset)
            let high = step * CGFloat(lines.upperBound) + inset
            return CGSize(width: width, height: max(low, min(high, fullHeight)))
        }
        return CGSize(width: width, height: min(108, max(ComposerMetrics.minimumEditorHeight, fullHeight)))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextInput
        var focusRequest: Int
        init(parent: ComposerTextInput) {
            self.parent = parent
            focusRequest = parent.focusRequest
        }

        func textDidBeginEditing(_ notification: Notification) {
            parent.focused = true
            #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
            RenderTrace.event("Composer focus", value: 1)
            #endif
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.focused = false
            #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
            RenderTrace.event("Composer focus", value: 0)
            #endif
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            let next = editor.hasMarkedText() ? nil : ComposerToken.edited(
                editor.string, from: parent.text, selection: editor.selectedRange(), continuing: parent.currentToken())
            parent.text = editor.string
            parent.onToken(next)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, editor.string == parent.text,
                  editor.window?.firstResponder === editor else { return }
            if let token = parent.currentToken(), !token.contains(editor.selectedRange()) { parent.onToken(nil) }
        }

        func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard textView.isEditable, !textView.hasMarkedText() else { return false }
            if parent.onCompletion(command) { return true }
            if parent.onSubmit == nil, command == #selector(NSResponder.insertTab(_:)), let window = textView.window {
                window.selectNextKeyView(nil)
                return true
            }
            // Plain Tab remains available for completions and indentation.
            // Shift-Tab returns to the response without changing the draft.
            if command == #selector(NSResponder.insertBacktab(_:)), let window = textView.window {
                window.selectPreviousKeyView(nil)
                return true
            }
            let accept = command == #selector(NSResponder.insertTab(_:)) || command == #selector(NSResponder.moveRight(_:))
            if accept || command == #selector(NSResponder.cancelOperation(_:)),
               let editor = textView as? Editor, editor.handlePrompt(insert: accept) {
                return true
            }
            if command == #selector(NSResponder.cancelOperation(_:)), let onEscape = parent.onEscape {
                onEscape()
                return true
            }
            guard command == #selector(NSResponder.insertNewline(_:)), let onSubmit = parent.onSubmit else { return false }
            if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return true }
            let modifiers = NSApp.currentEvent?.modifierFlags ?? []
            if modifiers.contains(.shift) || modifiers.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                onSubmit()
            }
            return true
        }
    }

    final class Editor: ComposerPasteEditor, AstraInlineDismissal {
        // NSTextView owns drags over its text even when the surrounding SwiftUI
        // composer accepts the type. Keep native text drops and handle only our
        // local chat format here, using the same validation as the footer.
        func registerChatDrop() {
            let current = registeredDraggedTypes
            if !current.contains(ChatReferenceDrop.pasteboardType) {
                registerForDraggedTypes(current + [ChatReferenceDrop.pasteboardType])
            }
        }

        private func referenceOperation(_ sender: NSDraggingInfo) -> NSDragOperation? {
            guard sender.draggingPasteboard.availableType(from: [ChatReferenceDrop.pasteboardType]) != nil else { return nil }
            guard sender.draggingSource != nil, sender.draggingSourceOperationMask.contains(.copy),
                  isEditable, !hasMarkedText(), (delegate as? Coordinator)?.parent.onReference != nil else { return [] }
            return .copy
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            referenceOperation(sender) ?? super.draggingEntered(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            referenceOperation(sender) ?? super.draggingUpdated(sender)
        }

        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
            if let operation = referenceOperation(sender) { return operation == .copy }
            return super.prepareForDragOperation(sender)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let operation = referenceOperation(sender) else { return super.performDragOperation(sender) }
            guard operation == .copy,
                  let handler = (delegate as? Coordinator)?.parent.onReference,
                  let item = ChatReferenceDrop.read(from: sender.draggingPasteboard, local: sender.draggingSource != nil)
            else { return false }
            return handler(item)
        }

        // A read-only NSTextView remains selectable and is normally a Tab
        // stop. A covered composer must preserve selection without accepting
        // keyboard focus from the foreground presentation.
        override var acceptsFirstResponder: Bool { isEditable && super.acceptsFirstResponder }
        override var canBecomeKeyView: Bool { isEditable && super.canBecomeKeyView }

        func dismissInlineSuggestion() -> Bool {
            guard isEditable, !hasMarkedText(), let coordinator = delegate as? Coordinator else { return false }
            return coordinator.parent.onCompletion(#selector(NSResponder.cancelOperation(_:))) || handlePrompt(insert: false)
        }

        // AppKit may use a physical Tab for key-view traversal before
        // interpreting insertTab:. Give only a focused, live offer priority.
        private var acceptedTab = false
        private func handleTab(_ event: NSEvent) -> Bool {
            guard event.type == .keyDown, event.keyCode == 48, event.window === window,
                  window?.firstResponder === self, isEditable, !hasMarkedText(),
                  event.modifierFlags.intersection([.shift, .control, .option, .command, .function]).isEmpty
            else { return false }
            if !event.isARepeat { acceptedTab = handlePrompt(insert: true, event: event) }
            return acceptedTab
        }

        override func keyDown(with event: NSEvent) {
            if !handleTab(event) { super.keyDown(with: event) }
        }

        func handlePrompt(insert: Bool, event: NSEvent? = nil,
                          clicked: ComposerPromptSuggestion? = nil) -> Bool {
            guard isEditable, string.isEmpty, !hasMarkedText(), !isHiddenOrHasHiddenAncestor,
                  let window, window.attachedSheet == nil,
                  !AstraModalMonitor.hasPopover(in: window), let coordinator = delegate as? Coordinator,
                  let suggestion = coordinator.parent.suggestion else { return false }
            if let clicked {
                guard clicked == suggestion, window.makeFirstResponder(self) else { return false }
            } else if let event = event ?? NSApp.currentEvent, event.type == .keyDown {
                // macOS adds the function flag to the physical arrow keys.
                let modifiers: NSEvent.ModifierFlags = event.keyCode == 124
                    ? [.shift, .control, .option, .command] : [.shift, .control, .option, .command, .function]
                guard event.modifierFlags.intersection(modifiers).isEmpty, !event.isARepeat else { return false }
            }
            guard window.firstResponder === self, coordinator.parent.consume(insert) else { return false }
            if insert {
                // A single plain-text edit preserves undo and never executes Return.
                breakUndoCoalescing()
                insertText(suggestion.text, replacementRange: NSRange(location: 0, length: 0))
                setSelectedRange(NSRange(location: string.utf16.count, length: 0))
                breakUndoCoalescing()
            }
            return true
        }

        // A successful submit starts a fresh undo history without touching
        // any other editor sharing this window.
        private let history = UndoManager()
        override var undoManager: UndoManager? { history }

        // The proposing web view is normally the previous first responder.
        // Transfer keyboard edits only to the visible recipient, after its
        // review sheet has finished restoring the old responder.
        func focusApprovedDraft() {
            guard isEditable, let window, !isHiddenOrHasHiddenAncestor else { return }
            if window.attachedSheet != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(reviewEnded(_:)),
                                                       name: NSWindow.didEndSheetNotification, object: window)
            } else {
                focusIfStillApproved(in: window)
            }
        }

        @objc private func reviewEnded(_ note: Notification) {
            guard let parent = note.object as? NSWindow else { return }
            NotificationCenter.default.removeObserver(self, name: note.name, object: parent)
            focusIfStillApproved(in: parent)
        }

        private func focusIfStillApproved(in parent: NSWindow) {
            DispatchQueue.main.async { [weak self, weak parent] in
                guard let self, let parent, window === parent, parent.attachedSheet == nil,
                      isEditable, !isHiddenOrHasHiddenAncestor, !hasMarkedText(),
                      let coordinator = delegate as? Coordinator, coordinator.parent.isWidgetDraft,
                      coordinator.parent.text == string else { return }
                parent.makeFirstResponder(self)
            }
        }

        // An external replacement can invalidate every range in AppKit's
        // undo stack. Ordinary edits already match the binding and keep it.
        func replaceDraft(with text: String, widget: Bool = false) {
            breakUndoCoalescing()
            history.removeAllActions()
            setDraft(text, undoTo: widget ? "" : nil)
        }

        // A widget is only allowed to insert into an empty draft. Never use
        // the previous editor contents, which may belong to another chat.
        private func setDraft(_ text: String, undoTo previous: String?) {
            string = text
            setSelectedRange(NSRange(location: text.utf16.count, length: 0))
            if let previous {
                history.registerUndo(withTarget: self) { editor in
                    editor.setDraft(previous, undoTo: text)
                }
            }
        }

        // The window's Edit menu otherwise targets the window undo manager.
        // Keep both menu actions and their key equivalents on the focused draft.
        private var activeHistory: UndoManager? {
            guard isEditable, !hasMarkedText(), let window, window.firstResponder === self,
                  window.attachedSheet == nil else { return nil }
            return history
        }

        @objc func undo(_ sender: Any?) { activeHistory?.undo() }
        @objc func redo(_ sender: Any?) { activeHistory?.redo() }

        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            switch item.action {
            case #selector(undo(_:)): return activeHistory?.canUndo == true
            case #selector(redo(_:)): return activeHistory?.canRedo == true
            default: return super.validateUserInterfaceItem(item)
            }
        }

        func observeHistory() {
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(historyChanged(_:)),
                                                       name: name, object: history)
            }
        }

        // AppKit can undo a rendered insertion without notifying the text
        // delegate when we use a private undo manager. Keep the retained
        // draft in sync so a cleared field can offer the same hint again.
        @objc private func historyChanged(_ notification: Notification) {
            guard isEditable, !hasMarkedText(), window?.firstResponder === self,
                  let coordinator = delegate as? Coordinator, coordinator.parent.text != string else { return }
            didChangeText()
        }

        var focusOnAppear = false
        var onStop: (() -> Void)?

        // Command-period stops only this editor’s turn without invoking
        // submit, dismissing the modal or disturbing text and attachments.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if handleTab(event) { return true }
            guard let onStop, isEditable, let window, window.firstResponder === self, window.attachedSheet == nil,
                  event.type == .keyDown, event.charactersIgnoringModifiers == ".",
                  event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command else {
                return super.performKeyEquivalent(with: event)
            }
            if !event.isARepeat { onStop() }
            return true
        }

        // Keep the actual document (and hence wrapping and accessibility)
        // within the viewport, including when a vertical scrollbar appears.
        override func setFrameSize(_ newSize: NSSize) {
            let width = (superview as? NSClipView)?.bounds.width ?? newSize.width
            super.setFrameSize(NSSize(width: width, height: newSize.height))
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard focusOnAppear, window != nil else { return }
            focusOnAppear = false
            DispatchQueue.main.async { [weak self] in
                guard let self, isEditable, let window, window.attachedSheet == nil else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}
