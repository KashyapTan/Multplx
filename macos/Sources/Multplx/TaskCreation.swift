import CryptoKit
import Foundation
import Observation

enum TaskCreationRole: String, Codable, CaseIterable {
    case researcher, implementer, reviewer, coordinator
}

struct TaskCreationItem: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var text = ""
    var role = TaskCreationRole.researcher
    var projectID: String?
    var provider = ""
    var model = ""
    var holdSeconds: UInt64 = 0

    static func suggested(_ snapshot: NativeHostSnapshot) -> Self {
        let main = snapshot.main
        let ready = snapshot.providers.filter { $0.state == "connected" && !$0.models.isEmpty }
        var item = Self(projectID: main?.projectID)
        if let choice = ready.first(where: { $0.id == main?.provider }) ?? ready.first {
            item.provider = choice.id
            item.model = main?.provider == choice.id && choice.models.contains(main?.requestedModel ?? "")
                ? main?.requestedModel ?? "" : choice.models.first ?? ""
        }
        return item
    }

    var title: String {
        let custom = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        let first = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isNewline }
        return first.isEmpty ? "Untitled task" : String(first.prefix(64))
    }

    func denialExpiry(in snapshot: NativeHostSnapshot) -> Date? {
        // The host resolves role defaults. Never infer another provider's
        // allowance when a choice is still ambiguous.
        let matches = snapshot.providers.filter {
            provider.isEmpty ? ($0.state == "connected" && !$0.models.isEmpty) : $0.id == provider
        }
        return matches.count == 1 ? matches[0].denialExpiry() : nil
    }

    func issue(in snapshot: NativeHostSnapshot) -> String? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Describe the task." }
        if text.contains("\0") || name.contains("\0") || text.utf8.count > 65_536 || title.utf8.count > 65_536 {
            return "Use plain text up to 64 KB per task."
        }
        if role == .implementer && projectID == nil { return "Choose a project for implementation." }
        if let projectID, snapshot.projects.filter({ $0.id == projectID }).count != 1 {
            return "This project is unavailable. Choose a project again."
        }
        if holdSeconds > 86_400 || (holdSeconds > 0 && role != .researcher) {
            return "Only researchers can wait, for up to 24 hours."
        }
        let ready = snapshot.providers.filter { $0.state == "connected" && !$0.models.isEmpty }
        if ready.isEmpty { return "Connect a provider with an available model in Chat." }
        if denialExpiry(in: snapshot) != nil { return UsageDenialNotice.message }
        if provider.isEmpty && model.isEmpty { return nil } // Resolve the role's defaults in the host.
        guard let match = ready.first(where: { $0.id == provider }) else {
            return "Choose a connected provider."
        }
        if !model.isEmpty && !match.models.contains(model) { return "Choose an available model." }
        return nil
    }
}

struct TaskCreationBatch: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var target: NativeTarget
    var items: [TaskCreationItem]

    struct Payload: Encodable, Sendable {
        let target: NativeTarget
        let items: [TaskCreationItem]
    }

    var payload: Payload {
        Payload(target: target, items: items.map { item in
            var value = item
            value.name = item.title
            return value
        })
    }

    func issue(in snapshot: NativeHostSnapshot) -> String? {
        guard let main = snapshot.main, !main.archived, main.target == target,
              target.homeID == snapshot.homeID, target.ownerID == snapshot.ownerID else {
            return "Main chat changed. Review the current conversation before creating tasks."
        }
        guard !items.isEmpty, Set(items.map(\.id)).count == items.count else { return "Check the task list." }
        for (index, item) in items.enumerated() {
            if let issue = item.issue(in: snapshot) {
                return items.count == 1 ? issue : "Task \(index + 1) · \(issue)"
            }
        }
        return nil
    }

    // IDs are local to a parent and may repeat. Never infer an authority to
    // act on a child from this display-only lookup, even after a saved receipt.
    func observation(for item: TaskCreationItem, in snapshot: NativeHostSnapshot) -> NativeAgent? {
        guard snapshot.homeID == target.homeID, snapshot.main?.target.conversationID == target.conversationID else {
            return nil
        }
        let matches = snapshot.agents.filter {
            $0.parentID == target.conversationID && $0.target.taskID == item.id
        }
        guard matches.count == 1, let agent = matches.first, agent.target.ownerID == snapshot.ownerID,
              agent.projectID == item.projectID, agent.role == item.role.rawValue,
              agent.name == item.title, item.provider.isEmpty || agent.provider == item.provider else { return nil }
        return agent
    }
}

/// Local UI state only. Persist the entire immutable intent before crossing
/// the transport boundary. A crash at any later point leaves a locked request.
@MainActor @Observable final class TaskCreationModel {
    private struct Archive: Codable {
        var draft: TaskCreationBatch?
        var pending: [TaskCreationBatch] = []
    }

    private var archive = Archive()
    private(set) var sending = false
    private(set) var checking = false
    private(set) var receipt: NativeReceipt?
    private(set) var problem: String?
    private(set) var storageProblem: String?
    private(set) var selectedRequest: String?
    @ObservationIgnored private var file: URL?
    @ObservationIgnored private var previous: Data?

    var draft: TaskCreationBatch? { archive.draft }
    var pending: [TaskCreationBatch] { archive.pending }
    var displayed: TaskCreationBatch? {
        if let selectedRequest { return pending.first { $0.id == selectedRequest } }
        return draft
    }

    func open(_ host: NativeHostStore) {
        guard file == nil, let snapshot = host.snapshot, let main = snapshot.main else { return }
        let directory = host.home.deletingLastPathComponent().appending(path: "TaskDrafts")
        let hash = SHA256.hash(data: Data(main.target.homeID.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = directory.appending(path: hash + ".json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            previous = try read(url)
            if let previous {
                let state = try JSONDecoder().decode(Archive.self, from: previous)
                guard (state.pending + [state.draft].compactMap { $0 }).allSatisfy({
                    $0.target.homeID == main.target.homeID && $0.target.taskID == "main" && !$0.items.isEmpty
                }) else { throw CocoaError(.fileReadCorruptFile) }
                archive = state
            }
            file = url
            storageProblem = nil
            if draft == nil {
                selectedRequest = pending.last?.id
                archive.draft = Self.blank(snapshot)
            }
        } catch {
            storageProblem = "Couldn’t open the private task drafts. Your existing drafts are unchanged."
        }
    }

    private static func blank(_ snapshot: NativeHostSnapshot) -> TaskCreationBatch? {
        guard let main = snapshot.main else { return nil }
        return TaskCreationBatch(target: main.target, items: [.suggested(snapshot)])
    }

    func edit(_ batch: TaskCreationBatch) {
        guard !sending, selectedRequest == nil, batch.id == draft?.id, !batch.items.isEmpty else { return }
        archive.draft = batch
        problem = nil
        save()
    }

    func show(_ id: String?) {
        guard !sending, receipt == nil else { return }
        selectedRequest = id
        problem = nil
    }

    func review(_ target: NativeTarget) {
        guard var batch = draft, batch.target.homeID == target.homeID,
              batch.target.conversationID == target.conversationID,
              batch.target.taskID == target.taskID else { return }
        batch.target = target
        edit(batch)
    }

    func discardDraft(_ snapshot: NativeHostSnapshot) {
        guard !sending, selectedRequest == nil else { return }
        archive.draft = Self.blank(snapshot)
        problem = nil
        save()
    }

    func issue(_ host: NativeHostStore) -> String? {
        guard host.isReady, let snapshot = host.snapshot else {
            return host.problem?.message ?? "Reconnect to the workspace before creating tasks."
        }
        return draft?.issue(in: snapshot)
    }

    func submit(_ host: NativeHostStore) async {
        guard !sending, selectedRequest == nil, let batch = draft, let snapshot = host.snapshot else { return }
        if let issue = issue(host) { problem = issue; return }
        let payload = batch.payload
        do {
            // Leave enough room for the read-only lookup of this exact intent.
            let check = Inspection(target: batch.target, originalTarget: batch.target,
                                   requestID: batch.id, items: payload.items)
            _ = try NativeRequest(id: UUID().uuidString, operation: "inspect_batch", payload: check).bytes()
        } catch {
            problem = error.localizedDescription
            return
        }
        archive.pending.append(batch)
        archive.draft = nil
        guard save() else {
            archive.pending.removeLast()
            archive.draft = batch
            return
        }
        sending = true
        selectedRequest = batch.id
        problem = nil
        defer { sending = false }
        do {
            let result: NativeReceipt = try await host.request("batch", payload, id: batch.id)
            guard result.id == batch.id, result.status == "saved" else { throw NativeHostError.invalidFrame }
            receipt = result
            // Keep the review visible until dismissal. The host owns the durable tasks.
        } catch let error as NativeHostError where Self.rejected.contains(error.code) {
            archive.pending.removeLast()
            var restored = batch
            restored.id = UUID().uuidString
            archive.draft = restored
            selectedRequest = nil
            problem = error.message
            save()
        } catch {
            archive.draft = Self.blank(snapshot)
            problem = "Delivery unconfirmed. Check Tasks before creating similar work. Nothing will be resent."
        }
    }

    private struct Inspection: Encodable, Sendable {
        let target, originalTarget: NativeTarget
        let requestID: String
        let items: [TaskCreationItem]
    }

    func inspect(_ host: NativeHostStore) async {
        guard !sending, selectedRequest != nil, let batch = displayed, receipt == nil else { return }
        sending = true
        checking = true
        defer { sending = false; checking = false }
        await host.refresh()
        guard host.isReady, let target = host.snapshot?.main?.target,
              target.homeID == batch.target.homeID, target.taskID == batch.target.taskID,
              target.conversationID == batch.target.conversationID else {
            problem = "Reconnect to the original workspace to check delivery."
            return
        }
        let payload = Inspection(target: target, originalTarget: batch.target,
                                 requestID: batch.id, items: batch.payload.items)
        do {
            let result: NativeReceipt = try await host.request("inspect_batch", payload)
            guard result.status == "saved" else { throw NativeHostError.invalidFrame }
            receipt = result
            problem = nil
        } catch {
            problem = "Delivery is still unconfirmed. Nothing was resent. " + error.localizedDescription
        }
    }

    func finish() -> Bool {
        guard !sending else { return false }
        if receipt != nil {
            let prior = archive.pending
            archive.pending.removeAll { $0.id == selectedRequest }
            if save() { return true }
            archive.pending = prior
            return false
        }
        if selectedRequest != nil || file == nil { return true }
        return storageProblem == nil || save()
    }

    private static let rejected: Set<String> = [
        "stale_target", "invalid_state", "unsupported", "overloaded", "frame_too_large", "hello_required"
    ]

    private func read(_ url: URL) throws -> Data? {
        let directory = url.deletingLastPathComponent()
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw CocoaError(.fileReadNoPermission) }
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    @discardableResult private func save() -> Bool {
        do {
            guard let file, try read(file) == previous else {
                storageProblem = "These drafts changed in another window. Copy your text before closing."
                return false
            }
            let data = try JSONEncoder().encode(archive)
            let temporary = file.deletingLastPathComponent().appending(path: UUID().uuidString)
            let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { close(fd); unlink(temporary.path) }
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
            guard rename(temporary.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            previous = data
            storageProblem = nil
            return true
        } catch {
            storageProblem = "Couldn’t save the draft. Check storage and try again."
            return false
        }
    }
}
