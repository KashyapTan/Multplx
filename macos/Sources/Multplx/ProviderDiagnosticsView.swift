import SwiftUI
import HostBridge

struct ProviderSupportTools: View {
    let workspace: Workspace

    var body: some View {
        if !workspace.demo {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(ChatHarness.allCases) { provider in
                    Divider()
                    HStack(alignment: .top, spacing: 7) {
                        ProviderMark(provider: provider).frame(height: 26)
                        ProviderDiagnosticsView(connections: workspace.providerConnections, provider: provider,
                                                title: provider.settingsName + " diagnostics")
                    }
                    .padding(.vertical, 12)
                    .frame(minHeight: SettingsLayout.rowHeight)
                    .settingsTarget("tools.provider." + provider.rawValue)
                }
            }
        }
    }
}

struct ProviderDiagnosticsView: View {
    @ObservedObject var connections: ProviderConnections
    let provider: ChatHarness
    var title = "Provider diagnostics"

    var body: some View {
        AstraDisclosure(title) {
            DiagnosticsPanel(connections: connections, provider: provider)
                .id([provider.rawValue, connections.host?.snapshot?.ownerID, connections.host?.snapshot?.main?.id,
                     connections.diagnosticsAccount(provider),
                     connections.info(provider)?.version, connections.info(provider)?.authSource,
                     connections.info(provider)?.executionHold?.installationHold == true ? "held" : nil])
        }
    }
}

private struct DiagnosticsPanel: View {
    enum Check: String, CaseIterable, Identifiable {
        case authentication = "Verify authentication"
        case initialization = "Verify provider initialization"
        case metadata = "Test account details"
        case configuration = "Validate configuration"
        case models = "Refresh model catalog"
        case tools = "Refresh tool discovery"
        case usage = "Refresh usage"
        case recovery = "Validate session recovery"

        var id: Self { self }
    }

    @ObservedObject var connections: ProviderConnections
    let provider: ChatHarness
    @State private var result: ProviderDiagnostics?
    @State private var inventory: ProviderInventory?
    @State private var working = false
    @State private var notice: String?
    @State private var copied = false

    private var info: NativeProviderInfo? { connections.info(provider) }
    private var available: Bool {
        connections.host?.hasLiveSnapshot == true && connections.active == nil && !connections.changingPlan &&
        connections.updates.working != provider &&
        !connections.signingOut && connections.pendingSignOut == nil && connections.refreshingUsage == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                let health = ProviderHealth(provider: provider, info: info, diagnostics: result,
                                            inventory: inventory, now: context.date)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        AstraRefreshIndicator(refreshing: working, label: "Checking provider")
                        Text(health.readiness).fontWeight(.semibold)
                            .accessibilityIdentifier("diagnostics-readiness-" + provider.rawValue)
                        Spacer()
                        AstraIconButton("Refresh diagnostics", icon: "refresh") { Task { await refresh() } }
                            .help("Refresh local status and recovery checks")
                            .accessibilityIdentifier("diagnostics-refresh-" + provider.rawValue)
                            .disabled(working || !available)
                        AstraMenu("Run a check", style: .compact, items: Check.allCases.map { check in
                            AstraMenuItem(check.rawValue, enabled: canRun(check),
                                          id: "diagnostics-" + provider.rawValue + "-" + String(describing: check)) {
                                Task { await refresh(check) }
                            }
                        })
                        .fixedSize()
                        .disabled(working || !available)
                        .accessibilityIdentifier("diagnostics-check-" + provider.rawValue)
                    }
                    Text("Checks never submit a prompt. Profile verification also checks initialization, account details and models.")
                        .foregroundStyle(AstraStyle.muted).font(.astra(.caption))
                    if let notice { Text(verbatim: notice).textSelection(.enabled) }
                    summary(health)
                    if let result {
                        if let failure = result.lastFailure { failed(failure) }
                        AstraDisclosure("Network and certificates") {
                            network(result)
                        }
                        AstraDisclosure("Session recovery") {
                            Text(verbatim: result.recovery).textSelection(.enabled)
                            Text("Checks local ownership and compatibility without resuming a conversation.")
                                .foregroundStyle(AstraStyle.muted)
                        }
                    }
                    if NativeEnvironment.available {
                        DiagnosticLaunchSettings(provider: provider)
                    }
                    inventoryView(health)
                    HStack {
                        Button(copied ? "Report copied" : "Copy diagnostics") {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(health.sanitizedReport, forType: .string)
                            if !copied { notice = "Couldn’t copy the report. Try again." }
                        }
                        .accessibilityIdentifier("diagnostics-copy-" + provider.rawValue)
                        .help("Copy status, timestamps and counts without identities, paths or provider content.")
                        Spacer()
                        if let result {
                            Text("Checked " + ProviderDiagnostics.date(result.checkedAtMs))
                                .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                        }
                    }
                }
            }
        }
        .font(.astra(.callout))
        .padding(10)
        .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 9))
        .task { await refresh() }
        .onChange(of: connections.verifying?.provider == provider) { _, checking in
            // Setup can also verify while this panel is open. Drop stale
            // feedback on start and a previous report if that check fails.
            guard !working else { return }
            if checking {
                notice = nil
            } else if connections.notice(provider) != nil {
                clearReport()
            }
        }
    }

    private func clearReport() {
        result = nil
        inventory = nil
        copied = false
    }

    @ViewBuilder private func summary(_ health: ProviderHealth) -> some View {
        let candidate = connections.setup(for: provider).detectedPackage
        let version = UsageDetails.label(info?.version ?? candidate?.build)
        let origin = UsageDetails.label(result?.origin ?? candidate?.origin)
        let installation = [version, origin].compactMap { $0 }.joined(separator: " · ")
        LabeledContent("CLI") {
            Text(verbatim: installation.isEmpty ? "Not selected" : installation)
            if let path = result?.executable ?? candidate?.path {
                WorkspacePathButton(path: path, actionLabel: "Copy CLI executable path")
            }
        }
        LabeledContent("Profile", value: info?.accountSource?.label ?? "Unselected")
        LabeledContent("Authentication", value: health.authentication)
        if let info, let label = ProviderAccount.maskedLabel(info.accountDisplay ?? info.preview?.accountDisplay,
                                                            provider: info.id) {
            LabeledContent("Account", value: label)
        }
        if let organization = UsageDetails.label(info?.usage?.details?.organization ?? info?.preview?.organization) {
            LabeledContent("Organization", value: organization)
        }
        if let plan = UsageDetails.label(info?.usage?.details?.subscription) {
            LabeledContent("Plan", value: plan)
        }
        LabeledContent("Usage", value: health.usage.title)
        if let observed = info?.usage?.observedAtMs ?? result?.lastUsageAtMs {
            LabeledContent("Last usage reading", value: ProviderDiagnostics.date(observed))
        }
        LabeledContent("Last verification", value: ProviderDiagnostics.date(info?.verifiedAtMs ?? info?.preview?.verifiedAtMs))
        if let warning = info?.approvalWarning { Text(verbatim: warning) }
    }

    private func failed(_ failure: ProviderDiagnostics.Failure) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Last failure · " + ProviderDiagnostics.date(failure.atMs))
                .fontWeight(.medium)
            Text(verbatim: "\(failure.safeOperation.capitalized) · \(failure.capability) · " +
                 failure.safeCategory.replacingOccurrences(of: "_", with: " "))
            Text(verbatim: failure.recommendation).textSelection(.enabled)
            if failure.safeOperation == "execution" || failure.safeOperation == "recovery" {
                Text("Review pending work before retrying.").font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
            } else {
                Text(failure.retryable ? "You can retry this check." : "Resolve the issue before retrying.")
                    .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
            }
            AstraDisclosure("Technical details") {
                Text(verbatim: failure.technicalDetails.joined(separator: "\n"))
                    .font(.astra(.caption)).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private func network(_ report: ProviderDiagnostics) -> some View {
        LabeledContent("Connectivity", value: report.network(verified: info?.verifiedAtMs))
        LabeledContent("Proxy", value: report.proxy ? "Configured" : "No override detected")
        LabeledContent("Custom certificates", value: report.customCertificate ? "Configured" : "No override detected")
        Text("Finder and background launches use the macOS login environment. Shell startup files don’t apply. Make certificate and proxy settings available at login, then restart Multplx and its background service.")
            .foregroundStyle(AstraStyle.muted)
        if NativeCertificate.available || NativeCertificate.selected != nil { DiagnosticCertificatePicker() }
    }

    @ViewBuilder private func inventoryView(_ health: ProviderHealth) -> some View {
        let models = health.account.models
        if !models.isEmpty {
            AstraDisclosure("Available models (\(models.count))") {
                Text(verbatim: models.joined(separator: " · ")).textSelection(.enabled)
            }
        }
        if let inventory {
            AstraDisclosure(inventory.partial ? "Native tools · Partial results" : "Native tools") {
                LabeledContent("MCP servers", value: inventory.servers.formatted())
                LabeledContent("Installed skills", value: inventory.skills.formatted())
                LabeledContent("Plugins", value: inventory.plugins.formatted())
                LabeledContent("Restricted by policy", value: inventory.restricted.formatted())
                LabeledContent("Available integrations", value: inventory.integrations.isEmpty ? "None reported" : inventory.integrations.joined(separator: ", "))
                LabeledContent("Last discovery", value: ProviderDiagnostics.date(inventory.observedAt))
            }
        } else {
            Text("No tool inventory reported. Refresh discovery after connecting.").foregroundStyle(AstraStyle.muted)
        }
    }

    private func canRun(_ check: Check) -> Bool {
        guard connections.recovering != provider, info?.executionHold?.installationHold != true else { return false }
        switch check {
        case .recovery: return true
        case .usage: return connections.showsRefreshUsage(provider)
        case .tools: return info?.state == "connected" && info?.account != nil
        default: return connections.displayedAccount(provider) != nil || info?.canPreview == true
        }
    }

    private func refresh(_ check: Check? = nil) async {
        guard !working, let host = connections.host, let target = host.snapshot?.main?.target,
              let original = info, check.map(canRun) != false else { return }
        copied = false
        working = true
        notice = nil
        defer { working = false }
        guard await host.readySnapshot(for: target) != nil, original == info, available,
              check.map(canRun) != false else {
            notice = "Review the current provider connection and try again."
            return
        }
        if let check {
            switch check {
            case .recovery: break
            case .usage:
                await connections.refreshUsage(provider)
                notice = connections.usageMessage(provider)
            case .tools:
                guard let account = original.account else { return }
                do {
                    let receipt = try await host.toolDiscovery.refresh(host: host, target: target,
                                                                       provider: provider.rawValue,
                                                                       account: account, full: true)
                    if receipt.status == "pending" { notice = "Discovery is pending. Run the check again to read its result." }
                    else if receipt.status != "saved" { notice = "Couldn’t confirm discovery. Check the CLI and retry." }
                } catch {
                    notice = (error as? NativeHostError)?.message ?? "Tool discovery failed. Check the latest provider diagnostic."
                }
            default:
                if let review = connections.reviewAccount(provider) {
                    clearReport()
                    if !(await connections.verify(review)) {
                        notice = connections.notice(provider) ?? "Review the provider status and retry verification."
                    }
                } else if original.canPreview {
                    connections.preview(provider)
                    await connections.previewFinished(provider)
                    notice = connections.notice(provider)
                }
            }
        }
        guard !Task.isCancelled, host.snapshot?.main?.target == target, original.account == info?.account else { return }
        do {
            let report = try await ProviderDiagnostics.read(host: host, target: target, provider: provider)
            guard !Task.isCancelled, host.snapshot?.main?.target == target, original.account == info?.account else { return }
            result = report
            if check == .recovery { notice = report.recovery }
            else if notice == nil, let check {
                notice = feedback(check)
            }
            let catalog = try? await LibraryCatalog.read(host: host, target: target, projectID: nil)
            guard !Task.isCancelled, host.snapshot?.main?.target == target, original.account == info?.account else { return }
            inventory = catalog.flatMap { ProviderInventory($0, provider: provider) }
        } catch {
            notice = (error as? NativeHostError)?.message ?? "Couldn’t read provider diagnostics. Refresh to try again."
        }
    }

    private func feedback(_ check: Check) -> String? {
        guard let info, info.state != "connecting" else { return "Checking the CLI profile…" }
        if check == .usage { return connections.usageMessage(provider) }
        if check == .tools { return nil }
        guard info.preview != nil || info.state == "connected" else {
            return "Review the provider status and retry verification."
        }
        switch check {
        case .authentication: return "The CLI confirmed sign-in."
        case .initialization: return "The provider initialized successfully."
        case .metadata: return "Account identity verified."
        case .configuration: return "The provider accepted the profile during initialization."
        case .models:
            return info.models.isEmpty ? "Connect the verified account to see its models." :
                "Model catalog refreshed · \(info.models.count) reported"
        default: return nil
        }
    }
}

private struct DiagnosticCertificatePicker: View {
    @State private var selected = NativeCertificate.selected
    @State private var pending: URL?
    @State private var needsReview = false
    @State private var notice: String?

    var body: some View {
        HStack {
            Button("Choose CA file…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.prompt = "Review certificate"
                if panel.runModal() == .OK { pending = panel.url }
            }
            .disabled(!NativeCertificate.available)
            if let selected {
                WorkspacePathButton(path: selected.path, actionLabel: "Copy certificate path")
                Button("Remove override") { apply(nil) }
            }
        }
        .task(id: selected) {
            needsReview = await Task.detached(priority: .utility) { NativeCertificate.needsReview }.value
        }
        .astraAlert("Trust this certificate file?", isPresented: Binding(get: { pending != nil },
                set: { if !$0 { pending = nil } }), presenting: pending) { url in
            Button("Trust certificate") { apply(url) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Only choose a file from a trusted administrator. This extends trust for providers that use NODE_EXTRA_CA_CERTS and Tool Library HTTP connections. System trust stays unchanged.")
        }
        if !NativeCertificate.available {
            Text("The launch environment supplies NODE_EXTRA_CA_CERTS and takes priority over the selected file.")
        } else if needsReview {
            Text("The chosen certificate file changed or is unavailable. It will be ignored on launch. Select a trusted file again.")
        }
        if let notice { Text(verbatim: notice) }
    }

    private func apply(_ url: URL?) {
        do {
            try NativeCertificate.set(url)
            selected = NativeCertificate.selected
            needsReview = false
            notice = "Restart Multplx and its background service to apply this change."
        } catch {
            notice = "Couldn’t update certificate trust. Choose a readable PEM file containing only trusted public certificates."
        }
    }
}
