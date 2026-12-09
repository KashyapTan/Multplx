import Darwin
import Foundation

/// Follow messages and telemetry written by a managed Codex session.
final class ChatRolloutObserver: @unchecked Sendable {
    private static let initialWindow = 3 * 1024 * 1024
    private let queue = DispatchQueue(label: "Multplx.Codex.Transcript", qos: .utility)
    private let source: DispatchSourceFileSystemObject
    private let handle: FileHandle

    // Mutable reader state is confined to the transcript queue.
    private var refreshScheduled = false
    private var offset: UInt64 = 0
    private var framing = LineBuffer()
    private var snapshot = ChatTranscript.Rollout()
    private var atStart = true

    init(url: URL, target: ChatTarget) throws {
        let file = try Self.open(url, threadID: target.thread)
        handle = file
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file.fileDescriptor,
            eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
        source.setCancelHandler { try? file.close() }
    }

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
        var remaining = UInt64(info.st_size)
        var framing = LineBuffer()
        var snapshot = ChatTranscript.Rollout(historyIDs: ids)
        do {
            try file.seek(toOffset: 0)
            while remaining > 0, !Task.isCancelled {
                guard let bytes = try file.read(upToCount: Int(min(remaining, 262_144))), !bytes.isEmpty else { break }
                remaining -= UInt64(bytes.count)
                if let lines = framing.ingest(bytes) { ChatTranscript.appendRollout(lines, to: &snapshot) }
            }
        } catch {
            return [:]
        }
        return snapshot.metadata
    }

    @MainActor
    func start(_ receive: @escaping @MainActor (ChatTranscript.Rollout?) -> Void) {
        source.setEventHandler { [weak self] in self?.scheduleRefresh(receive) }
        source.activate()
        queue.async { [weak self] in self?.refresh(receive) }
    }

    func close() { source.cancel() }

    private func scheduleRefresh(_ receive: @escaping @MainActor (ChatTranscript.Rollout?) -> Void) {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(130)) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh(receive)
        }
    }

    private func refresh(_ receive: @escaping @MainActor (ChatTranscript.Rollout?) -> Void) {
        guard !source.isCancelled else { return }
        var file = stat()
        guard source.data.intersection([.rename, .delete, .revoke]).isEmpty,
              fstat(handle.fileDescriptor, &file) == 0, file.st_size >= 0 else {
            DispatchQueue.main.async { receive(nil) }
            return
        }
        let length = UInt64(file.st_size)
        do {
            if atStart || length < offset {
                offset = length > Self.initialWindow ? length - UInt64(Self.initialWindow) : 0
                try handle.seek(toOffset: offset)
                framing = LineBuffer(discardFirstLine: offset > 0)
                snapshot = ChatTranscript.Rollout()
                atStart = false
            } else if length == offset {
                return
            }
            while length > offset {
                let count = Int(min(length - offset, 262_144))
                guard let bytes = try handle.read(upToCount: count), !bytes.isEmpty else { break }
                offset += UInt64(bytes.count)
                if let lines = framing.ingest(bytes) { ChatTranscript.appendRollout(lines, to: &snapshot) }
            }
            let current = snapshot
            DispatchQueue.main.async { receive(current) }
        } catch {
            DispatchQueue.main.async { receive(nil) }
        }
    }

    private struct LineBuffer {
        var discardFirstLine = false
        private var partialLine = Data()

        init(discardFirstLine: Bool = false) { self.discardFirstLine = discardFirstLine }

        mutating func ingest(_ bytes: Data) -> Data? {
            partialLine.append(bytes)
            if discardFirstLine, let newline = partialLine.firstIndex(of: 10) {
                partialLine.removeSubrange(...newline)
                discardFirstLine = false
            }
            var complete: Data?
            if let newline = partialLine.lastIndex(of: 10) {
                complete = Data(partialLine[...newline])
                partialLine.removeSubrange(...newline)
            }
            if partialLine.count > ChatRolloutObserver.initialWindow {
                // Skip oversized tool records through their next newline.
                partialLine.removeAll()
                discardFirstLine = true
            }
            return complete
        }
    }
}
