import SwiftUI

extension NativeAgent {
    var hasPausedMessages: Bool { paused && !queue.isEmpty }

    // Home omits system notices from its compact transcript. Link to the
    // latest recovery only until another message or execution supersedes it.
    var hasRecoveryNotice: Bool {
        guard state == "idle", !paused, target.turnID == nil, target.sessionID == nil,
              let last = messages.last, last.role == "system", last.status == "uncertain" else { return false }
        return last.id == "recovery:" + target.executionID
    }

    var homeReviewLabel: String {
        if hasRecoveryNotice { return "Last result unknown · Review conversation" }
        let count = queue.count == 1 ? "1 message saved" : "\(queue.count) messages saved"
        if offersRecovery {
            return (hasPausedMessages ? count + " · " : "") + "Review and recover conversation…"
        }
        guard hasPausedMessages else { return portfolioLabel + " · Review conversation" }
        return portfolioLabel + " · " + count + " · Review queue"
    }
}

extension ChatController {
    // Open the existing queue disclosure only. Reviewing cannot release a message.
    func prepareQueueReview(_ agent: NativeAgent) {
        guard main == agent, hasLiveSnapshot, agent.hasPausedMessages,
              agent.state == "failed", !agent.archived else { return }
        drafts.drafts(for: agent.target).expanded = true
    }
}

/// The home dock always addresses the orchestrator. A worker sheet may
/// obscure the dock, but never changes its draft, recipient or queue mode.
struct OrbitHomeChat: View {
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    @Binding var hasDraft: Bool
    @ObservedObject private var controller: ChatController
    private let maximumHeight: CGFloat?
    private static let spacing: CGFloat = 8
    @State private var recentHeight: CGFloat = 0
    @State private var inputHeight: CGFloat = 62
    @State private var dockHeight: CGFloat?

    init(workspace: Workspace, snapshot: PortfolioSnapshot, hasDraft: Binding<Bool>, maximumHeight: CGFloat? = nil) {
        self.maximumHeight = maximumHeight
        self.workspace = workspace
        self.snapshot = snapshot
        _hasDraft = hasDraft
        _controller = ObservedObject(wrappedValue: workspace.chat)
    }

    var body: some View {
        let messages = controller.main.map { ChatTranscript.recent(controller.transcript(for: $0)) } ?? []
        let desired = recentHeight > 0 && !messages.isEmpty ? recentHeight : CGFloat(messages.count * 25)
        let transcript = Self.transcriptHeight(desired, inputHeight: inputHeight, maximumHeight: maximumHeight)
        let stack = contents(messages: messages, transcriptHeight: transcript)
        Group {
            if let maximumHeight {
                // Keep one editor mounted when extra controls and the minimum
                // transcript need to scroll together. Mirror the reserved track
                // on the leading side to keep the composer centered.
                let gutter = AstraScrollGutter.reserved
                AstraScrollView(gutter: gutter) {
                    stack
                        .padding(.leading, gutter.width)
                        .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) {
                            dockHeight = $0
                        }
                }
                .defaultScrollAnchor(.bottom)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: Self.viewportHeight(dockHeight, transcript: transcript, inputHeight: inputHeight,
                                                   maximumHeight: maximumHeight))
                .frame(maxWidth: ComposerMetrics.homeWidth + 2 * gutter.width)
            } else {
                stack.frame(maxWidth: ComposerMetrics.homeWidth)
            }
        }
        .id(controller.main?.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-home-chat")
        // The tray overlaps the native graph. Keep it outside the dock's
        // accessibility group so only its own bounds take priority there.
        .chatMessageSurface(compact: true)
        .chatReferenceSurface()
        .modelRequestSheet(decisions: controller.modelDecisions)
    }

    @ViewBuilder private func contents(messages: [ChatMessage], transcriptHeight: CGFloat) -> some View {
        let main = controller.main
        let writable = main.map {
            !workspace.demo && workspace.store.hasLiveProjection && snapshot.primary?.nativeTarget == $0.target
                && controller.hasLiveSnapshot && !$0.archived
        } ?? false
        VStack(spacing: Self.spacing) {
            if let main {
                recent(main, messages: messages, height: transcriptHeight, writable: writable)
                    .chatAppearance(compact: true)
                    .filePreviewLinks(for: main.target)
                ChatInboxLink(workspace: workspace, target: main.target)
                if let requests = controller.snapshot?.modelRequests, !requests.isEmpty {
                    if requests.count == 1, let request = requests.first {
                        ModelRequestButton(request: request, controller: controller, compact: true)
                            .disabled(!writable)
                    } else {
                        Button { workspace.showInbox() } label: {
                            AstraLabel("Choose models · \(requests.count) requests", icon: "inbox")
                        }
                        .buttonStyle(AstraButtonStyle())
                        .accessibilityLabel("Choose models for \(requests.count) requests in Inbox")
                        .help("Open model requests in Inbox")
                    }
                }
                if !controller.providerReady(main) {
                    if writable {
                        HomeProviderAction(workspace: workspace, target: main.target,
                                           connections: workspace.providerConnections)
                    }
                } else if let expiry = controller.usageDeniedUntil(main) {
                    UsageDenialNotice(expiry: expiry, providerID: main.provider, connections: workspace.providerConnections,
                                      refresh: controller.refresh)
                }
                if !writable || main.needsReconciliation || main.paused || main.hasRecoveryNotice ||
                    (main.state == "stopping" && !main.continuingCursorConversation) {
                    Button {
                        if writable { controller.prepareQueueReview(main) }
                        workspace.showPrimaryChat()
                    } label: {
                        Text(!writable ? "Read-only · Review conversation" :
                                main.homeReviewLabel)
                    }
                    .font(.astra(.caption)).buttonStyle(.plain).foregroundStyle(.orange)
                    .accessibilityIdentifier("chat-review-session")
                }
            } else if let problem = controller.problem {
                Text(verbatim: problem).foregroundStyle(.orange).textSelection(.enabled)
                AstraIconButton("Check again", icon: "refresh") { Task { await controller.refresh() } }
            } else {
                WorkspaceLoading("Opening workspace")
            }
            ChatQueueComposer(controller: controller, agent: main,
                              canSend: writable && main.map(controller.canDisplaySend) == true,
                              onDraftStateChanged: { hasDraft = $0 }, compact: true,
                              stopTarget: writable ? main?.target : nil)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) {
                    inputHeight = $0
                }
        }
    }

    static func transcriptHeight(_ desired: CGFloat, inputHeight: CGFloat, maximumHeight: CGFloat?) -> CGFloat {
        guard let maximumHeight else { return desired }
        // Keep a one-row viewport accessible even with a multi-line draft.
        return min(desired, max(44, maximumHeight - inputHeight - spacing))
    }

    static func viewportHeight(_ measured: CGFloat?, transcript: CGFloat, inputHeight: CGFloat,
                               maximumHeight: CGFloat) -> CGFloat {
        // The last stack measurement can predate a reply received behind Chat.
        // Reserve the current rows first, retaining any additional notices.
        let required = inputHeight + (transcript > 0 ? spacing + transcript : 0)
        return min(maximumHeight, max(measured ?? maximumHeight, required))
    }

    @ViewBuilder private func recent(_ main: NativeAgent, messages: [ChatMessage], height: CGFloat,
                                     writable: Bool) -> some View {
        let drafts = controller.drafts.drafts(for: main.target)
        if drafts.deliveries.contains(where: { item in
            (item.state == .failed || item.state == .uncertain) && !messages.contains { $0.id == item.id }
        }) {
            Button("Review earlier delivery issues") { workspace.showPrimaryChat() }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("chat-delivery-history")
        }
        if messages.isEmpty {
            if !main.historyTruncated && !main.hasPausedMessages && controller.providerReady(main) {
                Text("What would you like to work on?")
                    .font(.astra(size: 14, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
        } else {
            // Keep the same row identities when an expanded prompt grows
            // beyond the dock. Switching to a second stack loses disclosure
            // state and immediately collapses a long prompt.
            ChatTranscriptReader(visit: nil, messages: messages, submissions: drafts, gutter: ChatLayout.compactGutter) {
                lines(messages, main: main, writable: writable)
                    .onGeometryChange(for: CGFloat.self, of: { min(175, $0.size.height.rounded(.up)) }) {
                        recentHeight = $0
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: height)
            .padding(ChatLayout.compactGutter.insets(13))
            .transformAnchorPreference(key: ChatTrayAnchor.self, value: .bounds) { item, viewport in
                item?.viewport = viewport
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("orbit-recent")
        }
    }

    private func lines(_ messages: [ChatMessage], main: NativeAgent, writable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(ChatMessageGroup.rows(messages)) { group in
                ChatMessageView(group: group, assistant: main.name,
                                openConversation: workspace.showPrimaryChat, homeStrip: true) {
                    if writable {
                        ConversationMessageActions(controller: controller, agent: main, message: group.first)
                    }
                }
            }
        }
    }
}

/// Home never previews personal account data or grants access. Review
/// lives above the workspace, leaving this draft and its undo stack mounted.
private struct HomeProviderAction: View {
    let workspace: Workspace
    let target: NativeTarget
    @ObservedObject var connections: ProviderConnections

    var body: some View {
        let setup = connections.setup(for: connections.currentProvider)
        let needsReview = setup.phase == .unavailable || setup.offers(.verifyAccount) ||
            setup.offers(.approvePlan) || !setup.diagnostics.isEmpty
        let label = needsReview ? "Review provider" : "Connect provider"
        Button {
            guard workspace.chat.main?.target == target, workspace.sheet == nil else { return }
            if setup.phase == .ready { workspace.sheet = .modelSetup }
            else { workspace.providerReviewTarget = target }
        } label: {
            AstraLabel(label, icon: needsReview ? "circle-alert" : "credentials")
        }
        .buttonStyle(AstraButtonStyle())
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityIdentifier("home-provider-setup")
        .help("Review provider setup and account access")
    }
}
