import ScrollChrome
import SwiftUI

/// The title keeps assignment tools within reach without competing with
/// Chat and Timeline. All destinations share the same reviewed selection.
struct AgentConversationHeader<Options: View>: View {
    let title: String
    @Binding var tab: AgentWorkspaceTab
    @Binding var optionsOpen: Bool
    let destinations: [AgentWorkspaceTab]
    let editing: Bool
    let close: () -> Void
    var handoff: AgentHandoff?
    var threadControls: AgentThreadControls?
    var allowsSideChat = true
    var threadProject: String?
    var subagents: ChatSubagents?
    @ViewBuilder let options: () -> Options
    @FocusState private var focusedTab: AgentWorkspaceTab?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                if let open = threadControls?.openThreads {
                    AstraIconButton("Show threads", icon: "panel-left-open",
                                    help: "Show threads to switch conversations or start a new thread (⌃⌘S)", action: open)
                        .keyboardShortcut("s", modifiers: [.command, .control])
                        .accessibilityIdentifier("agent-threads-open")
                }
                Button { optionsOpen.toggle() } label: {
                    HStack(spacing: 7) {
                        if let index = threadControls?.avatar, index >= 0 {
                            OrbitAvatar(index: index, size: 33)
                        }
                        Text(verbatim: title)
                            .font(.astra(size: 17, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle)
                        AstraIcon("chevron-down", size: 12).foregroundStyle(AstraStyle.muted)
                    }
                    .frame(minHeight: 32).contentShape(Rectangle())
                }
                .astraButtonStyle(.plain)
                .help("\(title) · Conversation options")
                .accessibilityLabel("Recipient")
                .accessibilityValue("To \(title)")
                .accessibilityHint("Show conversation options")
                .accessibilityIdentifier("graph-message-recipient")
                .astraPopover(isPresented: $optionsOpen, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        options()
                        Divider().padding(.vertical, 4)
                        ForEach(destinations) { destination in
                            destinationButton(destination)
                        }
                    }
                    .padding(12).frame(width: 270).astraPanel()
                }
                Spacer(minLength: 0)
                if let open = threadControls?.openRail {
                    AstraIconButton("Show Tasks and Git", icon: "panel-left-open", action: open)
                        .scaleEffect(x: -1, y: 1)
                        .accessibilityIdentifier("agent-rail-open")
                }
                if allowsSideChat, tab == .transcript, let controls = threadControls, let toggle = controls.toggleSideChat {
                    AstraIconButton(controls.sideChatOpen ? "Hide Side Chat" : "Open Side Chat",
                                    icon: "side-chat", size: 18, selected: controls.sideChatOpen, action: toggle)
                        .foregroundStyle(AstraStyle.muted)
                        .keyboardShortcut(controls.sideChatOpen && !optionsOpen ? .cancelAction : nil)
                        .accessibilityIdentifier("agent-side-chat-open")
                }
                if let handoff, tab == .transcript {
                    AgentHandoffButton(review: handoff)
                }
                WorkspaceToolbarButton(symbol: "x", label: "Close conversation", action: close)
                    .foregroundStyle(AstraStyle.muted)
                    .background(Circle().fill(AstraStyle.card))
                    .keyboardShortcut(editing || optionsOpen || threadControls?.interceptsEscape == true ? nil : .cancelAction)
            }
            HStack(spacing: 22) {
                ForEach(destinations.isEmpty ? [.transcript] : AgentWorkspaceTab.tabs) { section in
                    sectionButton(section).layoutPriority(1)
                }
                if tab == .transcript { subagents }
                if tab == .transcript, let threadProject {
                    AstraLabel(threadProject, icon: "folder")
                        .font(.astra(size: 12, weight: .medium))
                        .foregroundStyle(AstraStyle.muted)
                        .lineLimit(1).truncationMode(.middle)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: "Project, \(threadProject)"))
                        .accessibilityIdentifier("agent-thread-project")
                        .help(Text(verbatim: threadProject))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(.top, 14).padding(.leading, 24).padding(.trailing, 16)
    }

    private func destinationButton(_ destination: AgentWorkspaceTab) -> some View {
        Button {
            optionsOpen = false
            tab = destination
        } label: {
            HStack {
                Text(destination.rawValue)
                Spacer()
                if tab == destination { AstraIcon("check", size: 13) }
            }
            .padding(.horizontal, 10).frame(minHeight: 30).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(tab == destination)
        .accessibilityIdentifier("agent-tab-" + destination.id)
        .accessibilityAddTraits(tab == destination ? .isSelected : [])
    }

    private func sectionButton(_ section: AgentWorkspaceTab) -> some View {
        let selected = section == tab
        return Button { tab = section } label: {
            Text(section.rawValue)
                .font(.astra(size: 13, weight: .medium))
                .foregroundStyle(selected ? AstraStyle.text : AstraStyle.muted)
                .padding(.horizontal, 2).frame(minHeight: 38)
                .overlay(alignment: .bottom) {
                    if selected { Rectangle().fill(AstraStyle.text).frame(height: 2) }
                }
                .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .accessibilityIdentifier("agent-tab-" + section.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .focused($focusedTab, equals: section)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end]) { press in
            guard !destinations.isEmpty else { return .ignored }
            switch press.key {
            case .home: tab = .transcript
            case .end: tab = .timeline
            default: tab = section == .transcript ? .timeline : .transcript
            }
            focusedTab = tab
            return .handled
        }
    }
}
