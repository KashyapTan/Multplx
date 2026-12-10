import Foundation
import SwiftTerm

/// Observes Codex's display-only completion list in a throwaway terminal. Its
/// results can suggest CLI commands, but never authorize input to a live session.
@MainActor
enum CodexTUIInventory {
    private struct Executable: Hashable {
        let path: String
        let inode: UInt64
        let size: UInt64
        let modified: Date

        init?(_ url: URL) {
            let canonical = url.resolvingSymlinksInPath().path
            guard FileManager.default.isExecutableFile(atPath: canonical),
                  let info = try? FileManager.default.attributesOfItem(atPath: canonical),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let inode = (info[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (info[.size] as? NSNumber)?.uint64Value,
                  let modified = info[.modificationDate] as? Date else { return nil }
            path = canonical
            self.inode = inode
            self.size = size
            self.modified = modified
        }
    }

    struct Menu {
        let selected: String
        let commands: [SlashSuggestion]

        init?(_ snapshot: TerminalContentSnapshot) {
            guard snapshot.cursorColumn == 3,
                  let cursor = snapshot.rows.firstIndex(where: { $0.absoluteRow == snapshot.cursorRow }),
                  snapshot.rows[cursor].text.trimmingCharacters(in: .whitespaces) == "› /" else { return nil }
            var entries: [SlashSuggestion] = []
            var marked: String?
            let above = snapshot.rows[..<cursor].reversed().drop(while: {
                $0.text.trimmingCharacters(in: .whitespaces).isEmpty
            })
            for row in above.prefix(12) {
                let line = row.text.trimmingCharacters(in: .whitespaces)
                let selected = line.hasPrefix("› ")
                let content = selected ? String(line.dropFirst(2)) : line
                let parts = content.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard let first = parts.first, first.hasPrefix("/"),
                      let invocation = try? SlashInvocation(String(first)), !invocation.isBrowser else { break }
                if selected {
                    let commandCells = row.cells.prefix(first.count + 2)
                    let inverse = commandCells.contains { $0.attribute.style.contains(.inverse) }
                    let background = commandCells.first?.attribute.bg ?? .defaultColor
                    let colored = background != .defaultColor && commandCells.allSatisfy { $0.attribute.bg == background }
                    guard marked == nil, inverse || colored else { return nil }
                    marked = invocation.name
                }
                entries.append(SlashSuggestion(name: invocation.name, detail: parts.count == 2 ? String(parts[1]) : nil))
            }
            guard let marked, !entries.isEmpty else { return nil }
            selected = marked
            commands = entries.reversed()
        }
    }

    private struct Cached {
        let expires: Date
        let task: Task<[SlashSuggestion], Never>
    }

    private static var cache: [Executable: Cached] = [:]

    static func commands(executable url: URL) async -> [SlashSuggestion] {
        guard !Task.isCancelled, let executable = Executable(url) else { return [] }
        let now = Date()
        if let cached = cache[executable], cached.expires > now { return await cached.task.value }
        cache = cache.filter { $0.value.expires > now }
        if cache.count >= 4, let oldest = cache.min(by: { $0.value.expires < $1.value.expires })?.key {
            cache.removeValue(forKey: oldest)
        }
        let task = Task { (try? await probe(executable)) ?? [] }
        cache[executable] = Cached(expires: now.addingTimeInterval(600), task: task)
        return await task.value
    }

    private static func probe(_ executable: Executable) async throws -> [SlashSuggestion] {
        let files = FileManager.default
        let temporary = files.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mx-codex-inventory-\(UUID())", isDirectory: true)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: temporary) }
        let root = try ChatRuntime.canonicalSlashHome(temporary)
        let work = root.appendingPathComponent("work", isDirectory: true)
        let codex = root.appendingPathComponent("codex", isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        try files.createDirectory(at: codex, withIntermediateDirectories: false)
        let config = """
        model_provider = "multplx_inventory"
        cli_auth_credentials_store = "file"
        check_for_update_on_startup = false
        sandbox_mode = "read-only"
        [features]
        daemon_auto_start = false
        plugins = false
        [model_providers.multplx_inventory]
        name = "Multplx inventory"
        base_url = "http://127.0.0.1:1/v1"
        wire_api = "responses"
        requires_openai_auth = false
        [projects.\(String(reflecting: work.path))]
        trust_level = "trusted"
        """
        try config.write(to: codex.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        let policy = """
        (version 1)
        (allow default)
        (deny network*)
        (deny file-write*)
        (allow file-write* (subpath (param "PROBE_ROOT")))
        (allow file-write-data (literal "/dev/null") (regex #"^/dev/ttys[0-9]+$"))
        """
        var options = TerminalOptions.default
        options.cols = 120
        options.rows = 36
        options.scrollback = 0
        let terminal = HeadlessTerminal(queue: .main, options: options, onEnd: { _ in })
        try terminal.process.startProcessChecked(executable: "/usr/bin/sandbox-exec",
            args: ["-D", "PROBE_ROOT=" + root.path, "-p", policy, executable.path],
            environment: ["HOME=" + root.path, "CODEX_HOME=" + codex.path, "XDG_CONFIG_HOME=" + root.path,
                          "TMPDIR=" + root.path, "PATH=/usr/bin:/bin", "TERM=xterm-256color", "LC_ALL=en_US.UTF-8"],
            currentDirectory: work.path).get()
        defer { terminal.process.terminate() }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(6))
        let started = try await observe(terminal, until: clock.now.advanced(by: .seconds(3))) { snapshot -> Bool? in
            guard let cursor = snapshot.rows.firstIndex(where: { $0.absoluteRow == snapshot.cursorRow }),
                  snapshot.rows.prefix(cursor).contains(where: { $0.text.contains("OpenAI Codex") }),
                  snapshot.rows.prefix(cursor).contains(where: {
                      let row = $0.text.trimmingCharacters(in: .whitespaces)
                      return row == "~/work" || row == work.path
                  }) else { return nil }
            let screen = SlashTerminalScreen(snapshot.rows.map(\.text).joined(separator: "\n"), y: cursor)
            return screen.isEmptyPrompt(provider: .codex, x: snapshot.cursorColumn) ? true : nil
        }
        guard started == true else { return [] }
        terminal.send("/")

        guard var menu = try await observe(terminal, until: clock.now.advanced(by: .milliseconds(700)), Menu.init) else { return [] }
        let initial = menu.selected
        var seen = Set<String>()
        var commands: [SlashSuggestion] = []
        for _ in 0..<100 {
            commands += menu.commands.filter { seen.insert($0.name).inserted }
            guard clock.now < deadline else { break }
            let previous = menu.selected
            let applicationCursor = terminal.terminalInputStateSnapshot().applicationCursor
            terminal.send(applicationCursor ? "\u{1b}OB" : "\u{1b}[B")
            let next: Menu? = try await observe(terminal, until: min(deadline, clock.now.advanced(by: .milliseconds(200)))) {
                guard let next = Menu($0), next.selected != previous else { return nil }
                return next
            }
            guard let next, next.selected != initial else { break }
            menu = next
        }
        return commands
    }

    private static func observe<Value>(_ terminal: HeadlessTerminal, until deadline: ContinuousClock.Instant,
                                       _ read: (TerminalContentSnapshot) -> Value?) async throws -> Value? {
        while terminal.process.running, ContinuousClock.now < deadline {
            let snapshot = terminal.terminalContentSnapshot(region: .viewport)
            if let value = read(snapshot) { return value }
            try await Task.sleep(for: .milliseconds(12))
        }
        return nil
    }
}
