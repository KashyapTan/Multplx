import Darwin
import Foundation

extension ChatRuntime {
    @MainActor
    static func cursorTerminalCommands(home: URL, environment: [String: String]) async throws -> NativeSlashCapabilities? {
        let pane = try await PrimarySlashPane.connect(provider: .cursor, home: home, environment: environment)
        guard let adapter = CursorTerminalCommands(pane: pane) else { return nil }
        return try await adapter.commands()
    }

    @MainActor
    static func cursorTerminalSetting(_ invocation: SlashInvocation, home: URL,
                                      environment: [String: String]) async throws -> SlashResult? {
        guard ["model", "permissions"].contains(invocation.name), invocation.arguments.isEmpty,
              let pane = try? await PrimarySlashPane.connect(provider: .cursor, home: home, environment: environment),
              let adapter = CursorTerminalCommands(pane: pane) else { return nil }
        if invocation.name == "permissions" { return try await adapter.permissionStatus().map(SlashResult.setting) }
        return try await adapter.modelSetting().map(SlashResult.setting)
    }
}

@MainActor
struct CursorTerminalCommands {
    private static let version = "2026.10.01-e373342"
    private static var transactions = Set<URL>()
    let pane: any SlashMenuPane

    init(verifiedPane: any SlashMenuPane) {
        pane = verifiedPane
    }

    init?(pane: PrimarySlashPane) {
        guard pane.record.harness == .cursor, let pid = Int32(exactly: pane.record.owner.pid) else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let node = URL(fileURLWithPath: String(cString: buffer))
        let versionDirectory = node.deletingLastPathComponent()
        guard node.lastPathComponent == "node", versionDirectory.lastPathComponent == Self.version,
              versionDirectory.deletingLastPathComponent().lastPathComponent == "versions" else { return nil }
        self.init(verifiedPane: pane)
    }

    func commands() async throws -> NativeSlashCapabilities {
        try await transaction {
            try await typeCommand("/")
            let completion = try await observe(draft: "/")
            try await send(["BSpace"], from: completion, draft: "/")
            try await Task.sleep(for: .milliseconds(90))
            _ = try await emptyComposer()
            return NativeSlashCapabilities(sessionID: pane.sessionID,
                                           version: Self.version, commands: completion.menu.commands)
        }
    }

    func activate(_ invocation: SlashInvocation) async throws {
        try await transaction {
            let command = "/" + invocation.name
            try await typeCommand(command)
            if invocation.isBrowser { return }
            let completion = try await observe(draft: command)
            guard completion.menu.selected == invocation.name else { throw unavailable }
            guard invocation.arguments.isEmpty else {
                // Cursor may change the selected command while arguments are entered.
                // Leave that interaction in its own composer for the user to review.
                try await send(["-l", "--", " " + invocation.arguments], from: completion, draft: command)
                throw ChatFailure.unavailable("Review the arguments in Cursor’s composer and press Enter there.")
            }
            try Task.checkCancellation()
            try await send(["Enter"], from: completion, draft: command)
        }
    }

    func modelSetting() async throws -> NativeSettingRequest? {
        let original = try await transaction {
            let capture = try await openModel()
            try await closeModel(from: capture)
            return capture.menu
        }
        guard let current = original.current else { return nil }
        let options = original.choices.map { choice in
            NativeSettingOption(id: choice.id, title: choice.title, detail: choice.detail,
                                isSelected: choice.id == current.id,
                                confirmation: "Use \(choice.title) in this conversation and save it as Cursor’s default model?")
        }
        let detail = original.more
            ? "Showing the visible choices. Open /model in Cursor to browse the full list or adjust model parameters."
            : "Cursor also saves a model change as its default. Use /model in Cursor to adjust model parameters."
        return NativeSettingRequest(title: "Cursor model", detail: detail,
                                    sections: [NativeSettingSection(id: "model", options: options)]) { id in
            guard let choice = original.choices.first(where: { $0.id == id }), choice.id != current.id else { throw unavailable }
            try await transaction { try await applyModel(choice, original: original) }
        }
    }

    func permissionStatus() async throws -> NativeSettingRequest? {
        let controls = [("sandbox", "Sandbox"), ("auto-review", "Auto-review"), ("run-everything", "Run Everything")]
        let options = try await transaction {
            var options: [NativeSettingOption] = []
            for (name, title) in controls {
                let draft = "/" + name
                try await typeCommand(draft)
                let completion = try await observe(draft: draft)
                guard completion.menu.selected == name,
                      let detail = completion.menu.commands.first(where: { $0.name == name })?.detail else { throw unavailable }
                try await send(Array(repeating: "BSpace", count: draft.count), from: completion, draft: draft)
                try await waitForEmptyComposer()
                options.append(NativeSettingOption(id: name, title: title, detail: detail, isEnabled: false))
            }
            return options
        }
        return NativeSettingRequest(title: "Cursor permissions", detail: "Live status from Cursor. Open its console to review or change these controls.",
                                    sections: [NativeSettingSection(id: "permissions", options: options)]) { _ in
            throw ChatFailure.unavailable("Review permissions in the Cursor console.")
        }
    }

    private typealias ModelCapture = (cursor: (x: Int, y: Int), screen: SlashTerminalScreen, menu: CursorModelMenu)

    private func openModel() async throws -> ModelCapture {
        try await typeCommand("/model")
        let completion = try await observe(draft: "/model")
        guard completion.menu.selected == "model" else { throw unavailable }
        try Task.checkCancellation()
        try await send(["Enter"], from: completion, draft: "/model")
        return try await waitForModel()
    }

    private func readModel() async throws -> ModelCapture? {
        let cursor = try await pane.verify(forInput: true)
        let screen = try await pane.screen(y: cursor.y)
        guard cursor.x == 0, screen.cursorModelRegion != nil else { return nil }
        let styled = try await pane.tmuxCommand(["capture-pane", "-p", "-e", "-t", pane.pane])
        guard let menu = screen.cursorModelMenu(styled: styled) else { return nil }
        return (cursor, screen, menu)
    }

    private func waitForModel() async throws -> ModelCapture {
        var previous: ModelCapture?
        for _ in 0..<12 {
            let current = try await readModel()
            if let current, let previous, current.cursor == previous.cursor,
               current.screen.rows == previous.screen.rows, current.menu == previous.menu { return current }
            previous = current
            try await Task.sleep(for: .milliseconds(100))
        }
        throw unavailable
    }

    private func modelKey(_ key: String, from capture: ModelCapture) async throws {
        guard let fresh = try await readModel(), fresh.cursor == capture.cursor,
              fresh.screen.rows == capture.screen.rows, fresh.menu == capture.menu else { throw unavailable }
        if key != "Escape" { try Task.checkCancellation() }
        _ = try await pane.tmuxCommand(["send-keys", "-t", pane.pane, key])
    }

    private func closeModel(from capture: ModelCapture) async throws {
        try await modelKey("Escape", from: capture)
        try await waitForEmptyComposer()
    }

    private func waitForEmptyComposer() async throws {
        for _ in 0..<12 {
            if (try? await emptyComposer()) != nil { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw unavailable
    }

    private func applyModel(_ choice: CursorModelMenu.Choice, original: CursorModelMenu) async throws {
        var capture = try await openModel()
        do {
            guard capture.menu == original,
                  let selected = capture.menu.selected,
                  let from = original.choices.firstIndex(of: selected),
                  let to = original.choices.firstIndex(of: choice) else { throw unavailable }
            let key = from < to ? "Down" : "Up"
            let indices = from < to ? Array((from + 1)...to) : Array((to..<from).reversed())
            for index in indices {
                try await modelKey(key, from: capture)
                capture = try await waitForModel()
                guard capture.menu.sameChoices(as: original), capture.menu.current == original.current,
                      capture.menu.selected == original.choices[index] else { throw unavailable }
            }
            guard capture.menu.selected == choice else { throw unavailable }
            try await modelKey("Enter", from: capture)
            try await waitForEmptyComposer()
            let confirmed = try await openModel()
            try await closeModel(from: confirmed)
            guard confirmed.menu.current == choice else {
                throw ChatFailure.unavailable("Cursor did not confirm that model. Reopen its picker to check the current selection.")
            }
        } catch {
            if let live = try? await readModel(), live.menu.sameChoices(as: original) { try? await closeModel(from: live) }
            throw error
        }
    }

    private typealias Capture = (cursor: (x: Int, y: Int), screen: SlashTerminalScreen, menu: CursorCompletionMenu)

    private func transaction<T>(_ operation: () async throws -> T) async throws -> T {
        guard Self.transactions.insert(pane.home).inserted else { throw unavailable }
        defer { Self.transactions.remove(pane.home) }
        return try await operation()
    }

    private func emptyComposer() async throws -> (cursor: (x: Int, y: Int), screen: SlashTerminalScreen) {
        let cursor = try await pane.verify(forInput: true)
        let screen = try await pane.screen(y: cursor.y)
        let providerCwd = try await pane.tmuxCommand(["display-message", "-p", "-t", pane.pane, "#{pane_current_path}"])
            .trimmingCharacters(in: .newlines)
        guard cursor.x == 0, let prompt = screen.cursorIdlePrompt(cwd: providerCwd) else { throw unavailable }
        let styled = try await pane.tmuxCommand(["capture-pane", "-e", "-p", "-t", pane.pane, "-S", String(prompt), "-E", String(prompt)])
        guard styled.contains("\u{001b}[2m→ "), styled.contains("\u{001b}[0;7m") else { throw unavailable }
        return (cursor, screen)
    }

    private func typeCommand(_ command: String) async throws {
        let initial = try await emptyComposer()
        try Task.checkCancellation()
        let fresh = try await emptyComposer()
        guard fresh.cursor == initial.cursor, fresh.screen.rows == initial.screen.rows else { throw unavailable }
        _ = try await pane.tmuxCommand(["send-keys", "-t", pane.pane, "-l", "--", command])
    }

    private func observe(draft: String) async throws -> Capture {
        var previous: Capture?
        for _ in 0..<8 {
            let cursor = try await pane.verify(forInput: true)
            let screen = try await pane.screen(y: cursor.y)
            if cursor.x == 0, let menu = screen.cursorCompletions(draft: draft) {
                if let previous, previous.cursor == cursor, previous.screen.rows == screen.rows { return (cursor, screen, menu) }
                previous = (cursor, screen, menu)
            } else {
                previous = nil
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw unavailable
    }

    private func send(_ arguments: [String], from capture: Capture, draft: String) async throws {
        var current = capture
        for _ in 0..<3 {
            let cursor = try await pane.verify(forInput: true)
            let screen = try await pane.screen(y: cursor.y)
            if cursor == current.cursor, screen.rows == current.screen.rows {
                _ = try await pane.tmuxCommand(["send-keys", "-t", pane.pane] + arguments)
                return
            }
            // A footer can redraw while the completion is stable. Retry only
            // before sending a key and only for the same visible invocation.
            current = try await observe(draft: draft)
            guard current.menu == capture.menu else { throw unavailable }
        }
        throw unavailable
    }

    private var unavailable: ChatFailure {
        .unavailable("Cursor’s terminal is busy or its composer changed. Continue in that console.")
    }
}

struct CursorCompletionMenu: Equatable {
    let commands: [SlashSuggestion]
    let selected: String
}

struct CursorModelMenu: Equatable {
    struct Choice: Equatable {
        let title: String
        let detail: String
        var id: String { title + "\t" + detail }
    }

    let choices: [Choice]
    let current: Choice?
    let selected: Choice?
    let mode: String
    let page: String?
    var more: Bool { page != nil }

    func sameChoices(as other: Self) -> Bool {
        choices == other.choices && mode == other.mode && page == other.page
    }
}

extension SlashTerminalScreen {
    fileprivate var cursorModelRegion: (header: Int, footer: Int)? {
        guard let footer = rows.lastIndex(where: { !$0.isEmpty }), footer <= cursorRow,
              rows[footer] == "Type to filter • Enter to select • Tab to edit",
              let header = rows[..<footer].lastIndex(where: { $0.hasPrefix("Available models") }),
              header >= 3, footer >= header + 5, rows[header - 3] == "→ Plan, search, build anything",
              rows[header - 2].isEmpty, rows[header - 1].isEmpty, rows[header + 1].isEmpty,
              rows[header + 2] == "Filter:", rows[header + 3].isEmpty else { return nil }
        return (header, footer)
    }

    func cursorModelMenu(styled: String) -> CursorModelMenu? {
        guard let (header, footer) = cursorModelRegion else { return nil }
        let mode = rows[header].dropFirst("Available models".count).trimmingCharacters(in: .whitespaces)
        guard ["", "Max mode: OFF", "Max mode: ON"].contains(mode) else { return nil }
        let styledRows = styled.components(separatedBy: "\n")
        guard styledRows.indices.contains(footer) else { return nil }
        var choices: [CursorModelMenu.Choice] = []
        var selected: CursorModelMenu.Choice?
        var current: CursorModelMenu.Choice?
        var page: String?
        for index in (header + 4)..<footer where !rows[index].isEmpty {
            let row = rows[index]
            if row.range(of: #"^\d+-\d+ of \d+$"#, options: .regularExpression) != nil {
                guard page == nil else { return nil }
                page = row
                continue
            }
            let highlighted = row.hasPrefix("→  ")
            var plain = highlighted ? String(row.dropFirst(3)) : row
            if highlighted, plain.hasSuffix(" (Tab to modify)") { plain.removeLast(" (Tab to modify)".count) }
            let separator = plain.range(of: #"\s{2,}"#, options: .regularExpression)
            let title = separator.map { String(plain[..<$0.lowerBound]) } ?? plain
            let detail = separator.map { String(plain[$0.upperBound...]) } ?? ""
            guard !title.isEmpty, title.count <= 95, !title.hasPrefix("→"), !title.hasPrefix("…") else { return nil }
            let choice = CursorModelMenu.Choice(title: title, detail: detail)
            if highlighted {
                guard selected == nil, styledRows[index].contains("\u{001b}[36m→ ") else { return nil }
                selected = choice
            }
            if styledRows[index].contains("\u{001b}[32m" + title + "\u{001b}[39m") {
                guard current == nil else { return nil }
                current = choice
            }
            choices.append(choice)
        }
        guard Set(choices.map(\.id)).count == choices.count, choices.isEmpty == (selected == nil) else { return nil }
        return CursorModelMenu(choices: choices, current: current, selected: selected, mode: mode, page: page)
    }

    func cursorIdlePrompt(cwd: String) -> Int? {
        guard let last = rows.lastIndex(where: { !$0.isEmpty }), last <= cursorRow,
              let prompt = rows.lastIndex(of: "→ Plan, search, build anything"),
              (4...6).contains(last - prompt), rows[prompt + 1].isEmpty, rows[prompt + 2].isEmpty,
              !rows[prompt + 3].isEmpty, rows[prompt + 4].hasPrefix("/") else { return nil }
        let path = rows[(prompt + 4)...last]
        guard [path.joined(separator: " "), path.joined()].contains(where: { sameChatDirectory($0, cwd) }) else { return nil }
        return prompt
    }

    func cursorCompletions(draft: String) -> CursorCompletionMenu? {
        guard let last = rows.lastIndex(where: { !$0.isEmpty }), last <= cursorRow,
              let input = rows[..<last].lastIndex(of: "→ " + draft), input + 3 <= last,
              rows[input + 1].isEmpty, rows[input + 2].isEmpty else { return nil }
        var commands: [SlashSuggestion] = []
        var selected: String?
        for row in rows[(input + 3)...last] {
            if row == "↓ more below" || row == "↑ more above" { continue }
            let marked = row.hasPrefix("→ /")
            let line = marked ? String(row.dropFirst(2)) : row
            guard let separator = line.range(of: #"\s{2,}"#, options: .regularExpression),
                  let token = line[..<separator.lowerBound].split(whereSeparator: \.isWhitespace).first,
                  let invocation = try? SlashInvocation(String(token)), !invocation.isBrowser else { return nil }
            if marked {
                guard selected == nil else { return nil }
                selected = invocation.name
            }
            commands.append(SlashSuggestion(name: invocation.name, detail: String(line[separator.upperBound...])))
        }
        guard let selected, Set(commands.map(\.id)).count == commands.count else { return nil }
        return CursorCompletionMenu(commands: commands, selected: selected)
    }
}
