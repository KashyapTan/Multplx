import Darwin
import SwiftUI

/// The host verifies the lease and supplies the path, branch, base, HEAD and
/// bounded tracked diff together. A project registration path is never used.
struct ProjectWorkSnapshot {
    private struct Artifact: Decodable, Sendable {
        let evidenceID: String
        let text: String
        let truncated: Bool
        enum CodingKeys: String, CodingKey {
            case evidenceID = "evidence_id", text, truncated
        }
    }

    let directory: URL
    let path: String
    let summary: String
    let truncated: Bool

    @MainActor static func current(_ target: NativeTarget, host: NativeHostStore) -> Bool {
        host.hasLiveSnapshot && target.ownerID == host.snapshot?.ownerID && target.taskID != "main"
            && host.snapshot?.agents.contains { $0.target == target && (!$0.archived || $0.state == "retired") && $0.projectID != nil } == true
    }

    @MainActor static func read(_ target: NativeTarget, host: NativeHostStore) async throws -> Self {
        guard await host.readySnapshot(for: target) != nil, current(target, host: host) else {
            throw NativeHostError.stale
        }
        let reply: Artifact = try await host.request("read_work", NativeTargetPayload(target: target))
        try Task.checkCancellation()
        guard await host.readySnapshot(for: target) != nil, current(target, host: host) else {
            throw NativeHostError.stale
        }
        let parts = reply.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard reply.evidenceID == "work", parts.count == 2, parts[1].hasPrefix("Branch "),
              parts[0].hasPrefix("/"), parts[0].count > 1,
              !parts[0].contains(where: { $0.isNewline }) else { throw NativeHostError.invalidFrame }
        let path = String(parts[0])
        let directory = try await verifiedDirectory(path)
        try Task.checkCancellation()
        guard await host.readySnapshot(for: target) != nil, current(target, host: host) else {
            throw NativeHostError.stale
        }
        // A retired worktree receipt repeats the recovery path as its final line.
        // Keep the exact first line for copying. Live Git output stays verbatim.
        var summary = String(parts[1])
        let suffix = "\n" + path
        if host.snapshot?.agents.contains(where: { $0.target == target && $0.state == "retired" }) == true,
           summary.utf8.suffix(suffix.utf8.count).elementsEqual(suffix.utf8) {
            summary.removeLast(suffix.count)
        }
        return Self(directory: directory, path: path, summary: summary, truncated: reply.truncated)
    }

    // The host sends the physical checkout path. Foundation can display an
    // existing /private/tmp checkout as /tmp, so compare physical bytes instead.
    private static func verifiedDirectory(_ path: String) async throws -> URL {
        guard !path.utf8.contains(0),
              path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                  .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let physical = realpath(path, nil) else { throw NativeHostError.invalidFrame }
        defer { free(physical) }
        var metadata = stat()
        guard String(cString: physical).utf8.elementsEqual(path.utf8),
              lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
            throw NativeHostError.invalidFrame
        }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    func cleanupLabel(_ receipt: String) -> String {
        let prefix = "Worktree retained at " + path + ". "
        guard receipt.utf8.starts(with: prefix.utf8) else { return receipt }
        return "Worktree retained. " + receipt.dropFirst(prefix.count)
    }

    static func recoveryPath(_ receipt: String) -> String? {
        let prefix = "Agent retired. Branch and files kept on disk at "
        guard receipt.hasPrefix(prefix + "/"), receipt.hasSuffix(".") else { return nil }
        let path = String(receipt.dropFirst(prefix.count).dropLast())
        return path.count > 1 && path.rangeOfCharacter(from: .controlCharacters) == nil ? path : nil
    }

    @MainActor static func canReviewCleanup(_ target: NativeTarget, host: NativeHostStore) -> Bool {
        guard current(target, host: host), let snapshot = host.snapshot,
              let agent = snapshot.agents.first(where: { $0.target == target }) else { return false }
        return target.turnID == nil && agent.queue.isEmpty
            && ["idle", "completed", "failed", "cancelled", "interrupted"].contains(agent.state)
            && !snapshot.questions.contains { $0.target == target && $0.status == "pending" }
    }

    @MainActor static func reviewCleanup(_ target: NativeTarget, host: NativeHostStore) async throws -> String {
        guard await host.readySnapshot(for: target) != nil, canReviewCleanup(target, host: host) else {
            throw NativeHostError.stale
        }
        let reply: NativeReceipt = try await host.request("cleanup", NativeTargetPayload(target: target))
        guard await host.readySnapshot(for: target) != nil, current(target, host: host) else {
            throw NativeHostError.stale
        }
        guard reply.status == "saved" else { throw WorkspaceFailure(reply.message) }
        return reply.message
    }
}

struct ProjectWorkReview: View {
    @Environment(NativeHostStore.self) private var host
    let target: NativeTarget
    @State private var selected: NativeTarget?

    var body: some View {
        Button("Review work") { selected = target }
            .font(.astra(.body))
            .disabled(!ProjectWorkSnapshot.current(target, host: host))
            .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                if let selected {
                    ProjectWorkSheet(target: selected, host: host)
                }
            }
    }
}

private struct ProjectWorkSheet: View {
    let target: NativeTarget
    let host: NativeHostStore
    @Environment(\.dismiss) private var dismiss
    @State private var work: ProjectWorkSnapshot?
    @State private var message: String?
    @State private var busy = false

    private var retired: Bool {
        host.snapshot?.agents.contains { $0.target == target && $0.state == "retired" } == true
    }

    var body: some View {
        let current = ProjectWorkSnapshot.current(target, host: host)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review work").font(.astra(.headline))
                Spacer()
                AstraRefreshIndicator(refreshing: busy, label: "Checking work")
                AstraIconButton("Refresh", icon: "refresh") { Task { await load() } }.disabled(!current || busy)
                Button("Keep") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if !current {
                Text("This assignment changed. Close the review and check the current agent.")
            } else {
                if let work {
                    HStack {
                        Text(retired ? "Recovery folder" : "Worktree").font(.astra(.body, weight: .medium))
                        WorkspacePathButton(path: work.path, actionLabel: retired ? "Copy recovery folder path" : "Copy worktree path")
                        Spacer()
                        AstraIconButton("Reveal work in Finder", icon: "reveal") { Task { await load(reveal: true) } }
                        if !retired {
                            let available = ProjectWorkSnapshot.canReviewCleanup(target, host: host)
                            Button("Review cleanup") { Task { await cleanup() } }
                                .disabled(!available)
                                .help(available ? "Review cleanup without deleting files" : "Finish pending work before reviewing cleanup.")
                        }
                    }.disabled(busy)
                    if !retired {
                        Text("Cleanup review keeps all files. The diff omits submodules and untracked file contents.")
                            .foregroundStyle(AstraStyle.muted)
                    }
                    if work.truncated {
                        AstraLabel("Partial diff. Reveal the folder in Finder for all changes.", icon: "circle-alert")
                    }
                    AstraScrollView([.horizontal, .vertical]) {
                        Text(verbatim: work.summary).font(.astra(.body)).textSelection(.enabled)
                            .fixedSize().padding(12)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).astraCard()
                }
                if let message { Text(verbatim: message).textSelection(.enabled) }
            }
        }
        .font(.astra(.body))
        .padding(20).frame(minWidth: 490, idealWidth: 700, minHeight: 280, idealHeight: 500)
        .astraPanel().task { await load() }
        .astraModalClose()
    }

    private func load(reveal: Bool = false) async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let fresh = try await ProjectWorkSnapshot.read(target, host: host)
            if reveal {
                guard fresh.directory == work?.directory else { throw NativeHostError.stale }
                NSWorkspace.shared.activateFileViewerSelecting([fresh.directory])
            }
            work = fresh
        } catch {
            work = nil
            message = error.localizedDescription
        }
    }

    private func cleanup() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let receipt = try await ProjectWorkSnapshot.reviewCleanup(target, host: host)
            message = work?.cleanupLabel(receipt) ?? receipt
        }
        catch { message = error.localizedDescription }
    }
}
