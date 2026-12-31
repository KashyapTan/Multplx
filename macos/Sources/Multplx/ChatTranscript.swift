import Foundation

struct ChatMessage: Identifiable, Equatable {
    enum Role: Equatable { case user, assistant, recovery, handoff, imageFailure, peer(PeerAttribution) }
    let id: String
    let role: Role
    var text: String
    var attachments: [ChatAttachment] = []
    var sentFileTarget: NativeTarget?
    var chatReferences: [ChatReference] = []
    var images: [ChatImageItem] = []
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
    // Host message IDs are execution:item. Never infer a shared run from
    // proximity, model or text, including in a truncated history.
    fileprivate var executionPrefix: String {
        guard let colon = id.firstIndex(of: ":"), colon != id.startIndex else { return id }
        return String(id[...colon])
    }

    fileprivate func imageItems(for target: NativeTarget) -> [ChatImageItem] {
        var seen = Set<String>()
        return images.compactMap { image in
            guard seen.insert(image.id).inserted else { return nil }
            return ChatImageItem(target: target, image: image)
        }
    }

    func hasSystemMarker(_ prefix: String) -> Bool {
        guard role == "system", id.hasPrefix(prefix), id.utf8.count == prefix.utf8.count + 64 else { return false }
        return id.utf8.suffix(64).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // Only the host's public status and notification records are notices.
    // A routed continuation or tool result stays in the normal activity feed.
    fileprivate var isHandoffNotice: Bool {
        guard role == "system", ["completed", "failed", "sent", "queued"].contains(status) else { return false }
        let prefix = id.hasPrefix("handoff-notice-") ? "handoff-notice-" : "handoff-"
        return hasSystemMarker(prefix)
    }

    // A local image rejection is a host notice about an existing action.
    // Only the exact marker determines the explanation. Never use supplied text.
    fileprivate var imageFailureNotice: String? {
        guard role == "system", status == "failed" else { return nil }
        let fields = id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == 2, !fields[0].isEmpty else { return nil }
        switch fields[1] {
        case "image-format":
            return "Image not shown. The file appears damaged or its contents don’t match the extension. Check the image encoding before sharing it."
        case "image-dimensions":
            return "Image not shown. Resize the PNG to at most 16,384 pixels per side and 40 million pixels total."
        default: return nil
        }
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
            ($0.role == .user || $0.role == .assistant) &&
                (!$0.text.isEmpty || !$0.attachments.isEmpty || !$0.images.isEmpty || $0.localDelivery != nil)
        }.suffix(4))
    }

    // Only the full Chat surface needs a timer before the first provider item.
    static func withPendingWork(_ rows: [ChatMessage], for agent: NativeAgent) -> [ChatMessage] {
        guard agent.isWorking, let last = rows.last, last.role == .user, last.localDelivery == nil,
              !["held", "queued"].contains(last.status), rows.last(where: { $0.activity != nil })?.activity?.status != .running
        else { return rows }
        let start = NativeWorkDetail.date(agent.workLog?[last.id]?.started) ?? last.timestamp
        return rows + [ChatTurnActivity.begin("pending:" + last.id, at: start).row]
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
        var imageRows = [String: [Int]]()
        // Providers without explicit phases can stream several assistant
        // messages. Only fold older text when another answer exists in this run.
        var lastReply = [String: String]()
        for message in agent.messages where message.role == "assistant" && !message.text.isEmpty {
            lastReply[message.executionPrefix] = message.id
        }
        var promptTime: Date?
        var execution: String?
        var latestEnd: Date?
        for message in agent.messages where seen.insert(message.id).inserted {
            let info = agent.workLog?[message.id]
            let run = message.executionPrefix
            let live = run == agent.target.executionID + ":" && agent.isWorking
            if message.role != "user", run.hasPrefix("run-"), run.hasSuffix(":"), execution != run {
                if execution != nil {
                    if let work { rows.append(work.row) }
                    work = nil
                    promptTime = nil
                }
                execution = run
            }
            latestEnd = NativeWorkDetail.date(info?.ended) ?? message.recordedDate
            let start = promptTime ?? NativeWorkDetail.date(info?.started) ?? message.recordedDate
            if let notice = message.imageFailureNotice {
                if let work { rows.append(work.row) }
                work = nil
                rows.append(ChatMessage(id: message.id, role: .imageFailure, text: notice,
                                        timestamp: message.recordedDate, status: message.status))
                continue
            }
            if let peer = message.peerNotice {
                if let work { rows.append(work.row) }
                work = nil
                let text = ActivityText.clean(String(peer.body)) ?? "Message unavailable"
                rows.append(ChatMessage(id: message.id, role: .peer(peer.attribution), text: text,
                                        timestamp: message.recordedDate, status: message.status))
                continue
            }
            let attachments = message.attachments.map(ChatAttachment.init(reference:))
            switch message.role {
            case "user":
                if let work { rows.append(work.row) }
                work = nil
                // Guidance is a visible prompt within the original turn.
                let steer = SteerStatus(rawValue: message.status)
                if steer == nil {
                    group = message.id
                    promptTime = NativeWorkDetail.date(info?.started) ?? message.recordedDate
                    execution = nil
                }
                let inspection = steer == .unconfirmed ? deliveries.first { $0.id == message.id } : nil
                rows.append(ChatMessage(id: message.id, role: .user, text: message.text,
                                        attachments: attachments,
                                        sentFileTarget: message.canPreviewFiles(in: agent) ? agent.target : nil,
                                        chatReferences: agent.references(for: message.id),
                                        model: message.recordedModel,
                                        timestamp: message.recordedDate, status: message.status,
                                        localDelivery: inspection.map { $0.state == .checking ? .checking : .uncertain },
                                        deliveryDetail: inspection?.detail))
            case "assistant":
                let intermediate = info?.name == "commentary" ||
                    (info?.name != "answer" && run.hasPrefix("run-") && run.hasSuffix(":") &&
                     lastReply[run].map { $0 != message.id } == true)
                if intermediate, attachments.isEmpty, message.images.isEmpty,
                   let text = ActivityText.clean(message.text) {
                    var turn = work ?? .begin(message.id, at: start, status: .unknown)
                    turn.add(.init(id: message.id, kind: .commentary, title: "Progress update",
                                   detail: text, status: .completed, startedAt: message.recordedDate))
                    work = turn
                    continue
                }
                if live {
                    work?.status = .running
                } else if run == agent.target.executionID + ":" && agent.state == "failed" {
                    work?.finish(.failed, at: latestEnd)
                } else if run == agent.target.executionID + ":" && agent.state == "interrupted" {
                    work?.finish(.interrupted, at: latestEnd)
                } else {
                    work?.finish(.completed, at: latestEnd)
                }
                if !message.images.isEmpty {
                    imageRows[message.executionPrefix, default: []].append(rows.count)
                }
                rows.append(ChatMessage(id: message.id, role: .assistant, text: message.text,
                                        attachments: attachments, images: message.imageItems(for: agent.target),
                                        model: message.recordedModel,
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
                let images = message.imageItems(for: agent.target)
                guard let detail = ActivityText.clean(message.text) ?? (images.isEmpty ? nil : "Image output") else { continue }
                var step = work ?? ChatTurnActivity.begin(message.id, at: start, status: .unknown)
                if let info, let name = info.name, let action = ChatWorkAction.presentation(name),
                   message.id.contains(":work:") {
                    step.add(.init(id: message.id, kind: name == "reasoning" ? .reasoning : .tool,
                                   title: action.title, detail: ActivityText.clean(info.output),
                                   status: .completed, startedAt: message.recordedDate, action: name))
                    work = step
                    continue
                }
                if var tool = message.toolActivity(step: step.entries.count + 1) {
                    if let info, let name = info.name, let action = ChatWorkAction.presentation(name) {
                        tool.title = action.title
                        if message.status == "uncertain" { tool.title += " · Outcome unknown" }
                        if message.status == "declined" { tool.title += " · Declined" }
                        tool.action = name
                        tool.startedAt = NativeWorkDetail.date(info.started) ?? message.recordedDate
                        tool.durationMs = ActivityText.elapsed(tool.startedAt, NativeWorkDetail.date(info.ended))
                        tool.detail = ActivityText.clean(info.input)
                        if let output = ActivityText.clean(info.output) {
                            if message.status == "uncertain" || message.status == "declined" ||
                                message.text.contains("unavailable") || message.text.contains("could not be displayed") {
                                tool.output = [output, tool.output].compactMap { $0 }.joined(separator: "\n")
                            } else {
                                tool.output = output
                            }
                        } else if message.status == "completed", !message.text.contains(" · ") {
                            tool.output = nil
                        }
                        if live && message.status == "sent" { tool.status = .running }
                    }
                    tool.images = images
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
                step.add(.init(id: message.id, kind: .tool, title: "Activity", detail: detail,
                               status: status, images: images))
                work = step
            default: continue
            }
        }
        if var work {
            switch agent.state {
            case "busy", "starting": work.status = .running
            case "blocked": work.status = .waiting
            case "failed": work.finish(.failed, at: latestEnd)
            case "interrupted": work.finish(.interrupted, at: latestEnd)
            case "idle", "completed": work.finish(.completed, at: latestEnd)
            default: break
            }
            rows.append(work.row)
        }
        if !imageRows.isEmpty { collectImages(imageRows, in: &rows) }
        // Never deduplicate by text. Repeated intentional sends can be identical.
        let localIDs = Set(deliveries.map(\.id))
        for item in agent.queue {
            guard let id = item.clientMessageID, !localIDs.contains(id), seen.insert(id).inserted else { continue }
            rows.append(ChatMessage(id: id, role: .user, text: item.text,
                                    attachments: item.attachments.map(ChatAttachment.init(reference:)),
                                    chatReferences: agent.references(for: id), status: item.held ? "held" : "queued"))
        }
        for delivery in deliveries where seen.insert(delivery.id).inserted {
            rows.append(delivery.row(in: agent))
        }
        if let pending, !seen.contains(pending.id) { rows.append(pending) }
        return rows
    }

    // Several public image returns can belong to one execution. Keep the
    // final reply addressable by Inbox, and retain independent text, source,
    // activity and notices. Only redundant, empty image rows disappear.
    private static func collectImages(_ groups: [String: [Int]], in rows: inout [ChatMessage]) {
        var folded = Set<String>()
        for indices in groups.values where indices.count > 1 {
            guard let last = indices.last else { continue }
            var seen = Set<String>()
            var images = [ChatImageItem]()
            for index in indices {
                for image in rows[index].images where seen.insert(image.id).inserted {
                    images.append(image)
                }
                guard index != last else { continue }
                rows[index].images = []
                let row = rows[index]
                if row.text.isEmpty && row.attachments.isEmpty && row.activity == nil && !row.needsAttention {
                    folded.insert(row.id)
                }
            }
            rows[last].images = images
        }
        if !folded.isEmpty { rows.removeAll { folded.contains($0.id) } }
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
        // Host omission markers describe the display result, separately
        // from whether the action completed. Still require a known label.
        let separator = " · "
        let omission = ["Image unavailable", "Some images unavailable"].first {
            status == "completed" && text.hasSuffix(separator + $0)
        }
        let partial = text == "Integration tool · Some result content could not be displayed"
        let base = omission.map { String(text.dropLast(separator.count + $0.count)) }
            ?? (partial ? "Integration tool" : text)
        let prefix = "Command · exit "
        let code = base.hasPrefix(prefix) ? Int32(base.dropFirst(prefix.count)) : nil
        let known = labels.contains(base)
        let label = skillRead ?? (code != nil ? "Command" : known ? base : "Tool call")
        let imageNotice = known || code != nil ? omission : nil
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
                } else if !images.isEmpty {
                    details.append("The provider returned image output.")
                } else if code == nil && imageNotice == nil && !partial {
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
        if let imageNotice {
            details.append("\(imageNotice). Ask the agent for a smaller size or a different format.")
        } else if partial {
            details.append("Some result content could not be displayed. Ask the agent for a smaller selection.")
        }
        return ChatActivityEntry(id: id, kind: .tool, title: title,
                                 output: details.joined(separator: "\n"), status: state)
    }
}
