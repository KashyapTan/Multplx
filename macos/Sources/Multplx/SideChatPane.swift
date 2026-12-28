import ScrollChrome
import SwiftUI

private enum SideChatPresented: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var sideChatPresented: Bool {
        get { self[SideChatPresented.self] }
        set { self[SideChatPresented.self] = newValue }
    }
}

struct SideChatPane: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let docked: Bool
    let close: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(spacing: 0) {
            if let snapshot = workspace.host.snapshot, scope.matches(snapshot) {
                let source = SideChats.Source(scope.target, in: snapshot)
                let state = workspace.chat.sideChats
                let history = source.history(in: snapshot)
                let selected = state.selected[source]
                let active = history.first { $0.id == selected }
                let local = state.drafts[source] ?? []
                let draft = local.first { $0.conversationID == selected }
                let current = workspace.canOpenSideChat(for: scope)
                header(source, history: history, local: local, selected: selected, active: active)
                Divider()
                if let active {
                    SideConversation(controller: workspace.chat, source: source, parent: scope.target,
                                     agent: active, questions: workspace.chat.questions(for: active),
                                     writable: current && !active.archived)
                        .id(active.id)
                } else if let draft {
                    Spacer(minLength: 0)
                    SideChatNotice(controller: workspace.chat, agent: scope.agent)
                    firstQuestion(draft, source: source, enabled: current)
                        .id(draft.id)
                        .background {
                            // Opening from an AppKit answer shortcut can leave the
                            // header's cancel shortcut inactive until the first edit.
                            // Drawers already route Escape through their backdrop.
                            if docked && isEnabled {
                                AstraModalAnchor(.overlay, close: close).accessibilityHidden(true)
                            }
                        }
                        .padding(12)
                } else {
                    Text("Reopen Side Chat to continue.").padding()
                }
            } else {
                HStack {
                    Text("Conversation changed").font(.astra(.headline))
                    Spacer()
                    closeButton
                }.padding(16)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(AstraStyle.rail)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("side-chat-pane")
    }

    static func title(_ text: String) -> String {
        let label = String(text.prefix(512))
        guard label.contains("/") else { return label }
        return String(ChatFileLinks.display(AttributedString(label)).characters)
    }

    private func header(_ source: SideChats.Source, history: [NativeAgent], local: [SideChats.Draft],
                        selected: String?, active: NativeAgent?) -> some View {
        let state = workspace.chat.sideChats
        let items = history.reversed().map { agent in
            AstraMenuItem(Self.title(agent.name), selected: selected == agent.id, id: "side-chat-open-" + agent.id) {
                state.select(agent.id, for: source)
            }
        } + local.compactMap { draft -> AstraMenuItem? in
            guard draft.message.hasContent else { return nil }
            let title = Self.title(draft.message.text).prefix(60).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return AstraMenuItem("Draft · " + title, selected: selected == draft.conversationID) {
                state.select(draft.conversationID, for: source)
            }
        }
        return HStack(spacing: 3) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Side Chat").font(.astra(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let active {
                    Text(verbatim: Self.title(active.name)).font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
            if let active, active.hasActiveTurn {
                WorkspaceLoading("Working").fixedSize()
            }
            AstraMenu("Side chat history", items: items) {
                AstraIcon("history", size: 16).frame(width: 28, height: 28)
            }
            .accessibilityIdentifier("side-chat-history")
            .help("Side chat history")
            AstraIconButton("New side chat", icon: "plus") { state.new(for: source) }
                .accessibilityIdentifier("side-chat-new")
            closeButton
        }
        .padding(.horizontal, 14).frame(height: 59)
    }

    private var closeButton: some View {
        AstraIconButton("Close side chat", icon: "x", action: close)
            .accessibilityIdentifier("side-chat-close")
    }

    private func firstQuestion(_ draft: SideChats.Draft, source: SideChats.Source, enabled: Bool) -> some View {
        let controller = workspace.chat
        let parent = scope.agent
        let start = {
            Task { await controller.sideChats.start(draft, for: source, parent: parent.target, chat: controller) }
        }
        return MessageComposer(
            placeholder: "Ask about this chat", editorID: "side-chat-composer", focusOnAppear: true,
            canSend: { _, files in
                enabled && files.isEmpty && parent.allowsConversation && !parent.handoffPending &&
                    controller.providerReady(parent) && controller.usageDeniedUntil(parent) == nil
            },
            retainedDraft: draft.message, sideChat: parent,
            onQueue: { _, _ in _ = start() }, onCheckDelivery: { _ = start() }
        ) { _, _ in throw NativeHostError.stale }
    }
}

private struct SideConversation: View {
    @ObservedObject var controller: ChatController
    let source: SideChats.Source
    let parent: NativeTarget
    let agent: NativeAgent
    let questions: [NativeQuestion]
    let writable: Bool
    @State private var notice: String?
    private var canContinue: Bool { writable && agent.sideSourceUnavailable != true }

    var body: some View {
        VStack(spacing: 0) {
            // A detached source can still have a queue to discard or a
            // provider run to stop or reconcile. It cannot accept input.
            ChatPendingMessages(controller: controller, agent: agent).disabled(!writable)
                .padding(.horizontal, 12)
            transcript
            VStack(spacing: 4) {
                if let notice {
                    Text(notice).font(.astra(.callout)).accessibilityIdentifier("side-chat-notice")
                }
                SideChatNotice(controller: controller, agent: agent)
                ChatSessionControls(controller: controller, agent: agent, writable: writable)
                ChatQueueComposer(controller: controller, agent: agent,
                                  canSend: canContinue && controller.canDisplaySend(agent),
                                  onDraftStateChanged: { _ in })
                    .disabled(!writable)
            }
            .padding(12)
        }
        .task(id: notice) {
            guard notice != nil else { return }
            do { try await Task.sleep(for: .seconds(3)); notice = nil } catch {}
        }
    }

    private var transcript: some View {
        let messages = controller.transcript(for: agent)
        let drafts = controller.drafts.drafts(for: agent.target)
        let onAdd: (ChatMessage) -> Void = { message in add(message) }
        return ChatTranscriptReader(visit: nil, messages: messages, submissions: drafts) {
            VStack(alignment: .leading, spacing: 14) {
                if agent.historyTruncated { EarlierMessagesNotice() }
                ChatMessageRows(messages: messages, assistant: "Side Chat", lazyHistorySpacing: 14,
                                addToChat: canContinue ? onAdd : nil) { message in
                    if canContinue, message.localDelivery != nil {
                        ConversationMessageActions(controller: controller, agent: agent, message: message)
                    }
                }
                // Relative links resolve against the original verified
                // checkout, never against a successor's workspace.
                .filePreviewLinks(for: parent, available: canContinue)
                ForEach(questions, id: \.chatIdentity) { question in
                    ChatPromptView(question: question, agent: agent, controller: controller)
                        .disabled((!writable || (!canContinue && question.kind != "permission")) &&
                                  question.status != "uncertain")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(AstraScrollGutter.reserved.insets(14)).padding(.vertical, 14)
        }
        .chatMessageSurface()
        .chatAppearance()
    }

    private func add(_ message: ChatMessage) {
        do {
            try controller.sideChats.add(message, from: agent.target, to: parent, source: source, chat: controller)
            notice = "Added to draft"
        } catch { notice = error.localizedDescription }
    }
}

private struct SideChatNotice: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent

    var body: some View {
        if let expiry = controller.usageDeniedUntil(agent) {
            UsageDenialNotice(expiry: expiry, providerID: agent.provider, connections: nil, refresh: controller.refresh)
        } else if !controller.providerReady(agent) {
            Text("Check \(agent.provider.capitalized) in Models & accounts.")
                .font(.astra(.callout)).foregroundStyle(.secondary)
        }
    }
}

/// Read-only summary. Changes to the parent’s settings belong to its own
/// composer, never to a pending side draft or an already opened side turn.
struct SideChatSettings: View {
    let agent: NativeAgent

    var body: some View {
        let model = agent.preferences?.model ?? agent.requestedModel ?? agent.actualModel ?? agent.provider.capitalized
        let permission = agent.preferences.flatMap { AgentPermission(rawValue: $0.permission) }
        HStack(spacing: 5) {
            if let provider = ChatHarness(rawValue: agent.provider) {
                ProviderMark(provider: provider, size: ComposerMetrics.iconSize)
            }
            Text(verbatim: model).lineLimit(1).truncationMode(.middle).help(model)
            if let permission {
                Text(verbatim: permission.title).lineLimit(1).help(permission.detail)
                    .layoutPriority(1)
            }
            Spacer(minLength: 0)
        }
        .font(ComposerMetrics.controlFont).foregroundStyle(AstraStyle.muted)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("side-chat-settings")
    }
}
