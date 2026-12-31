import Darwin
import Foundation

extension ChatDrafts {
    struct Archive: Codable, Equatable, Sendable {
        var key: ChatDraftKey
        let draft: SavedMessage
        let alternates: [SavedMessage]
        let heldID: String?
        let edit: SavedMessage?
        var deliveries: [SavedDelivery]?
        var workerThread: WorkerThreadDraft?
    }

    struct SavedDelivery: Codable, Equatable, Sendable {
        let id: String
        let input: SavedMessage
        let timestamp: Date
        var state: ChatDeliveryState

        var restoredState: ChatDeliveryState {
            switch state {
            case .pending, .sending, .checking: .uncertain
            default: state
            }
        }

        init(_ delivery: ChatDelivery) {
            id = delivery.id
            input = SavedMessage(delivery)
            timestamp = delivery.timestamp
            state = delivery.state
        }

        func restore(_ store: ChatAttachmentStore) -> ChatDelivery {
            let message = input.restore(store)
            // A crash after the write-ahead marker may have lost only the receipt.
            // Never replay anything from disk without first resolving uncertainty.
            return ChatDelivery(id: id, text: message.text, attachments: message.attachments, timestamp: timestamp,
                                state: restoredState, detail: message.error, missingAttachment: message.missingAttachment,
                                chatReferences: message.chatReferences)
        }
    }

    struct SavedMessage: Codable, Equatable, Sendable {
        let version: UUID?
        let text: String
        let deliveryID: String?
        let missingAttachment: Bool
        let files: [File]
        let chatReferences: [ChatReference]?
        let secretReferences: [ComposerSecretReference]?

        var containsInput: Bool {
            !text.isEmpty || !files.isEmpty || chatReferences?.isEmpty == false || secretReferences?.isEmpty == false
                || deliveryID != nil || missingAttachment
        }

        static let empty = SavedMessage()

        private init() {
            version = nil
            text = ""
            deliveryID = nil
            missingAttachment = false
            files = []
            chatReferences = nil
            secretReferences = nil
        }

        enum File: Codable, Equatable, Sendable {
            case registered(String)
            case staged(UUID, String, Bool, Int)
        }

        init(_ delivery: ChatDelivery) {
            version = nil
            text = delivery.text
            deliveryID = nil
            missingAttachment = delivery.missingAttachment
            files = Self.files(delivery.attachments)
            chatReferences = delivery.chatReferences.isEmpty ? nil : delivery.chatReferences
            // A submitted delivery already carries the safe names in its text.
            secretReferences = nil
        }

        init(_ message: MessageDraft) {
            version = message.archiveVersion
            text = message.text
            deliveryID = message.deliveryID
            missingAttachment = message.missingAttachment
            files = Self.files(message.attachments)
            chatReferences = message.chatReferences.isEmpty ? nil : message.chatReferences
            secretReferences = message.secretReferences.isEmpty ? nil : message.secretReferences
        }

        private static func files(_ attachments: [ChatAttachment]) -> [File] {
            attachments.map { attachment in
                if let handle = attachment.reference { return .registered(handle) }
                return .staged(attachment.id, attachment.name, attachment.isImage, attachment.byteCount)
            }
        }

        func restore(_ store: ChatAttachmentStore) -> MessageDraft {
            let message = MessageDraft()
            message.archiveVersion = version
            message.text = text
            message.chatReferences = chatReferences ?? []
            message.secretReferences = secretReferences ?? []
            message.deliveryID = deliveryID
            message.missingAttachment = missingAttachment
            message.attachments = files.compactMap { file in
                switch file {
                case .registered(let handle): return ChatAttachment(reference: handle)
                case .staged(let id, let name, let isImage, let bytes):
                    return store.restored(id: id, name: name, isImage: isImage, byteCount: bytes)
                }
            }
            if message.attachments.count != files.count {
                message.error = "A saved attachment changed or is unavailable. Check the draft and attach it again."
                message.missingAttachment = true
            }
            return message
        }
    }
}

extension ChatDrafts {
    enum SaveResult: Sendable { case saved, changed, failed }
    enum Claim: Sendable {
        case draft(SavedMessage), retry(String), send(String)

        func matches(_ archive: Archive?) -> Bool {
            switch self {
            case .draft(let source): archive?.drafts.contains(source) == true
            case .retry(let id): archive?.deliveries?.contains { $0.id == id && $0.state == .failed } == true
            case .send(let id): archive?.deliveries?.contains { $0.id == id && $0.state == .pending } == true
            }
        }
    }

    /// Each viewer has its own baseline. Only ChatDrafts.disk accesses this
    /// writer after binding. The directory lock spans other app processes and
    /// remains valid when the archive is replaced or removed.
    final class Writer: @unchecked Sendable {
        private var previous: Archive?
        private struct Change {
            let archive: Archive
            let claim: Claim?
        }
        private var interrupted: [Change] = []
        private let store: ChatAttachmentStore
        private(set) var result = SaveResult.saved

        init(previous: Archive?, store: ChatAttachmentStore) {
            self.previous = previous
            self.previous?.deliveries = previous?.deliveries?.map { saved in
                var copy = saved
                copy.state = saved.restoredState
                return copy
            }
            self.store = store
        }

        func save(_ next: Archive, to file: URL, claim: Claim?) -> SaveResult {
            let change = Change(archive: next, claim: claim)
            // Unsubmitted keystrokes can coalesce, but a transfer and the
            // version it consumes must survive every intervening I/O failure.
            if claim == nil, let last = interrupted.last, last.claim == nil {
                interrupted.removeLast()
            }
            do {
                result = try locked(file) {
                    let latest = try ChatDrafts.archive(for: next.key, file: file)
                    var merged = latest
                    var baseline = previous
                    for pending in interrupted {
                        _ = try apply(pending, baseline: &baseline, merged: &merged)
                    }
                    let outcome = try apply(change, baseline: &baseline, merged: &merged)
                    if merged != latest {
                        try replace(merged, at: file)
                        releaseFiles(from: latest, keeping: merged, at: file)
                    }
                    previous = baseline
                    interrupted.removeAll()
                    return outcome
                }
            } catch {
                // A send must cross its own live barrier. Never replay it later.
                result = .failed
                if case .send = claim { return result }
                interrupted.append(change)
            }
            return result
        }

        private func apply(_ change: Change, baseline: inout Archive?, merged: inout Archive?) throws -> SaveResult {
            let next = change.archive
            if let claim = change.claim {
                guard claim.matches(baseline) else { throw ChatAttachmentError.invalidStorage }
                guard claim.matches(merged) else {
                    // Remember the rejected local row so a later .failed or
                    // keystroke cannot insert it as a newly owned delivery.
                    baseline = next
                    return .changed
                }
            }
            merged = try next.merging(previous: baseline, latest: merged)
            if case .send(let id) = change.claim,
               merged?.deliveries?.first(where: { $0.id == id })?.state != .sending {
                throw ChatAttachmentError.invalidStorage
            }
            baseline = next
            return .saved
        }

        /// A destructive action must match the one reviewed version on disk.
        /// Never queue this operation for replay after an I/O failure.
        func discard(_ source: SavedMessage, from key: ChatDraftKey, file: URL) throws {
            try locked(file) {
                guard result == .saved, interrupted.isEmpty,
                      let saved = try ChatDrafts.archive(for: key, file: file), saved == previous,
                      saved.draft == source, saved.alternates.isEmpty, saved.edit == nil,
                      saved.deliveries?.isEmpty != false else { throw NativeHostError.stale }
                try replace(nil, at: file)
                releaseFiles(from: saved, keeping: nil, at: file)
                previous = nil
            }
        }

        func move(from old: ChatDraftKey, file: URL, to key: ChatDraftKey, destination: URL) throws {
            try locked(file) {
                guard result == .saved, var saved = try ChatDrafts.archive(for: old, file: file) else {
                    throw ChatAttachmentError.invalidStorage
                }
                // Carry every viewer's saved changes, never just this window's copy.
                saved.key = key
                try replace(saved, at: destination, exclusive: true)
                guard unlink(file.path) == 0 else {
                    _ = unlink(destination.path)
                    throw ChatAttachmentError.invalidStorage
                }
                previous?.key = key
            }
        }

        private func locked<T>(_ file: URL, _ operation: () throws -> T) throws -> T {
            let directory = file.deletingLastPathComponent()
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw ChatAttachmentError.invalidStorage }
            defer { close(fd) }
            guard ChatDrafts.isPrivate(directory, type: S_IFDIR) else { throw ChatAttachmentError.invalidStorage }
            // A suspended peer must not indefinitely block quit or a synchronous save.
            let deadline = ContinuousClock.now + .milliseconds(100)
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else {
                    throw ChatAttachmentError.invalidStorage
                }
                usleep(1_000)
            }
            return try operation()
        }

        private func replace(_ archive: Archive?, at file: URL, exclusive: Bool = false) throws {
            guard let archive else {
                guard unlink(file.path) == 0 || errno == ENOENT else { throw ChatAttachmentError.invalidStorage }
                return
            }
            let temporary = file.deletingLastPathComponent().appending(path: UUID().uuidString)
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw ChatAttachmentError.invalidStorage }
            defer { close(fd); unlink(temporary.path) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try handle.write(contentsOf: JSONEncoder().encode(archive))
            let flags = exclusive ? UInt32(RENAME_EXCL) : 0
            guard renamex_np(temporary.path, file.path, flags) == 0 else { throw ChatAttachmentError.invalidStorage }
        }

        private func releaseFiles(from old: Archive?, keeping new: Archive?, at file: URL) {
            guard let old else { return }
            var candidates = Set(old.files.compactMap(\.stagedID))
            candidates.subtract((new?.files ?? []).compactMap(\.stagedID))
            guard !candidates.isEmpty else { return }

            // A viewer can edit an old revision after another moves its files
            // forward. Check sibling archives only on actual attachment release.
            let directory = file.deletingLastPathComponent()
            guard let siblings = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ) else { return }
            for sibling in siblings where sibling.pathExtension == "json"
                && sibling.lastPathComponent != file.lastPathComponent {
                guard ChatDrafts.isPrivate(sibling, type: S_IFREG),
                      let data = try? Data(contentsOf: sibling),
                      let other = try? JSONDecoder().decode(Archive.self, from: data) else { return }
                candidates.subtract(other.files.compactMap(\.stagedID))
                if candidates.isEmpty { return }
            }
            for file in old.files {
                guard case let .staged(id, name, image, bytes) = file, candidates.contains(id),
                      let attachment = store.restored(id: id, name: name, isImage: image, byteCount: bytes) else { continue }
                store.discard(attachment)
            }
        }
    }
}

private extension ChatDrafts.SavedMessage.File {
    var stagedID: UUID? {
        if case .staged(let id, _, _, _) = self { return id }
        return nil
    }
}

private extension ChatDrafts.Archive {
    var drafts: [ChatDrafts.SavedMessage] {
        ([draft] + alternates).filter(\.containsInput)
    }

    var files: [ChatDrafts.SavedMessage.File] {
        drafts.flatMap(\.files) + (edit?.files ?? []) + (deliveries ?? []).flatMap { $0.input.files }
    }

    /// Apply only changes made in this window to the last committed archive.
    /// An independently edited draft gets a new version and is retained as an
    /// alternate. Never match deliveries by text or resurrect a consumed ID.
    func merging(previous: Self?, latest: Self?) throws -> Self? {
        let before = previous?.drafts ?? []
        let current = latest?.drafts ?? []
        var messages = drafts.filter { !before.contains($0) || current.contains($0) }
        for other in current where !before.contains(other) && !messages.contains(other) {
            messages.append(other)
        }

        let edited = previous?.edit != edit || previous?.heldID != heldID
        if edited, previous?.edit != latest?.edit || previous?.heldID != latest?.heldID {
            throw ChatAttachmentError.invalidStorage
        }
        let buffer = edited ? edit : latest?.edit
        let held = edited ? heldID : latest?.heldID

        var pending = latest?.deliveries ?? []
        let prior = Dictionary(uniqueKeysWithValues: (previous?.deliveries ?? []).map { ($0.id, $0) })
        let remaining = Set((deliveries ?? []).map(\.id))
        pending.removeAll { item in
            guard let old = prior[item.id], !remaining.contains(item.id) else { return false }
            return item == old || old.state == .checking || old.state == .uncertain
        }
        for delivery in deliveries ?? [] {
            if let old = prior[delivery.id] {
                guard old != delivery, let index = pending.firstIndex(where: { $0.id == delivery.id }) else { continue }
                // A live owner may still be dispatching an ID restored as uncertain.
                // Only the inspection or a host projection can resolve that state.
                guard pending[index] == old || delivery.state == .checking ||
                        (old.state == .uncertain && [.accepted, .queued].contains(delivery.state)) else { continue }
                pending[index] = delivery
            } else {
                guard !pending.contains(where: { $0.id == delivery.id }) else { throw ChatAttachmentError.invalidStorage }
                pending.append(delivery)
            }
        }

        guard !messages.isEmpty || buffer != nil || !pending.isEmpty else { return nil }
        let primary = messages.first ?? .empty
        return Self(key: key, draft: primary, alternates: Array(messages.dropFirst()), heldID: held,
                    edit: buffer, deliveries: pending, workerThread: workerThread)
    }
}
