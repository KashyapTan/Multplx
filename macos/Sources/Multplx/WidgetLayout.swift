import SwiftUI

enum WidgetKind: String, CaseIterable, Codable, Identifiable {
    case tasks, dependencies, questions, decisionHistory, draftsQueues, resumePoints
    case projectUpdates, gitPullRequests, artifacts, projects, usage, performance, notes, reviewGroups

    case stayAwake, calendar, screenshotTray
    var id: Self { self }
    var title: String {
        switch self {
        case .screenshotTray: "Copy Tray"
        case .calendar: "Calendar"
        case .stayAwake: "Stay Awake"
        case .tasks: "Tasks"
        case .dependencies: "Dependencies"
        case .questions: "Questions"
        case .decisionHistory: "Decision History"
        case .draftsQueues: "Drafts & Queues"
        case .resumePoints: "Resume Points"
        case .projectUpdates: "Project Updates"
        case .gitPullRequests: "Git"
        case .artifacts: "Artifacts"
        case .projects: "Projects"
        case .usage: "Usage"
        case .performance: "Performance"
        case .notes: "Notes"
        case .reviewGroups: "Review Groups"
        }
    }

    var briefTitle: String {
        switch self {
        case .decisionHistory: "Decisions"
        case .draftsQueues: "Drafts"
        case .projectUpdates: "Updates"
        case .resumePoints: "Resume"
        case .reviewGroups: "Reviews"
        default: title
        }
    }

    @MainActor var icon: some View {
        AstraIcon("widget-" + rawValue, size: 16)
    }

    var detail: String {
        switch self {
        case .screenshotTray: "Paste text and images here to copy later on this Mac"
        case .calendar: "See events from the calendars you choose on this Mac"
        case .stayAwake: "Keep this Mac and its display awake for a set time"
        case .tasks: "Active assignments and history"
        case .dependencies: "Prerequisites still blocking work"
        case .questions: "Choose questions to answer together"
        case .decisionHistory: "Recorded questions, answers and replies"
        case .draftsQueues: "Unsent drafts and queued messages"
        case .resumePoints: "Remember recent conversation positions on this Mac"
        case .projectUpdates: "Recent activity by project"
        case .gitPullRequests: "Session pull requests and local changes"
        case .artifacts: "Recorded files and deliverables"
        case .projects: "Checkouts and assigned work"
        case .usage: "Reported tokens and provider limits"
        case .performance: "Sample app and runtime CPU and memory"
        case .notes: "One private page saved on this Mac, never shared with agents"
        case .reviewGroups: "One alert when all selected tasks deliver, even while hidden"
        }
    }

    var initial: TaskTilePlacement {
        guard self != .tasks else { return TaskTilePlacement() }
        if self == .stayAwake { return TaskTilePlacement(width: 318, height: 330) }
        let index = Self.allCases.firstIndex(of: self) ?? 0
        return TaskTilePlacement(right: !index.isMultiple(of: 2), width: 272, height: 204)
    }
}

/// Only presentation preferences are persisted. An item keeps its expanded
/// footprint when it is hidden, folded or fitted to a smaller display.
struct WidgetItem: Identifiable, Codable, Equatable {
    let id: WidgetKind
    var enabled: Bool
    var hidden = false
    var collapsed = false
    var placement: TaskTilePlacement
    var visible: Bool { enabled && !hidden }

    init(_ kind: WidgetKind) {
        id = kind
        enabled = kind == .tasks
        placement = kind.initial
    }
}

struct WidgetLayout: Equatable {
    private(set) var items = WidgetKind.allCases.map(WidgetItem.init)

    var custom = WidgetExtensionLayout()

    init(data: Data = Data(), legacy: Data = Data(), custom: Data = Data()) {
        self.custom = (try? JSONDecoder().decode(WidgetExtensionLayout.self, from: custom)) ?? .init()
        guard let saved = try? JSONDecoder().decode([WidgetItem].self, from: data),
              Set(saved.map(\.id)).count == saved.count, !saved.isEmpty else {
            self[.tasks].placement = .restore(legacy)
            return
        }
        let restored = Set(saved.map(\.id))
        items = saved + items.filter { !restored.contains($0.id) }
    }

    var data: Data? { try? JSONEncoder().encode(items) }
    var visible: [WidgetItem] { items.filter(\.visible) }

    subscript(_ kind: WidgetKind) -> WidgetItem {
        get { items.first { $0.id == kind } ?? WidgetItem(kind) }
        set {
            guard newValue.id == kind, let index = items.firstIndex(where: { $0.id == kind }) else { return }
            items[index] = newValue
        }
    }

    mutating func enable(_ id: WidgetKind, _ enabled: Bool) {
        self[id].enabled = enabled
        if enabled { self[id].hidden = false }
    }

    mutating func place(_ id: WidgetKind, at placement: TaskTilePlacement) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items.remove(at: index)
        item.placement = placement
        // The last manual placement takes priority in collision resolution.
        items.insert(item, at: 0)
        if !custom.positions.isEmpty { custom.prioritize(.native(id)) }
    }

    mutating func resetPositions() {
        let previous = self
        items = WidgetKind.allCases.map { kind in
            var item = previous[kind]
            item.placement = kind.initial
            return item
        }
    }
}

@MainActor @propertyWrapper struct WidgetPreferences: DynamicProperty {
    private let workspace: Workspace
    private let id: String
    @AppStorage private var stored: Data
    @AppStorage private var legacy: Data
    @AppStorage private var custom: Data

    init(_ workspace: Workspace) {
        self.workspace = workspace
        id = workspace.host.snapshot?.homeID ?? "preview"
        _custom = AppStorage(wrappedValue: Data(), Self.extensionKey(id))
        _stored = AppStorage(wrappedValue: Data(), Self.key(id))
        _legacy = AppStorage(wrappedValue: Data(), "orbit.tasks.layout." + id)
    }

    static func key(_ homeID: String) -> String { "orbit.widgets.v1." + homeID }

    static func extensionKey(_ homeID: String) -> String { "orbit.widget-extensions.v1." + homeID }

    var wrappedValue: WidgetLayout {
        get { WidgetLayout(data: stored, legacy: legacy, custom: custom) }
        nonmutating set {
            guard (workspace.host.snapshot?.homeID ?? "preview") == id else { return }
            let previous = wrappedValue
            if previous.custom != newValue.custom, let encoded = try? JSONEncoder().encode(newValue.custom) {
                custom = encoded
            }
            guard previous.items != newValue.items, let encoded = newValue.data else { return }
            stored = encoded
            workspace.updateWidgets(in: id, layout: newValue)
            // Keep the single-tile fallback current for earlier versions.
            if let tasks = try? JSONEncoder().encode(newValue[.tasks].placement), tasks != legacy {
                legacy = tasks
            }
        }
    }
}

extension WidgetItem {
    enum Action: String {
        case hide = "Hide on graph"
        case show = "Show on graph"
        case disable = "Turn off"
        case collapse = "Collapse"
        case expand = "Expand"
        case left = "Move to left"
        case right = "Move to right"
        case reset = "Reset position and size"
    }

    // A hidden widget can keep a subscription. Turning it off also stops that work.
    var actions: [Action] {
        var result: [Action] = []
        if visible { result.append(.hide) }
        if enabled && hidden { result += [.show, .disable] }
        result.append(collapsed ? .expand : .collapse)
        result.append(placement.right ? .left : .right)
        result.append(.reset)
        return result
    }
}

extension WidgetLayout {
    mutating func apply(_ action: WidgetItem.Action, to kind: WidgetKind) {
        guard self[kind].actions.contains(action) else { return }
        switch action {
        case .hide, .show: self[kind].hidden = action == .hide
        case .disable: enable(kind, false)
        case .collapse, .expand: self[kind].collapsed = action == .collapse
        case .reset: place(kind, at: kind.initial)
        case .left, .right:
            var destination = self[kind].placement
            destination.right = action == .right
            place(kind, at: destination)
        }
    }
}
