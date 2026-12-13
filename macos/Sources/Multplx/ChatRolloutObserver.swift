import Darwin
import Foundation

/// Follow messages and telemetry written by a managed Codex session.
final class ChatRolloutObserver: @unchecked Sendable {
    private static let maximumRecordSize = 64 * 1024 * 1024
    private let queue = DispatchQueue(label: "Multplx.Codex.Transcript", qos: .utility)
    private let source: DispatchSourceFileSystemObject
    private let handle: FileHandle
    private let url: URL
    private let threadID: String
    private let historicalSource: ChatHistoricalImage.Source
    private let includeMessages: Bool

    // Mutable reader state is confined to the transcript queue.
    private var receive: (@MainActor @Sendable (ChatTranscript.Rollout?) -> Void)?
    private var refreshScheduled = false
    private var offset: UInt64 = 0
    private var framing = LineBuffer()
    private var snapshot: ChatTranscript.Rollout
    private var atStart = true

    convenience init(url: URL, target: ChatTarget, includeMessages: Bool = true) throws {
        try self.init(url: url, threadID: target.thread, includeMessages: includeMessages)
    }

    init(url: URL, threadID: String, includeMessages: Bool = true) throws {
        let file = try Self.open(url, threadID: threadID)
        var identity = stat()
        guard fstat(file.fileDescriptor, &identity) == 0 else {
            throw ChatFailure.unavailable("Could not verify the Codex transcript.")
        }
        handle = file
        self.url = url
        self.threadID = threadID
        historicalSource = ChatHistoricalImage.Source(url: url, threadID: threadID, device: identity.st_dev, inode: identity.st_ino)
        self.includeMessages = includeMessages
        snapshot = ChatTranscript.Rollout(includeMessages: includeMessages)
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file.fileDescriptor,
            eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
        source.setCancelHandler { try? file.close() }
        source.setEventHandler { [weak self] in
            guard let self, let receive = self.receive else { return }
            self.scheduleRefresh(receive)
        }
        source.activate()
    }

    deinit { source.cancel() }

    private static func open(_ url: URL, threadID: String) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ChatFailure.unavailable("Could not follow the Codex transcript.") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG,
              let prefix = try file.read(upToCount: 32_768),
              ChatRuntime.matchesTranscriptHeader(prefix, threadID: threadID) else {
            throw ChatFailure.unavailable("The Codex transcript no longer matches the managed conversation.")
        }
        return file
    }

    static func historyMetadata(in url: URL, codexHome: URL, threadID: String, ids: Set<String>) -> [String: ChatMessageMetadata] {
        guard !ids.isEmpty, ChatRuntime.reliableTranscript(url, codexHome: codexHome, threadID: threadID),
              let file = try? open(url, threadID: threadID) else { return [:] }
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_size >= 0 else { return [:] }
        let source = ChatHistoricalImage.Source(url: url, threadID: threadID, device: info.st_dev, inode: info.st_ino)
        var remaining = UInt64(info.st_size)
        var framing = LineBuffer()
        var snapshot = ChatTranscript.Rollout(historyIDs: ids)
        do {
            try file.seek(toOffset: 0)
            while remaining > 0, !Task.isCancelled {
                guard let bytes = try file.read(upToCount: Int(min(remaining, 262_144))), !bytes.isEmpty else { break }
                remaining -= UInt64(bytes.count)
                if let lines = framing.ingest(bytes) {
                    ChatTranscript.appendRollout(lines.data, to: &snapshot, source: source, offset: lines.offset)
                }
            }
        } catch {
            return [:]
        }
        return snapshot.metadata
    }

    @MainActor
    func start(_ receive: @escaping @MainActor @Sendable (ChatTranscript.Rollout?) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.receive = receive
            self.refresh(receive)
        }
    }

    func close() { source.cancel() }

    /// Reads appended bytes before returning the cached, parsed conversation.
    func readLatest() async throws -> ChatTranscript.Rollout {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    _ = try readNewRecords()
                    return snapshot
                })
            }
        }
    }

    private func scheduleRefresh(_ receive: @escaping @MainActor @Sendable (ChatTranscript.Rollout?) -> Void) {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(130)) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh(receive)
        }
    }

    private func refresh(_ receive: @escaping @MainActor @Sendable (ChatTranscript.Rollout?) -> Void) {
        guard !source.isCancelled else { return }
        do {
            guard try readNewRecords() else { return }
            let current = snapshot
            DispatchQueue.main.async { receive(current) }
        } catch {
            DispatchQueue.main.async { receive(nil) }
        }
    }

    private func readNewRecords() throws -> Bool {
        var file = stat()
        var path = stat()
        guard !source.isCancelled, source.data.intersection([.rename, .delete, .revoke]).isEmpty,
              fstat(handle.fileDescriptor, &file) == 0, file.st_size >= 0,
              lstat(url.path, &path) == 0, file.st_dev == path.st_dev, file.st_ino == path.st_ino else {
            throw ChatFailure.unavailable("The Codex transcript file changed.")
        }
        let length = UInt64(file.st_size)
        if atStart || length < offset {
            try handle.seek(toOffset: 0)
            if !atStart {
                guard let prefix = try handle.read(upToCount: 32_768),
                      ChatRuntime.matchesTranscriptHeader(prefix, threadID: threadID) else {
                    throw ChatFailure.unavailable("The Codex transcript no longer matches the managed conversation.")
                }
                try handle.seek(toOffset: 0)
            }
            offset = 0
            framing = LineBuffer()
            snapshot = ChatTranscript.Rollout(includeMessages: includeMessages)
            atStart = false
        } else if length == offset {
            return false
        }
        while length > offset, !source.isCancelled {
            let count = Int(min(length - offset, 262_144))
            guard let bytes = try handle.read(upToCount: count), !bytes.isEmpty else { break }
            offset += UInt64(bytes.count)
            if let lines = framing.ingest(bytes) {
                ChatTranscript.appendRollout(lines.data, to: &snapshot, source: historicalSource, offset: lines.offset)
            }
        }
        guard !source.isCancelled else { throw CancellationError() }
        return true
    }

    private struct LineBuffer {
        private var discardFirstLine = false
        private var partialLine = Data()
        private var offset: UInt64 = 0

        mutating func ingest(_ bytes: Data) -> (data: Data, offset: UInt64)? {
            partialLine.append(bytes)
            if discardFirstLine, let newline = partialLine.firstIndex(of: 10) {
                offset += UInt64(partialLine.distance(from: partialLine.startIndex, to: newline) + 1)
                partialLine.removeSubrange(...newline)
                discardFirstLine = false
            }
            var complete: (Data, UInt64)?
            if let newline = partialLine.lastIndex(of: 10) {
                let data = Data(partialLine[...newline])
                complete = (data, offset)
                offset += UInt64(data.count)
                partialLine.removeSubrange(...newline)
            }
            if partialLine.count > ChatRolloutObserver.maximumRecordSize {
                // Skip oversized tool records through their next newline.
                offset += UInt64(partialLine.count)
                partialLine.removeAll()
                discardFirstLine = true
            }
            return complete
        }
    }
}
