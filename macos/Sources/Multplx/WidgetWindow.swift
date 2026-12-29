import SwiftUI

struct WidgetWorkspaceLayer: ViewModifier {
    let workspace: Workspace
    @State private var focus = WorkspaceOverlayFocus()

    func body(content: Content) -> some View {
        let route = workspace.widgetOverlay
        content
            .disabled(route != nil)
            .allowsHitTesting(route == nil)
            // Keep the window free of a shared accessibility group. Even
            // when visible, it can intercept hits on nested Settings rows.
            // Home, Chat and Settings each hide their existing group below.
            .overlay {
                if let route, let item = workspace.widgetItem(at: route) {
                    panel(item, route: route)
                        .workspaceScale(workspace.zoom.scale)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("widget-" + route.placement.rawValue + "-" + item.id)
                        .accessibilitySortPriority(1)
                }
            }
            .onChange(of: route) { previous, current in
                if previous == nil, current != nil {
                    focus.anchor = workspace.overlayFocus.anchor
                    focus.remember()
                } else if current == nil {
                    workspace.widgets.presentation.dismiss()
                    focus.restore()
                }
            }
            .onChange(of: workspace.sheet?.id) { workspace.widgets.presentation.dismiss() }
            .onDisappear { workspace.widgets.presentation.dismiss() }
            .modifier(WidgetReviewLayer(workspace: workspace, origin: .main))
    }

    private func panel(_ item: WidgetExtensionItem, route: WidgetDestination) -> some View {
        let inspector = route.placement == .inspector
        let close = {
            if workspace.widgets.presentation.overlay == route { workspace.widgets.presentation.dismiss() }
        }
        return GeometryReader { area in
            ZStack(alignment: .trailing) {
                AstraModalBackdrop(close: close)
                VStack(spacing: 10) {
                    HStack {
                        AstraIcon("layout-grid", size: 16)
                        Text(verbatim: item.name).font(.astra(.headline)).lineLimit(1)
                        Spacer(minLength: 4)
                        AstraIconButton("Close widget", icon: "x", action: close)
                    }
                    Divider()
                    WidgetSingleCanvas(workspace: workspace, item: item, placement: route.placement)
                }
                .padding(14)
                .frame(width: inspector ? WidgetInspectorStyle.sidebar.width(in: area.size) : area.size.width)
                .frame(maxHeight: .infinity)
                .background(AstraStyle.rail)
                .clipShape(RoundedRectangle(cornerRadius: inspector ? 18 : 0))
                .padding(inspector ? WidgetInspectorStyle.sidebar.inset : 0)
            }
        }
    }
}

/// An empty array during reconnect says nothing about whether a restored
/// window still has an installation. Render only a verified matching item.
enum WidgetWindowState: Equatable {
    case waiting, close, visible(WidgetExtensionItem)

    /// A refresh can confirm absence only when it finishes. Keep an existing
    /// matching window alive through changes that preserve its authority.
    @MainActor init(destination: WidgetDestination?, available: Bool, home: String?, session: String?,
                    registry: WidgetExtensionRegistry) {
        let live = available && registry.available
        if live, !registry.catalogLoaded, let destination, destination.placement == .window,
           destination.matches(home: home, session: session),
           let item = destination.resolve(in: registry.items), registry.canRetainWindow(item) {
            self = .visible(item)
            return
        }
        self.init(destination: destination, catalogLoaded: live && registry.catalogLoaded,
                  home: home, session: session, items: registry.items)
    }

    init(destination: WidgetDestination?, catalogLoaded: Bool, home: String?, session: String?,
         items: [WidgetExtensionItem]) {
        guard let destination, destination.placement == .window else { self = .close; return }
        guard catalogLoaded else { self = .waiting; return }
        guard destination.matches(home: home, session: session), let item = destination.resolve(in: items)
        else { self = .close; return }
        self = .visible(item)
    }
}

struct WidgetWindow: View {
    static let sceneID = "widget-window"
    let workspace: Workspace
    let destination: WidgetDestination?
    let registerFallback: (OpenWindowAction) -> Void
    @Environment(\.openWindow) private var open
    @Environment(\.dismiss) private var dismiss
    @AppStorage(MacPreference.workspaceTheme.rawValue) private var theme = WorkspaceTheme.orbit

    var body: some View {
        let registry = workspace.widgets.extensions
        let state = WidgetWindowState(destination: destination,
                                      available: workspace.widgetSurfacesAvailable,
                                      home: workspace.widgets.homeID, session: workspace.displayedSessionID,
                                      registry: registry)
        Group {
            if case .visible(let item) = state {
                WidgetSingleCanvas(workspace: workspace, item: item, placement: .window)
                    .workspaceScale(workspace.zoom.scale)
                    .navigationTitle(Text(verbatim: item.name))
                    .modifier(WidgetReviewLayer(workspace: workspace, origin: .window(item.id)))
            } else {
                VStack(spacing: 12) {
                    Text(state == .waiting ? "Waiting for the widget catalog…" : "Widget unavailable")
                        .font(.astra(.headline))
                    if registry.error != nil {
                        Button("Retry") { Task { await registry.refresh() } }.buttonStyle(AstraButtonStyle())
                    }
                    Button("Close") { dismiss() }.buttonStyle(AstraButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Multplx")
            }
        }
        .frame(minWidth: 320, minHeight: 240)
        .background(AstraStyle.base)
        .preferredColorScheme(theme == .orbit ? nil : .dark)
        .font(.astra(.body))
        .tint(.primary)
        .onAppear { registerFallback(open) }
        // Keep the same window through a reconnect. Only a verified new
        // catalog can establish removal, disablement or a session change.
        .onChange(of: state == .close, initial: true) { _, close in
            if close { dismiss() }
        }
    }
}
