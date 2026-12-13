import Darwin
import Foundation

extension ChatRuntime {
    @MainActor
    static func claudeTerminalCommands(home: URL, environment: [String: String]) async throws -> NativeSlashCapabilities? {
        guard let session = try await ClaudeTerminalCommands.connect(home: home, environment: environment) else { return nil }
        let commands = try await session.commands()
        return NativeSlashCapabilities(sessionID: "tmux:\(session.pane.record.owner.pid):\(session.pane.record.owner.started)",
                                       version: ClaudeTerminalCommands.version, commands: commands)
    }

    @MainActor
    static func claudeTerminalSetting(_ invocation: SlashInvocation, home: URL,
                                     environment: [String: String]) async throws -> SlashResult? {
        guard invocation.arguments.isEmpty, ["model", "effort"].contains(invocation.name),
              let session = try await ClaudeTerminalCommands.connect(home: home, environment: environment) else { return nil }
        return try await session.setting(effortOnly: invocation.name == "effort").map(SlashResult.setting)
    }
}

@MainActor
private struct ClaudeTerminalCommands {
    static let version = "2.1.332"
    private static var busyHomes = Set<URL>()
    let pane: PrimarySlashPane

    static func connect(home: URL, environment: [String: String]) async throws -> Self? {
        guard let pane = try? await PrimarySlashPane.connect(provider: .claude, home: home, environment: environment),
              let pid = Int32(exactly: pane.record.owner.pid) else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let executable = URL(fileURLWithPath: String(cString: path))
        guard executable.lastPathComponent == "claude",
              let output = try? await ChatRuntime.command(executable, ["--version"], environment: environment),
              String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "\(version) (Claude Code)"
        else { return nil }
        return Self(pane: pane)
    }

    func commands() async throws -> [SlashSuggestion] {
        try await transaction {
            try await pane.activate(SlashInvocation("/"))
            do {
                let (_, screen, commands) = try await exactBrowser()
                try await eraseBrowser()
                guard screen.hasDraft("/", provider: .claude) else { throw changed }
                return commands
            } catch {
                try? await eraseBrowser()
                throw error
            }
        }
    }

    func setting(effortOnly: Bool) async throws -> NativeSettingRequest? {
        let (original, efforts) = try await transaction {
            try await openModelPicker()
            do {
                let original = try await picker().menu
                let efforts = effortOnly ? try await availableEfforts(from: original) : []
                try await closeModelPicker()
                return (original, efforts)
            } catch {
                try? await closeModelPicker()
                throw error
            }
        }
        let options = effortOnly ? efforts.map {
            NativeSettingOption(id: $0, title: $0, isSelected: original.effort == $0)
        } : original.choices.map {
            NativeSettingOption(id: $0.title, title: $0.title, detail: $0.detail, isSelected: original.current == $0.title)
        }
        guard !options.isEmpty else { return nil }
        let title = effortOnly ? "Claude reasoning effort" : "Claude model"
        return NativeSettingRequest(title: title, detail: "Changes apply to this Claude session.",
                                    sections: [NativeSettingSection(id: "claude", options: options)]) { option in
            guard options.contains(where: { $0.id == option }) else { throw changed }
            try await transaction { try await apply(option, effortOnly: effortOnly, original: original) }
        }
    }

    private func transaction<T>(_ operation: () async throws -> T) async throws -> T {
        guard Self.busyHomes.insert(pane.home).inserted else {
            throw ChatFailure.unavailable("A Claude terminal control is still open. Try again after it closes.")
        }
        defer { Self.busyHomes.remove(pane.home) }
        return try await operation()
    }

    private func exactBrowser() async throws -> (cursor: (x: Int, y: Int), screen: SlashTerminalScreen, commands: [SlashSuggestion]) {
        for _ in 0..<6 {
            let cursor = try await pane.verify()
            let screen = try await pane.screen(y: cursor.y)
            if cursor.x == 3, let commands = screen.claudeBrowserCommands { return (cursor, screen, commands) }
            try await Task.sleep(for: .milliseconds(70))
        }
        throw changed
    }

    private func eraseBrowser() async throws {
        let (cursor, screen, _) = try await exactBrowser()
        let fresh = try await pane.verify()
        guard fresh == cursor, try await pane.screen(y: fresh.y).rows == screen.rows else { throw changed }
        _ = try await pane.tmuxCommand(["send-keys", "-t", pane.pane, "BSpace"])
        try await waitForEmptyPrompt()
    }

    private func openModelPicker() async throws {
        try await waitForEmptyPrompt()
        try await pane.activate(SlashInvocation("/model"))
        for _ in 0..<8 {
            if (try? await picker()) != nil { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw changed
    }

    private typealias Picker = (cursor: (x: Int, y: Int), screen: SlashTerminalScreen, menu: ClaudeModelMenu)

    private func picker() async throws -> Picker {
        let cursor = try await pane.verify()
        let screen = try await pane.screen(y: cursor.y)
        guard cursor.x == 2, let menu = screen.claudeModelMenu else { throw changed }
        return (cursor, screen, menu)
    }

    private func send(_ key: String, from prior: Picker) async throws {
        let fresh = try await picker()
        guard fresh.cursor == prior.cursor, fresh.screen.rows == prior.screen.rows else { throw changed }
        _ = try await pane.tmuxCommand(["send-keys", "-t", pane.pane, key])
    }

    private func move(_ key: String, from prior: Picker) async throws -> Picker {
        try Task.checkCancellation()
        try await send(key, from: prior)
        try await Task.sleep(for: .milliseconds(110))
        let next = try await picker()
        guard next.menu.choices == prior.menu.choices, next.menu.current == prior.menu.current else { throw changed }
        return next
    }

    private func closeModelPicker() async throws {
        try await send("Escape", from: picker())
        try await waitForEmptyPrompt()
    }

    private func waitForEmptyPrompt() async throws {
        var previous: (x: Int, y: Int, rows: [String])?
        for _ in 0..<8 {
            let cursor = try await pane.verify()
            let screen = try await pane.screen(y: cursor.y)
            if screen.isEmptyPrompt(provider: .claude, x: cursor.x), try await pane.hasNoTypedContent(y: cursor.y) {
                if let previous, previous.x == cursor.x, previous.y == cursor.y, previous.rows == screen.rows { return }
                previous = (cursor.x, cursor.y, screen.rows)
            } else {
                previous = nil
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw changed
    }

    private func availableEfforts(from original: ClaudeModelMenu) async throws -> [String] {
        guard let current = original.effort, original.selected == original.current else { return [] }
        var result = [current]
        var position = try await picker()
        for direction in ["Left", "Right"] {
            for _ in 0..<8 {
                let next = try await move(direction, from: position)
                guard next.menu.selected == original.selected, let effort = next.menu.effort else { throw changed }
                if effort == position.menu.effort { break }
                position = next
                if !result.contains(effort) {
                    if direction == "Left" { result.insert(effort, at: 0) }
                    else { result.append(effort) }
                }
            }
        }
        return result
    }

    private func apply(_ option: String, effortOnly: Bool, original: ClaudeModelMenu) async throws {
        try await openModelPicker()
        do {
            var position = try await picker()
            guard position.menu == original else { throw changed }
            if effortOnly {
                for direction in ["Left", "Right"] where position.menu.effort != option {
                    for _ in 0..<8 where position.menu.effort != option {
                        let next = try await move(direction, from: position)
                        guard next.menu.selected == original.selected else { throw changed }
                        if next.menu.effort == position.menu.effort { break }
                        position = next
                    }
                }
                guard position.menu.effort == option else { throw changed }
            } else {
                let names = original.choices.map(\.title)
                guard let currentIndex = names.firstIndex(of: position.menu.selected),
                      let targetIndex = names.firstIndex(of: option) else { throw changed }
                let key = currentIndex < targetIndex ? "Down" : "Up"
                for _ in 0..<abs(targetIndex - currentIndex) { position = try await move(key, from: position) }
                guard position.menu.selected == option else { throw changed }
            }
            try Task.checkCancellation()
            try await send("s", from: position)
            try await waitForEmptyPrompt()
            // Verify the effective setting in a fresh provider-owned picker.
            try await openModelPicker()
            let confirmed = try await picker().menu
            try await closeModelPicker()
            guard effortOnly ? confirmed.effort == option && confirmed.current == original.current : confirmed.current == option else {
                throw ChatFailure.unavailable("Claude did not confirm the requested setting. Check its current session.")
            }
        } catch {
            try? await closeModelPicker()
            throw error
        }
    }

    private var changed: ChatFailure {
        .unavailable("Claude’s terminal or active setting changed. Reopen the current session’s controls.")
    }
}

struct ClaudeModelMenu: Equatable {
    struct Choice: Equatable {
        let title: String
        let detail: String
    }

    let choices: [Choice]
    let selected: String
    let current: String
    let effort: String?
}

extension SlashTerminalScreen {
    /// In Claude 2.1.332 the transient undo hint occupies the row immediately
    /// above the upper rule. Never ignore arbitrary text or changes to other rows.
    func onlyClaudeHintChanged(to next: Self, x: Int) -> Bool {
        guard cursorRow >= 2, cursorRow == next.cursorRow, isEmptyPrompt(provider: .claude, x: x) else { return false }
        let hint = cursorRow - 2
        guard rows.count == next.rows.count,
              rows[hint] != next.rows[hint],
              rows.indices.allSatisfy({ $0 == hint || rows[$0] == next.rows[$0] }) else { return false }
        let undo = "ctrl+y to paste deleted text"
        let focus = "tmux focus-events off · add 'set -g focus-events on' to ~/.tmux.conf and reattach for focus tracking"
        let effort = ["○ low · /effort", "◐ medium · /effort", "● high · /effort", "◉ xhigh · /effort", "◈ max · /effort"]
        let before = rows[hint], after = next.rows[hint]
        if before == undo { return after.isEmpty || after == focus || effort.contains(after) }
        return after.isEmpty && (before == focus || effort.contains(before))
    }

    var claudeBrowserCommands: [SlashSuggestion]? {
        guard cursorRow > 2, rows.indices.contains(cursorRow + 1),
              hasDraft("/", provider: .claude), Self.claudeRule(rows[cursorRow - 1]), Self.claudeRule(rows[cursorRow + 1]) else { return nil }
        var commands: [SlashSuggestion] = []
        var selected = 0
        for row in rows[..<(cursorRow - 1)].suffix(8).reversed() {
            let marked = row.hasPrefix("❯ /")
            let command = marked ? String(row.dropFirst(2)) : row
            let parts = command.components(separatedBy: #"\s{2,}"#, options: .regularExpression)
            guard parts.count == 2, let invocation = try? SlashInvocation(parts[0]), !invocation.isBrowser,
                  invocation.arguments.isEmpty else { break }
            if marked { selected += 1 }
            commands.append(SlashSuggestion(name: invocation.name, detail: parts[1]))
        }
        guard selected == 1, Set(commands.map(\.id)).count == commands.count else { return nil }
        return commands.reversed()
    }

    var claudeModelMenu: ClaudeModelMenu? {
        guard let footer = rows.lastIndex(where: { !$0.isEmpty }),
              rows[footer] == "s to use this session only · Enter to save · Esc to cancel",
              let header = rows[..<footer].lastIndex(of: "Select model"), header > 0,
              Self.claudeRule(rows[header - 1].replacingOccurrences(of: " ctrl+y to paste deleted text ", with: "")),
              cursorRow > header, cursorRow < footer else { return nil }
        var choices: [ClaudeModelMenu.Choice] = []
        var selected: String?
        var current: String?
        var effort: String?
        for index in (header + 1)..<footer {
            let row = rows[index]
            let marker = row.hasPrefix("❯ ")
            let candidate = marker ? String(row.dropFirst(2)) : row
            if let delimiter = candidate.range(of: #"^\d+\. "#, options: .regularExpression) {
                let fields = String(candidate[delimiter.upperBound...]).components(separatedBy: #"\s{2,}"#, options: .regularExpression)
                guard fields.count >= 2, let titleField = fields.first else { return nil }
                let isCurrent = titleField.hasSuffix(" ✔")
                let title = isCurrent ? String(titleField.dropLast(2)) : titleField
                if isCurrent {
                    guard current == nil else { return nil }
                    current = title
                }
                if marker {
                    guard selected == nil, cursorRow == index else { return nil }
                    selected = title
                }
                choices.append(.init(title: title, detail: fields.dropFirst().joined(separator: " ")))
            } else if row.hasSuffix("←/→ to adjust"), let end = row.range(of: " effort") {
                effort = row[..<end.lowerBound].drop(while: { !$0.isLetter }).trimmingCharacters(in: .whitespaces)
            }
        }
        guard let selected, let current, Set(choices.map(\.title)).count == choices.count else { return nil }
        return ClaudeModelMenu(choices: choices, selected: selected, current: current, effort: effort)
    }

    private static func claudeRule(_ row: String) -> Bool {
        row.count >= 8 && row.allSatisfy { "─▔".contains($0) }
    }
}

private extension String {
    func components(separatedBy pattern: String, options: String.CompareOptions) -> [String] {
        guard let separator = range(of: pattern, options: options) else { return [self] }
        return [String(self[..<separator.lowerBound]), String(self[separator.upperBound...])]
    }
}
