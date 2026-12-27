import ScrollChrome
import AppKit
import SwiftUI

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

    static var supportsChooser: Bool {
        Bundle.main.bundleIdentifier == MacAppRelease.product &&
            Bundle.main.infoDictionary?["MultplxChannel"] as? String == "release" &&
            (try? MacAppRelease.installation(Bundle.main.bundleURL)) != nil
    }

    private var supported: Bool { !workspace.demo && Self.supportsChooser }

    @AppStorage(MacPreference.automaticUpdateChecks.rawValue) private var automatic = true

    private var tap: HomebrewUpdateCheck? {
        workspace.demo ? nil : workspace.updates.tap
    }

    private var checkMessage: String? {
        guard let tap else { return nil }
        if workspace.updates.failed {
            return tap.isKeg
                ? "Couldn’t check for updates. Check your connection and linked \(HomebrewUpdateCheck.channelName) installation."
                : "Couldn’t check for updates. Check your connection and try again."
        }
        return workspace.updates.latest.map { tap.status($0) }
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
                AstraRefreshIndicator(refreshing: busy || workspace.updates.checking, label: "Checking updates")
                if tap != nil {
                    Button("Check for updates") {
                        message = nil
                        Task { await workspace.updates.refresh() }
                    }
                    .disabled(busy || workspace.updates.checking || workspace.updatePrompt.installing
                              || workspace.widgets.quitting)
                    .accessibilityIdentifier("settings-check-for-updates")
                }
                if supported {
                    Button("Choose Update…") { choose() }
                        .disabled(busy || workspace.widgets.quitting || !workspace.host.hasLiveSnapshot)
                        .accessibilityIdentifier("settings-choose-update")
                }
            }
            .frame(minHeight: SettingsLayout.rowHeight)
            .settingsTarget("tools.updates")
            if let message = message ?? checkMessage {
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
                                 detail: "Check the public Multplx formula on GitHub while the app is active. Updates stay manual.",
                                 identifier: "settings-automatic-updates", isOn: $automatic)
                    .settingsTarget("tools.automatic")
            }
        }
        .onChange(of: requested, initial: true) { _, value in
            guard value else { return }
            requested = false
            if supported, workspace.host.hasLiveSnapshot, !busy { choose() }
        }
    }

    @ViewBuilder private var nameAndBuild: some View {
        Text("Multplx")
        let build = tap.flatMap { $0.isKeg ? "\(HomebrewUpdateCheck.channelName) · Build \($0.installed)" : nil }
        Text(verbatim: build ?? RuntimeSetup.version)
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
                    if workspace.widgets.awake.needsCleanup { message = "Stopping Stay Awake…" }
                    do {
                        try await MacAppUpdateScope.prepare(workspace)
                    } catch {
                        // No stop was requested. Release the staged record so
                        // the user can fix the problem and review a new build.
                        try record.archiveRecord()
                        message = error.localizedDescription
                        return false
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
