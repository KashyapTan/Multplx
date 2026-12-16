import CryptoKit
import Foundation
import Observation

/// Keep drafts with the assignment across turns and verified owner restarts.
/// An execution or a turn may change while the user types.
@Observable @MainActor final class ChatDraftShelf {
    private var startup = ChatDrafts()
    private var chats: [ChatDraftKey: ChatDrafts] = [:]
    private var directory: URL
    private var attachments: ChatAttachmentStore

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Multplx/Drafts"),
         attachments: ChatAttachmentStore = ChatAttachmentStore()) {
        self.directory = directory
        self.attachments = attachments
    }

    func bind(home: URL) {
        directory = home.deletingLastPathComponent().appending(path: "Drafts", directoryHint: .isDirectory)
        attachments = ChatAttachmentStore(home: home)
    }

    /// Only the verified reconcile receipt may carry an unsent draft to a
    /// successor attempt. Never migrate on snapshot changes or a lost reply.
    func preserveAfterRecovery(from previous: NativeTarget, to current: NativeTarget) throws {
        guard current.isRecovery(of: previous) else { throw NativeHostError.stale }
        let old = ChatDraftKey(previous)
        let next = ChatDraftKey(current)
        guard old != next else { return }
        let source = drafts(for: previous)
        guard source.hasSavedInput else { return }
        guard chats[next]?.hasSavedInput != true else { throw ChatAttachmentError.invalidStorage }
        try source.move(to: next, directory: directory)
        chats[next] = source
        chats[old] = nil
    }

    func hasInput(for target: NativeTarget) -> Bool {
        chats[ChatDraftKey(target)]?.hasSavedInput == true
    }

    /// Only consult the shelf that already owns this assignment. Creating a
    /// new empty draft here would conceal a missing or unbound recipient.
    func canLeave(_ target: NativeTarget) -> Bool {
        let key = ChatDraftKey(target)
        return chats[key]?.canLeave(key) == true
    }

    func loadedCounts(_ key: ChatDraftKey) -> DraftCounts? {
        chats[key].map { drafts in
            let messages = [drafts.draft] + drafts.alternates
            return DraftCounts(count: messages.filter { $0.hasContent || $0.unconfirmed }.count,
                               heldID: drafts.heldID, storageProblem: drafts.storageProblem != nil)
        }
    }

    func unreadArchives(_ keys: [ChatDraftKey]) -> DraftArchiveRequest {
        DraftArchiveRequest(directory: directory, keys: keys.filter { chats[$0] == nil })
    }

    func drafts(for target: NativeTarget?) -> ChatDrafts {
        guard let target else { return startup }
        let key = ChatDraftKey(target)
        if let existing = chats[key] { return existing }
        let drafts = ChatDrafts()
        if target.taskID == "main", target.conversationID == "main" {
            drafts.draft = startup.draft
            startup = ChatDrafts()
        }
        drafts.bind(to: key, directory: directory, attachments: attachments)
        chats[key] = drafts
        return drafts
    }
}

struct ChatDraftKey: Codable, Hashable, Sendable {
    let home, conversation, task, attempt: String
    let generation, revision: UInt64

    init(_ target: NativeTarget) {
        home = target.homeID
        conversation = target.conversationID
        task = target.taskID
        attempt = target.attemptID
        generation = target.generation
        revision = target.revision
    }

    func file(in directory: URL) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(self))
        return directory.appending(path: digest.map { String(format: "%02x", $0) }.joined() + ".json")
    }
}

@Observable final class ChatDrafts {
    fileprivate(set) var draft = MessageDraft()
    private(set) var alternates: [MessageDraft] = []
    private(set) var edit: MessageDraft?
    private(set) var heldID: String?
    private(set) var storageProblem: String?
    var current: MessageDraft { edit ?? draft }
    var managing = false
    var expanded = false
    var problem: String?
    @ObservationIgnored private var store = ChatAttachmentStore()
    @ObservationIgnored private var storage: (key: ChatDraftKey, file: URL)?

    fileprivate func bind(to key: ChatDraftKey, directory: URL, attachments: ChatAttachmentStore) {
        store = attachments
        do {
            let file = try key.file(in: directory)
            let manager = FileManager.default
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            if let archive = try Self.archive(for: key, file: file) {
                let restored = archive.draft.restore(attachments)
                if draft.hasContent || draft.busy {
                    // A typed startup draft and a recovered draft can coexist.
                    alternates.append(restored)
                } else {
                    draft = restored
                }
                alternates.append(contentsOf: archive.alternates.map { $0.restore(attachments) })
                edit = archive.edit?.restore(attachments)
                heldID = archive.heldID
            }
            storage = (key, file)
            observe(draft)
            alternates.forEach(observe)
            if let edit { observe(edit) }
            if draft.hasContent { save() }
        } catch {
            storageProblem = "The saved draft couldn’t be opened. New changes are kept only in this window."
        }
    }

    private func observe(_ message: MessageDraft) {
        message.changed = { [weak self] in self?.save() }
    }

    func switchDraft() {
        guard !alternates.isEmpty, edit == nil, !draft.busy else { return }
        if draft.hasContent || draft.unconfirmed { alternates.append(draft) }
        draft = alternates.removeFirst()
        save()
    }

    /// The caller must verify the new held token in the refreshed projection.
    func beginEditing(_ item: NativeQueueItem) {
        guard item.held, edit == nil, !draft.busy else { return }
        let buffer = MessageDraft()
        buffer.text = item.text
        buffer.attachments = item.attachments.map(ChatAttachment.init(reference:))
        observe(buffer)
        heldID = item.id
        edit = buffer
        save()
    }

    func finishEditing(_ id: String) {
        guard id == heldID else { return }
        edit?.changed = nil
        edit?.discardAttachments(using: store)
        edit = nil
        heldID = nil
        save()
    }

    private static func isPrivate(_ url: URL, type: mode_t) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_uid == geteuid() && (info.st_mode & S_IFMT) == type && (info.st_mode & 0o077) == 0
            && (type != S_IFREG || info.st_nlink == 1)
    }

    fileprivate var hasSavedInput: Bool {
        draft.hasContent || draft.unconfirmed || edit != nil || !alternates.isEmpty
    }

    fileprivate func canLeave(_ key: ChatDraftKey) -> Bool {
        guard let storage, storage.key == key, storageProblem == nil else { return false }
        // A send can finish while the worker is hidden and remove its draft.
        guard hasSavedInput else { return !current.busy && !managing }
        return Self.isPrivate(storage.file.deletingLastPathComponent(), type: S_IFDIR)
            && Self.isPrivate(storage.file, type: S_IFREG)
    }

    fileprivate func move(to key: ChatDraftKey, directory: URL) throws {
        let file = try key.file(in: directory)
        guard let previous = storage, previous.file.deletingLastPathComponent() == directory,
              Self.isPrivate(directory, type: S_IFDIR), !FileManager.default.fileExists(atPath: file.path) else {
            throw ChatFailure.unavailable("The previous draft could not be moved safely. Its original copy is retained.")
        }
        storage = (key, file)
        save()
        guard storageProblem == nil else {
            storage = previous
            throw ChatFailure.unavailable("The recovered draft could not be saved. Its original copy is retained.")
        }
        if Self.isPrivate(previous.file, type: S_IFREG) { _ = unlink(previous.file.path) }
    }

    private func save() {
        guard let (key, file) = storage else { return }
        let directory = file.deletingLastPathComponent()
        do {
            guard Self.isPrivate(directory, type: S_IFDIR) else { throw ChatAttachmentError.invalidStorage }
            if hasSavedInput {
                let archive = Archive(key: key, draft: SavedMessage(draft), alternates: alternates.map(SavedMessage.init),
                                      heldID: heldID, edit: edit.map(SavedMessage.init))
                let temporary = directory.appending(path: UUID().uuidString)
                let data = try JSONEncoder().encode(archive)
                guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw ChatAttachmentError.invalidStorage
                }
                guard rename(temporary.path, file.path) == 0 else {
                    try? FileManager.default.removeItem(at: temporary)
                    throw ChatAttachmentError.invalidStorage
                }
            } else if unlink(file.path) != 0 && errno != ENOENT {
                throw ChatAttachmentError.invalidStorage
            }
            storageProblem = nil
        } catch {
            storageProblem = "Changes couldn’t be saved on this Mac. Keep the app open to retain the draft."
        }
    }

    // Read metadata without binding a composer, rewriting its archive,
    // restoring attachments or moving the startup draft into another chat.
    static func counts(for key: ChatDraftKey, in directory: URL) -> DraftCounts {
        do {
            let file = try key.file(in: directory)
            var info = stat()
            if lstat(directory.path, &info) != 0 && errno == ENOENT { return DraftCounts() }
            guard let archive = try archive(for: key, file: file) else { return DraftCounts() }
            let saved = ([archive.draft] + archive.alternates).filter {
                !$0.text.isEmpty || !$0.files.isEmpty || $0.deliveryID != nil || $0.missingAttachment
            }
            return DraftCounts(count: saved.count, heldID: archive.heldID)
        } catch {
            return DraftCounts(storageProblem: true)
        }
    }

    // Both the composer and the read-only count require exactly the same
    // private file, recipient key and held-edit pairing.
    private static func archive(for key: ChatDraftKey, file: URL) throws -> Archive? {
        guard isPrivate(file.deletingLastPathComponent(), type: S_IFDIR) else {
            throw ChatAttachmentError.invalidStorage
        }
        var info = stat()
        if lstat(file.path, &info) != 0 && errno == ENOENT { return nil }
        guard isPrivate(file, type: S_IFREG) else { throw ChatAttachmentError.invalidStorage }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file))
        guard archive.key == key, (archive.edit == nil) == (archive.heldID == nil) else {
            throw ChatAttachmentError.invalidStorage
        }
        return archive
    }

    private struct Archive: Codable {
        let key: ChatDraftKey
        let draft: SavedMessage
        let alternates: [SavedMessage]
        let heldID: String?
        let edit: SavedMessage?
    }

    private struct SavedMessage: Codable {
        let text: String
        let deliveryID: String?
        let missingAttachment: Bool
        let files: [File]

        enum File: Codable {
            case registered(String)
            case staged(UUID, String, Bool, Int)
        }

        init(_ message: MessageDraft) {
            text = message.text
            deliveryID = message.deliveryID
            missingAttachment = message.missingAttachment
            files = message.attachments.map { attachment in
                if let handle = attachment.reference { return .registered(handle) }
                return .staged(attachment.id, attachment.name, attachment.isImage, attachment.byteCount)
            }
        }

        func restore(_ store: ChatAttachmentStore) -> MessageDraft {
            let message = MessageDraft()
            message.text = text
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
