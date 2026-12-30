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
    // Keep local delivery failures and unfinished edits on the full review path.
    func homeResume(for agent: NativeAgent) -> AgentResume? {
        guard agent.canResumeChat, main == agent, canDisplayQueueManagement(agent.target),
              providerReady(agent), questions(for: agent).isEmpty,
              let intent = AgentResume(agent.target, in: snapshot), intent.chatOnly else { return nil }
        let saved = drafts.drafts(for: agent.target)
        guard saved.deliveries.isEmpty, saved.edit == nil, !saved.managing, saved.storageProblem == nil,
              !saved.draft.busy, !saved.draft.unconfirmed, !saved.draft.changingSettings else { return nil }
        return intent
    }

    func resumeFromHome(_ intent: AgentResume) async throws {
        try await prepareChatAction(intent.target)
        guard let main, homeResume(for: main) == intent else { throw NativeHostError.stale }
        try await resume(intent.target, reviewed: intent)
    }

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
    @Environment(\.displayScale) private var displayScale
    private let maximumHeight: CGFloat?
    private let preferredInset: CGFloat
    private static let spacing: CGFloat = 8
    // The compact prompt and its disclosure button are 22 pt tall. The
    // inter-row gap is part of the estimate, not the last visible row.
    private static let compactRowHeight: CGFloat = 22
    private static let rowSpacing: CGFloat = 3
    @State private var failedResume: NativeTarget?
    @State private var recentHeight: CGFloat = 0
    @State private var inputHeight: CGFloat = ceil(ComposerMetrics.minimumHeight)
    @State private var dockHeight: CGFloat?

    init(workspace: Workspace, snapshot: PortfolioSnapshot, hasDraft: Binding<Bool>, maximumHeight: CGFloat? = nil,
         preferredInset: CGFloat = 0) {
        self.maximumHeight = maximumHeight
        self.preferredInset = preferredInset
        self.workspace = workspace
        self.snapshot = snapshot
        _hasDraft = hasDraft
        _controller = ObservedObject(wrappedValue: workspace.chat)
    }

    var body: some View {
        let messages = controller.main.map { ChatTranscript.recent(controller.transcript(for: $0)) } ?? []
        let estimated = CGFloat(messages.count) * (Self.compactRowHeight + Self.rowSpacing)
        let desired = recentHeight > 0 && !messages.isEmpty ? recentHeight : estimated
        let inset = maximumHeight.map {
            Self.bottomInset(preferredInset, transcript: desired, inputHeight: inputHeight,
                             maximumHeight: $0, displayScale: displayScale)
        } ?? 0
        let limit = maximumHeight.map { $0 - inset }
        let transcript = Self.transcriptHeight(desired, inputHeight: inputHeight, maximumHeight: limit)
        let stack = contents(messages: messages, transcriptHeight: transcript)
        Group {
            if let limit {
                // Follow the footer across resizes unless the user scrolled up.
                // Only the inner reader tracks submissions and message targets.
                // Mirror the track on the leading side to center the composer.
                let gutter = AstraScrollGutter.reserved
                let drafts = controller.drafts.drafts(for: controller.main?.target)
                ChatTranscriptReader(visit: nil, messages: [], submissions: drafts, gutter: gutter) {
                    stack
                        .padding(.leading, gutter.width)
                        .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) {
                            dockHeight = $0
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: Self.viewportHeight(dockHeight, transcript: transcript, inputHeight: inputHeight,
                                                   maximumHeight: limit, displayScale: displayScale))
                .frame(maxWidth: ComposerMetrics.homeWidth + 2 * gutter.width)
                .padding(.bottom, inset)
            } else {
                stack.frame(maxWidth: ComposerMetrics.homeWidth)
            }
        }
        .id(controller.main?.id)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-home-chat")
        // The shared widget browser also spans the transparent gap over
        // Home chat. Give these controls priority within their own bounds.
        .accessibilitySortPriority(1)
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
                if writable, failedResume != main.target, let intent = controller.homeResume(for: main) {
                    Button {
                        Task {
                            do { try await controller.resumeFromHome(intent) }
                            catch { failedResume = intent.target }
                        }
                    } label: {
                        AstraLabel("Resume chat", icon: "play")
                    }
                    .buttonStyle(AstraButtonStyle())
                    .accessibilityIdentifier("home-resume-chat")
                    .help("Resume this conversation without sending your draft.")
                } else if !writable || main.needsReconciliation || main.paused || main.hasRecoveryNotice ||
                    (main.state == "stopping" && !main.continuingCursorConversation) {
                    Button {
                        if writable { controller.prepareQueueReview(main) }
                        workspace.showPrimaryChat()
                    } label: {
                        Text(!writable ? "Read-only · Review conversation" :
                                failedResume == main.target ? "Check resume status · Review conversation" : main.homeReviewLabel)
                    }
                    .font(.astra(.caption)).astraButtonStyle(.plain).foregroundStyle(.orange)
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

    static func bottomInset(_ preferred: CGFloat, transcript: CGFloat, inputHeight: CGFloat,
                            maximumHeight: CGFloat, displayScale: CGFloat) -> CGFloat {
        // Recover the workspace margin from spare space. In a tight dock keep
        // one compact row visible before reserving a gap below the composer.
        let room = maximumHeight - inputHeight - (transcript > 0 ? spacing : 0)
        let rows = transcript <= room ? transcript : min(compactRowHeight, transcript)
        let margin = min(preferred, max(0, room - rows))
        // Use whole backing pixels, giving a fractional pixel to the rows
        // before the margin without exceeding the space above the window edge.
        let pixels = min(floor(maximumHeight * displayScale), ceil((maximumHeight - margin) * displayScale))
        return maximumHeight - pixels / displayScale
    }

    static func transcriptHeight(_ desired: CGFloat, inputHeight: CGFloat, maximumHeight: CGFloat?) -> CGFloat {
        guard let maximumHeight else { return desired }
        // A chip or a growing draft can leave room for just one compact row.
        // Let the recent reader scroll before moving the composer offscreen.
        return min(desired, max(compactRowHeight, maximumHeight - inputHeight - spacing))
    }

    static func viewportHeight(_ measured: CGFloat?, transcript: CGFloat, inputHeight: CGFloat,
                               maximumHeight: CGFloat, displayScale: CGFloat = 1) -> CGFloat {
        // The last stack measurement can predate a reply received behind Chat.
        // Reserve the current rows first, retaining any additional notices.
        let required = inputHeight + (transcript > 0 ? spacing + transcript : 0)
        // At fractional zoom a whole point can still straddle backing pixels.
        // Fit the scroll document even when its viewport would round down.
        let height = max(measured ?? maximumHeight, required)
        return min(maximumHeight, ceil(height * displayScale) / displayScale)
    }

    @ViewBuilder private func recent(_ main: NativeAgent, messages: [ChatMessage], height: CGFloat,
                                     writable: Bool) -> some View {
        let drafts = controller.drafts.drafts(for: main.target)
        if drafts.deliveries.contains(where: { item in
            (item.state == .failed || item.state == .uncertain) && !messages.contains { $0.id == item.id }
        }) {
            Button("Review earlier delivery issues") { workspace.showPrimaryChat() }
                .astraButtonStyle(.borderless)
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
        VStack(alignment: .leading, spacing: Self.rowSpacing) {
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

    // The same review overlay can resolve either a workspace hold or a
    // provider issue. Only describe the installation action it can offer.
    private func installationHelp(for setup: ProviderSetup) -> String? {
        guard setup.offers(.recoverInstallation) || setup.offers(.recheckInstallation) else { return nil }
        switch connections.info(setup.harness)?.executionHold {
        case .workspaceChanged:
            return "The Multplx installation changed. Review it before sending a message."
        case .workspaceUnverified:
            return "Multplx couldn’t verify the installation. Open the review to check again."
        default:
            return nil
        }
    }

    var body: some View {
        let setup = connections.setup(for: connections.currentProvider)
        let installation = installationHelp(for: setup)
        let needsReview = setup.phase == .unavailable || setup.offers(.verifyAccount) ||
            setup.offers(.approvePlan) || !setup.diagnostics.isEmpty
        let label = installation != nil ? "Review installation" : (needsReview ? "Review provider" : "Connect provider")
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
        .help(Text(verbatim: installation ?? "Review provider setup and account access"))
    }
}
