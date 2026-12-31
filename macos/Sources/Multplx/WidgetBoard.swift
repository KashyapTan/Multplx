import SwiftUI

/// Keep the existing entry point so a workspace and its task tile retain a
/// single lifetime. The underlying graph remains interactive between frames.
struct OrbitTaskTile: View {
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    @Binding var expanded: WidgetBoardID?
    @Binding var inspector: WidgetInspector?
    @WidgetPreferences private var layout: WidgetLayout
    @State private var page = 0
    @State private var manipulation: WidgetManipulation?
    private let covered: Bool

    init(workspace: Workspace, snapshot: PortfolioSnapshot, expanded: Binding<WidgetBoardID?> = .constant(nil),
         inspector: Binding<WidgetInspector?> = .constant(nil), covered: Bool = false) {
        self.workspace = workspace
        self.snapshot = snapshot
        self.covered = covered
        _expanded = expanded
        _inspector = inspector
        _layout = WidgetPreferences(workspace)
    }

    var body: some View {
        let items = layout.board(workspace.widgets.extensions.items)
        GeometryReader { proxy in
            if !items.isEmpty {
                let rails = TaskTileArea(proxy.size)
                let bounds = rails ?? TaskTileArea(overlay: proxy.size)
                let crowded = MixedWidgetPlan.requiresPaging(items: items, area: bounds)
                let reduced = CGSize(width: proxy.size.width, height: proxy.size.height - 36)
                let area = crowded ? TaskTileArea(reduced) ?? bounds : bounds
                let compact = rails == nil || (crowded && reduced.height < 96)
                let plan = MixedWidgetPlan(area: area, items: compact ? [] : items, page: page)
                let mounted = plan.including(expanded, items: items)
                ZStack(alignment: .topLeading) {
                    if manipulation?.resizing == true && expanded == nil && !compact {
                        WidgetResizeGrid(area: area)
                            .offset(y: proxy.size.height - area.size.height)
                    }
                    if compact && expanded == nil {
                        AstraMenu("Widgets", items: items.map { item in
                            AstraMenuItem(item.title, id: "widget-open-" + item.id.rawValue) {
                                expanded = item.id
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
                        WidgetFrame(slot: slot, area: container, workspace: workspace, update: apply, manipulation: $manipulation,
                                    expanded: enlarged, toggleExpansion: { expanded = enlarged ? nil : slot.id }) { available in
                            tile(slot.item, size: available, enlarged: enlarged, active: active)
                        }
                        .frame(width: container.size.width, height: container.size.height)
                        .offset(y: proxy.size.height - container.size.height)
                        .disabled(!active)
                        .allowsHitTesting(active)
                        .accessibilityHidden(!active)
                        .zIndex(enlarged ? 3 : slot.id == manipulation?.id ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .overlayPreferenceValue(WidgetBoardAnchors.self) { anchors in
                    if !covered && inspector == nil && !anchors.isEmpty && workspace.widgetSurfacesAvailable {
                        GeometryReader { geometry in
                            let slots = WidgetBoardAnchors.resolve(anchors, size: geometry.size) { geometry[$0] }
                            if !slots.isEmpty {
                                WidgetExtensionCanvas(registry: workspace.widgets.extensions, slots: slots)
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                            }
                        }
                    }
                }
                .onChange(of: mounted.map(\.id), initial: true) { _, ids in
                    if let inspector, !ids.contains(.native(inspector.kind)) { self.inspector = nil }
                }
            }
        }
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            workspace.resumePointsEnabled = ids.contains(.native(.resumePoints))
            if let expanded, !ids.contains(expanded) { self.expanded = nil }
            if let inspector, !ids.contains(.native(inspector.kind)) { self.inspector = nil }
        }
        .onDisappear {
            workspace.resumePointsEnabled = false
            expanded = nil
            inspector = nil
        }
    }

    private func pager(_ plan: MixedWidgetPlan) -> some View {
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
        .astraButtonStyle(.plain).padding(.top, 8).padding(.leading, 12)
        .help("Show next widgets")
    }

    private func apply(_ item: WidgetBoardEntry, priority: Bool) {
        if let registration = item.registration, item.hidden {
            Task { await workspace.widgets.extensions.perform(registration.onBoard(false), on: registration) }
            return
        }
        if priority { page = 0 }
        layout.update(item, priority: priority)
    }

    @ViewBuilder private func tile(_ item: WidgetBoardEntry, size: CGSize, enlarged: Bool, active: Bool) -> some View {
        if let kind = item.native {
            let context = WidgetContext(
                workspace: workspace, snapshot: snapshot, size: size, collapsed: !enlarged && item.collapsed,
                stale: !workspace.store.hasLiveProjection || snapshot.freshness.partial, expanded: enlarged,
                present: { detail in
                    if let selected = workspace.host.snapshot?.workspaceSessionID,
                       snapshot.primary?.nativeTarget?.conversationID != selected { return }
                    inspector = WidgetInspector(kind: kind, detail: detail)
                }
            )
            content(kind, context)
        } else if !enlarged && item.collapsed {
            Text(verbatim: item.title).font(.astra(.caption, weight: .medium))
        } else if active, let placement = item.placementName(expanded: enlarged) {
            Color.clear
                .anchorPreference(key: WidgetBoardAnchors.self, value: .bounds) {
                    [.content(item.id, placement, $0)]
                }
                // Keep both native corner handles clear, even on the smallest card.
                .padding(.bottom, enlarged ? 0 : 8)
                .accessibilityHidden(true)
        }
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
