import SwiftUI

/// The registry stores which placements the user allows. Selecting one in
/// a particular conversation or window is local to that presentation.
enum WidgetPlacement: String, CaseIterable, Codable {
    case sidebar, chat, composer, inspector, workspace, window

    var label: String {
        switch self {
        case .sidebar: "Thread sidebar"
        case .chat: "Chat panel"
        case .composer: "Composer"
        case .inspector: "Open inspector"
        case .workspace: "Open full workspace"
        case .window: "Open in separate window"
        }
    }

    var opensImmediately: Bool {
        self == .workspace || self == .inspector || self == .window
    }

    func change(to item: WidgetExtensionItem) -> [String]? {
        guard self != .window, item.enabled, item.surfaces.contains(rawValue) else { return nil }
        if item.placements.contains(rawValue) {
            return opensImmediately ? nil : item.placements.filter { $0 != rawValue }
        }
        return item.placements + [rawValue]
    }
}

/// A WindowGroup value identifies one widget in one workspace session.
/// Never use a restored value as permission to switch the selected session.
struct WidgetDestination: Codable, Hashable {
    let home, session, id: String
    let placement: WidgetPlacement

    func matches(home: String?, session: String?) -> Bool {
        self.home == home && self.session == session
    }

    func resolve(in items: [WidgetExtensionItem]) -> WidgetExtensionItem? {
        items.first { $0.id == id && $0.mounted(on: placement.rawValue) }
    }
}

@MainActor @Observable final class WidgetPresentation {
    var overlay: WidgetDestination?
    @ObservationIgnored private var pendingOpen: UUID?

    func dismiss() {
        pendingOpen = nil
        overlay = nil
    }

    /// A placement receipt includes the follow-up catalog read. Never
    /// infer success from an unrelated refresh that happens to show this ID.
    func select(_ route: WidgetDestination, item: WidgetExtensionItem,
                perform: ([String]) async -> Bool, current: () -> WidgetExtensionItem?,
                openWindow: (WidgetDestination) -> Void) async {
        guard route.id == item.id, !Task.isCancelled else { return }
        let placement = route.placement
        let request = UUID()
        if placement.opensImmediately { pendingOpen = request }
        defer { if pendingOpen == request { pendingOpen = nil } }
        if let placements = placement.change(to: item) {
            guard await perform(placements) else { return }
        }
        guard placement.opensImmediately, pendingOpen == request, !Task.isCancelled, let confirmed = current(),
              confirmed.id == item.id, confirmed.version == item.version,
              confirmed.mounted(on: placement.rawValue) else { return }
        if placement == .window { openWindow(route) }
        else { overlay = route }
    }
}

extension Workspace {
    var widgetSurfacesAvailable: Bool {
        guard !demo, !widgets.quitting, !updateHandoff, setupHomeID == nil,
              widgets.extensions.available, host.hasLiveSnapshot, store.hasLiveProjection,
              let snapshot = host.snapshot, !snapshot.readOnly, widgets.homeID == snapshot.homeID,
              let session = displayedSessionID, session == snapshot.main?.target.conversationID else { return false }
        return true
    }

    func widgetDestination(_ item: WidgetExtensionItem, on placement: WidgetPlacement) -> WidgetDestination? {
        guard widgetSurfacesAvailable, let home = widgets.homeID, let session = displayedSessionID,
              item.enabled, item.version != nil, item.surfaces.contains(placement.rawValue) else { return nil }
        return WidgetDestination(home: home, session: session, id: item.id, placement: placement)
    }

    func widgetItem(at destination: WidgetDestination) -> WidgetExtensionItem? {
        guard widgetSurfacesAvailable, destination.matches(home: widgets.homeID, session: displayedSessionID)
            else { return nil }
        return destination.resolve(in: widgets.extensions.items)
    }

    var widgetOverlay: WidgetDestination? {
        guard let route = widgets.presentation.overlay, !filePreviews.isPresented, !findingAgent,
              providerReviewTarget == nil, sheet?.isNativeSheet != true, widgetItem(at: route) != nil else { return nil }
        return route
    }

    func selectWidgetPlacement(_ placement: WidgetPlacement, for item: WidgetExtensionItem, open: OpenWindowAction) {
        let registry = widgets.extensions
        guard let destination = widgetDestination(item, on: placement),
              let binding = registry.binding, registry.catalogLoaded, !registry.busy.contains(item.id),
              registry.items.contains(item) else { return }
        let source = sheet?.id
        Task { [self] in
            guard registry.binding == binding, registry.catalogLoaded, !registry.busy.contains(item.id),
                  registry.items.contains(item), sheet?.id == source,
                  widgetDestination(item, on: placement) == destination else { return }
            await widgets.presentation.select(destination, item: item, perform: { placements in
                await registry.perform(.place(placements), on: item)
            }, current: {
                guard registry.binding == binding, registry.catalogLoaded, sheet?.id == source,
                      !filePreviews.isPresented, !findingAgent,
                      providerReviewTarget == nil else { return nil }
                return widgetItem(at: destination)
            }, openWindow: { open(id: WidgetWindow.sceneID, value: $0) })
        }
    }
}

struct WidgetPlacementMenu: View {
    let item: WidgetExtensionItem
    let workspace: Workspace
    @Environment(\.openWindow) private var open

    var body: some View {
        let options = WidgetPlacement.allCases.filter { item.surfaces.contains($0.rawValue) }
        if !options.isEmpty {
            AstraMenu("Widget locations", value: item.name, items: options.map(option)) {
                AstraIcon("panels-top-left", size: 15).frame(width: 26, height: 26)
            }
            .help("Widget locations")
            .accessibilityIdentifier("widget-locations-" + item.id)
            .disabled(!workspace.widgetSurfacesAvailable || !workspace.widgets.extensions.catalogLoaded ||
                      !item.enabled || workspace.widgets.extensions.busy.contains(item.id))
        }
    }

    private func option(_ placement: WidgetPlacement) -> AstraMenuItem {
        AstraMenuItem(placement.label, selected: placement.opensImmediately ? nil : item.mounted(on: placement.rawValue),
                      id: "widget-location-" + placement.rawValue) {
            workspace.selectWidgetPlacement(placement, for: item, open: open)
        }
    }
}

/// Single-slot surfaces use the exact same renderer and mount owner as
/// the board. The frame is local to this slot, before workspace zoom.
struct WidgetSingleCanvas: View {
    let workspace: Workspace
    let item: WidgetExtensionItem
    let placement: WidgetPlacement
    @Environment(\.isEnabled) private var enabled

    static func slot(for item: WidgetExtensionItem, on placement: WidgetPlacement,
                     size: CGSize, visible: Bool) -> WidgetExtensionSlot? {
        guard visible, item.mounted(on: placement.rawValue), size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return WidgetExtensionSlot(id: item.id, frame: CGRect(origin: .zero, size: size), placement: placement.rawValue)
    }

    var body: some View {
        GeometryReader { area in
            if let slot = Self.slot(for: item, on: placement, size: area.size,
                                    visible: enabled && workspace.widgetSurfacesAvailable) {
                WidgetExtensionCanvas(registry: workspace.widgets.extensions, slots: [slot])
            }
        }
        .clipped()
    }
}
