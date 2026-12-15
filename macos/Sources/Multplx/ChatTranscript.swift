import Foundation

struct ChatMessage: Identifiable, Equatable {
    enum Role { case user, assistant, recovery }
    let id: String
    let role: Role
    var text: String
    var attachments: [ChatAttachment] = []
    var model: String?
    var timestamp: Date?
    var hasUnrestorableInput = false
    var activity: ChatTurnActivity?
    var turnID: String?
    var status: String?
}

extension NativeMessage {
    // The current agent can have a different model from the one that wrote
    // the message. Historical rows without provenance stay unattributed.
    var recordedModel: String? {
        guard let value = actualModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    var recordedDate: Date? {
        guard let timestampMs, timestampMs > 0, timestampMs < 253_402_300_800_000 else { return nil }
        return Date(timeIntervalSince1970: Double(timestampMs) / 1_000)
    }
}

enum ChatTranscript {
    /// Preserve host sequence, including identical repeated requests. Tool
    /// activity and recovery notices remain in the full scoped conversation.
    static func recent(_ messages: [ChatMessage]) -> [ChatMessage] {
        Array(messages.lazy.filter {
            $0.role != .recovery && (!$0.text.isEmpty || !$0.attachments.isEmpty)
        }.suffix(4))
    }

    static func isOperational(_ text: String) -> Bool {
        text.hasPrefix("\u{2063}MULTPLX_OP:") || text.hasPrefix("[mx-from-")
    }

    /// Render only the host's public rows. Group related system steps between
    /// user turns without promoting a single failed step into a failed turn.
    static func rows(for agent: NativeAgent, pending: ChatMessage? = nil) -> [ChatMessage] {
        var rows = [ChatMessage]()
        var work: ChatTurnActivity?
        var seen = Set<String>()
        var group = "initial"
        for message in agent.messages where seen.insert(message.id).inserted {
            let attachments = message.attachments.map(ChatAttachment.init(reference:))
            switch message.role {
            case "user":
                if let work { rows.append(work.row) }
                work = nil
                group = message.id
                rows.append(ChatMessage(id: message.id, role: .user, text: message.text,
                                        attachments: attachments, model: message.recordedModel,
                                        timestamp: message.recordedDate, status: message.status))
            case "assistant":
                rows.append(ChatMessage(id: message.id, role: .assistant, text: message.text,
                                        attachments: attachments, model: message.recordedModel,
                                        timestamp: message.recordedDate, activity: work, turnID: group,
                                        status: message.status))
                work = nil
            case "system" where ["uncertain", "held"].contains(message.status):
                // Keep recovery notices visible by default, separate from
                // normal tool activity and never as a replayable user row.
                if let work { rows.append(work.row) }
                work = nil
                rows.append(ChatMessage(id: message.id, role: .recovery, text: message.text, status: message.status))
            case "system":
                guard let detail = ActivityText.clean(message.text) else { continue }
                var step = work ?? ChatTurnActivity.begin(message.id, at: nil, status: .unknown)
                let status: ChatActivityStatus
                switch message.status {
                case "completed": status = .completed
                case "failed": status = .failed
                case "interrupted": status = .interrupted
                case "running": status = .running
                default: status = .unknown
                }
                step.add(.init(id: message.id, kind: .tool, title: "Activity", detail: detail, status: status))
                work = step
            default: continue
            }
        }
        if var work {
            switch agent.state {
            case "busy", "starting": work.status = .running
            case "blocked": work.status = .waiting
            case "failed": work.status = .failed
            case "interrupted": work.status = .interrupted
            default: break
            }
            rows.append(work.row)
        }
        // Never deduplicate by text. Repeated intentional sends can be identical.
        if let pending, !seen.contains(pending.id) { rows.append(pending) }
        return rows
    }
}
