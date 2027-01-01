import SwiftUI

/// Only the host-approved payload reaches a native review. The widget can
/// choose neither the recipient nor a notification title or navigation route.
enum WidgetReviewAction: Equatable {
    case draft(String)
    case notification(String)
    case window

    init?(method: String, text: String?) {
        switch (method, text) {
        case ("agent.draft", let text?) where text.utf8.count <= 4096 && !text.isEmpty:
            self = .draft(text)
        case ("notifications.propose", let text?) where text.utf8.count <= 1024 && !text.isEmpty:
            self = .notification(text)
        case ("window.open", nil):
            self = .window
        default:
            return nil
        }
    }

    var title: String {
        switch self {
        case .draft: "Start an orchestrator draft?"
        case .notification: "Post this notification?"
        case .window: "Open a separate widget window?"
        }
    }

    var button: String {
        switch self {
        case .draft: "Create draft"
        case .notification: "Post notification"
        case .window: "Open window"
        }
    }

    @MainActor static func canInsert(into drafts: ChatDrafts) -> Bool {
        let draft = drafts.draft
        return drafts.storageProblem == nil && drafts.edit == nil && !drafts.managing && !draft.busy &&
            !draft.hasContent && !draft.unconfirmed && !draft.changingSettings
    }

    @MainActor func insert(into drafts: ChatDrafts) -> Bool {
        guard case .draft(let text) = self, Self.canInsert(into: drafts) else { return false }
        drafts.draft.insertWidgetDraft(text)
        return true
    }
}

enum WidgetReviewOrigin {
    case main, window(String), composer(String)

    func owns(placement: String, id: String) -> Bool {
        switch self {
        case .main: ["widget", "expanded", "sidebar", "chat", "inspector", "workspace"].contains(placement)
        case .window(let expected): placement == "window" && id == expected
        case .composer(let expected): placement == "composer" && id == expected
        }
    }
}

struct WidgetReviewLayer: ViewModifier {
    let workspace: Workspace
    let origin: WidgetReviewOrigin

    private var proposal: WidgetExtensionProposal? {
        guard let request = workspace.widgets.extensions.proposal,
              origin.owns(placement: request.placement, id: request.item.id) else { return nil }
        return request
    }

    @ViewBuilder func body(content: Content) -> some View {
        // Asking AppKit for a sheet from a transient popover can dismiss
        // that very popover. Keep the proposing mount alive for the reply.
        if case .composer = origin {
            content
                .allowsHitTesting(proposal == nil)
                .accessibilityHidden(proposal != nil)
                .overlay {
                    if let proposal {
                        WidgetReview(workspace: workspace, proposal: proposal)
                            .id(proposal.id)
                    }
                }
        } else {
            let current = proposal
            content.sheet(item: Binding(get: { current }, set: { next in
                if next == nil, let current {
                    Task { _ = await workspace.widgets.extensions.resolve(current, accepted: false) }
                }
            })) { request in
                WidgetReview(workspace: workspace, proposal: request)
                    .frame(width: 430, height: 300)
                    .interactiveDismissDisabled()
            }
        }
    }
}

private struct WidgetReview: View {
    let workspace: Workspace
    let proposal: WidgetExtensionProposal
    @State private var reviewing = false
    @State private var visible = false
    @Environment(\.openWindow) private var open

    private var action: WidgetReviewAction? {
        WidgetReviewAction(method: proposal.method, text: proposal.text)
    }

    private var drafts: ChatDrafts? {
        guard let main = workspace.chat.main, !main.archived, main.target == workspace.host.snapshot?.main?.target,
              workspace.chat.showsComposer(for: main) else { return nil }
        return workspace.chat.drafts.drafts(for: main.target)
    }

    private var ready: Bool {
        guard workspace.widgetSurfacesAvailable, workspace.widgets.extensions.catalogLoaded,
              workspace.host.isReady else { return false }
        switch action {
        case .draft: return drafts.map(WidgetReviewAction.canInsert) ?? false
        case .notification: return workspace.notices.enabled
        case .window: return proposal.item.mounted(on: "window")
        case nil: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: action?.title ?? "Unsupported widget request").font(.astra(.headline))
            HStack(spacing: 6) {
                Text(verbatim: proposal.item.name)
                Text(verbatim: proposal.item.id).monospaced().layoutPriority(1)
            }
            .lineLimit(1).truncationMode(.middle).foregroundStyle(AstraStyle.muted)
            if let text = proposal.text {
                AstraScrollView {
                    Text(verbatim: text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8).background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 8))
            }
            if case .draft = action {
                Text(ready ? "You can edit and send this in Chat." : "An empty orchestrator draft is required.")
                    .font(.astra(.caption))
            } else if case .notification = action, !workspace.notices.enabled {
                Text("Notifications are off.").font(.astra(.caption))
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Cancel") { decide(false) }
                    .buttonStyle(AstraButtonStyle()).keyboardShortcut(.cancelAction)
                if let action {
                    Button(action.button) { decide(true) }
                        .buttonStyle(AstraButtonStyle(primary: true)).disabled(!ready)
                        .accessibilityIdentifier("widget-confirm")
                }
            }.disabled(reviewing)
        }
        .font(.astra(.body))
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AstraStyle.rail)
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }

    private func decide(_ accept: Bool) {
        guard !reviewing, !accept || ready else { return }
        reviewing = true
        let target = workspace.host.snapshot?.main?.target
        Task {
            _ = await workspace.widgets.extensions.resolve(proposal, accepted: accept) {
                guard accept, visible, ready, let action, target == workspace.host.snapshot?.main?.target else { return false }
                switch action {
                case .draft:
                    guard let drafts else { return false }
                    return action.insert(into: drafts)
                case .notification(let text):
                    guard let target, let current = workspace.widgets.extensions.notificationCheck(proposal, target: target),
                          current() else { return false }
                    return workspace.notices.postWidgetRequest(id: proposal.id, text: text) { [workspace] in
                        workspace.widgetSurfacesAvailable && current()
                    }
                case .window:
                    guard let route = workspace.widgetDestination(proposal.item, on: .window),
                          workspace.widgetItem(at: route) != nil else { return false }
                    open(id: WidgetWindow.sceneID, value: route)
                    return true
                }
            }
        }
    }
}
