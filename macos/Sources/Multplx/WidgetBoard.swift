import SwiftUI

/// Keep the existing entry point so a workspace and its task tile retain a
/// single lifetime. The underlying graph remains interactive between frames.
struct OrbitTaskTile: View {
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    @Binding var expanded: WidgetKind?
    @Binding var inspector: WidgetInspector?
    @WidgetPreferences private var layout: WidgetLayout
    @State private var page = 0
    @State private var resizing: WidgetKind?

    init(workspace: Workspace, snapshot: PortfolioSnapshot, expanded: Binding<WidgetKind?> = .constant(nil),
         inspector: Binding<WidgetInspector?> = .constant(nil)) {
        self.workspace = workspace
        self.snapshot = snapshot
        _expanded = expanded
        _inspector = inspector
        _layout = WidgetPreferences(workspace)
    }

    var body: some View {
        let items = layout.visible
        GeometryReader { proxy in
            if !items.isEmpty {
                let rails = TaskTileArea(proxy.size)
                let bounds = rails ?? TaskTileArea(overlay: proxy.size)
                let crowded = WidgetBoardPlan.requiresPaging(items: items, area: bounds)
                let reduced = CGSize(width: proxy.size.width, height: proxy.size.height - 36)
                let area = crowded ? TaskTileArea(reduced) ?? bounds : bounds
                let compact = rails == nil || (crowded && reduced.height < 96)
                let plan = WidgetBoardPlan(area: area, items: compact ? [] : items, page: page)
                let mounted = plan.including(expanded, items: items)
                ZStack(alignment: .topLeading) {
                    if resizing != nil && expanded == nil && !compact {
                        WidgetResizeGrid(area: area)
                            .offset(y: proxy.size.height - area.size.height)
                    }
                    if compact && expanded == nil {
                        AstraMenu("Widgets", items: items.map { item in
                            AstraMenuItem(item.id.title, id: "widget-open-" + item.id.rawValue) {
                                if layout[item.id].visible { expanded = item.id }
                            }
                        })
                        .accessibilityIdentifier("widget-chooser")
                        .fixedSize().padding(12)
                    } else if crowded && expanded == nil { pager(plan) }
                    if expanded != nil {
                        AstraModalBackdrop(color: AstraStyle.base.opacity(0.56), disabled: inspector != nil) {
                            expanded = nil
                        }.zIndex(2)
                    }
                    ForEach(mounted) { slot in
                        let enlarged = slot.id == expanded
                        let active = (expanded == nil || enlarged) && inspector == nil
                        let container = enlarged ? bounds : area
                        WidgetFrame(slot: slot, area: container, workspace: workspace, update: apply, resizing: $resizing,
                                    expanded: enlarged, toggleExpansion: { expanded = enlarged ? nil : slot.id }) { available in
                            let context = WidgetContext(
                                workspace: workspace, snapshot: snapshot, size: available, collapsed: !enlarged && slot.item.collapsed,
                                stale: !workspace.store.hasLiveProjection || snapshot.freshness.partial, expanded: enlarged,
                                present: { detail in
                                    if let selected = workspace.host.snapshot?.workspaceSessionID,
                                       snapshot.primary?.nativeTarget?.conversationID != selected { return }
                                    inspector = WidgetInspector(kind: slot.id, detail: detail)
                                }
                            )
                            content(slot.id, context)
                        }
                        .frame(width: container.size.width, height: container.size.height)
                        .offset(y: proxy.size.height - container.size.height)
                        .disabled(!active)
                        .allowsHitTesting(active)
                        .accessibilityHidden(!active)
                        .zIndex(enlarged ? 3 : slot.id == resizing ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onChange(of: mounted.map(\.id), initial: true) { _, ids in
                    if let inspector, !ids.contains(inspector.kind) { self.inspector = nil }
                }
            }
        }
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            workspace.resumePointsEnabled = ids.contains(.resumePoints)
            if let expanded, !ids.contains(expanded) { self.expanded = nil }
            if let inspector, !ids.contains(inspector.kind) { self.inspector = nil }
        }
        .onDisappear {
            workspace.resumePointsEnabled = false
            expanded = nil
            inspector = nil
        }
    }

    private func pager(_ plan: WidgetBoardPlan) -> some View {
        Button {
            page = (plan.page + 1) % plan.pageCount
        } label: {
            HStack(spacing: 6) {
                AstraIcon("layout-grid", size: 14)
                Text("\(plan.page + 1) / \(plan.pageCount)").monospacedDigit()
                AstraIcon("chevron-right", size: 12)
            }
            .font(.astra(.caption, weight: .medium))
            .padding(.horizontal, 8).frame(height: 24)
            .background(.regularMaterial, in: Capsule())
        }
        .accessibilityLabel("Next widget page")
        .accessibilityValue("Page \(plan.page + 1) of \(plan.pageCount)")
        .buttonStyle(.plain).padding(.top, 8).padding(.leading, 12)
        .help("Show next widgets")
    }

    private func apply(_ item: WidgetItem, priority: Bool) {
        var next = layout
        next[item.id] = item
        if priority {
            next.place(item.id, at: item.placement)
            page = 0
        }
        layout = next
    }

    @ViewBuilder private func content(_ kind: WidgetKind, _ context: WidgetContext) -> some View {
        switch kind {
        case .stayAwake: StayAwakeWidget(context: context)
        case .calendar: CalendarWidget(context: context)
        case .screenshotTray: ScreenshotTrayWidget(context: context)
        case .tasks: TasksWidget(context: context)
        case .dependencies: DependenciesWidget(context: context)
        case .questions: QuestionsWidget(context: context)
        case .decisionHistory: DecisionHistoryWidget(context: context)
        case .draftsQueues: DraftsQueuesWidget(context: context)
        case .resumePoints: ResumePointsWidget(context: context)
        case .projectUpdates: ProjectUpdatesWidget(context: context)
        case .gitPullRequests: GitPullRequestsWidget(context: context)
        case .artifacts: ArtifactsWidget(context: context)
        case .projects: ProjectsWidget(context: context)
        case .usage: UsageWidget(context: context)
        case .performance: PerformanceWidget(context: context)
        case .notes: NotesWidget(context: context)
        case .reviewGroups: ReviewGroupsWidget(context: context)
        }
    }
}

enum WidgetInspectorStyle {
    case sidebar, reader

    var inset: CGFloat { self == .reader ? 22 : 12 }

    func width(in size: CGSize) -> CGFloat {
        let available = max(0, size.width - 2 * inset)
        return self == .reader ? available : min(640, max(340, size.width * 0.43), available)
    }
}

struct WidgetInspector: Identifiable {
    let id = UUID()
    let kind: WidgetKind
    let detail: WidgetContext.Inspector
}

struct WidgetInspectorOverlay: View {
    @Binding var selection: WidgetInspector?
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        if let selection {
            GeometryReader { proxy in
                let style = selection.detail.style
                ZStack(alignment: .trailing) {
                    AstraModalBackdrop { close(selection.id) }
                    selection.detail { close(selection.id) }
                        .font(.astra(.body))
                        .padding(16)
                        .frame(width: style.width(in: proxy.size))
                        .frame(maxHeight: .infinity, alignment: .topLeading)
                        .background(AstraStyle.rail.opacity(opaque ? 1 : 0.98))
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.12)))
                        .id(selection.id)
                        .onExitCommand { close(selection.id) }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("widget-inspector-" + selection.kind.rawValue)
                        .padding(style.inset)
                }
            }
        }
    }

    private func close(_ id: UUID) {
        if selection?.id == id { selection = nil }
    }
}
