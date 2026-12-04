import Darwin
import Foundation

/// Follow completed messages written by a managed embedded Codex server.
final class ChatRolloutObserver: @unchecked Sendable {
    private static let initialWindow = 3 * 1024 * 1024
    private let queue = DispatchQueue(label: "Multplx.Codex.Transcript", qos: .utility)
    private let source: DispatchSourceFileSystemObject
    private let handle: FileHandle

    // Mutable reader state is confined to the transcript queue.
    private var refreshScheduled = false
    private var offset: UInt64 = 0
    private var partialLine = Data()
    private var discardFirstLine = false
    private var snapshot = ChatTranscript.Rollout()
    private var atStart = true

    init(url: URL, target: ChatTarget) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ChatFailure.unavailable("Could not follow the Codex transcript.") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG,
              let prefix = try file.read(upToCount: 32_768),
              ChatRuntime.matchesTranscriptHeader(prefix, target: target) else {
            throw ChatFailure.unavailable("The Codex transcript no longer matches the managed conversation.")
        }
        handle = file
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
        source.setCancelHandler { try? file.close() }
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
                discardFirstLine = offset > 0
                partialLine.removeAll()
                snapshot = ChatTranscript.Rollout()
                atStart = false
            } else if length == offset {
                return
            }
            while length > offset {
                let count = Int(min(length - offset, 262_144))
                guard let bytes = try handle.read(upToCount: count), !bytes.isEmpty else { break }
                offset += UInt64(bytes.count)
                ingest(bytes)
            }
            let current = snapshot
            DispatchQueue.main.async { receive(current) }
        } catch {
            DispatchQueue.main.async { receive(nil) }
        }
    }

    private func ingest(_ bytes: Data) {
        partialLine.append(bytes)
        if discardFirstLine, let newline = partialLine.firstIndex(of: 10) {
            partialLine.removeSubrange(...newline)
            discardFirstLine = false
        }
        if let newline = partialLine.lastIndex(of: 10) {
            ChatTranscript.appendRollout(Data(partialLine[...newline]), to: &snapshot)
            partialLine.removeSubrange(...newline)
        }
        if partialLine.count > Self.initialWindow {
            // Extremely large tool records have no conversation content. Skip
            // through their next newline while retaining the visible messages.
            partialLine.removeAll()
            discardFirstLine = true
        }
    }
}
