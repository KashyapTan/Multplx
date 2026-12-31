import ScrollChrome
import SwiftUI

struct LibraryInvitation: View {
    let workspace: Workspace

    var body: some View {
        HStack(spacing: 8) {
            AstraIcon("library", size: 18)
            ViewThatFits(in: .horizontal) {
                Text("Find tools from your providers and this Mac").fixedSize()
                Text("Skills and MCP").fontWeight(.medium)
            }
            Spacer(minLength: 0)
            Button("Skip") { workspace.finishLibraryOffer(open: false) }
                .astraButtonStyle(.plain).fixedSize().accessibilityIdentifier("library-skip")
            Button("Browse") { workspace.finishLibraryOffer(open: true) }
                .buttonStyle(AstraButtonStyle(primary: true)).fixedSize()
                .accessibilityLabel("Browse local skills and MCP servers")
                .accessibilityIdentifier("library-invite")
        }
        .font(.astra(size: 13)).padding(.horizontal, 14).padding(.vertical, 9)
        .frame(maxWidth: 764).astraCard().padding(.horizontal, 16)
    }
}

struct LibrarySettings: View {
    let workspace: Workspace
    var navigate: ((SetupSection) -> Void)?
    let model: LibraryModel
    init(workspace: Workspace, navigate: ((SetupSection) -> Void)? = nil, model: LibraryModel? = nil) {
        self.workspace = workspace
        self.navigate = navigate
        self.model = model ?? workspace.host.toolDiscovery.library
    }

    @Environment(\.settingsPageActive) var active
    @State private var reading: LibraryItem?
    @State var inspecting: LibraryItem?
    @State var protection = LibraryDraftProtection()
    @State private var showHeld = false
    @FocusState private var searchFocused: Bool
    @State private var filterRowHeight: CGFloat = 36

    private struct RefreshKey: Equatable {
        let context: LibraryContext
        let ready: Bool
        let application: UInt64?
        let active: Bool
    }

    var host: NativeHostStore { workspace.host }
    var projects: [NativeProject] { host.snapshot?.projects ?? [] }
    var editable: Bool { !model.busy && model.catalog != nil }
    var connected: Bool { editable && model.displaysLive(host) }

    var body: some View {
        SettingsPage(.library) {
            if !workspace.demo && workspace.home == host.home {
                GeometryReader { bounds in
                    browse(width: bounds.size.width, height: bounds.size.height)
                        .sheet(isPresented: editorPresented, onDismiss: { protection = LibraryDraftProtection() }) {
                            editor(width: bounds.size.width, height: bounds.size.height)
                        }
                        .sheet(item: $reading) { item in
                            let selected = model.selected[item.id] != nil
                            let selectable = model.canSelect(item)
                            SkillViewer(host: host, item: item, projectID: model.projectID,
                                        selectionTitle: selectable ? (selected ? "Deselect tool" : "Select tool") : nil,
                                        select: selectable ? { model.select(item, !selected) } : nil)
                        }
                }
                .task(id: RefreshKey(context: LibraryContext(host), ready: host.hasLiveSnapshot,
                                     application: host.snapshot?.applicationRevision, active: active)) {
                    if active { rescan() }
                }
                .task(id: active) {
                    guard active else { return }
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(30)) } catch { return }
                        await model.checkForChanges(host: host)
                    }
                }
                .onChange(of: host.toolDiscovery.focusRequest?.id) { _, id in
                    if active && id != nil { rescan() }
                }
                .onChange(of: host.toolDiscovery.changes) { _, value in
                    if active && model.lastChange != value { rescan() }
                }
                .onChange(of: LibraryVersion(host)) { old, new in
                    guard active, old.application == new.application, !model.current(host),
                          !model.refreshing || old.members != new.members else { return }
                    Task { await model.refreshNative(host: host) }
                }
                .onChange(of: model.busy || model.scanning || model.refreshing) { _, working in
                    if active && !working && host.isReady && model.target != nil && !model.current(host) {
                        rescan()
                    }
                }
                .onChange(of: model.revealID) { _, id in
                    if let id {
                        inspecting = model.item(id: id)
                        model.revealID = nil
                    }
                }
            } else {
                Text("Connect a workspace to browse tools.").foregroundStyle(AstraStyle.muted)
            }
        } actions: {
            if let project = projects.first(where: { $0.id == model.projectID }) {
                Text(project.label(in: projects)).lineLimit(1).truncationMode(.middle)
                    .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                    .help("Including tools for " + project.label(in: projects))
            }
            AstraRefreshIndicator(refreshing: model.busy || model.refreshing || model.scanning,
                                  label: model.busy ? "Saving tools" : "Checking tools")
            discoveryInfo
        }
    }

    func rescan() {
        guard !model.busy else { return }
        var project = model.projectID
        if let focus = host.toolDiscovery.focusRequest, !model.reviewing && model.removals.isEmpty {
            host.toolDiscovery.clearFocus()
            project = focus.projectID
            model.pendingFocus = focus.id
        }
        Task {
            if host.hasLiveSnapshot && !host.isReady { await host.refresh() }
            await model.scan(host: host, project: project)
            await model.discover(host: host, force: false)
        }
    }

    @ViewBuilder var connectionNotice: some View {
        if !host.hasLiveSnapshot && model.catalog != nil {
            Text("Showing saved results while reconnecting.")
                .font(.astra(.callout)).accessibilityIdentifier("library-offline")
        } else if let error = model.error {
            HStack {
                AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    .accessibilityIdentifier("library-error")
                Button("Retry") { rescan() }.disabled(model.busy || model.scanning)
                    .accessibilityIdentifier("library-retry")
            }
        }
    }

    private func browse(width: CGFloat, height: CGFloat) -> some View {
        let columns = LibraryColumns(width: width)
        return VStack(alignment: .leading, spacing: 0) {
            filters(narrow: width < 565, spaceBelow: height - filterRowHeight).padding(.bottom, 20)
            LibraryTableHeader(model: model, columns: columns)
            AstraScrollView(gutter: .reserved) {
                LazyVStack(spacing: 0) {
                    ForEach(model.pageItems) { item in
                        LibraryToolRow(model: model, id: item.id, columns: columns, inspect: {
                            if $0.kind == "skill" { reading = $0 } else { inspecting = $0 }
                        }, manage: { inspecting = $0 })
                    }
                }.scrollTargetLayout()
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollPosition(id: Binding(get: { model.anchor }, set: { model.anchor = $0 }))
            .overlay { if model.matches.rows.isEmpty { empty } }
            .settingsTarget("library.results")
            Divider()
            connectionNotice
            if let result = model.result, model.error == nil {
                Text(verbatim: result).font(.astra(.callout)).accessibilityIdentifier("library-result")
            }
            footer(narrow: width < 490).padding(.top, 14)
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            if model.scanning || model.searching || model.refreshing {
                Text("Finding tools…")
            } else if model.error == nil {
                if model.query.isEmpty && model.filters.count == 0 && model.source.isEmpty {
                    Text("No tools found").fontWeight(.medium)
                    Text("Connect a provider or add a skill or MCP server.")
                } else {
                    Text("No matching tools").fontWeight(.medium)
                    Button("Clear search and filters") {
                        model.query = ""
                        model.source = ""
                        model.filters = LibraryFilters()
                    }
                }
            }
        }.foregroundStyle(AstraStyle.muted).multilineTextAlignment(.center)
    }

    private func filters(narrow: Bool, spaceBelow: CGFloat) -> some View {
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 10) {
                search.frame(minWidth: 110, maxWidth: 380)
                    .settingsTarget("library.search")
                LibraryFilterMenu(model: model, spaceBelow: spaceBelow) { projectScope }
                    .settingsTarget("library.filters")
            }
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { filterRowHeight = $0 }
            if !narrow { Spacer(minLength: 0) }
            pageControls.settingsTarget("library.page")
        }
    }

    private var search: some View {
        @Bindable var model = model
        return HStack(spacing: 8) {
            AstraIcon("search", size: 14)
            TextField("Search tools…", text: $model.query).font(SettingsLayout.rowFont).textFieldStyle(.plain).astraKeyboardFocus()
                .focused($searchFocused).accessibilityIdentifier("library-search")
            if !model.query.isEmpty {
                AstraIconButton("Clear search", icon: "circle-x") {
                    model.query = ""
                    searchFocused = true
                }
            } else if active {
                Button("/") { searchFocused = true }.astraButtonStyle(.plain)
                    .keyboardShortcut("/", modifiers: [])
                    .accessibilityLabel("Focus tool search").foregroundStyle(AstraStyle.muted)
                    .frame(width: 17, height: 17)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(AstraStyle.line).allowsHitTesting(false))
            }
        }.padding(.horizontal, 11).frame(minHeight: 36).astraCard()
    }

    private var projectChoices: [AstraChoice<String?>] {
        var choices = [AstraChoice(String?.none, "Workspace", id: "library-scope-workspace")]
        for project in projects {
            choices.append(AstraChoice(project.id, project.label(in: projects), id: "library-scope-project-" + project.id))
        }
        if let id = model.projectID, !projects.contains(where: { $0.id == id }) {
            choices.append(AstraChoice(id, "Unavailable project", enabled: false))
        }
        return choices
    }

    @ViewBuilder private var projectScope: some View {
        if !projects.isEmpty || model.projectID != nil {
            ToolFilterGroup("Scope") {
                AstraPicker("Include project", selection: Binding(get: { model.projectID }, set: { project in
                    Task {
                        if let target = host.snapshot?.main?.target, await host.readySnapshot(for: target) != nil {
                            await model.scan(host: host, project: project)
                        }
                    }
                }), options: projectChoices)
                .frame(width: 220)
                .accessibilityIdentifier("library-project")
                .disabled(!host.hasLiveSnapshot || model.busy || model.scanning)
                .help("Include a project’s tools. Project assignments stay in that project.")
                if let project = projects.first(where: { $0.id == model.projectID }) {
                    WorkspacePathButton(path: project.path, actionLabel: "Copy project path")
                }
            }
        }
    }

    private var pageControls: some View {
        HStack(spacing: 8) {
            Text(verbatim: model.matches.pageLabel(model.page))
                .monospacedDigit().accessibilityIdentifier("library-range")
            AstraIconButton("Previous page", icon: "chevron-left", size: 14) { model.movePage(-1) }
                .disabled(model.page == 0).accessibilityIdentifier("library-previous-page")
            AstraIconButton("Next page", icon: "chevron-right", size: 14) { model.movePage(1) }
                .disabled(model.page + 1 >= model.matches.pages).accessibilityIdentifier("library-next-page")
        }.font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            .fixedSize().disabled(model.searching)
    }

    private func footer(narrow: Bool) -> some View {
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Button("Select all on page") { model.selectPage() }
                .astraButtonStyle(.plain).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                .disabled(!editable || model.searching || !model.selectablePage.contains { model.selected[$0.id] == nil })
                .accessibilityIdentifier("library-select-page")
                .settingsTarget("library.select")
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if !model.selected.isEmpty {
                    Text("\(model.selected.count) selected").monospacedDigit().font(SettingsLayout.secondaryFont)
                    if !model.held.isEmpty {
                        AstraIconButton("Review changes", icon: "circle-alert") { showHeld.toggle() }
                            .accessibilityIdentifier("library-held")
                            .astraPopover(isPresented: $showHeld) {
                                AstraScrollView { heldItems.padding(14) }.font(.astra(.body)).frame(width: 340, height: 280)
                                    .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
                            }
                    }
                    if model.review.contains(where: { $0.item.imported }) {
                        AstraIconButton("Remove selected assignments", icon: "trash") { model.removingSelection = true }
                            .accessibilityIdentifier("library-remove-selected").disabled(!connected)
                    }
                    Button("Clear") { model.back(clear: true) }.disabled(model.busy)
                        .accessibilityIdentifier("library-clear")
                }
                Button(model.selected.isEmpty ? "Add" : "Review") { model.beginReview() }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(!editable || model.review.isEmpty)
                    .accessibilityIdentifier("library-review").settingsTarget("library.add")
            }
        }
    }
}
