import ScrollChrome
import SwiftUI

/// Acknowledging a prompt never changes the installed version. Keep the last
/// displayed build across launches and keep an active install across windows.
@MainActor @Observable
final class HomeUpdatePrompt {
    private static let lastShown = "multplxUpdateLastShown"
    var anchor = CGRect.zero
    var presented: UInt64?
    private(set) var progress: String?
    private(set) var recovery: String?
    private var failure: (version: UInt64, message: String)?
    var installing: Bool { progress != nil }

    func offer(_ version: UInt64?, defaults: UserDefaults) {
        guard presented != version else { return }
        presented = nil
        if let version, version > (defaults.string(forKey: Self.lastShown).flatMap(UInt64.init) ?? 0) {
            presented = version
        }
    }

    func appeared(_ version: UInt64, defaults: UserDefaults) {
        guard presented == version,
              version > (defaults.string(forKey: Self.lastShown).flatMap(UInt64.init) ?? 0) else { return }
        defaults.set(String(version), forKey: Self.lastShown)
    }

    func error(for version: UInt64) -> String? {
        failure?.version == version ? failure?.message : nil
    }

    func reopen(_ action: @MainActor () async throws -> Void) async {
        guard recovery != nil, !installing else { return }
        progress = "Reopening Multplx…"
        do {
            try await action()
        } catch {
            progress = nil
            recovery = (error as? HomebrewUpdateIssue ?? .reopen).localizedDescription
        }
    }

    func install(_ version: UInt64, host: NativeHostStore,
                 perform: @MainActor (@escaping @MainActor @Sendable (String) -> Void) async throws -> Void) async {
        guard recovery == nil, !installing, presented == version else { return }
        progress = "Preparing update…"
        failure = nil
        do {
            try await perform { [weak self] in self?.progress = $0 }
            progress = "Reopening Multplx…"
        } catch {
            progress = nil
            // After the host has stopped, ordinary reconnect and retry cannot
            // work. Keep the recovery path visible even if progress was hidden.
            if host.draining {
                recovery = (error as? HomebrewUpdateIssue ?? .reopen).localizedDescription
                presented = nil
            } else {
                failure = (version, error.localizedDescription)
            }
        }
    }
}

extension Workspace {
    var updateHandoff: Bool {
        (widgets.quitting && MacAppUpdateLaunch.installing) || (host.draining && updatePrompt.installing)
    }
}

struct HomeUpdateRecovery: View {
    let workspace: Workspace
    let message: String
    private var prompt: HomeUpdatePrompt { workspace.updatePrompt }

    var body: some View {
        HStack(spacing: 12) {
            AstraLabel(message, icon: "triangle-alert").textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("workspace-update-recovery")
            if HomebrewUpdateInstaller.canReopen {
                Button("Reopen") {
                    Task { await prompt.reopen { try await HomebrewUpdateInstaller.reopen(workspace: workspace) } }
                }
                .buttonStyle(AstraButtonStyle(primary: true))
                .disabled(prompt.installing)
                .accessibilityIdentifier("workspace-update-reopen")
            }
        }
        .padding(12).background(AstraStyle.card)
    }
}

struct HomeUpdateHandoffLayer: ViewModifier {
    let workspace: Workspace

    func body(content: Content) -> some View {
        let locked = workspace.updateHandoff
        content
            .disabled(locked)
            .allowsHitTesting(!locked)
            .overlay {
                if locked {
                    let progress = workspace.updatePrompt.progress ?? "Updating Multplx…"
                    ZStack {
                        Color.black.opacity(0.18)
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(verbatim: progress)
                        }
                        .padding(18)
                        .foregroundStyle(AstraStyle.text)
                        .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("workspace-update-progress")
                    }
                }
            }
    }
}

struct HomeUpdateButton: View {
    let workspace: Workspace

    var body: some View {
        if workspace.updatePrompt.recovery == nil, workspace.setupHomeID == nil,
           let version = workspace.updates.available {
            WorkspaceToolbarButton(symbol: "app-update", label: "Multplx update available",
                                   help: "Multplx build \(version) is available") {
                let prompt = workspace.updatePrompt
                prompt.presented = prompt.presented == version ? nil : version
            }
            .accessibilityIdentifier("workspace-update")
            .accessibilityValue("Build \(String(version))")
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("home-update"))
            } action: { frame in
                workspace.updatePrompt.anchor = frame
            }
        }
    }
}

typealias HomeUpdateInstall = @MainActor (Workspace, UInt64, @escaping @MainActor @Sendable (String) -> Void) async throws -> Void

/// Keep the prompt inside Home. A native popover would move key focus out
/// of the composer, and a modal backdrop would swallow the next click.
struct HomeUpdateLayer: ViewModifier {
    let workspace: Workspace
    let covered: Bool
    var install: HomeUpdateInstall = { workspace, version, progress in
        try await HomebrewUpdateInstaller.install(workspace: workspace, latest: version, progress: progress)
    }
    @Environment(\.scenePhase) private var phase
    @AppStorage(MacPreference.automaticUpdateChecks.rawValue) private var automatic = true

    func body(content: Content) -> some View {
        let prompt = workspace.updatePrompt
        let anchor = prompt.anchor
        let active = !workspace.demo && phase == .active && workspace.updates.tap != nil && prompt.recovery == nil
        let monitor: Bool? = active && !prompt.installing && !workspace.widgets.quitting ? automatic : nil
        let visible = active && !covered && !anchor.isEmpty && workspace.setupHomeID == nil
            ? workspace.updates.available : nil
        content
            .simultaneousGesture(prompt.presented == nil ? nil : SpatialTapGesture().onEnded { tap in
                if !anchor.contains(tap.location) { prompt.presented = nil }
            })
            .overlay(alignment: .topLeading) {
                if let version = visible, prompt.presented == version,
                   !workspace.updateHandoff, let tap = workspace.updates.tap {
                    HomeUpdatePopover(workspace: workspace, version: version, tap: tap, install: install)
                        .fixedSize()
                        .offset(x: anchor.midX - HomeUpdatePopover.width / 2, y: anchor.maxY + 3)
                        .onAppear { prompt.appeared(version, defaults: workspace.widgetDefaults) }
                        .id(version)
                }
            }
            .coordinateSpace(name: "home-update")
            .onChange(of: visible, initial: true) { _, value in
                prompt.offer(value, defaults: workspace.widgetDefaults)
            }
            .task(id: monitor) {
                guard let monitor else { return }
                if monitor { await workspace.updates.monitor() }
                else { await workspace.updates.revalidateOffer() }
            }
    }
}

struct HomeUpdatePopover: View {
    static let width: CGFloat = 274
    let workspace: Workspace
    let version: UInt64
    let tap: HomebrewUpdateCheck
    let install: HomeUpdateInstall
    @ObservedObject private var providers: ProviderConnections

    init(workspace: Workspace, version: UInt64, tap: HomebrewUpdateCheck, install: @escaping HomeUpdateInstall) {
        self.workspace = workspace
        self.version = version
        self.tap = tap
        self.install = install
        providers = workspace.providerConnections
    }

    private var prompt: HomeUpdatePrompt { workspace.updatePrompt }
    private var choose: Bool { tap.isRelease && MacAppUpdateView.supportsChooser }

    private var unavailable: String? {
        if workspace.updates.checking { return "Checking for updates…" }
        guard workspace.host.isReady, let snapshot = workspace.host.snapshot, !snapshot.readOnly else {
            return "Reconnect the workspace to update."
        }
        guard snapshot.service == "foreground", workspace.host.background.status.allowsForeground else {
            return "Turn off background work in Settings → Preferences to update."
        }
        if providers.updates.working != nil { return "Wait for the provider update to finish." }
        if workspace.widgets.quitting || !snapshot.permitsIdleTransition {
            return "Finish active work and review pending items before updating."
        }
        return nil
    }

    private var detail: String {
        if let progress = prompt.progress { return progress }
        if !tap.isKeg && !choose {
            return tap.isRelease ? "Use a newer signed Multplx release." : "Rebuild the development app to update."
        }
        if let error = prompt.error(for: version) { return error }
        if let unavailable { return unavailable }
        return choose ? "Choose a downloaded release to verify and install." : "Multplx will reopen after updating."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: "Multplx build \(version) is available")
                .font(.astra(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(verbatim: detail)
                .font(.astra(.body)).foregroundStyle(AstraStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("home-update-detail")
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if prompt.installing { ProgressView().controlSize(.small) }
                Button(prompt.installing ? "Hide" : "Not now") { prompt.presented = nil }
                    .buttonStyle(AstraButtonStyle())
                    .accessibilityIdentifier("home-update-later")
                if !prompt.installing && (tap.isKeg || choose) {
                    Button(choose ? "Choose update…" : prompt.error(for: version) == nil ? "Update" : "Retry") {
                        Task { await start() }
                    }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(unavailable != nil)
                    .accessibilityIdentifier("home-update-action")
                }
            }
            .padding(.top, 7)
        }
        .foregroundStyle(AstraStyle.text)
        .padding(16)
        .frame(width: Self.width)
        .padding(.top, 7)
        .background {
            UpdateSurface().fill(AstraStyle.base)
                .overlay(UpdateSurface().stroke(AstraStyle.line))
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        }
        .background(AstraModalAnchor(.overlay) { prompt.presented = nil }.allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-update-popover")
    }

    private func start() async {
        guard workspace.sheet == nil, workspace.updates.available == version,
              prompt.presented == version, unavailable == nil else { return }
        if choose {
            prompt.presented = nil
            workspace.sheet = .setup
            workspace.showApprovedSettings(.chooseUpdate)
        } else if tap.isKeg {
            await prompt.install(version, host: workspace.host) { progress in
                do {
                    try await install(workspace, version, progress)
                } catch HomebrewUpdateIssue.stale {
                    await workspace.updates.refresh()
                    throw HomebrewUpdateIssue.stale
                }
            }
        }
    }
}

private struct UpdateSurface: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = rect.midX
        let y = rect.minY + 7
        path.move(to: CGPoint(x: x - 9, y: y))
        path.addLine(to: CGPoint(x: x - 1.5, y: y - 6))
        path.addQuadCurve(to: CGPoint(x: x + 1.5, y: y - 6), control: CGPoint(x: x, y: y - 7.5))
        path.addLine(to: CGPoint(x: x + 9, y: y))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: y), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: 14)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: 14)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: y), radius: 14)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: y), tangent2End: CGPoint(x: rect.maxX, y: y), radius: 14)
        path.closeSubpath()
        return path
    }
}
