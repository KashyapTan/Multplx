import Foundation

/// The defaults domain also contains private data. Only typed control bindings
/// belong in the host schema. Never enumerate defaults or send widget payloads.
enum MacPreference: String, CaseIterable {
    case notificationSounds, automaticUpdateChecks
    case chatTextSize, chatReadingWidth, orbitReduceMotion, alertsEnabled
    case workspaceTheme, menuBarAttention, workspaceZoom, busyFollowUp
    case chatTextRGB, chatBackgroundRGB
    case agentTaskRailWidth, agentSideChatWidth

    static let busyModes = ["queue", "steer"]

    var definition: PreferenceDefinition {
        switch self {
        case .chatTextRGB:
            .size("chat.text_rgb", -1, -1...0xFFFFFF, "Chat text color as 24-bit sRGB. Use -1 for automatic.")
        case .chatBackgroundRGB:
            .size("chat.background_rgb", -1, -1...0xFFFFFF, "Chat background as 24-bit sRGB. Use -1 for automatic.")
        case .chatTextSize:
            .size("chat.text_size", ChatLayout.defaultTextSize, ChatLayout.textSizes, "Chat text size in points")
        case .chatReadingWidth:
            .choice("chat.reading_width", ChatReadingWidth.comfortable.rawValue,
                    ChatReadingWidth.allCases.map(\.rawValue), "Conversation width")
        case .agentTaskRailWidth:
            .size("chat.task_rail_width", 0, 0...32768, "Preferred Tasks and Git panel width in points. Use 0 for automatic.")
        case .agentSideChatWidth:
            .size("chat.side_chat_width", 0, 0...32768, "Preferred Side Chat width in points. Use 0 for automatic.")
        case .orbitReduceMotion:
            .toggle("graph.pause_orbits", "Pause orbits. macOS Reduce Motion and VoiceOver take precedence.")
        case .notificationSounds:
            .toggle("notifications.sounds", "Play sounds for desktop alerts.", enabled: true, sensitive: true)
        case .automaticUpdateChecks:
            .toggle("updates.automatic", "Check the public \(HomebrewUpdateCheck.channelName) formula on launch and periodically while active.", enabled: true, sensitive: true)
        case .alertsEnabled:
            .toggle("notifications.enabled", "Send workspace notifications with macOS permission.", sensitive: true)
        case .workspaceTheme:
            .choice("appearance.theme", WorkspaceTheme.orbit.rawValue,
                    WorkspaceTheme.allCases.map(\.rawValue), "Workspace background")
        case .menuBarAttention:
            .toggle("menu_bar.attention", "Show an attention dot in the menu bar.", enabled: true, sensitive: true)
        case .workspaceZoom:
            PreferenceDefinition(key: "workspace.zoom", type: "integer", default: .integer(100),
                                 values: WorkspaceZoom.levels.map(ApplicationValue.integer),
                                 description: "Workspace zoom percentage")
        case .busyFollowUp:
            .choice("chat.when_busy", "queue", Self.busyModes, "Steer guides a supported turn. Cursor can cancel and continue in the same conversation.", sensitive: true)
        }
    }
}

enum WorkspaceTheme: String, CaseIterable {
    case orbit, black, graphite
}

enum ApplicationValue: Codable, Equatable, Sendable {
    case boolean(Bool), integer(Int), number(Double), string(String)
    case object([String: ApplicationValue]), list([ApplicationValue]), null

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let flag = try? value.decode(Bool.self) { self = .boolean(flag) }
        else if let text = try? value.decode(String.self) { self = .string(text) }
        else if let count = try? value.decode(Int.self) { self = .integer(count) }
        else if let size = try? value.decode(Double.self) { self = .number(size) }
        else if let items = try? value.decode([ApplicationValue].self) { self = .list(items) }
        else { self = .object(try value.decode([String: ApplicationValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .boolean(let flag): try value.encode(flag)
        case .integer(let count): try value.encode(count)
        case .number(let size): try value.encode(size)
        case .string(let text): try value.encode(text)
        case .list(let items): try value.encode(items)
        case .object(let fields): try value.encode(fields)
        case .null: try value.encodeNil()
        }
    }

    var scalar: Any? {
        switch self {
        case .boolean(let value): value
        case .integer(let value): value
        case .number(let value): value
        case .string(let value): value
        default: nil
        }
    }
}

struct PreferenceDefinition: Encodable, Sendable {
    var key: String
    let type: String
    let `default`: ApplicationValue
    var values: [ApplicationValue]?
    var min, max: Int?
    var sensitive = false
    var scope = "app"
    var description: String

    enum CodingKeys: String, CodingKey {
        case type, `default`, values, min, max, sensitive, scope, description
    }

    static func size(_ key: String, _ value: Int, _ range: ClosedRange<Int>, _ description: String) -> Self {
        Self(key: key, type: "integer", default: .integer(value), min: range.lowerBound,
             max: range.upperBound, description: description)
    }

    static func choice(_ key: String, _ value: String, _ options: [String], _ description: String,
                       sensitive: Bool = false) -> Self {
        Self(key: key, type: "string", default: .string(value), values: options.map(ApplicationValue.string),
             sensitive: sensitive, description: description)
    }

    static func toggle(_ key: String, _ description: String, enabled: Bool = false, sensitive: Bool = false) -> Self {
        Self(key: key, type: "boolean", default: .boolean(enabled), sensitive: sensitive, description: description)
    }

    func validated(_ value: ApplicationValue) -> ApplicationValue? {
        guard values?.contains(value) != false else { return nil }
        switch (type, value) {
        case ("boolean", .boolean), ("string", .string): return value
        case ("integer", .integer(let count)):
            return count >= (min ?? Int.min) && count <= (max ?? Int.max) ? value : nil
        case ("number", .integer(let count)): return validated(.number(Double(count)))
        case ("number", .number(let n)):
            return n.isFinite && n >= Double(min ?? Int.min) && n <= Double(max ?? Int.max) ? value : nil
        default: return nil
        }
    }

    func read(_ defaults: UserDefaults, key: String) -> ApplicationValue {
        guard defaults.object(forKey: key) != nil else { return self.default }
        switch type {
        case "boolean": return .boolean(defaults.bool(forKey: key))
        case "integer":
            let count = Swift.min(max ?? Int.max, Swift.max(min ?? Int.min, defaults.integer(forKey: key)))
            return validated(.integer(count)) ?? self.default
        default: return validated(.string(defaults.string(forKey: key) ?? "")) ?? self.default
        }
    }
}

enum WidgetField: String, CaseIterable {
    case enabled, hidden, collapsed, right, inset, bottom, width, height

    func value(_ item: WidgetItem) -> ApplicationValue {
        switch self {
        case .enabled: .boolean(item.enabled)
        case .hidden: .boolean(item.hidden)
        case .collapsed: .boolean(item.collapsed)
        case .right: .boolean(item.placement.right)
        case .inset: .number(item.placement.inset)
        case .bottom: .number(item.placement.bottom)
        case .width: .number(item.placement.width)
        case .height: .number(item.placement.height)
        }
    }

    func definition(_ kind: WidgetKind) -> PreferenceDefinition {
        let name = kind.rawValue.reduce("") { $0 + ($1.isUppercase ? "_" : "") + $1.lowercased() }
        let key = "widgets." + name + "." + rawValue
        let initial = value(WidgetItem(kind))
        let description = kind.title + " · " + rawValue
        if case .number = initial {
            return PreferenceDefinition(key: key, type: "number", default: initial,
                                        min: self == .width ? 96 : self == .height ? 72 : 12,
                                        max: self == .width ? 480 : 32768, scope: "workspace",
                                        description: description + " in points")
        }
        // Showing a widget may expose local data or start observation.
        let visibility = self == .enabled || self == .hidden
        let warning = visibility && kind == .stayAwake ? ". Hiding stops its timer." : ""
        return PreferenceDefinition(key: key, type: "boolean", default: initial,
                                    sensitive: visibility, scope: "workspace", description: description + warning)
    }

    func apply(_ value: ApplicationValue, to item: inout WidgetItem) {
        switch (self, value) {
        case (.hidden, .boolean(let hidden)): item.hidden = hidden
        case (.collapsed, .boolean(let collapsed)): item.collapsed = collapsed
        case (.right, .boolean(let right)): item.placement.right = right
        case (.inset, .number(let n)): item.placement.inset = n
        case (.bottom, .number(let n)): item.placement.bottom = n
        case (.width, .number(let n)): item.placement.width = n
        case (.height, .number(let n)): item.placement.height = n
        default: break
        }
    }
}
