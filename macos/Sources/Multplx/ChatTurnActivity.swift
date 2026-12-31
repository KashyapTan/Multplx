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
    var action: String?
    var images: [ChatImageItem] = []
}

struct ChatTurnActivity: Identifiable, Equatable {
    let id: String
    var entries: [ChatActivityEntry]
    var status: ChatActivityStatus
    var startedAt: Date?
    var durationMs: Int?
}

extension ChatActivityStatus {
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

    static func elapsed(_ start: Date?, _ end: Date?) -> Int? {
        guard let start, let end, end >= start else { return nil }
        return Int(exactly: (end.timeIntervalSince(start) * 1_000).rounded())
    }
}

extension ChatActivityEntry {
    mutating func update(with next: Self) {
        if status.terminal && next.status == .running { return }
        let start = startedAt ?? next.startedAt
        let previous = self
        self = next
        startedAt = start
        detail = next.detail ?? previous.detail
        output = next.output ?? previous.output
        if next.images.isEmpty { images = previous.images }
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
}
