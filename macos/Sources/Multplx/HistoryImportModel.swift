import Foundation
import Observation

/// This model only exists while the user has opened the archive. Keep both
/// source selection and displayed text out of the workspace and composer.
@MainActor @Observable final class HistoryImportModel: Identifiable {
    struct Transcript: Decodable, Sendable {
        struct Message: Decodable, Sendable { let user: Bool, text: String }
        let provider: ChatHarness
        let project: String?
        let messages: [Message]

        // The host supplies the transcript's filtered working directory.
        // Preserve a redaction or a plain project name as a label only.
        var projectPath: String? {
            guard let project, project.contains("/") else { return nil }
            return project
        }
        var projectLabel: String {
            projectPath.map(WorkspaceLocation.pathLabel) ?? project ?? "Unknown project"
        }
    }

    struct Row: Decodable, Sendable {
        let digest: String
        let provider: ChatHarness
        let project: String?
        let title: String
    }

    private struct Archive: Decodable, Sendable {
        let rows: [Row]
        let folders: [String: String]
    }

    struct Preview: Decodable, Sendable {
        let digest: String
        let chat: Transcript
    }

    struct Choice {
        let url: URL
        let preview: Preview
        var selected = false
    }

    private struct Action: Encodable, Sendable {
        let kind: String
        var provider: ChatHarness?
        var path: String?
        var digest: String?
        var query: String?
    }
    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let action: Action
    }
    private struct Reply<T: Decodable & Sendable>: Decodable, Sendable { let value: T }

    let host: NativeHostStore
    let target: NativeTarget
    var provider = ChatHarness.codex
    var search = ""
    var busy = false
    var status: String?
    private(set) var removalNeedsCheck = false
    var rows: [Row] = []
    private var folders: [String: String] = [:]
    var folderHint: String? { folders[provider.rawValue] }
    var active: String?
    var transcript: Transcript?
    var choices: [Choice] = []
    var reviewing: Bool { !choices.isEmpty }
    var current: Bool { ExtensionSettings.current(host) == target }
    var source: URL? { choices.first { $0.preview.digest == active }?.url }

    init(host: NativeHostStore, target: NativeTarget) {
        self.host = host
        self.target = target
    }

    private func request<T: Decodable & Sendable>(_ action: Action) async throws -> T {
        guard current else { throw NativeHostError.stale }
        let reply: T = try await host.request("settings", Request(target: target, action: action))
        guard current else { throw NativeHostError.stale }
        return reply
    }

    private func write(_ action: Action) async throws {
        guard current else { throw NativeHostError.stale }
        let receipt: NativeReceipt = try await host.request("settings", Request(target: target, action: action))
        guard receipt.status == "saved" else {
            throw NativeHostError(code: "unconfirmed", message: "Check the imported chats before trying again.")
        }
    }

    private func load(_ digest: String) async throws {
        active = nil
        transcript = nil
        let reply: Reply<Transcript> = try await request(Action(kind: "history_read", digest: digest))
        transcript = reply.value
        active = digest
    }

    private func list(prefer digest: String? = nil) async throws {
        guard search.utf8.count <= 512 else { throw WorkspaceFailure("Search with a shorter phrase.") }
        let reply: Reply<Archive> = try await request(Action(kind: "history_list", query: search))
        removalNeedsCheck = false
        active = nil
        transcript = nil
        folders = reply.value.folders
        rows = reply.value.rows.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        if let row = rows.first(where: { $0.digest == digest }) ?? rows.first {
            try await load(row.digest)
        }
    }

    func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        status = nil
        let previous = reviewing ? nil : active
        choices = []
        if previous == nil { active = nil; transcript = nil }
        do { try await list(prefer: previous) }
        catch { status = ExtensionSettings.message(error, writing: false) }
    }

    func open(_ digest: String) async {
        guard !busy else { return }
        if let choice = choices.first(where: { $0.preview.digest == digest }) {
            active = digest
            transcript = choice.preview.chat
        } else if !reviewing {
            busy = true
            defer { busy = false }
            do { try await load(digest) }
            catch { status = ExtensionSettings.message(error, writing: false) }
        }
    }

    func review(_ files: [URL]) async {
        guard !busy, !reviewing, !files.isEmpty else { return }
        guard files.count <= 16, files.allSatisfy(\.isFileURL) else {
            status = "Choose up to 16 local transcripts at a time."
            return
        }
        busy = true
        defer { busy = false }
        var warnings: [String] = []
        var pending: [Choice] = []
        for file in files {
            do {
                let reply: Reply<Preview> = try await request(
                    Action(kind: "history_review", provider: provider, path: file.path))
                guard !pending.contains(where: { $0.preview.digest == reply.value.digest }) else { continue }
                pending.append(Choice(url: file, preview: reply.value))
            } catch {
                warnings.append("\(file.lastPathComponent) — \(ExtensionSettings.message(error, writing: false))")
                if !current { break }
            }
        }
        status = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
        if let first = pending.first, current {
            choices = pending
            transcript = first.preview.chat
            active = first.preview.digest
        }
    }

    func save() async {
        let selected = choices.filter(\.selected)
        guard current, !busy, !selected.isEmpty else { return }
        busy = true
        defer { busy = false }
        var saved: [String] = []
        var note: String?
        for choice in selected {
            do {
                try await write(Action(kind: "history_import", provider: choice.preview.chat.provider,
                                       path: choice.url.path, digest: choice.preview.digest))
                saved.append(choice.preview.digest)
            } catch {
                note = "\(saved.count) confirmed. Stopped at \(choice.url.lastPathComponent). " +
                    ExtensionSettings.message(error, writing: true)
                break
            }
        }
        choices = []
        active = nil
        transcript = nil
        search = ""
        status = note ?? "Saved to Imported chats. Identical copies appear once."
        do { try await list(prefer: saved.first) }
        catch { status = (status ?? "") + " " + ExtensionSettings.message(error, writing: false) }
    }

    func remove(_ digest: String) async {
        guard !busy, !reviewing, !removalNeedsCheck, active == digest else { return }
        busy = true
        defer { busy = false }
        status = nil
        do {
            try await write(Action(kind: "history_remove", digest: digest))
        } catch {
            removalNeedsCheck = MutationOutcome.afterDispatch(error) == .uncertain
            status = removalNeedsCheck
                ? "Removal unconfirmed. Check the list before trying again."
                : ExtensionSettings.message(error, writing: true)
            return
        }
        rows.removeAll { $0.digest == digest }
        transcript = nil
        active = nil
        status = "Removed the imported copy."
        do { try await list() }
        catch { status = "Removed the imported copy. Search again to refresh the list." }
    }
}
