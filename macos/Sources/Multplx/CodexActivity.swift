import Foundation

extension ChatTurnActivity {
    static func codex(_ turn: ChatObject, status: ChatActivityStatus) -> Self? {
        guard let id = turn["id"] as? String else { return nil }
        let started = ChatSessionTelemetry.tokenCount(turn["startedAt"], positive: true).map { Date(timeIntervalSince1970: Double($0)) }
        let state = ChatActivityStatus.provider(turn["status"], fallback: turn["error"] is ChatObject ? .failed : status)
        return Self(id: id, entries: [], status: state, startedAt: started,
                    durationMs: ChatSessionTelemetry.tokenCount(turn["durationMs"]))
    }

    // RPC item lifecycle notifications and both saved history APIs use the same
    // ThreadItem. Some producers only report timing on the containing envelope.
    mutating func codexItem(_ item: ChatObject, envelope: ChatObject, started: Bool = false) -> Bool {
        guard let id = item["id"] as? String, let type = item["type"] as? String else { return false }
        let start = ChatTranscript.date(envelope["startedAtMs"] ?? item["startedAtMs"])
        let end = ChatTranscript.date(envelope["completedAtMs"] ?? item["completedAtMs"])
        let status = ChatActivityStatus.provider(item["status"], fallback: started ? .running : .completed)
        let duration = ChatSessionTelemetry.tokenCount(item["durationMs"])
        var entry: ChatActivityEntry
        switch type {
        case "agentMessage":
            guard item["phase"] as? String == "commentary" else { return false }
            entry = .init(id: id, kind: .commentary, title: "Update", detail: ActivityText.clean(item["text"] as? String),
                          status: status)
        case "reasoning":
            let summary = (item["summary"] as? [String])?.joined(separator: "\n\n")
            guard let text = ActivityText.clean(summary) else {
                if !started, let index = entries.lastIndex(where: { $0.id == id }) {
                    entries[index].status = status
                }
                return true
            }
            entry = .init(id: id, kind: .reasoning, title: "Reasoning summary", detail: text, status: status)
        case "commandExecution":
            let exit = item["exitCode"] as? Int
            entry = .init(id: id, kind: .command, title: exit.map { "Command · exit \($0)" } ?? "Command",
                          detail: ActivityText.clean(item["command"] as? String),
                          output: ActivityText.clean(item["aggregatedOutput"] as? String),
                          status: exit.map { $0 != 0 } == true ? .failed : status)
        case "mcpToolCall", "dynamicToolCall":
            let name = [item["server"] as? String ?? item["namespace"] as? String, item["tool"] as? String]
                .compactMap { $0 }.joined(separator: ".")
            let result = item["result"] as? ChatObject
            let error = item["error"] as? ChatObject
            let failed = error != nil || result?["isError"] as? Bool == true || item["success"] as? Bool == false
            entry = .call(id: id, name: name, arguments: ActivityText.object(item["arguments"]),
                          status: failed ? .failed : status, startedAt: start)
            entry.output = ActivityText.clean(error?["message"] as? String)
                ?? ActivityText.content(result?["content"] ?? item["contentItems"])
        case "functionCallOutput":
            if entries.contains(where: { $0.id == id }) {
                result(id: id, output: ActivityText.content(item["output"]), status: status, at: end)
                return true
            }
            entry = .call(id: id, name: item["name"] as? String ?? "Tool", arguments: [:], status: status, startedAt: start)
            entry.output = ActivityText.content(item["output"])
        case "collabAgentToolCall":
            let receivers = item["receiverThreadIds"] as? [String] ?? []
            let states = item["agentsStates"] as? [String: ChatObject] ?? [:]
            let output = states.keys.sorted().compactMap { key in
                (states[key]?["status"] as? String).map { "\(key) · \($0)" }
            }.joined(separator: "\n")
            entry = .init(id: id, kind: .agent, title: ActivityText.clean(item["tool"] as? String) ?? "Agent",
                          detail: ActivityText.clean(receivers.joined(separator: ", ")),
                          output: ActivityText.clean(output), status: status)
        case "subAgentActivity":
            let action = item["kind"] as? String ?? ""
            entry = .init(id: id, kind: .agent, title: ActivityText.clean("Agent \(action)") ?? "Agent",
                          detail: ActivityText.clean(item["agentPath"] as? String),
                          status: action == "interrupted" ? .interrupted : status)
        case "fileChange":
            let paths = (item["changes"] as? [ChatObject] ?? []).prefix(40).compactMap { $0["path"] as? String }
            entry = .init(id: id, kind: .tool, title: "File changes", detail: ActivityText.clean(paths.joined(separator: "\n")),
                          status: status)
        case "webSearch", "imageView", "imageGeneration", "plan":
            let names = ["webSearch": "Web search", "imageView": "View image", "imageGeneration": "Generate image", "plan": "Plan"]
            let detail = item["query"] as? String ?? item["path"] as? String ?? item["text"] as? String
            entry = .init(id: id, kind: type == "plan" ? .commentary : .tool, title: names[type] ?? type,
                          detail: ActivityText.clean(detail), status: status)
        default:
            return false
        }
        entry.startedAt = start
        entry.durationMs = duration
        add(entry, ended: end)
        return true
    }

    mutating func delta(_ method: String, params: ChatObject) -> Bool {
        guard let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return false }
        let index = entries.lastIndex { $0.id == id }
        if method == "item/reasoning/summaryTextDelta", index == nil {
            add(.init(id: id, kind: .reasoning, title: "Reasoning summary", detail: ActivityText.clean(delta), status: .running))
            return true
        }
        guard let index else { return false }
        guard !entries[index].status.terminal else { return true }
        switch method {
        case "item/commandExecution/outputDelta", "item/fileChange/outputDelta":
            entries[index].output = ActivityText.clean((entries[index].output ?? "") + delta)
        case "item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/plan/delta":
            entries[index].detail = ActivityText.clean((entries[index].detail ?? "") + delta)
        default:
            return false
        }
        return true
    }

    // Current Codex persists the real command under an item event, even
    // when the corresponding response item is only a generic exec wrapper.
    mutating func rolloutEvent(_ event: ChatObject, completed: Bool) {
        guard let row = event["item"] as? ChatObject, let id = row["id"] as? String,
              let type = row["type"] as? String else { return }
        var item: ChatObject = ["id": id, "type": String(type.prefix(1)).lowercased() + type.dropFirst()]
        switch type {
        case "CommandExecution":
            let command = row["command"] as? [String]
            item["command"] = command?.joined(separator: " ") ?? row["command"] as? String
            item["aggregatedOutput"] = row["aggregated_output"]
            item["exitCode"] = row["exit_code"]
        case "Reasoning":
            item["summary"] = row["summary_text"]
        case "CollabAgentToolCall":
            item["tool"] = row["tool"]
            item["receiverThreadIds"] = row["receiver_thread_ids"]
            item["agentsStates"] = row["agents_states"]
        case "SubAgentActivity":
            item["agentPath"] = row["agent_path"]
            item["kind"] = row["kind"]
        case "McpToolCall", "DynamicToolCall":
            for key in ["server", "tool", "arguments", "result", "error", "success"] { item[key] = row[key] }
            item["contentItems"] = row["content_items"]
        case "FileChange": item["changes"] = row["changes"]
        default: return
        }
        item["status"] = row["status"]
        var timing: ChatObject = [:]
        timing["startedAtMs"] = event["started_at_ms"]
        timing["completedAtMs"] = event["completed_at_ms"]
        _ = codexItem(item, envelope: timing, started: !completed)
    }

    mutating func rolloutItem(_ item: ChatObject, fallbackID: String, at time: Date?) {
        let type = item["type"] as? String
        let id = item["call_id"] as? String ?? item["id"] as? String
        switch type {
        case "function_call", "custom_tool_call":
            guard let id, let name = item["name"] as? String, type != "custom_tool_call" || name != "exec" else { return }
            add(.call(id: id, name: name, arguments: ActivityText.object(item["arguments"]), status: .running, startedAt: time))
        case "function_call_output", "custom_tool_call_output":
            guard let id else { return }
            let output = ActivityText.content(item["output"])
            let failed = item["success"] as? Bool == false ||
                output?.range(of: #"(?m)^(?:Process exited with code |Exit code: )[1-9]\d*\b"#, options: .regularExpression) != nil
            result(id: id, output: output, status: failed ? .failed : .completed, at: time)
        case "reasoning":
            let summary = (item["summary"] as? [ChatObject] ?? []).compactMap {
                $0["type"] as? String == "summary_text" ? $0["text"] as? String : nil
            }.joined(separator: "\n\n")
            if let detail = ActivityText.clean(summary) {
                add(.init(id: id ?? fallbackID, kind: .reasoning, title: "Reasoning summary", detail: detail,
                          status: .completed, startedAt: time))
            }
        case "web_search_call":
            let action = item["action"] as? ChatObject
            add(.init(id: id ?? fallbackID, kind: .tool, title: "Web search", detail: ActivityText.clean(action?["query"] as? String),
                      status: .provider(item["status"]), startedAt: time))
        default: break
        }
    }
}
