import SwiftUI

extension LibrarySettings {
    var discoveryInfo: some View {
        AstraInfoButton("About tool discovery") {
            Text("Provider discovery can contact services and start configured servers. It grants no additional permissions.")
            Text("A check means the tool is already available. Filter by Added to edit or remove saved assignments together.")
            if let summary = model.discoverySummary {
                Text(verbatim: summary).accessibilityIdentifier("library-progress")
            }
            if let catalog = model.catalog {
                if host.snapshot?.providers.contains(where: {
                    $0.id == "codex" && $0.state == "connected" && $0.account?.isEmpty == false
                }) == true {
                    directoryControls(catalog)
                }
                ForEach(AstraStringItem.rows(catalog.warnings)) { warning in
                    ToolNotice(message: warning.text)
                }
            }
            if let notice = model.discoveryNotice { Text(verbatim: notice) }
        }.accessibilityIdentifier("library-info").settingsTarget("library.info")
    }

    @ViewBuilder var heldItems: some View {
        if !model.held.isEmpty {
            AstraDisclosure("\(model.held.count) set aside · Review changes") {
                ForEach(model.held.values.sorted { $0.id < $1.id }) { pending in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: pending.name).fontWeight(.medium)
                        Text(verbatim: pending.reason)
                        if let item = model.item(id: pending.id) {
                            if item.compatible.isEmpty {
                                Text(item.status)
                            } else if pending.excluding && item.native?.excludable != true {
                                Text("This tool can no longer be excluded.")
                            } else {
                                Text(item.originLabel + " · " + scope(item)).foregroundStyle(AstraStyle.muted)
                                Button("Review latest version") { model.includeForReview(item.id) }
                                    .disabled(!model.displaysLive(host) || !model.canReviewHeld(item.id))
                                    .accessibilityLabel("Review latest version of \(pending.name)")
                            }
                        }
                        Button("Deselect") { model.discard(pending.id) }.disabled(model.busy)
                            .accessibilityLabel("Deselect \(pending.name)")
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).astraCard()
                }
            }.font(.astra(.callout)).accessibilityIdentifier("library-held-items")
        }
    }

    func directoryControls(_ catalog: LibraryCatalog) -> some View {
        let status = model.refreshingDirectory ? "Loading full directory…" :
            model.loadingProviders.contains("codex") ? "Checking installed tools…" : catalog.directoryStatus(provider: "codex")
        let title = catalog.nativeCatalogObservedAt?["codex"] == nil ? "Load full directory" : "Refresh full directory"
        let label = Text("Codex · \(status)").foregroundStyle(AstraStyle.muted)
            .accessibilityIdentifier("library-catalog-mode")
        let action = Button(title) {
            Task { await model.discover(host: host, force: true, provider: "codex", full: true) }
        }
        .disabled(!connected || model.loadingProviders.contains("codex"))
        .accessibilityIdentifier("library-full-catalog")
        .help("Ask Codex for its complete app directory. This can take longer. You can keep browsing.")
        return ViewThatFits(in: .horizontal) {
            HStack { label.fixedSize(); Spacer(minLength: 0); action.fixedSize() }
            VStack(alignment: .leading, spacing: 4) { label; action }
        }.font(.astra(.callout))
    }

    func scope(_ item: LibraryItem) -> String {
        let scopeID = item.native == nil ? item.projectID : model.projectID
        guard let id = scopeID else { return "Workspace" }
        return (projects.first(where: { $0.id == id })?.label(in: projects) ?? "Project") + " only"
    }

}
