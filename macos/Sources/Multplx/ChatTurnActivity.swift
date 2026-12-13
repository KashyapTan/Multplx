import Foundation

enum ChatActivityStatus: Equatable {
    case running, waiting, completed, failed, interrupted, unknown
}

/// A projection of provider-reported work. Never store raw provider objects here.
struct ChatActivityEntry: Identifiable, Equatable {
    enum Kind: Equatable { case command, tool, agent, commentary, reasoning }

    let id: String
    let kind: Kind
    var title: String
    var detail: String?
    var output: String?
    var status: ChatActivityStatus
    var startedAt: Date?
    var durationMs: Int?
}

struct ChatTurnActivity: Identifiable, Equatable {
    let id: String
    var entries: [ChatActivityEntry]
    var status: ChatActivityStatus
    var startedAt: Date?
    var durationMs: Int?
}

extension ChatActivityStatus {
    static func provider(_ raw: Any?, fallback: Self = .unknown) -> Self {
        switch raw as? String {
        case "running", "started", "in_progress", "inProgress": .running
        case "completed", "success", "stop", "end_turn", "finished": .completed
        case "failed", "error", "declined", "denied": .failed
        case "interrupted", "aborted", "cancelled", "canceled": .interrupted
        default: fallback
        }
    }

    var terminal: Bool { self != .running && self != .waiting && self != .unknown }
}

enum ActivityText {
    // Don't serialize arbitrary arguments, structured results, environments or
    // hidden reasoning. Only explicitly selected, bounded text reaches Chat.
    private static let protected = try? NSRegularExpression(pattern:
        #"(?i)(?:\b(?:[\w-]*(?:authorization|cookie|password|passwd|secret|token|api[_-]?key|private[_-]?key|access[_-]?key)[\w-]*)["']?(?:\s*[:=]|\s+["']?[^\s]+)|\bbearer\s|://[^/\s]+:[^/\s]+@|\b(?:sk-|gh[pousr]_|github_pat_|xox[baprs]-|AKIA)[\w-]{8,}|-----BEGIN [^\n]*PRIVATE KEY|data:[^;]+;base64,|encrypted_content|<think(?:ing)?>|<environment_context>|# AGENTS.md instructions|MULTPLX_OP:|\[mx-from-)"#)

    static func clean(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        if value.hasPrefix("[Sensitive content hidden]") { return "[Sensitive content hidden]" }
        let prefix = String(decoding: value.utf8.prefix(8_192), as: UTF8.self)
        guard let protected else { return "[Sensitive content hidden]" }
        if protected.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) != nil {
            return "[Sensitive content hidden]"
        }
        return value.utf8.count > 8_192 ? prefix + "\n…" : prefix
    }

    static func content(_ value: Any?) -> String? {
        if let text = value as? String { return clean(text) }
        guard let blocks = value as? [ChatObject] else { return nil }
        return clean(blocks.prefix(16).compactMap { block -> String? in
            guard let type = block["type"] as? String, ["text", "input_text", "output_text", "inputText"].contains(type)
            else { return nil }
            return clean(block["text"] as? String)
        }.joined(separator: "\n"))
    }

    static func object(_ value: Any?) -> ChatObject {
        if let object = value as? ChatObject { return object }
        guard let text = value as? String, text.utf8.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? ChatObject else { return [:] }
        return object
    }

    static func elapsed(_ start: Date?, _ end: Date?) -> Int? {
        guard let start, let end, end >= start else { return nil }
        return Int(exactly: (end.timeIntervalSince(start) * 1_000).rounded())
    }
}

extension ChatActivityEntry {
    static func call(id: String, name: String, arguments: ChatObject, status: ChatActivityStatus,
                     startedAt: Date?) -> Self {
        let command = arguments["command"] as? String ?? arguments["cmd"] as? String
            ?? (arguments["command"] as? [String])?.joined(separator: " ")
        let tool = name.split(separator: ".").last?.lowercased() ?? ""
        let kind: Kind
        if ["bash", "shell", "exec_command", "shell_command", "run_terminal_cmd", "commandexecution"].contains(tool) {
            kind = .command
        } else if ["agent", "task", "subagent", "spawn_agent", "spawnagent", "wait_agent", "send_message",
                   "resume_agent", "close_agent", "list_agents", "interrupt_agent", "followup_task"].contains(tool) {
            kind = .agent
        } else {
            kind = .tool
        }
        let keys = kind == .agent ? ["agent_name", "agent", "subagent_type", "task_name", "description", "target"]
            : ["path", "file_path", "filePath", "query", "pattern", "description"]
        let detail = kind == .command ? command : keys.compactMap { arguments[$0] as? String }.first
        return Self(id: id, kind: kind, title: ActivityText.clean(name) ?? "Tool",
                    detail: ActivityText.clean(detail), status: status, startedAt: startedAt)
    }

    mutating func update(with next: Self) {
        if status.terminal && next.status == .running { return }
        let start = startedAt ?? next.startedAt
        let previous = self
        self = next
        startedAt = start
        detail = next.detail ?? previous.detail
        output = next.output ?? previous.output
        durationMs = next.durationMs ?? previous.durationMs
        if next.status == .unknown { status = previous.status }
    }
}

extension ChatTurnActivity {
    static func begin(_ id: String, at date: Date?, status: ChatActivityStatus = .running) -> Self {
        Self(id: id, entries: [], status: status, startedAt: date)
    }

    mutating func add(_ entry: ChatActivityEntry, ended: Date? = nil) {
        let index = entries.lastIndex { $0.id == entry.id }
        if let index {
            entries[index].update(with: entry)
        } else {
            entries.append(entry)
        }
        let position = index ?? entries.count - 1
        if entries[position].durationMs == nil, let elapsed = ActivityText.elapsed(entries[position].startedAt, ended) {
            entries[position].durationMs = elapsed
        }
    }

    mutating func finish(_ state: ChatActivityStatus, at date: Date?, duration: Int? = nil) {
        status = state
        durationMs = duration ?? ActivityText.elapsed(startedAt, date) ?? durationMs
        for index in entries.indices where entries[index].status == .running {
            entries[index].status = state == .completed ? .unknown : state
        }
    }

    mutating func result(id: String, output: String?, status: ChatActivityStatus, at date: Date?, duration: Int? = nil) {
        guard let index = entries.lastIndex(where: { $0.id == id }) else { return }
        entries[index].output = ActivityText.clean(output) ?? entries[index].output
        entries[index].status = status
        entries[index].durationMs = duration ?? ActivityText.elapsed(entries[index].startedAt, date) ?? entries[index].durationMs
    }

    var row: ChatMessage {
        ChatMessage(id: "activity:\(id)", role: .assistant, text: "", timestamp: startedAt, activity: self, turnID: id)
    }

    // Keep the original assistant item IDs for history metadata, replay and
    // scroll anchors. A work-only turn has a stable row even without an answer.
    static func project(_ rows: [ChatMessage]) -> [ChatMessage] {
        var work = [String: Self]()
        var answers = [String: String]()
        for row in rows where row.role == .assistant {
            if let activity = row.activity {
                work[activity.id] = activity
            } else if let id = row.turnID {
                answers[id] = row.id
            }
        }
        guard !work.isEmpty else { return rows }
        return rows.compactMap { row in
            guard let id = row.turnID, let activity = work[id] else { return row }
            if row.activity != nil {
                guard answers[id] == nil, !activity.entries.isEmpty || [.failed, .interrupted].contains(activity.status) else { return nil }
                return row
            }
            var message = row
            if answers[id] == row.id, !activity.entries.isEmpty || [.failed, .interrupted].contains(activity.status) {
                message.activity = activity
            }
            return message
        }
    }
}
