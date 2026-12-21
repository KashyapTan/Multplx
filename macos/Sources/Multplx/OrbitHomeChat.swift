import SwiftUI

extension NativeAgent {
    var hasPausedMessages: Bool { paused && !queue.isEmpty }

    var homeReviewLabel: String {
        guard hasPausedMessages else { return portfolioLabel + " · Review conversation" }
        let count = queue.count == 1 ? "1 message saved" : "\(queue.count) messages saved"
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
    @State private var recentHeight: CGFloat = 0

    init(workspace: Workspace, snapshot: PortfolioSnapshot, hasDraft: Binding<Bool>) {
        self.workspace = workspace
        self.snapshot = snapshot
        _hasDraft = hasDraft
        _controller = ObservedObject(wrappedValue: workspace.chat)
    }

    var body: some View {
        let main = controller.main
        let writable = main.map {
            !workspace.demo && workspace.store.hasLiveProjection && snapshot.primary?.nativeTarget == $0.target
                && controller.hasLiveSnapshot && !$0.archived
        } ?? false
        VStack(spacing: 8) {
            if let main {
                recent(main, writable: writable)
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
                    ChatConnection(connections: workspace.providerConnections,
                                   provider: controller.suggestedHarness ?? .codex)
                        .disabled(!writable)
                } else if let expiry = controller.usageDeniedUntil(main) {
                    UsageDenialNotice(expiry: expiry, providerID: main.provider, connections: workspace.providerConnections,
                                      refresh: controller.refresh)
                }
                if !writable || main.needsReconciliation || main.paused || main.state == "stopping" {
                    Button {
                        if writable { controller.prepareQueueReview(main) }
                        workspace.showPrimaryChat()
                    } label: {
                        Text(!writable ? "Read-only · Review conversation" :
                                main.homeReviewLabel)
                    }
                    .font(.caption).buttonStyle(.plain).foregroundStyle(.orange)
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
        }
        .frame(maxWidth: 396)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-home-chat")
        // The tray overlaps the native graph. Keep it outside the dock's
        // accessibility group so only its own bounds take priority there.
        .chatMessageSurface(compact: true)
        .modelRequestSheet(decisions: controller.modelDecisions)
    }

    @ViewBuilder private func recent(_ main: NativeAgent, writable: Bool) -> some View {
        let messages = ChatTranscript.recent(controller.transcript(for: main))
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
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
        } else {
            // Keep the same row identities when an expanded prompt grows
            // beyond the dock. Switching to a second stack loses disclosure
            // state and immediately collapses a long prompt.
            AstraScrollView(gutter: .reserved) {
                lines(messages, main: main, writable: writable)
                    .onGeometryChange(for: CGFloat.self, of: { min(175, $0.size.height.rounded(.up)) }) {
                        recentHeight = $0
                    }
            }
            .defaultScrollAnchor(.bottom).scrollBounceBehavior(.basedOnSize)
            .resumeReader(nil, messages: messages, submissions: drafts)
            .frame(height: recentHeight > 0 ? recentHeight : CGFloat(messages.count * 25))
            .padding(AstraScrollGutter.reserved.insets(13))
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
