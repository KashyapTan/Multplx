import AppKit

struct MacAppUpdateScope: Equatable, Sendable {
    let target: NativeTarget
    let cursor: UInt64
    let expected: String

    init(_ snapshot: NativeHostSnapshot, rows: [UpdateComponent], current: MacAppRelease) throws {
        try self.init(snapshot, rows: rows, label: current.label)
    }

    init(_ snapshot: NativeHostSnapshot, rows: [UpdateComponent], label: String) throws {
        guard snapshot.service == "foreground", !snapshot.readOnly,
              let main = snapshot.main, main.target.ownerID == snapshot.ownerID,
              main.target.homeID == snapshot.homeID else { throw UpdateIssue.ownership }
        guard snapshot.permitsIdleTransition else { throw UpdateIssue.busy }
        let pair = rows.filter { $0.component == "app" || $0.component == "runtime" }
        guard pair.count == 2, let app = pair.first(where: { $0.component == "app" }),
              pair.contains(where: { $0.component == "runtime" }), LegacyAction.valid(app.expected),
              pair.allSatisfy({ $0.expected == app.expected && $0.state == "current"
                  && $0.version == label && $0.candidate == nil }) else { throw UpdateIssue.changed }
        target = main.target
        cursor = snapshot.cursor
        expected = app.expected
    }

    @MainActor static func review(_ host: NativeHostStore, current: MacAppRelease) async throws -> Self {
        try await review(host, label: current.label, identifier: MacAppRelease.product)
    }

    @MainActor static func components(_ host: NativeHostStore, target: NativeTarget) async throws -> [UpdateComponent] {
        struct Reply: Decodable, Sendable {
            struct Status: Decodable, Sendable { let components: [UpdateComponent] }
            let value: Status
        }
        let reply: Reply = try await host.request("update",
            UpdateRequest(target: target, action: .init(kind: "status")))
        return reply.value.components
    }

    @MainActor static func review(_ host: NativeHostStore, label: String, identifier: String) async throws -> Self {
        await host.refresh()
        guard host.isReady, let snapshot = host.snapshot, let target = snapshot.main?.target,
              snapshot.service == "foreground", host.background.status.allowsForeground,
              MacAppUpdateLaunch.onlyCopy(identifier: identifier) else { throw UpdateIssue.ownership }
        let rows = try await components(host, target: target)
        guard host.isReady, host.snapshot?.cursor == snapshot.cursor,
              host.snapshot?.main?.target == target else { throw UpdateIssue.changed }
        return try Self(snapshot, rows: rows, label: label)
    }
}

@MainActor
extension MacAppUpdateScope {
    private static func checkLocalWrites(_ workspace: Workspace, identifier: String) throws {
        guard identifier == MacAppRelease.product || workspace.sheet == nil,
              workspace.providerConnections.updates.working == nil,
              workspace.host.background.status.allowsForeground,
              MacAppUpdateLaunch.onlyCopy(identifier: identifier)
        else { throw UpdateIssue.busy }
        guard NSApp.windows.allSatisfy({ $0.makeFirstResponder(nil) }),
              !workspace.chat.hasChatWrites, workspace.chat.drafts.canCloseForUpdate() else {
            throw HomebrewUpdateIssue.drafts
        }
        guard !workspace.copyTrayWrites.busy, workspace.widgetNotes.finishSaving() else {
            throw HomebrewUpdateIssue.saving
        }
    }

    static func prepare(_ workspace: Workspace, identifier: String = MacAppRelease.product) async throws {
        try checkLocalWrites(workspace, identifier: identifier)
        if workspace.widgets.awake.needsCleanup {
            guard await workspace.widgets.awake.prepareToQuit(), !workspace.widgets.awake.needsCleanup else {
                throw HomebrewUpdateIssue.awake
            }
            try checkLocalWrites(workspace, identifier: identifier)
        }
        try Task.checkCancellation()
    }
}
