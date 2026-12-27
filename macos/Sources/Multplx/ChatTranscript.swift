import Foundation

struct ChatMessage: Identifiable, Equatable {
    enum Role { case user, assistant, recovery, handoff }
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
    var localDelivery: ChatDeliveryState?
    var deliveryDetail: String?
}

extension NativeMessage {
    // Only the host's public status and notification records are notices.
    // A routed continuation or tool result stays in the normal activity feed.
    fileprivate var isHandoffNotice: Bool {
        guard role == "system", ["completed", "failed", "sent", "queued"].contains(status) else { return false }
        let prefix = id.hasPrefix("handoff-notice-") ? "handoff-notice-" : "handoff-"
        guard id.hasPrefix(prefix), id.utf8.count == prefix.utf8.count + 64 else { return false }
        return id.utf8.suffix(64).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // A verified child command denial is recorded on its parent. Only the
    // host marker qualifies. Ordinary interrupted tools remain in Activity.
    fileprivate var isCommandDenial: Bool {
        guard role == "system", status == "interrupted" else { return false }
        let fields = id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        return fields.count == 2 && fields[1] == "denied"
            && !fields[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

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
            $0.role != .recovery && $0.role != .handoff &&
                (!$0.text.isEmpty || !$0.attachments.isEmpty || $0.localDelivery != nil)
        }.suffix(4))
    }

    static func isOperational(_ text: String) -> Bool {
        text.hasPrefix("\u{2063}MULTPLX_OP:") || text.hasPrefix("[mx-from-")
    }

    /// Render only the host's public rows. Group related system steps between
    /// user turns without promoting a single failed step into a failed turn.
    static func rows(for agent: NativeAgent, pending: ChatMessage? = nil,
                     deliveries: [ChatDelivery] = []) -> [ChatMessage] {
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
                // Guidance is a visible prompt within the original turn.
                let steer = SteerStatus(rawValue: message.status)
                if steer == nil { group = message.id }
                let inspection = steer == .unconfirmed ? deliveries.first { $0.id == message.id } : nil
                rows.append(ChatMessage(id: message.id, role: .user, text: message.text,
                                        attachments: attachments, model: message.recordedModel,
                                        timestamp: message.recordedDate, status: message.status,
                                        localDelivery: inspection.map { $0.state == .checking ? .checking : .uncertain },
                                        deliveryDetail: inspection?.detail))
            case "assistant":
                rows.append(ChatMessage(id: message.id, role: .assistant, text: message.text,
                                        attachments: attachments, model: message.recordedModel,
                                        timestamp: message.recordedDate, activity: work, turnID: group,
                                        status: message.status))
                work = nil
            case "system" where message.isHandoffNotice:
                guard let text = ActivityText.clean(message.text) else { continue }
                if let work { rows.append(work.row) }
                work = nil
                rows.append(ChatMessage(id: message.id, role: .handoff, text: text, timestamp: message.recordedDate,
                                        status: message.status))
            case "system" where message.isCommandDenial || message.status == "held" ||
                (message.status == "uncertain" && !message.id.contains(":tool:")):
                // Keep recovery notices visible by default, separate from
                // normal tool activity and never as a replayable user row.
                if let work { rows.append(work.row) }
                work = nil
                rows.append(ChatMessage(id: message.id, role: .recovery, text: message.text, status: message.status))
            case "system":
                guard let detail = ActivityText.clean(message.text) else { continue }
                var step = work ?? ChatTurnActivity.begin(message.id, at: nil, status: .unknown)
                if let tool = message.toolActivity(step: step.entries.count + 1) {
                    step.add(tool)
                    work = step
                    continue
                }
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
        let localIDs = Set(deliveries.map(\.id))
        for item in agent.queue {
            guard let id = item.clientMessageID, !localIDs.contains(id), seen.insert(id).inserted else { continue }
            rows.append(ChatMessage(id: id, role: .user, text: item.text,
                                    attachments: item.attachments.map(ChatAttachment.init(reference:)),
                                    status: item.held ? "held" : "queued"))
        }
        for delivery in deliveries where seen.insert(delivery.id).inserted {
            rows.append(delivery.row(in: agent))
        }
        if let pending, !seen.contains(pending.id) { rows.append(pending) }
        return rows
    }
}

extension NativeMessage {
    var skillRead: String? {
        guard role == "system", id.contains(":tool:skill-read:") else { return nil }
        for label in ["Selected skill read", "Automatic skill read", "Skill read"] {
            if text == label { return label }
            let prefix = label + " · "
            guard text.hasPrefix(prefix) else { continue }
            let name = text.dropFirst(prefix.count)
            guard (1...128).contains(name.utf8.count), ActivityText.clean(text) == text,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }) else { return label }
            return text
        }
        return nil
    }

    /// Tool details stay in the expanded body. Never echo a provider title,
    /// tool id, argument, URL or result from an unrecognized record.
    func toolActivity(step: Int) -> ChatActivityEntry? {
        guard role == "system", id.contains(":tool:") else { return nil }
        let labels = ["Command", "File change", "File read", "File search", "Search",
                      "File move", "File deletion", "Web search", "Image generation",
                      "Integration tool", "Workspace tool", "Tool call", "Skill invocation"]
        let prefix = "Command · exit "
        let code = text.hasPrefix(prefix) ? Int32(text.dropFirst(prefix.count)) : nil
        let label = skillRead ?? (code != nil ? "Command" : labels.contains(text) ? text : "Tool call")
        var title = "\(step). \(label)"
        var state = ChatActivityStatus.unknown
        var details = [String]()
        if let recordedDate {
            details.append("Recorded \(recordedDate.formatted(date: .abbreviated, time: .standard))")
        }
        if text == "Tool ended" && status != "uncertain" {
            // Older hosts marked every ended tool completed, even after an error.
            title += " · Ended"
            details.append("The tool type and outcome weren’t recorded.")
        } else {
            if let code { details.append("Exit code \(code)") }
            switch status {
            case "failed":
                state = .failed
                if skillRead != nil {
                    details.append("Couldn’t load the skill. Check its current version and agent access in Tools.")
                } else if code == nil {
                    details.append("The provider reported a failure. No error details were saved.")
                }
            case "completed":
                state = .completed
                title += " · Completed"
                if skillRead != nil {
                    details.append("Multplx supplied instructions to the agent. Helper runs are reported separately.")
                } else if code == nil {
                    details.append("The provider reported completion. No output was saved.")
                }
            case "declined":
                title += " · Declined"
                details.append("The provider reported that this action was declined.")
            case "cancelled", "interrupted":
                state = .interrupted
                details.append("The action stopped before completion.")
            case "sent":
                title += " · Started"
                details.append("No final outcome has been recorded.")
            case "uncertain":
                title += " · Outcome unknown"
                details.append("The action may have taken effect. Review any changes before repeating it.")
            default:
                details.append("No outcome was recorded for this tool.")
            }
        }
        return ChatActivityEntry(id: id, kind: .tool, title: title,
                                 output: details.joined(separator: "\n"), status: state)
    }
}
