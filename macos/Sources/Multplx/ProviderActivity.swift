import Darwin
import Foundation

/// One selected terminal session. Discovery is deliberately independent of
/// provider history indexes, recency, the active project and terminal contents.
struct ProviderActivitySource: Equatable {
    let provider: ChatHarness
    let session: String
    let url: URL
    let generation: String
    var leaf: String? = nil

    private struct Binding: Decodable {
        let schema: String
        let owner: PrimarySlashPane.Record.Owner
        let provider: ChatHarness
        let home: String
        let sessionID: String
        let transcriptPath: String?
    }

    static func hook(_ provider: ChatHarness, home: URL) -> Self? {
        guard provider == .cursor || provider == .claude,
              let home = try? ChatRuntime.canonicalSlashHome(home),
              let route = try? PrimarySlashPane.readRecord(home: home), route.harness == provider else { return nil }
        let state = home.appendingPathComponent("state")
        guard let data = ChatRuntime.readRegular(state.appendingPathComponent(".chat-activity-\(provider.rawValue).json"), limit: 8192),
              let receipt = try? JSONDecoder().decode(Binding.self, from: data),
              receipt.schema == "mx-chat-activity.v1", receipt.home == home.path, receipt.provider == provider,
              receipt.owner == route.owner,
              receipt.sessionID.range(of: #"^[a-zA-Z0-9_-]{1,128}$"#, options: .regularExpression) != nil else { return nil }
        let url: URL
        if provider == .cursor {
            url = state.appendingPathComponent(".chat-cursor-\(receipt.sessionID).jsonl")
        } else {
            guard let path = receipt.transcriptPath, path.hasPrefix("/"),
                  URL(fileURLWithPath: path).lastPathComponent == "\(receipt.sessionID).jsonl" else { return nil }
            url = URL(fileURLWithPath: path)
        }
        return Self(provider: provider, session: receipt.sessionID, url: url,
                    generation: "\(route.owner.pid):\(route.owner.started)")
    }

    /// Explicit per-call measurements. Never infer context size, aggregate a partial
    /// history or present a local model price calculation as a billing receipt.
    struct Usage: Equatable {
        let input: Int?
        let output: Int?
        let total: Int?

        init?(_ usage: ChatObject?) {
            guard let usage else { return nil }
            input = ChatSessionTelemetry.tokenCount(usage["input_tokens"] ?? usage["input"])
            output = ChatSessionTelemetry.tokenCount(usage["output_tokens"] ?? usage["output"])
            total = ChatSessionTelemetry.tokenCount(usage["totalTokens"])
            if input == nil && output == nil && total == nil { return nil }
        }
    }

    struct Snapshot {
        let source: ProviderActivitySource
        let stamp: String
        let messages: [ChatMessage]
        var usage: Usage? = nil
    }

    private var stamp: String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              provider != .cursor || (info.st_mode & 0o077 == 0 && info.st_nlink == 1) else { return nil }
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
    }

    func read(previous: Snapshot?) -> Snapshot? {
        guard let stamp else { return nil }
        if previous?.source == self, previous?.stamp == stamp { return previous }
        if provider == .pi {
            guard let prefix = ChatRuntime.readRegular(url, limit: 32768, head: true),
                  let first = prefix.split(separator: 10).first,
                  let header = try? JSONSerialization.jsonObject(with: Data(first)) as? ChatObject,
                  header["type"] as? String == "session", header["id"] as? String == session else { return nil }
        }
        // Bound replays and skip partial JSONL records during concurrent writes.
        let limit = 8 * 1024 * 1024
        guard let data = ChatRuntime.readRegular(url, limit: limit, tail: true), self.stamp == stamp else {
            return previous?.source == self ? previous : nil
        }
        let offset = data.count == limit ? data.firstIndex(of: 10).map { $0 + 1 } ?? data.endIndex : 0
        var lines = data[offset...].split(separator: 10, omittingEmptySubsequences: false)
        if !lines.isEmpty { lines.removeLast() }
        let records = lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? ChatObject }
        let timeline = timeline(records)
        return Snapshot(source: self, stamp: stamp, messages: timeline.messages, usage: timeline.usage)
    }

    func messages(_ records: [ChatObject]) -> [ChatMessage] { timeline(records).messages }

    private func timeline(_ records: [ChatObject]) -> ProviderActivityTimeline {
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso = ISO8601DateFormatter()
        var timeline = ProviderActivityTimeline()
        switch provider {
        case .claude:
            for row in records where row["sessionId"] as? String == session {
                guard row["isSidechain"] as? Bool != true, row["isMeta"] as? Bool != true,
                      ["assistant", "user"].contains(row["type"] as? String ?? ""),
                      let id = row["uuid"] as? String, let message = row["message"] as? ChatObject else { continue }
                let date = (row["timestamp"] as? String).flatMap { precise.date(from: $0) ?? iso.date(from: $0) }
                timeline.message(message, id: id, date: date)
            }
        case .pi:
            // A session file is a tree. Walk only the active branch, including
            // non-message nodes in the parent chain, without displaying them.
            var node = leaf
            var branch = [ChatObject]()
            for row in records.reversed() {
                guard let id = node, row["id"] as? String == id else { continue }
                node = row["parentId"] as? String
                if row["type"] as? String == "message" { branch.append(row) }
            }
            for row in branch.reversed() {
                guard let id = row["id"] as? String, let message = row["message"] as? ChatObject else { continue }
                timeline.message(message, id: id, date: ChatTranscript.date(message["timestamp"]))
            }
        case .cursor:
            var order = [String]()
            var groups = [String: [ChatObject]]()
            for row in records where row["sessionID"] as? String == session {
                guard let turn = row["turn"] as? String else { continue }
                if groups[turn] == nil { order.append(turn) }
                groups[turn, default: []].append(row)
            }
            for turn in order { timeline.cursor(turn, records: groups[turn] ?? []) }
        case .codex: break
        }
        timeline.flush()
        return timeline
    }
}

private struct ProviderActivityTimeline {
    var messages = [ChatMessage]()
    var usage: ProviderActivitySource.Usage?
    var work: ChatTurnActivity?
    var answer: ChatMessage?

    mutating func flush() {
        guard let work else { return }
        var rows = [work.row]
        if let answer { rows.append(answer) }
        messages += ChatTurnActivity.project(rows)
        self.work = nil
        answer = nil
    }

    private mutating func begin(id: String, prompt: String?, date: Date?) {
        flush()
        work = .begin(id, at: date)
        if let prompt, !ChatTranscript.isOperational(prompt),
           !prompt.hasPrefix("<system-reminder>"), !prompt.hasPrefix("<local-command-"),
           let text = ActivityText.clean(prompt) {
            messages.append(ChatMessage(id: id, role: .user, text: text, timestamp: date, turnID: id))
        }
    }

    private mutating func update(_ id: String, text: String?, date: Date?, model: String? = nil) {
        guard let text, let work else { return }
        answer = ChatMessage(id: id, role: .assistant, text: text, model: model, timestamp: date, turnID: work.id)
    }

    private mutating func commentary() {
        guard let answer else { return }
        work?.add(.init(id: answer.id, kind: .commentary, title: "Update", detail: answer.text,
                        status: .completed, startedAt: answer.timestamp))
        self.answer = nil
    }

    mutating func message(_ message: ChatObject, id: String, date: Date?) {
        let blocks = message["content"] as? [ChatObject] ?? []
        let text = ActivityText.content(message["content"])
        switch message["role"] as? String {
        case "user":
            let results = blocks.filter { $0["type"] as? String == "tool_result" }
            if results.isEmpty {
                begin(id: id, prompt: text, date: date)
            }
            for block in results {
                guard let call = block["tool_use_id"] as? String else { continue }
                work?.result(id: call, output: ActivityText.content(block["content"]),
                             status: block["is_error"] as? Bool == true ? .failed : .completed, at: date)
            }
        case "toolResult":
            guard let call = message["toolCallId"] as? String else { return }
            work?.result(id: call, output: text, status: message["isError"] as? Bool == true ? .failed : .completed, at: date)
        case "assistant":
            usage = ProviderActivitySource.Usage(message["usage"] as? ChatObject)
            if work == nil { begin(id: "turn:\(id)", prompt: nil, date: nil) }
            let calls = blocks.filter { ["toolCall", "tool_use"].contains($0["type"] as? String ?? "") }
            if answer?.id != id { commentary() }
            update(id, text: text, date: date, model: message["model"] as? String)
            if !calls.isEmpty {
                commentary()
                work?.status = .running
                for call in calls {
                    guard let callID = call["id"] as? String, let name = call["name"] as? String else { continue }
                    let args = ActivityText.object(call["input"] ?? call["arguments"])
                    work?.add(.call(id: callID, name: name, arguments: args, status: .running, startedAt: date))
                }
            } else {
                let status = ChatActivityStatus.provider(message["stopReason"] ?? message["stop_reason"],
                                                         fallback: text == nil ? .unknown : .completed)
                if status.terminal { work?.finish(status, at: date) }
            }
        default: break
        }
    }

    mutating func cursor(_ turn: String, records: [ChatObject]) {
        let first = records.first
        let prompt = records.first { $0["type"] as? String == "prompt" }
        begin(id: turn, prompt: prompt?["text"] as? String, date: ChatTranscript.date(first?["timestamp"]))
        var terminal: ChatObject?
        for row in records {
            let time = ChatTranscript.date(row["timestamp"])
            switch row["type"] as? String {
            case "response":
                if answer != nil { commentary() }
                update("\(turn):response:\(row["timestamp"] as? Int ?? 0)", text: ActivityText.clean(row["text"] as? String), date: time)
            case "pre-tool", "result", "failure":
                guard let call = row["id"] as? String, let name = row["name"] as? String else { continue }
                let started = row["type"] as? String == "pre-tool"
                if started { commentary() }
                let failed = row["type"] as? String == "failure"
                var entry = ChatActivityEntry.call(id: call, name: name, arguments: row,
                                                   status: started ? .running : (failed ? .failed : .completed),
                                                   startedAt: started ? time : nil)
                entry.output = ActivityText.clean(row["output"] as? String)
                entry.durationMs = ChatSessionTelemetry.tokenCount(row["duration"])
                work?.add(entry, ended: started ? nil : time)
            case "stop": terminal = row
            default: break
            }
        }
        if let terminal {
            work?.finish(.provider(terminal["status"], fallback: .completed), at: ChatTranscript.date(terminal["timestamp"]))
        }
    }
}
