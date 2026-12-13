import CryptoKit
import Darwin
import Foundation

typealias ChatObject = [String: Any]

struct ChatInput {
    private struct StoredAttachment: Codable {
        let id: UUID
        let name: String
        let isImage: Bool
        let byteCount: Int

        init(_ attachment: ChatAttachment) {
            id = attachment.id
            name = attachment.name
            isImage = attachment.isImage
            byteCount = attachment.byteCount
        }
    }

    private static let attachmentHeader = "Attached in Multplx [mx-attachments-v1:"
    private static let byteLimit = 256_000
    private let text: String
    private let attachments: [ChatAttachment]

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty }

    init(_ text: String, attachments: [ChatAttachment], store: ChatAttachmentStore = ChatAttachmentStore()) throws {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard text.utf8.count <= Self.byteLimit else {
            throw ChatFailure.unavailable("The message exceeds 256 KB.")
        }
        guard !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10].contains($0.value) || (127...159).contains($0.value) }) else {
            throw ChatFailure.unavailable("The message contains unsupported control characters.")
        }
        guard attachments.count <= 20, Set(attachments.map(\.id)).count == attachments.count,
              attachments.allSatisfy(store.validated) else {
            throw ChatFailure.unavailable("An attachment is unavailable or has changed. Reattach it before sending.")
        }
        self.text = text
        self.attachments = attachments
    }

    func renderedText(nativeImages: Bool) throws -> String {
        guard !attachments.isEmpty else { return text }
        let metadata = try JSONEncoder().encode(attachments.map(StoredAttachment.init)).base64EncodedString()
        let pathEncoder = JSONEncoder()
        pathEncoder.outputFormatting = .withoutEscapingSlashes
        let references = try attachments.map { attachment in
            let quotedPath = String(decoding: try pathEncoder.encode(attachment.url.path), as: UTF8.self)
            if attachment.isImage && nativeImages { return "- Image supplied with this message. Local copy \(quotedPath)" }
            let instruction = attachment.isImage ? "Open and view the image at" : "Open and read the file at"
            return "- \(instruction) this absolute local path \(quotedPath)"
        }.joined(separator: "\n")
        let caption = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text + "\n\n"
        let result = caption + Self.attachmentHeader + metadata + "]\n" + references
        guard result.utf8.count <= Self.byteLimit else {
            throw ChatFailure.unavailable("The message and attachment references exceed 256 KB.")
        }
        return result
    }

    func nativeInput() throws -> [ChatObject] {
        [["type": "text", "text": try renderedText(nativeImages: true), "text_elements": []]]
            + attachments.filter(\.isImage).map { ["type": "localImage", "path": $0.url.path] }
    }

    static func hasAttachmentManifest(in blocks: [ChatObject]) -> Bool {
        blocks.contains { ($0["text"] as? String)?.contains(attachmentHeader) == true }
    }

    static func history(_ blocks: [ChatObject], store: ChatAttachmentStore = ChatAttachmentStore())
      -> (text: String, attachments: [ChatAttachment], hasUnrestorableInput: Bool) {
        var lines: [String] = []
        var placeholders: [String] = []
        var attachments: [ChatAttachment] = []
        var includesManifest = false
        var hasUnrestorableInput = false
        for block in blocks {
            if let text = block["text"] as? String {
                let type = block["type"] as? String
                if let type, type != "text", type != "input_text" { hasUnrestorableInput = true }
                if let elements = block["text_elements"] as? [Any], !elements.isEmpty { hasUnrestorableInput = true }
                if let marker = text.range(of: attachmentHeader, options: .backwards),
                   marker.lowerBound == text.startIndex || text[..<marker.lowerBound].hasSuffix("\n\n") {
                    guard !includesManifest, let close = text[marker.upperBound...].firstIndex(of: "]"),
                          text.distance(from: marker.upperBound, to: close) <= 50_000,
                          let bytes = Data(base64Encoded: String(text[marker.upperBound..<close])),
                          let records = try? JSONDecoder().decode([StoredAttachment].self, from: bytes),
                          !records.isEmpty, records.count <= 20 else {
                        hasUnrestorableInput = true
                        lines.append(text)
                        continue
                    }
                    includesManifest = true
                    lines.append(String(text[..<marker.lowerBound].dropLast(2)))
                    for record in records {
                        if let attachment = store.restored(id: record.id, name: record.name,
                                                           isImage: record.isImage, byteCount: record.byteCount) {
                            attachments.append(attachment)
                        } else {
                            hasUnrestorableInput = true
                            lines.append("[Attachment unavailable: \(record.name)]")
                        }
                    }
                } else { lines.append(text) }
            } else {
                switch block["type"] as? String {
                case "localImage", "local_image", "image", "input_image": placeholders.append("[Image]")
                case "audio", "input_audio":
                    lines.append("[Audio]")
                    hasUnrestorableInput = true
                default: hasUnrestorableInput = true
                }
            }
        }
        if !includesManifest { lines += placeholders }
        hasUnrestorableInput = hasUnrestorableInput || placeholders.count > attachments.filter(\.isImage).count
        return (lines.filter { !$0.isEmpty }.joined(separator: "\n"), attachments, hasUnrestorableInput)
    }
}

enum ChatFailure: LocalizedError {
    case unavailable(String)
    case wire(String)
    case rpc(code: Int, message: String)
    case uncertain
    case managedDeliveryUnconfirmed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .wire(let message), .rpc(_, let message), .managedDeliveryUnconfirmed(let message): message
        case .uncertain: "Codex did not confirm the message. Check the conversation before sending it again."
        }
    }

    var isMethodMissing: Bool {
        if case .rpc(let code, _) = self { return code == -32601 }
        return false
    }

    var isDeliveryUnconfirmed: Bool {
        switch self {
        case .uncertain, .managedDeliveryUnconfirmed: true
        default: false
        }
    }
}

/// The installed Codex CLI proxy carries WebSocket bytes over its stdin and stdout.
/// It connects to the existing daemon, without opening a new listener or model process.
struct ChatWebSocket {
    enum Event {
        case ready
        case message(Data)
        case ping(Data)
        case closed
    }

    static let maxMessage = 16 * 1024 * 1024
    let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    private var buffer = Data()
    private var handshakeComplete = false
    private var fragmented: Data?

    var upgrade: Data {
        Data((
            "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" +
            "Connection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        ).utf8)
    }

    mutating func receive(_ bytes: Data) throws -> [Event] {
        buffer.append(bytes)
        var events: [Event] = []
        if !handshakeComplete {
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > 16_384 { throw ChatFailure.wire("Invalid Codex connection response.") }
                return events
            }
            let header = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
            let lines = header.components(separatedBy: "\r\n")
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                .base64EncodedString()
            guard lines.first?.hasPrefix("HTTP/1.1 101 ") == true,
                  lines.dropFirst().contains(where: { line in
                      let pair = line.split(separator: ":", maxSplits: 1)
                      return pair.count == 2 && pair[0].lowercased() == "sec-websocket-accept"
                          && pair[1].trimmingCharacters(in: .whitespaces) == accept
                  }) else {
                throw ChatFailure.wire("Codex declined the local connection.")
            }
            buffer.removeSubrange(..<end.upperBound)
            handshakeComplete = true
            events.append(.ready)
        }
        while let frame = try popFrame() {
            switch frame.opcode {
            case 0:
                guard var message = fragmented, message.count + frame.payload.count <= Self.maxMessage else {
                    throw ChatFailure.wire("Invalid fragmented response from Codex.")
                }
                message.append(frame.payload)
                fragmented = frame.final ? nil : message
                if frame.final { events.append(.message(message)) }
            case 1:
                guard fragmented == nil else { throw ChatFailure.wire("Overlapping responses from Codex.") }
                if frame.final { events.append(.message(frame.payload)) } else { fragmented = frame.payload }
            case 8:
                events.append(.closed)
                return events
            case 9: events.append(.ping(frame.payload))
            case 10: break
            default: throw ChatFailure.wire("Unsupported frame from Codex.")
            }
        }
        return events
    }

    private mutating func popFrame() throws -> (opcode: UInt8, final: Bool, payload: Data)? {
        guard buffer.count >= 2 else { return nil }
        let start = buffer.startIndex
        let flags = buffer[start]
        let size = buffer[start + 1]
        let opcode = flags & 0x0f
        let final = flags & 0x80 != 0
        guard flags & 0x70 == 0, size & 0x80 == 0,
              opcode < 8 || (final && size <= 125) else {
            throw ChatFailure.wire("Invalid frame from Codex.")
        }
        let extra = size == 127 ? 8 : size == 126 ? 2 : 0
        let offset = 2 + extra
        guard buffer.count >= offset else { return nil }
        var length = UInt64(size)
        if extra > 0 {
            length = 0
            for byte in buffer[(start + 2)..<(start + offset)] { length = (length << 8) | UInt64(byte) }
        }
        guard length <= Self.maxMessage else { throw ChatFailure.wire("Codex sent a response larger than 16 MB.") }
        let end = start + offset + Int(length)
        guard buffer.endIndex >= end else { return nil }
        let payload = Data(buffer[(start + offset)..<end])
        buffer.removeSubrange(..<end)
        return (opcode, final, payload)
    }

    static func frame(_ payload: Data, opcode: UInt8 = 1) -> Data {
        var result = Data([0x80 | opcode])
        switch payload.count {
        case 0...125: result.append(0x80 | UInt8(payload.count))
        case 126...65_535:
            result.append(contentsOf: [0xfe, UInt8(truncatingIfNeeded: payload.count >> 8), UInt8(truncatingIfNeeded: payload.count)])
        default:
            result.append(0xff)
            for shift in stride(from: 56, through: 0, by: -8) {
                result.append(UInt8(truncatingIfNeeded: UInt64(payload.count) >> shift))
            }
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        result.append(contentsOf: mask)
        result.append(contentsOf: payload.enumerated().map { position, byte in byte ^ mask[position % 4] })
        return result
    }
}

@MainActor
final class ChatRPC {
    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private let diagnostic = Pipe()
    private var wire = ChatWebSocket()
    private let stdio: Bool
    private let requestTimeout: Duration
    private var partialLine = Data()
    // Decoded Foundation values stay on the main actor across the continuation.
    @MainActor private struct Reply {
        let result: ChatObject
    }
    private var waiting: [Int: CheckedContinuation<Reply, Error>] = [:]
    private var nextID = 0
    private var ready: CheckedContinuation<Void, Error>?
    private var closed = false
    private var diagnosticText = ""

    var onEvent: ((ChatObject) -> Void)?
    var onClose: ((String) -> Void)?

    init(executable: URL, codexHome: URL, environment: [String: String], stdio: Bool = false,
         socket: String? = nil, managedProxy: ConsoleCommand? = nil,
         requestTimeout: Duration = .seconds(12)) {
        self.stdio = stdio
        self.requestTimeout = requestTimeout
        process = Process()
        process.executableURL = managedProxy?.executable ?? executable
        let transport = stdio ? ["app-server", "--listen", "stdio://"]
            : ["app-server", "proxy"] + (socket.map { ["--sock", $0] } ?? [])
        process.arguments = managedProxy?.arguments ?? transport
        process.environment = (managedProxy?.environment ?? environment).merging(["CODEX_HOME": codexHome.path]) { _, value in value }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostic
    }

    nonisolated static func observePipe(_ reader: FileHandle, deliver: @escaping @Sendable (Data) -> Void) {
        reader.readabilityHandler = { handle in
            let data = handle.availableData
            // EOF stays readable. Stop the source here, before a busy main actor
            // can accumulate repeat EOF callbacks ahead of the next connection.
            if data.isEmpty { handle.readabilityHandler = nil }
            deliver(data)
        }
    }

    func connect() async throws {
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        Self.observePipe(output.fileHandleForReading) { [weak self] data in
            DispatchQueue.main.async { [weak self] in self?.read(data) }
        }
        Self.observePipe(diagnostic.fileHandleForReading) { [weak self] data in
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.diagnosticText.utf8.count < 12_000 else { return }
                self.diagnosticText += String(decoding: data.prefix(4_000), as: UTF8.self)
            }
        }
        try process.run()
        if stdio { return }
        try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            write(wire.upgrade)
            Task { [weak self] in
                try await Task.sleep(for: .seconds(5))
                guard let self, self.ready != nil else { return }
                self.close("Codex did not open the local connection.")
            }
        }
    }

    func request(_ method: String, _ params: ChatObject = [:]) async throws -> ChatObject {
        guard !closed else { throw ChatFailure.wire("The Codex connection is closed.") }
        nextID += 1
        let id = nextID
        let frame = try encode(["id": id, "method": method, "params": params])
        let reply: Reply = try await withCheckedThrowingContinuation { continuation in
            waiting[id] = continuation
            write(frame)
            Task { [weak self, requestTimeout] in
                try await Task.sleep(for: requestTimeout)
                self?.waiting.removeValue(forKey: id)?.resume(throwing: ChatFailure.uncertain)
            }
        }
        return reply.result
    }

    func notify(_ method: String) throws {
        guard !closed else { throw ChatFailure.wire("The Codex connection is closed.") }
        write(try encode(["method": method]))
    }

    func reply(_ id: Any, result: ChatObject) throws {
        guard !closed else { throw ChatFailure.wire("The Codex connection is closed.") }
        write(try encode(["id": id, "result": result]))
    }

    func close(_ message: String = "Disconnected from Codex.") {
        guard !closed else { return }
        closed = true
        output.fileHandleForReading.readabilityHandler = nil
        diagnostic.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        let pending = waiting
        waiting.removeAll()
        for continuation in pending.values { continuation.resume(throwing: ChatFailure.wire(message)) }
        ready?.resume(throwing: ChatFailure.wire(message))
        ready = nil
        onClose?(message)
    }

    private func encode(_ document: ChatObject) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: document)
        return stdio ? data + Data([10]) : ChatWebSocket.frame(data)
    }

    private func events(_ data: Data) throws -> [ChatWebSocket.Event] {
        guard stdio else { return try wire.receive(data) }
        var result: [ChatWebSocket.Event] = []
        for chunk in data.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
            if chunk.offset > 0 {
                if !partialLine.isEmpty { result.append(.message(partialLine)) }
                partialLine = Data()
            }
            guard partialLine.count + chunk.element.count <= 64 * 1024 * 1024 else {
                throw ChatFailure.wire("This history page is too large to display.")
            }
            partialLine.append(chunk.element)
        }
        return result
    }

    private func write(_ data: Data) {
        let handle = input.fileHandleForWriting
        // Preserve request ordering even under concurrent UI actions.
        writeQueue.async { [weak self] in
            do { try handle.write(contentsOf: data) } catch {
                DispatchQueue.main.async { [weak self] in self?.close("Could not write to the Codex connection.") }
            }
        }
    }

    private let writeQueue = DispatchQueue(label: "Multplx.Codex.Write")

    private func read(_ data: Data) {
        guard !closed else { return }
        if data.isEmpty {
            let detail = diagnosticText.trimmingCharacters(in: .whitespacesAndNewlines)
            close(detail.isEmpty ? "The Codex connection closed." : String(detail.prefix(900)))
            return
        }
        do {
            for event in try events(data) {
                switch event {
                case .ready:
                    ready?.resume()
                    ready = nil
                case .ping(let payload): write(ChatWebSocket.frame(payload, opcode: 10))
                case .closed: close("The Codex server closed the connection.")
                case .message(let payload):
                    let message = try JSONSerialization.jsonObject(with: payload) as? ChatObject ?? [:]
                    if message["method"] != nil {
                        onEvent?(message)
                    } else if let id = message["id"] as? Int,
                              let request = waiting.removeValue(forKey: id) {
                        if let error = message["error"] as? ChatObject {
                            request.resume(throwing: ChatFailure.rpc(
                                code: error["code"] as? Int ?? -1,
                                message: error["message"] as? String ?? "Codex rejected the request."
                            ))
                        } else {
                            request.resume(returning: Reply(result: message["result"] as? ChatObject ?? [:]))
                        }
                    }
                }
            }
        } catch {
            close(error.localizedDescription)
        }
    }
}
