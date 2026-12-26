import ScrollChrome
import AppKit
import SwiftUI

struct MacAppUpdateScope: Equatable, Sendable {
    let target: NativeTarget
    let cursor: UInt64
    let expected: String

    init(_ snapshot: NativeHostSnapshot, rows: [UpdateComponent], current: MacAppRelease) throws {
        guard snapshot.service == "foreground", !snapshot.readOnly,
              let main = snapshot.main, main.target.ownerID == snapshot.ownerID,
              main.target.homeID == snapshot.homeID else { throw UpdateIssue.ownership }
        guard snapshot.permitsIdleTransition else { throw UpdateIssue.busy }
        let pair = rows.filter { $0.component == "app" || $0.component == "runtime" }
        guard pair.count == 2, let app = pair.first(where: { $0.component == "app" }),
              pair.contains(where: { $0.component == "runtime" }), LegacyAction.valid(app.expected),
              pair.allSatisfy({ $0.expected == app.expected && $0.state == "current"
                  && $0.version == current.label && $0.candidate == nil }) else { throw UpdateIssue.changed }
        target = main.target
        cursor = snapshot.cursor
        expected = app.expected
    }

    @MainActor static func review(_ host: NativeHostStore, current: MacAppRelease) async throws -> Self {
        struct Reply: Decodable, Sendable {
            struct Status: Decodable, Sendable { let components: [UpdateComponent] }
            let value: Status
        }
        await host.refresh()
        guard host.isReady, let snapshot = host.snapshot, let target = snapshot.main?.target,
              snapshot.service == "foreground", host.background.status.allowsForeground,
              MacAppUpdateLaunch.onlyCopy() else { throw UpdateIssue.ownership }
        let reply: Reply = try await host.request("update",
            UpdateRequest(target: target, action: .init(kind: "status")))
        guard host.isReady, host.snapshot?.cursor == snapshot.cursor,
              host.snapshot?.main?.target == target else { throw UpdateIssue.changed }
        return try Self(snapshot, rows: reply.value.components, current: current)
    }
}

@MainActor
struct MacAppUpdateView: View {
    let workspace: Workspace
    @Binding var requested: Bool

    init(workspace: Workspace, requested: Binding<Bool> = .constant(false)) {
        self.workspace = workspace
        _requested = requested
    }

    @State private var message: String?
    @State private var busy = false

    private var supported: Bool {
        !workspace.demo && Bundle.main.bundleIdentifier == MacAppRelease.product &&
            Bundle.main.infoDictionary?["MultplxChannel"] as? String == "release" &&
            (try? MacAppRelease.installation(Bundle.main.bundleURL)) != nil
    }

    @AppStorage(MacPreference.automaticUpdateChecks.rawValue) private var automatic = false
    @Environment(\.settingsPageActive) private var active

    private var tap: HomebrewUpdateCheck? {
        workspace.demo ? nil : HomebrewUpdateCheck.current
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: AppBrand.workspaceMark).renderingMode(.template).resizable()
                    .scaledToFit().frame(width: 20, height: 16).foregroundStyle(AstraStyle.muted)
                    .accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { nameAndBuild }
                    VStack(alignment: .leading, spacing: 4) { nameAndBuild }
                }
                Spacer(minLength: 0)
                AstraRefreshIndicator(refreshing: busy, label: "Checking updates")
                if let tap {
                    Button("Check for updates") { Task { await check(tap) } }
                        .disabled(busy || workspace.widgets.quitting)
                        .accessibilityIdentifier("settings-check-for-updates")
                } else if supported {
                    Button("Choose Update…") { choose() }
                        .disabled(busy || workspace.widgets.quitting || !workspace.host.hasLiveSnapshot)
                        .accessibilityIdentifier("settings-choose-update")
                }
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            .settingsTarget("tools.updates")
            if let message {
                Text(verbatim: message).textSelection(.enabled)
                    .font(SettingsLayout.secondaryFont).padding(.bottom, 14)
            } else if tap == nil {
                Text(verbatim: explanation).font(SettingsLayout.secondaryFont)
                    .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 14)
            }
            if tap != nil {
                Divider()
                PreferenceSwitch(title: "Automatic checks",
                                 detail: "Compare the installed version with the public \(HomebrewUpdateCheck.channelName) formula on GitHub when you open this page. Updates stay manual.",
                                 identifier: "settings-automatic-updates", isOn: $automatic)
                    .settingsTarget("tools.automatic")
            }
        }
        .task(id: active && automatic) {
            guard active, automatic, let tap else { return }
            await check(tap)
        }
        .onChange(of: requested, initial: true) { _, value in
            guard value else { return }
            requested = false
            if supported, workspace.host.hasLiveSnapshot, !busy { choose() }
        }
    }

    @ViewBuilder private var nameAndBuild: some View {
        Text("Multplx")
        Text(verbatim: tap.map { "\(HomebrewUpdateCheck.channelName) · Build \($0.installed)" } ?? RuntimeSetup.version)
            .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
    }

    private var explanation: String {
        if supported {
            return workspace.host.hasLiveSnapshot
                ? "Choose a downloaded release to verify it before installing."
                : "Reconnect the workspace to verify a downloaded release."
        }
        if Bundle.main.infoDictionary?["MultplxChannel"] as? String == HomebrewUpdateCheck.channel {
            return "\(HomebrewUpdateCheck.channelName) build unavailable. Open the installed app with multplx --app to check for updates."
        }
        return UpdateIssue.unsupported.localizedDescription
    }

    private func check(_ tap: HomebrewUpdateCheck) async {
        guard !busy, !workspace.widgets.quitting, !Task.isCancelled else { return }
        busy = true
        defer { busy = false }
        do {
            let latest = try await tap.latest()
            guard !Task.isCancelled else { return }
            message = tap.status(latest)
        } catch {
            if !Task.isCancelled {
                message = "Couldn’t verify the \(HomebrewUpdateCheck.channelName) formula. Check your connection and try again."
            }
        }
    }

    private func choose() {
        guard supported, !workspace.widgets.quitting, !MacAppUpdateLaunch.installing else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a newer Multplx app"
        panel.prompt = "Review Update"
        panel.allowedContentTypes = [.applicationBundle]
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await review(url) }
    }

    private func review(_ source: URL) async {
        guard !workspace.widgets.quitting, !MacAppUpdateLaunch.installing else { return }
        busy = true
        MacAppUpdateLaunch.installing = true
        defer {
            busy = false
            MacAppUpdateLaunch.installing = false
        }
        let host = workspace.host
        let app = Bundle.main.bundleURL
        do {
            message = "Checking both releases…"
            let (current, candidate) = try await Task.detached {
                try MacAppRelease.installation(app)
                let current = try MacAppRelease.validated(app, running: true)
                let candidate = try MacAppRelease.validated(source)
                try current.accepts(candidate)
                return (current, candidate)
            }.value
            let scope = try await MacAppUpdateScope.review(host, current: current)
            let prompt = NSAlert()
            prompt.messageText = "Install Multplx \(candidate.label) and reopen?"
            prompt.informativeText = "This replaces \(current.label) and its private runtime. Multplx keeps the previous build, messages, projects and settings. Review the new build in Updates & recovery after reopening.\n\nVerified developer team \(candidate.team)"
            prompt.reviewFiles([.init(title: "Installed app", path: app.path), .init(title: "Update", path: source.path)])
            prompt.addButton(withTitle: "Install and Reopen")
            prompt.addButton(withTitle: "Later")
            message = nil
            guard prompt.runModal(outsideCancel: .alertSecondButtonReturn) == .alertFirstButtonReturn else { return }
            let record = MacAppUpdateTransaction(id: UUID(), app: app, current: current, candidate: candidate,
                                                 target: scope.target, cursor: scope.cursor, parent: getpid())
            message = "Preparing the verified app…"
            try await Task.detached {
                try record.stage(from: source) { try MacAppRelease.validated($0) }
            }.value
            do {
                guard try await MacAppUpdateScope.review(host, current: current) == scope else {
                    throw UpdateIssue.changed
                }
                try await workspace.widgets.handoff.requestUpdate {
                    guard !workspace.copyTrayWrites.busy else {
                        try record.archiveRecord()
                        message = "Update deferred. Wait for Copy Tray to finish saving, then try again."
                        return false
                    }
                    guard workspace.widgetNotes.finishSaving() else {
                        try record.archiveRecord()
                        message = "Update deferred. Save or copy your unsaved Notes before reopening Multplx."
                        return false
                    }
                    if workspace.widgets.awake.needsCleanup {
                        message = "Stopping Stay Awake…"
                        guard await workspace.widgets.awake.prepareToQuit(), !workspace.widgets.awake.needsCleanup else {
                            try record.archiveRecord()
                            message = "Update deferred. Confirm that Stay Awake stopped before reopening Multplx."
                            return false
                        }
                    }
                    message = "Waiting for the workspace to close…"
                    let receipt = try await host.stopForQuit(target: scope.target, cursor: scope.cursor,
                                                           id: record.id.uuidString, forUpdate: true)
                    try await replace(record, receipt: receipt)
                    return MacAppUpdateLaunch.handingOff
                }
            } catch {
                if host.isReady { try? record.archiveRecord() }
                throw error
            }
        } catch {
            message = error.localizedDescription
            if MacAppUpdateTransaction.exists(MacAppUpdateTransaction.folder(app)),
               error as? UpdateIssue != .interrupted {
                message = error.localizedDescription + " " + UpdateIssue.interrupted.localizedDescription
            }
        }
    }

    private func replace(_ staged: MacAppUpdateTransaction, receipt: NativeReceipt) async throws {
        var record = staged
        try record.confirm(receipt)
        guard MacAppUpdateLaunch.onlyCopy(), workspace.host.background.status.allowsForeground else {
            throw UpdateIssue.interrupted
        }
        try MacAppRelease.installation(record.app)
        message = "Opening the new version…"
        let read: MacAppUpdateTransaction.Reader = { try MacAppRelease.read($0) }
        try record.exchange(rollback: false, read: read)
        do {
            try record.check(installed: true, read: read)
            try await MacAppUpdateLaunch.launch(record)
        } catch {
            guard MacAppUpdateLaunch.onlyCopy() else { throw UpdateIssue.interrupted }
            try record.exchange(rollback: true, read: read)
            try record.check(installed: false, read: read)
            try record.archiveRecord()
            throw UpdateIssue.restored
        }
    }
}
