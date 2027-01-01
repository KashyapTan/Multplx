import CryptoKit
import Foundation
import Observation

/// Keep drafts with the assignment across turns and verified owner restarts.
/// An execution or a turn may change while the user types.
@Observable @MainActor final class ChatDraftShelf {
    private var startup = ChatDrafts()
    @ObservationIgnored private var startupTarget: ChatDraftKey?
    private var chats: [ChatDraftKey: ChatDrafts] = [:]
    private struct AnswerDraft {
        let storage: ChatDrafts
        var submittedVersion: UUID?
    }
    @ObservationIgnored private var answers = [ChatDraftKey: AnswerDraft]()
    private var directory: URL
    private var attachments: ChatAttachmentStore
    @ObservationIgnored private var latest: NativeHostSnapshot?
    @ObservationIgnored private var followUps: [ChatDraftKey: ChatDraftKey] = [:]

    func reconcile(_ snapshot: NativeHostSnapshot) {
        latest = snapshot
        if let session = snapshot.workspaceSessionID, !snapshot.readOnly, !answers.isEmpty {
            for question in snapshot.chatQuestions where ["answered", "superseded"].contains(question.status) {
                guard let key = ChatDraftKey(question: question, session: session),
                      let saved = answers.removeValue(forKey: key) else { continue }
                // A terminal snapshot may arrive before the submission returns.
                // An intervening edit belongs to a different version.
                let draft = saved.storage.draft
                if let version = saved.submittedVersion, version != draft.archiveVersion { continue }
                if !draft.text.isEmpty { draft.text = "" }
            }
        }
        // Pin the first verified main even when a different session opens
        // before the composer has mounted. Inactive shelves remain intact.
        if startupTarget == nil, let main = snapshot.main,
           snapshot.workspaceSessionID == nil || snapshot.workspaceSessionID == main.id {
            startupTarget = ChatDraftKey(main.target)
            if startup.draft.hasContent || startup.draft.busy {
                _ = drafts(for: main.target)
            }
        }
        for agent in snapshot.chatAgents {
            adoptFollowUp(agent, loadArchive: false)
            chats[ChatDraftKey(agent.target)]?.reconcile(agent)
        }
    }

    /// Only this user's accepted Send can open the next revision on behalf
    /// of the current editor. A parent revision can also increment revision.
    private func adoptFollowUp(_ agent: NativeAgent, loadArchive: Bool) {
        let next = ChatDraftKey(agent.target)
        guard agent.target.taskID != "main", let old = next.previousRevision, followUps[old] == nil else { return }
        if loadArchive, chats[old] == nil, let file = try? old.file(in: directory),
           FileManager.default.fileExists(atPath: file.path) {
            let previous = ChatDrafts()
            previous.bind(to: old, directory: directory, attachments: attachments)
            chats[old] = previous
        }
        guard let id = agent.followUpMessageID, !id.isEmpty,
              let source = chats[old], source.deliveries.contains(where: { $0.id == id }),
              chats[next]?.hasSavedInput != true else { return }
        do {
            try source.move(to: next, directory: directory)
            chats[next] = source
            chats[old] = nil
            followUps[old] = next
        } catch {
            source.problem = "The previous draft couldn’t move safely. Its original copy is retained."
        }
    }

    /// A separately revised assignment must never adopt an earlier draft
    /// just because the conversation and attempt have not changed.
    func previousDrafts(for target: NativeTarget) -> ChatDrafts? {
        guard target.taskID != "main", let old = ChatDraftKey(target).previousRevision,
              let source = chats[old], source.hasSavedInput else { return nil }
        return source
    }

    func follows(_ target: NativeTarget, from original: NativeTarget) -> Bool {
        guard target.ownerID == original.ownerID, target.epoch == original.epoch,
              target.revision > original.revision else { return false }
        var key = ChatDraftKey(original)
        while let successor = followUps[key] { key = successor }
        return key == ChatDraftKey(target)
    }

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

    /// Ordinary answers use the same protected, atomic archive as a composer,
    /// with a separate address. Never archive authorization prompts or model
    /// decisions, and never stage a restored answer for submission.
    func answerDraft(for question: NativeQuestion) -> MessageDraft? {
        guard let snapshot = latest, let session = snapshot.workspaceSessionID,
              ["pending", "unavailable"].contains(question.status),
              snapshot.chatQuestions.contains(question),
              let key = ChatDraftKey(question: question, session: session) else { return nil }
        if let previous = answers[key] { return previous.storage.draft }
        let value = ChatDrafts()
        value.bind(to: key, directory: directory, attachments: attachments)
        answers[key] = AnswerDraft(storage: value)
        return value.draft
    }

    /// A receipt confirms the exact answer submitted before the suspension.
    /// By then the host may already have cleared or replaced the turn ID.
    /// Never derive a deletion key from that later target or load a new file.
    func answerConfirmation(for question: NativeQuestion, text: String) -> (() -> Void)? {
        guard let snapshot = latest, !snapshot.readOnly, let session = snapshot.workspaceSessionID,
              question.status == "pending", snapshot.chatQuestions.contains(question),
              let key = ChatDraftKey(question: question, session: session), let saved = answers[key]?.storage,
              saved.draft.text.utf8.elementsEqual(text.utf8), let version = saved.draft.archiveVersion else { return nil }
        answers[key]?.submittedVersion = version
        return { [weak self] in
            guard let self, self.answers[key]?.storage === saved, saved.draft.archiveVersion == version else { return }
            self.answers[key] = nil
            saved.draft.text = ""
        }
    }

    /// An update must account for every loaded editor, including drafts
    /// mounted in another window, an inactive chat or an answer sheet.
    func canCloseForUpdate() -> Bool {
        ChatDrafts.flushPendingWrites()
        func safe(_ key: ChatDraftKey, _ editor: ChatDrafts) -> Bool {
            !editor.current.busy && !editor.managing && editor.canLeave(key)
        }
        return !startup.hasSavedInput && !startup.current.busy && !startup.managing &&
            chats.allSatisfy { safe($0.key, $0.value) } &&
            answers.allSatisfy { safe($0.key, $0.value.storage) }
    }

    func canLeaveAnswers(in snapshot: NativeHostSnapshot) -> Bool {
        guard let session = snapshot.workspaceSessionID, !answers.isEmpty else { return true }
        return snapshot.chatQuestions.allSatisfy { question in
            guard let key = ChatDraftKey(question: question, session: session), let saved = answers[key]?.storage,
                  saved.hasSavedInput else { return true }
            return saved.canLeave(key)
        }
    }

    func hasInput(for target: NativeTarget) -> Bool {
        chats[ChatDraftKey(target)]?.hasSavedInput == true
    }

    // Read just the address and settings on a background thread. No prompt,
    // file or chat reference goes into a second index.
    func savedWorkerThreads() async -> [WorkerThreadDraft] {
        struct Header: Decodable {
            let key: ChatDraftKey
            let workerThread: WorkerThreadDraft?
        }
        return await Task.detached(priority: .utility) { [directory] in
            ChatDrafts.flushPendingWrites()
            guard ChatDrafts.isPrivate(directory, type: S_IFDIR),
                  let files = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                          includingPropertiesForKeys: nil) else { return [] }
            return files.compactMap { file -> WorkerThreadDraft? in
                guard file.lastPathComponent.hasPrefix("draft-"), file.pathExtension == "json",
                      ChatDrafts.isPrivate(file, type: S_IFREG),
                      let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                      let archive = try? JSONDecoder().decode(Header.self, from: data),
                      let record = archive.workerThread, record.valid,
                      archive.key == ChatDraftKey(record.agent.target),
                      (try? archive.key.file(in: directory).lastPathComponent) == file.lastPathComponent else { return nil }
                return record
            }.sorted { $0.createdAt < $1.createdAt }
        }.value
    }

    func loadIfSaved(_ target: NativeTarget) {
        let key = ChatDraftKey(target)
        if chats[key] == nil, let file = try? key.file(in: directory), FileManager.default.fileExists(atPath: file.path) {
            _ = drafts(for: target)
        }
    }

    func releaseBlank(_ target: NativeTarget) {
        let key = ChatDraftKey(target)
        if let local = chats[key], !local.retainsThread, local.canLeave(key) { chats[key] = nil }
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
        if let agent = latest?.chatAgents.first(where: { $0.target.belongsToAssignment(target) }) {
            adoptFollowUp(agent, loadArchive: true)
            if let adopted = chats[key] {
                adopted.reconcile(agent)
                return adopted
            }
        }
        let drafts = ChatDrafts()
        if startupTarget == nil, latest == nil, target.taskID == "main", target.conversationID == "main" {
            // Legacy standalone clients can bind without a snapshot.
            startupTarget = key
        }
        if key == startupTarget {
            drafts.draft = startup.draft
            startup = ChatDrafts()
        }
        drafts.bind(to: key, directory: directory, attachments: attachments)
        if let agent = latest?.chatAgents.first(where: { $0.target.belongsToAssignment(target) }) {
            drafts.reconcile(agent)
        }
        chats[key] = drafts
        return drafts
    }
}

struct ChatDraftKey: Codable, Hashable, Sendable {
    let home, conversation, task, attempt: String
    let generation: UInt64
    private(set) var revision: UInt64
    // Nil is omitted by Codable, preserving legacy file names byte for byte.
    private var questionFingerprint: String?

    fileprivate init?(question: NativeQuestion, session: String) {
        guard question.kind == "question", !question.id.isEmpty else { return nil }
        self.init(question.target)
        let identity = [session, question.id, question.text, question.target.executionID, question.target.turnID ?? ""]
            + question.choices
        guard let data = try? JSONEncoder().encode(identity) else { return nil }
        questionFingerprint = Data(SHA256.hash(data: data)).base64EncodedString()
    }

    var previousRevision: Self? {
        guard revision > 0 else { return nil }
        var prior = self
        prior.revision -= 1
        return prior
    }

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
        let prefix = questionFingerprint == nil && conversation.hasPrefix("thread-draft-") &&
            UUID(uuidString: String(conversation.dropFirst("thread-draft-".count))) != nil ? "draft-" : ""
        return directory.appending(path: prefix + digest.map { String(format: "%02x", $0) }.joined() + ".json")
    }
}

@Observable @MainActor final class ChatDrafts {
    fileprivate(set) var draft = MessageDraft()
    private(set) var alternates: [MessageDraft] = []
    private(set) var edit: MessageDraft?
    private(set) var heldID: String?
    private(set) var storageProblem: String?
    var current: MessageDraft { edit ?? draft }
    private(set) var deliveries: [ChatDelivery] = []
    private(set) var latestSubmissionID: String?
    @ObservationIgnored private var workerThread: WorkerThreadDraft?
    private(set) var operation: String?
    private(set) var queueFailure: String?
    private var queueScope: ChatActionScope?
    var managing: Bool { operation != nil }

    func beginOperation(_ label: String, for target: NativeTarget) {
        queueScope = ChatActionScope(target)
        operation = label
        queueFailure = nil
    }

    func endOperation(for target: NativeTarget, failure: String? = nil) {
        guard queueScope == ChatActionScope(target) else { return }
        operation = nil
        queueFailure = failure
    }

    @ObservationIgnored private var lastWrite: Task<SaveResult, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    private nonisolated static let disk = DispatchQueue(label: "multplx.draft-storage", qos: .userInitiated)

    nonisolated static func flushPendingWrites() {
        disk.sync {}
    }

    var expanded = false
    var problem: String?
    @ObservationIgnored private var storage: (key: ChatDraftKey, file: URL, writer: Writer)?

    fileprivate func bind(to key: ChatDraftKey, directory: URL, attachments: ChatAttachmentStore) {
        do {
            let file = try key.file(in: directory)
            let manager = FileManager.default
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let startup = draft.hasContent || draft.busy
            let loaded = try Self.disk.sync { try Self.archive(for: key, file: file) }
            if let archive = loaded {
                workerThread = archive.workerThread
                let restored = archive.draft.restore(attachments)
                if startup {
                    // A typed startup draft and a recovered draft can coexist.
                    alternates.append(restored)
                } else {
                    draft = restored
                }
                alternates.append(contentsOf: archive.alternates.map { $0.restore(attachments) })
                edit = archive.edit?.restore(attachments)
                heldID = archive.heldID
                deliveries = (archive.deliveries ?? []).map { $0.restore(attachments) }
            }
            storage = (key, file, Writer(previous: loaded, store: attachments))
            observe(draft)
            alternates.forEach(observe)
            if let edit { observe(edit) }
            if startup { save() }
        } catch {
            storageProblem = "The saved draft couldn’t be opened. New changes are kept only in this window."
        }
    }

    private func observe(_ message: MessageDraft) {
        message.archived = true
        message.changed = { [weak self, weak message] in
            message?.archiveVersion = UUID()
            // Legacy held edits still require their marker to be durable before submission.
            self?.save(immediate: message?.deliveryID != nil)
        }
    }

    /// Prepare an editable suggestion without mixing in existing attachments
    /// or references. Switch saved drafts returns to the original first.
    func prepareUnsentDraft(_ text: String) -> Bool {
        guard !text.isEmpty, storageProblem == nil, edit == nil, heldID == nil, !managing,
              !draft.busy, !draft.unconfirmed, !draft.changingSettings else { return false }
        if draft.text == text && draft.attachments.isEmpty && !draft.hasReferences { return true }
        if draft.hasContent {
            alternates.insert(draft, at: 0)
            draft = MessageDraft()
            observe(draft)
        }
        draft.insertWidgetDraft(text)
        return true
    }

    func switchDraft() {
        guard !alternates.isEmpty, edit == nil, !draft.busy else { return }
        if draft.hasContent || draft.unconfirmed { alternates.append(draft) }
        draft = alternates.removeFirst()
        save()
    }

    /// The caller must verify the new held token in the refreshed projection.
    func beginEditing(_ item: NativeQueueItem, chatReferences: [ChatReference] = []) {
        guard item.held, edit == nil, !draft.busy else { return }
        let buffer = MessageDraft()
        let contents = ComposerSecretReference.contents(item.text)
        buffer.text = contents.prompt
        buffer.secretReferences = contents.references
        buffer.chatReferences = chatReferences
        buffer.attachments = item.attachments.map(ChatAttachment.init(reference:))
        observe(buffer)
        heldID = item.id
        edit = buffer
        save()
    }

    func finishEditing(_ id: String) {
        guard id == heldID else { return }
        edit?.changed = nil
        edit = nil
        heldID = nil
        save()
    }

    nonisolated static func isPrivate(_ url: URL, type: mode_t) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_uid == geteuid() && (info.st_mode & S_IFMT) == type && (info.st_mode & 0o077) == 0
            && (type != S_IFREG || info.st_nlink == 1)
    }

    fileprivate var hasSavedInput: Bool {
        draft.hasContent || draft.unconfirmed || edit != nil || !alternates.isEmpty || !deliveries.isEmpty
    }

    var retainsThread: Bool {
        hasSavedInput || current.busy || current.changingSettings || managing || storageProblem != nil
    }

    func bindThread(_ record: WorkerThreadDraft?) {
        guard workerThread != record else { return }
        workerThread = record
        if hasSavedInput { save() }
    }

    var canDiscardThread: Bool {
        draft.hasContent && !draft.unconfirmed && !draft.busy && !draft.changingSettings &&
            !managing && storageProblem == nil && deliveries.isEmpty && edit == nil && alternates.isEmpty
    }

    /// Consume just the reviewed local version. A concurrent save, in-flight
    /// delivery or a held edit must never be discarded by a sidebar button.
    func discardThread() throws {
        guard canDiscardThread, let storage else { throw NativeHostError.stale }
        let current = SavedMessage(draft)
        do {
            try Self.disk.sync { try storage.writer.discard(current, from: storage.key, file: storage.file) }
        } catch {
            throw WorkspaceFailure("This draft changed or couldn’t be saved. Reopen it to check.")
        }
        generation &+= 1
        lastWrite = nil
        draft.changed = nil
        draft = MessageDraft()
        observe(draft)
    }

    fileprivate func canLeave(_ key: ChatDraftKey) -> Bool {
        guard let storage, storage.key == key, storageProblem == nil else { return false }
        if lastWrite != nil, Self.disk.sync(execute: { storage.writer.result == .failed }) { return false }
        // A send can finish while the worker is hidden and remove its draft.
        guard hasSavedInput else { return !current.busy && !managing }
        return Self.isPrivate(storage.file.deletingLastPathComponent(), type: S_IFDIR)
            && Self.isPrivate(storage.file, type: S_IFREG)
    }

    fileprivate func move(to key: ChatDraftKey, directory: URL) throws {
        let file = try key.file(in: directory)
        guard let previous = storage, previous.file.deletingLastPathComponent() == directory else {
            throw ChatAttachmentError.invalidStorage
        }
        do {
            try Self.disk.sync {
                try previous.writer.move(from: previous.key, file: previous.file, to: key, destination: file)
            }
            storage = (key, file, previous.writer)
        } catch {
            throw ChatFailure.unavailable("The draft couldn’t move safely. Its original copy is retained.")
        }
    }

    /// Serialize immutable snapshots off the editor thread. A send must cross
    /// its own durability barrier before it can make any host request.
    private func save(immediate: Bool = true, claim: Claim? = nil) {
        guard let (key, file, writer) = storage else { return }
        let archive = Archive(key: key, draft: SavedMessage(draft), alternates: alternates.map(SavedMessage.init),
                              heldID: heldID, edit: edit.map(SavedMessage.init), deliveries: deliveries.map(SavedDelivery.init),
                              workerThread: workerThread)
        generation &+= 1
        let ticket = generation
        if immediate {
            lastWrite = nil
            saved(Self.disk.sync { writer.save(archive, to: file, claim: claim) })
            return
        }
        let (result, completion) = AsyncStream<SaveResult>.makeStream()
        Self.disk.async {
            completion.yield(writer.save(archive, to: file, claim: claim))
            completion.finish()
        }
        lastWrite = Task { [weak self] in
            for await outcome in result {
                if let self, self.generation == ticket {
                    self.saved(outcome)
                    self.lastWrite = nil
                }
                return outcome
            }
            return .failed
        }
    }

    private func saved(_ result: SaveResult) {
        let issue = result == .failed ? "Changes couldn’t be saved on this Mac. Keep the app open to retain the draft." : nil
        if storageProblem != issue { storageProblem = issue }
        if result == .changed { problem = Self.changedMessage }
    }

    private static let changedMessage = "This message changed in another window. Check that conversation before sending again."

    // Read metadata without binding a composer, rewriting its archive,
    // restoring attachments or moving the startup draft into another chat.
    nonisolated static func counts(for key: ChatDraftKey, in directory: URL) -> DraftCounts {
        do {
            let file = try key.file(in: directory)
            var info = stat()
            if lstat(directory.path, &info) != 0 && errno == ENOENT { return DraftCounts() }
            flushPendingWrites()
            guard let archive = try archive(for: key, file: file) else { return DraftCounts() }
            let saved = ([archive.draft] + archive.alternates).filter(\.containsInput)
            return DraftCounts(count: saved.count, heldID: archive.heldID)
        } catch {
            return DraftCounts(storageProblem: true)
        }
    }

    // Both the composer and the read-only count require exactly the same
    // private file, recipient key and held-edit pairing.
    nonisolated static func archive(for key: ChatDraftKey, file: URL) throws -> Archive? {
        guard isPrivate(file.deletingLastPathComponent(), type: S_IFDIR) else {
            throw ChatAttachmentError.invalidStorage
        }
        var info = stat()
        if lstat(file.path, &info) != 0 && errno == ENOENT { return nil }
        guard isPrivate(file, type: S_IFREG) else { throw ChatAttachmentError.invalidStorage }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file))
        let ids = archive.deliveries?.map(\.id) ?? []
        guard archive.key == key, (archive.edit == nil) == (archive.heldID == nil),
              !ids.contains(""), Set(ids).count == ids.count else {
            throw ChatAttachmentError.invalidStorage
        }
        return archive
    }
}

extension ChatDrafts {
    func stage(_ delivery: ChatDelivery, from source: MessageDraft?, replacing failedID: String?) throws {
        guard storage != nil, !deliveries.contains(where: { $0.id == delivery.id }) else {
            throw ChatFailure.unavailable(storageProblem ?? "Check this message before sending again.")
        }
        let claim: Claim? = source.map { .draft(SavedMessage($0)) } ?? failedID.map(Claim.retry)
        if let source {
            guard source === draft, !source.busy, !source.unconfirmed,
                  source.attachments == delivery.attachments, source.chatReferences == delivery.chatReferences,
                  source.submissionText == delivery.text else {
                throw NativeHostError.stale
            }
            // Keep the mounted NSTextView and move ownership in one archive write.
            source.changed = nil
            source.text = ""
            source.attachments = []
            source.chatReferences = []
            source.secretReferences = []
            source.error = nil
            observe(source)
        } else if let failedID {
            guard let index = deliveries.firstIndex(where: {
                $0.id == failedID && $0.state == .failed && !$0.missingAttachment
            }) else { throw NativeHostError.stale }
            deliveries.remove(at: index)
        }
        deliveries.append(delivery)
        latestSubmissionID = delivery.id
        save(immediate: false, claim: claim)
    }

    func beginSend(_ id: String) async throws {
        guard transition(id, from: [.pending], to: .sending), let barrier = lastWrite else {
            throw NativeHostError.stale
        }
        switch await barrier.value {
        case .saved: return
        case .changed:
            // Another viewer took ownership. Never offer a fresh-ID retry here.
            deliveries.removeAll { $0.id == id }
            problem = Self.changedMessage
            throw ChatFailure.unavailable(Self.changedMessage)
        case .failed:
            throw ChatFailure.unavailable("Couldn’t save this message. Check available storage and retry.")
        }
    }

    @discardableResult
    func transition(_ id: String, from expected: Set<ChatDeliveryState>, to state: ChatDeliveryState,
                    detail: String? = nil) -> Bool {
        guard let index = deliveries.firstIndex(where: { $0.id == id }), expected.contains(deliveries[index].state)
        else { return false }
        var delivery = deliveries[index]
        delivery.state = state
        delivery.detail = detail
        deliveries[index] = delivery
        save(immediate: false, claim: state == .sending ? .send(id) : nil)
        return true
    }

    func restoreFailed(_ id: String, original: SavedMessage? = nil) {
        guard !managing, !draft.busy, edit == nil,
              let index = deliveries.firstIndex(where: { $0.id == id && $0.state == .failed }) else { return }
        let delivery = deliveries.remove(at: index)
        if draft.hasContent || draft.unconfirmed { alternates.append(draft) }
        let buffer = MessageDraft()
        let contents = ComposerSecretReference.contents(delivery.text)
        buffer.text = original?.text ?? contents.prompt
        buffer.secretReferences = original?.secretReferences ?? contents.references
        buffer.attachments = delivery.attachments
        buffer.chatReferences = delivery.chatReferences
        buffer.missingAttachment = delivery.missingAttachment
        observe(buffer)
        draft = buffer
        save(immediate: false, claim: .retry(id))
    }

    func discardDelivery(_ id: String) {
        guard let index = deliveries.firstIndex(where: { $0.id == id }) else { return }
        deliveries.remove(at: index)
        save(immediate: false)
    }

    /// An edit can leave the queue before the next snapshot. A confirmed
    /// receipt is then our only copy of the revised prompt. A newer host
    /// row always wins, and an already settled delivery stays removed.
    func retainEdit(_ id: String, text: String, files: [String], chatReferences: [ChatReference] = [], in agent: NativeAgent) {
        guard storage?.key == ChatDraftKey(agent.target),
              !agent.queue.contains(where: { $0.clientMessageID == id }),
              !agent.messages.contains(where: { $0.role == "user" && $0.id == id }),
              let index = deliveries.firstIndex(where: { $0.id == id }) else { return }
        deliveries[index] = deliveries[index].projected(text: text, files: files, state: .accepted,
                                                         chatReferences: chatReferences)
        save(immediate: false)
    }

    fileprivate func reconcile(_ agent: NativeAgent) {
        if let queueScope, queueScope != ChatActionScope(agent.target) {
            self.queueScope = nil
            operation = nil
            queueFailure = nil
        }
        guard !deliveries.isEmpty else { return }
        // A reservation can roll back to the queue. Provider handoff also
        // remains in flight until a terminal user row or settlement receipt.
        let presented = Set(agent.messages.lazy.filter(\.settlesSubmission).map(\.id))
        let queued = Dictionary(agent.queue.compactMap { item in
            item.clientMessageID.map { ($0, item) }
        }, uniquingKeysWith: { first, _ in first })
        let reserved = Dictionary(agent.messages.lazy.filter {
            $0.role == "user" && !$0.settlesSubmission
        }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let remaining = deliveries.compactMap { item -> ChatDelivery? in
            if presented.contains(item.id) {
                return nil
            }
            if let row = queued[item.id] {
                return item.projected(text: row.text, files: row.attachments, state: .queued,
                                      chatReferences: agent.references(for: item.id))
            }
            if let row = reserved[item.id] {
                let uncertain = SteerStatus(rawValue: row.status) == .unconfirmed
                let state: ChatDeliveryState = uncertain ? (item.state == .checking ? .checking : .uncertain) : .accepted
                return item.projected(text: row.text, files: row.attachments, state: state,
                                      chatReferences: agent.references(for: item.id))
            }
            return item
        }
        guard deliveries != remaining else { return }
        deliveries = remaining
        save(immediate: false)
    }
}
