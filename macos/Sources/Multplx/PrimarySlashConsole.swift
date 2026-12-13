import Darwin
import Foundation

extension ChatRuntime {
    // Foundation may remove /private from the spelling of a resolved URL. The
    // runtime compares launch and route records against the filesystem path.
    static func canonicalSlashHome(_ home: URL) throws -> URL {
        guard let resolved = realpath(home.path, nil) else {
            throw ChatFailure.unavailable("The Multplx home could not be resolved.")
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    static func existingPrimaryConsole(provider: ChatHarness, home: URL,
                                       environment: [String: String]) async throws -> ConsoleCommand {
        try await PrimarySlashPane.connect(provider: provider, home: home, environment: environment).command
    }

    @MainActor static func primarySlashConsole(provider: ChatHarness, home: URL,
                                    environment: [String: String]) async throws -> SlashConsoleSession {
        let route = try await PrimarySlashPane.connect(provider: provider, home: home, environment: environment)
        if provider == .codex {
            let picker = PrimaryCodexPicker(pane: route)
            return SlashConsoleSession(command: route.command, activate: picker.activate, closeOwnedPicker: picker.close)
        }
        if let cursor = CursorTerminalCommands(pane: route) {
            return SlashConsoleSession(command: route.command, activate: cursor.activate)
        }
        return SlashConsoleSession(command: route.command, activate: route.activate)
    }
}

@MainActor
private final class PrimaryCodexPicker {
    private let pane: PrimarySlashPane
    private var opened = false

    init(pane: PrimarySlashPane) { self.pane = pane }

    func activate(_ invocation: SlashInvocation) async throws {
        try await pane.activate(invocation)
        opened = invocation.arguments.isEmpty && ["model", "effort"].contains(invocation.name)
    }

    func close() async {
        guard opened else { return }
        opened = false
        try? await pane.closeCodexModelPicker()
    }
}

struct PrimarySlashPane {
    struct Record: Decodable, Equatable {
        struct Owner: Decodable, Equatable {
            let pid: UInt32
            let started: String
        }

        let schema: String
        let home: String
        let state: String
        let harness: ChatHarness
        let backend: String?
        let pane: String?
        let tmuxSocket: String?
        let owner: Owner
    }

    let home: URL
    let record: Record
    let tmux: URL
    let socket: String
    let pane: String
    let environment: [String: String]

    var command: ConsoleCommand {
        (tmux, ["-S", socket, "attach-session", "-f", "active-pane", "-t", pane], environment)
    }

    static func connect(provider: ChatHarness, home: URL,
                        environment: [String: String]) async throws -> Self {
        let home = try ChatRuntime.canonicalSlashHome(home)
        let record = try readRecord(home: home)
        guard record.harness == provider, record.backend == "tmux",
              let pane = record.pane, pane.hasPrefix("%"), UInt64(pane.dropFirst()) != nil,
              let socket = record.tmuxSocket, socket.hasPrefix("/"),
              let tmux = ChatRuntime.findExecutable("tmux", environment: environment) else {
            throw ChatFailure.unavailable("The selected \(provider.displayName) session has no attachable tmux pane. Open its original terminal to use slash commands.")
        }
        var environment = environment
        environment.removeValue(forKey: "TMUX")
        environment.removeValue(forKey: "TMUX_PANE")
        let route = Self(home: home, record: record, tmux: tmux, socket: socket, pane: pane, environment: environment)
        _ = try await route.verify(forInput: false)
        return route
    }

    static func readRecord(home: URL) throws -> Record {
        let state = home.appendingPathComponent("state")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let bytes = ChatRuntime.readRegular(state.appendingPathComponent("workspace-connection.json"), limit: 16_384),
              let record = try? decoder.decode(Record.self, from: bytes),
              record.schema == "mx-workspace-connection.v1", record.home == home.path,
              record.state == state.path, record.owner.pid > 1, !record.owner.started.isEmpty else {
            throw ChatFailure.unavailable("The selected orchestrator has no verified live terminal route.")
        }
        return record
    }

    func verify(forInput: Bool = true) async throws -> (x: Int, y: Int) {
        guard try Self.readRecord(home: home) == record else { throw changed }
        let primary = try await ChatRuntime.primary(home: home, environment: environment)
        guard primary.identityVerified, primary.provider == record.harness.rawValue else { throw changed }
        let info = try await tmuxCommand(["display-message", "-p", "-t", pane,
                                          "#{pane_id} #{pane_pid} #{pane_dead} #{pane_in_mode} #{cursor_x} #{cursor_y}"])
        let columns = info.split(whereSeparator: \.isWhitespace)
        guard columns.count == 6, columns[0] == pane, let panePID = UInt32(columns[1]), panePID > 1,
              columns[2] == "0", !forInput || columns[3] == "0",
              let x = Int(columns[4]), let y = Int(columns[5]) else {
            throw changed
        }
        let process = try await ChatRuntime.command(URL(fileURLWithPath: "/bin/ps"),
            ["-axo", "pid=,ppid=,pgid=,tpgid="], environment: environment)
        guard Self.hasPaneOwner(record.owner.pid, of: panePID, processes: String(decoding: process, as: UTF8.self),
                                requireForeground: forInput),
              try Self.readRecord(home: home) == record else { throw changed }
        return (x, y)
    }

    static func hasPaneOwner(_ owner: UInt32, of pane: UInt32, processes: String,
                             requireForeground: Bool = true) -> Bool {
        var parents: [UInt32: UInt32] = [:]
        var foreground = false
        for line in processes.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 4, let pid = UInt32(fields[0]), let parent = UInt32(fields[1]) else { continue }
            parents[pid] = parent
            if pid == owner, let group = UInt32(fields[2]), group > 1, group == UInt32(fields[3]) {
                foreground = true
            }
        }
        guard parents[owner] != nil, !requireForeground || foreground else { return false }
        var pid = owner
        for _ in 0..<32 {
            if pid == pane { return true }
            guard let parent = parents[pid], parent > 1, parent != pid else { return false }
            pid = parent
        }
        return false
    }

    func activate(_ invocation: SlashInvocation) async throws {
        let cursor = try await verify()
        let initial = try await screen(y: cursor.y)
        guard initial.isEmptyPrompt(provider: record.harness, x: cursor.x),
              try await hasNoTypedContent(y: cursor.y) else {
            throw ChatFailure.unavailable("The provider console is busy or its composer is in use. Finish there, then try the command again.")
        }
        let name = record.harness == .codex && invocation.name == "effort" ? "model" : invocation.name
        guard invocation.name != "effort" || record.harness != .codex || invocation.arguments.isEmpty else {
            throw ChatFailure.unavailable("Open /effort without an argument to choose Codex reasoning effort.")
        }
        let command = "/" + name
        try Task.checkCancellation()
        let changedPrompt = ChatFailure.unavailable("The provider terminal changed while opening the command. Try again from its prompt.")
        let current = try await verify()
        guard current == cursor else { throw changedPrompt }
        let fresh = try await screen(y: cursor.y)
        if initial.rows != fresh.rows {
            // Claude rotates an idle hint above the composer. Require the new
            // frame to settle under the same ownership checks before any write.
            guard record.harness == .claude, initial.onlyClaudeHintChanged(to: fresh, x: current.x),
                  try await hasNoTypedContent(y: cursor.y),
                  try await verify() == cursor, try await screen(y: cursor.y).rows == fresh.rows else {
                throw changedPrompt
            }
        }
        try Task.checkCancellation()
        _ = try await tmuxCommand(["send-keys", "-t", pane, "-l", "--", command])
        if invocation.isBrowser { return }
        // Let the provider resolve aliases, feature flags, user commands and plugins itself.
        let resolved = try await waitForCompletion(command, name: name)
        guard resolved else {
            throw ChatFailure.unavailable("The command is in the provider console. Check its live suggestions before submitting it.")
        }
        if !invocation.arguments.isEmpty {
            _ = try await tmuxCommand(["send-keys", "-t", pane, "-l", "--", " " + invocation.arguments])
            try await Task.sleep(for: .milliseconds(125))
            let cursor = try await verify()
            let screen = try await screen(y: cursor.y)
            guard screen.hasDraft(command + " " + invocation.arguments, provider: record.harness) else {
                throw ChatFailure.unavailable("Review the command and its arguments in the provider console before submitting.")
            }
        }
        try Task.checkCancellation()
        _ = try await tmuxCommand(["send-keys", "-t", pane, "Enter"])
    }

    fileprivate func closeCodexModelPicker() async throws {
        guard record.harness == .codex else { return }
        // Back out only through visible picker steps. Escape on a normal
        // Codex prompt can interrupt work, and a draft must be left alone.
        try await Task.sleep(for: .milliseconds(100))
        var previous: SlashTerminalScreen.CodexPicker?
        for _ in 0..<3 {
            let cursor = try await verify()
            let first = try await screen(y: cursor.y)
            guard let step = first.codexPicker,
                  previous.map({ step.rawValue < $0.rawValue }) ?? true else { return }
            let fresh = try await verify()
            guard fresh == cursor, try await screen(y: fresh.y).rows == first.rows else { return }
            _ = try await tmuxCommand(["send-keys", "-t", pane, "Escape"])
            previous = step
            if step == .model { return }
            try await Task.sleep(for: .milliseconds(110))
        }
    }

    private func waitForCompletion(_ command: String, name: String) async throws -> Bool {
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(100))
            let cursor = try await verify()
            let screen = try await screen(y: cursor.y)
            if screen.hasDraft(command, provider: record.harness),
               screen.selects(name, provider: record.harness) { return true }
        }
        return false
    }

    func hasNoTypedContent(y: Int) async throws -> Bool {
        let line = String(y)
        let styled = try await tmuxCommand(["capture-pane", "-e", "-p", "-t", pane, "-S", line, "-E", line])
        let visible = try await ChatRuntime.command(
            PortfolioRuntime.defaultExecutable(environment: environment),
            ["primitive", "composer-strip-ghost"], environment: environment, input: Data(styled.utf8)
        )
        let content = String(decoding: visible, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return content.isEmpty || content == SlashTerminalScreen.promptMarker(for: record.harness)
    }

    func screen(y: Int) async throws -> SlashTerminalScreen {
        SlashTerminalScreen(try await tmuxCommand(["capture-pane", "-p", "-t", pane]), y: y)
    }

    func tmuxCommand(_ arguments: [String]) async throws -> String {
        String(decoding: try await ChatRuntime.command(tmux, ["-S", socket] + arguments, environment: environment), as: UTF8.self)
    }

    private var changed: ChatFailure {
        .unavailable("The recorded \(record.harness.displayName) terminal changed or is no longer in the foreground. Reopen its command menu.")
    }
}

/// Provider menus use one verified session throughout a read or update.
/// Every new screen and every key still goes through the pane's identity checks.
@MainActor
protocol SlashMenuPane {
    var home: URL { get }
    var pane: String { get }
    var sessionID: String { get }
    func verify(forInput: Bool) async throws -> (x: Int, y: Int)
    func screen(y: Int) async throws -> SlashTerminalScreen
    func hasNoTypedContent(y: Int) async throws -> Bool
    func activate(_ invocation: SlashInvocation) async throws
    func tmuxCommand(_ arguments: [String]) async throws -> String
}

extension PrimarySlashPane: SlashMenuPane {
    var sessionID: String { "tmux:\(record.owner.pid):\(record.owner.started)" }
}

struct SlashTerminalScreen {
    enum CodexPicker: Int {
        case model, effort, advanced
    }

    let rows: [String]
    let cursorRow: Int

    init(_ screen: String, y: Int) {
        rows = screen.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        cursorRow = y
    }

    func isEmptyPrompt(provider: ChatHarness, x: Int) -> Bool {
        guard rows.indices.contains(cursorRow) else { return false }
        let row = rows[cursorRow]
        switch provider {
        case .codex: return x == 2 && row.hasPrefix("›") && (dividedComposer || borderlessCodexComposer)
        case .claude: return x == 2 && row.hasPrefix("❯") && dividedComposer
        case .pi: return x == 0 && row.isEmpty && dividedComposer
        case .cursor: return (x == 0 || x == 2) && (row.hasPrefix("→") || row.isEmpty) && dividedComposer
        }
    }

    func hasDraft(_ text: String, provider: ChatHarness) -> Bool {
        guard rows.indices.contains(cursorRow) else { return false }
        let marker = Self.promptMarker(for: provider)
        let row = rows[cursorRow]
        guard row.hasPrefix(marker) else { return false }
        return row.dropFirst(marker.count).trimmingCharacters(in: .whitespaces) == text
    }

    static func promptMarker(for provider: ChatHarness) -> String {
        switch provider {
        case .codex: "›"
        case .claude: "❯"
        case .cursor: "→"
        case .pi: ""
        }
    }

    func selects(_ name: String, provider: ChatHarness) -> Bool {
        let candidates: ArraySlice<String>
        let marker: String
        let token: String
        switch provider {
        case .codex, .claude:
            candidates = rows.prefix(max(0, cursorRow - 1)).suffix(9)
            marker = provider == .codex ? "›" : "❯"
            token = "/" + name
        case .cursor, .pi:
            candidates = rows.dropFirst(cursorRow + 2).prefix(9)
            marker = "→"
            token = provider == .pi ? name : "/" + name
        }
        return candidates.contains { row in
            guard row.hasPrefix(marker) else { return false }
            return row.dropFirst(marker.count).split(whereSeparator: \.isWhitespace).first == token[...]
        }
    }

    var codexPicker: CodexPicker? {
        guard let footer = rows.lastIndex(where: { !$0.isEmpty }),
              let selected = rows[..<footer].lastIndex(where: {
                  guard $0.hasPrefix("› "), let index = $0.dropFirst(2).split(separator: ".").first else { return false }
                  return Int(index) != nil
              }) else { return nil }
        switch rows[footer] {
        case "enter select · esc back":
            return rows[..<selected].contains("Select Model and Effort") ? .model : nil
        case "enter default · s session · esc back":
            if rows[..<selected].contains("Advanced Reasoning") { return .advanced }
            if rows[..<selected].contains(where: { $0.hasPrefix("Select Reasoning Level for ") }) { return .effort }
            return nil
        default:
            return nil
        }
    }

    private var dividedComposer: Bool {
        // Single-line CLI composers are bracketed by terminal rules at rest.
        guard cursorRow > 0, rows.indices.contains(cursorRow + 1) else { return false }
        return [rows[cursorRow - 1], rows[cursorRow + 1]].allSatisfy {
            $0.count >= 8 && $0.allSatisfy { "─━═╌".contains($0) }
        }
    }

    private var borderlessCodexComposer: Bool {
        guard rows.indices.contains(cursorRow + 1), rows[cursorRow + 1].isEmpty else { return false }
        return rows.dropFirst(cursorRow + 2).prefix(3).contains { $0.contains("? for shortcuts") }
    }
}
