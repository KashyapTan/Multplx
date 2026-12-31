import SwiftUI

struct SkillsSettings: View {
    let workspace: Workspace

    var body: some View {
        if !workspace.demo, workspace.home == workspace.host.home {
            SkillsSettingsPane(host: workspace.host).id(workspace.host.home)
        } else {
            SettingsPage(.skills) {
                Text("Connect a workspace to manage skills.").foregroundStyle(AstraStyle.muted)
            }
        }
    }
}

struct SkillsSettingsPane: View {
    let host: NativeHostStore
    @State var model = SkillsSettingsModel()
    var pasteboard: NSPasteboard = .general
    var chooseSkill: (@MainActor () -> URL?)?
    @Environment(\.settingsPageActive) private var active
    @State private var selected: SkillCatalog.Skill?
    @FocusState private var focusedSkill: String?
    @FocusState private var searchFocused: Bool
    @State private var returnFocus: String?
    @State private var panel: NSOpenPanel?
    private struct ReadKey: Equatable {
        let target: NativeTarget?
        let active: Bool
    }

    private var editable: Bool {
        !model.busy && model.target != nil && model.target == ExtensionSettings.liveTarget(host)
    }

    private func addSkill() {
        guard editable, panel == nil, let expected = model.target else { return }
        func selected(_ url: URL?) {
            guard let url else { return }
            Task { await model.update(.importSkill(url), host: host, expected: expected) }
        }
        if let chooseSkill { selected(chooseSkill()); return }
        let panel = NSOpenPanel()
        panel.title = "Add skill"
        panel.prompt = "Add skill"
        panel.message = "Choose a trusted SKILL.md for instructions only or its folder for supporting files too. Originals stay in place."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        self.panel = panel
        panel.begin { response in
            guard self.panel === panel else { return }
            self.panel = nil
            if response == .OK { selected(panel.url) }
        }
    }

    private func dismissPicker() {
        let previous = panel
        panel = nil
        previous?.cancel(nil)
    }

    var body: some View {
        let key = ReadKey(target: ExtensionSettings.liveTarget(host), active: active)
        SettingsPage(.skills) {
            GeometryReader { bounds in
                VStack(alignment: .leading, spacing: 14) {
                    controls(compact: bounds.size.width < 530)
                    if let message = model.error {
                        HStack {
                            AstraLabel(message, icon: "circle-alert")
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(message).accessibilityIdentifier("skills-error")
                            Button("Retry") { Task { await model.refresh(host: host) } }
                                .disabled(model.busy || model.refreshing).accessibilityIdentifier("skills-retry")
                        }.font(SettingsLayout.secondaryFont)
                    } else if let result = model.result {
                        AstraLabel(result, icon: "circle-check").font(.astra(.callout))
                            .accessibilityIdentifier("skills-result")
                    }
                    if let catalog = model.catalog {
                        inventory(catalog)
                    } else if model.refreshing {
                        ProgressView("Loading skills…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        } actions: {
            AstraRefreshIndicator(refreshing: model.busy && model.pendingSwitch == nil, label: "Updating skills")
            Button(action: addSkill) { AstraLabel("Add skill", icon: "plus") }
                .buttonStyle(AstraButtonStyle(primary: true))
                .fixedSize().accessibilityIdentifier("skills-add")
                .help("Import a local SKILL.md file or skill folder")
                .disabled(!editable || panel != nil)
                .settingsTarget("skills.add")
        }
        // Keep this local to the inventory. Other editors, including the
        // sidebar and the skill sheet, must still accept a literal slash.
        .onKeyPress(keys: ["/"], phases: .down) { key in
            guard key.modifiers.isEmpty, active, !searchFocused, selected == nil, panel == nil else { return .ignored }
            searchFocused = true
            return .handled
        }
        .task(id: key) {
            guard key.active else { dismissPicker(); return }
            if model.target != key.target { dismissPicker() }
            await model.refresh(host: host)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard panel == nil, selected == nil, model.error == nil else { continue }
                await model.refresh(host: host)
            }
        }
        .onChange(of: host.toolDiscovery.changes) { _, generation in
            guard active, generation != model.mutationGeneration else { return }
            Task { await model.refresh(host: host) }
        }
        .onDisappear(perform: dismissPicker)
        .sheet(item: $selected, onDismiss: { focusedSkill = returnFocus }) { skill in
            SkillViewer(host: host, skill: skill, model: model, pasteboard: pasteboard)
        }
    }

    private func controls(compact: Bool) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    AstraIcon("search").foregroundStyle(AstraStyle.muted)
                    TextField("Search skills…", text: $model.search).font(SettingsLayout.rowFont).textFieldStyle(.plain).astraKeyboardFocus()
                        .focused($searchFocused).accessibilityIdentifier("skills-search")
                    if !model.search.isEmpty {
                        AstraIconButton("Clear skill search", icon: "circle-x") {
                            model.search = ""
                            searchFocused = true
                        }
                    } else if !searchFocused {
                        Button("/") { searchFocused = true }
                            .astraButtonStyle(.plain).font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                            .frame(width: 18, height: 18)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(AstraStyle.line).allowsHitTesting(false))
                            .accessibilityLabel("Focus skill search").accessibilityIdentifier("skills-focus-search")
                    }
                }
                .padding(.horizontal, 10).frame(maxWidth: 380, minHeight: 36)
                .astraCard(radius: 9).settingsTarget("skills.search")
                filters
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if let catalog = model.catalog {
                    AstraInfoButton("How skills work") {
                        if !catalog.notice.isEmpty { Text(verbatim: catalog.notice) }
                        Text("Turning off a skill keeps its files.")
                    }
                }
                let total = model.visible.count
                Text(total == 0 ? "0 results" : "\(model.pageStart + 1)–\(model.pageStart + model.pageRows.count) of \(total) results")
                    .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted).monospacedDigit().fixedSize()
                AstraIconButton("Previous skills", icon: "chevron-left") { model.move(-1) }
                    .disabled(model.page == 0).accessibilityIdentifier("skills-previous")
                AstraIconButton("Next skills", icon: "chevron-right") { model.move(1) }
                    .disabled(model.page == model.lastPage).accessibilityIdentifier("skills-next")
            }.settingsTarget("skills.page")
        }
    }

    private var filters: some View {
        let sources = Set((model.catalog?.sources ?? []) + [model.source].compactMap { $0 })
        return ToolFilterButton(count: (model.source == nil ? 0 : 1) + (model.filter == .all ? 0 : 1)) {
            model.source = nil
            model.filter = .all
        } content: {
            ToolFilterGroup("Source") {
                ForEach(sources.sorted(), id: \.self) { source in
                    ToolFilterChip(source, selected: model.source == source) {
                        model.source = model.source == source ? nil : source
                    }
                }
            }
            ToolFilterGroup("Status") {
                ForEach(SkillsSettingsModel.Filter.allCases.filter { $0 != .all }, id: \.self) { option in
                    ToolFilterChip(option.rawValue, selected: model.filter == option) {
                        model.filter = model.filter == option ? .all : option
                    }
                }
            }
        }
        .fixedSize().accessibilityIdentifier("skills-filters").settingsTarget("skills.filters")
    }

    private func inventory(_ catalog: SkillCatalog) -> some View {
        ScrollViewReader { proxy in
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("skills-top")
                    if !catalog.warnings.isEmpty {
                        AstraDisclosure(catalog.warnings.count == 1 ? "1 discovery warning" : "\(catalog.warnings.count) discovery warnings") {
                            ForEach(AstraStringItem.rows(catalog.warnings)) { warning in
                                ToolNotice(message: warning.text, pasteboard: pasteboard)
                            }
                        }.padding(.vertical, 8)
                    }
                    if model.visible.isEmpty {
                        VStack(spacing: 12) {
                            if catalog.skills.isEmpty {
                                AstraIcon("skill", size: 26)
                                Text("No skills found").fontWeight(.medium)
                                Text("Add a SKILL.md file or skill folder.").font(.astra(.callout))
                            } else {
                                Text("No skills match these filters.")
                                Button("Clear filters") { model.resetFilters() }
                            }
                        }.foregroundStyle(AstraStyle.muted).padding(22).frame(maxWidth: .infinity)
                    }
                    let expected = model.target
                    ForEach(model.pageRows) { skill in
                        SkillSettingsRow(skill: skill, checkout: model.checkoutLabels[skill.id],
                                         busy: !editable || panel != nil, pending: model.proposedEnabled(for: skill),
                                         inspect: { returnFocus = skill.id; selected = skill }) { enabled in
                            Task { await model.update(.setSkill(skill.id, enabled), host: host, expected: expected) }
                        }
                        .focused($focusedSkill, equals: skill.id)
                        .overlay(alignment: .bottom) { Divider() }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: model.page) { proxy.scrollTo("skills-top", anchor: .top) }
        }
        .settingsTarget("skills.results")
    }
}

struct SkillSettingsRow: View {
    let skill: SkillCatalog.Skill
    let checkout: String?
    let busy: Bool
    var pending: Bool? = nil
    let inspect: @MainActor () -> Void
    let setEnabled: @MainActor @Sendable (Bool) -> Void
    private var title: String { checkout.map { skill.name + " · " + $0 } ?? skill.name }

    var rowLabel: String {
        ["\(title) from \(skill.sourceLabel).", pending.map { $0 ? "Enabling." : "Disabling." }
            ?? (skill.available ? (skill.enabled ? "Enabled." : "Disabled.") : "Unavailable."),
         skill.reason.isEmpty ? nil : "Needs attention.",
         skill.explicitOnly == true ? "Requires an explicit request." : nil]
            .compactMap { $0 }.joined(separator: " ")
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: inspect) {
                HStack(spacing: 12) {
                    AstraIcon("skill", size: 17).frame(width: 30, height: 30).astraCard(radius: 8)
                    Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if !skill.available || !skill.reason.isEmpty {
                        AstraIcon("circle-alert", size: 15).help(skill.reason)
                    }
                }
                .frame(minHeight: SettingsLayout.rowHeight).contentShape(Rectangle())
            }
            .astraButtonStyle(.plain).astraSelection(false).focusable().astraKeyboardFocus()
            .onKeyPress(.return) { inspect(); return .handled }
            .accessibilityIdentifier("skills-row-" + skill.controlID)
            .accessibilityLabel(rowLabel).help("View \(title) · \(skill.sourceLabel)")
            Toggle("Enable \(title)", isOn: Binding(get: { (pending ?? skill.enabled) && skill.available }, set: { setEnabled($0) }))
                .labelsHidden().toggleStyle(SkillSwitchStyle())
                .disabled(!skill.available || busy || skill.source == "library")
                .accessibilityIdentifier("skills-toggle-" + skill.controlID)
                .accessibilityLabel("Enable \(title) from \(skill.sourceLabel)")
                .help(skill.source == "library" ? "Manage access in Tool library" :
                        skill.available ? "Offer \(title) on eligible assignments at next launch" : "View details to check availability")
            AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted)
                .accessibilityHidden(true).onTapGesture(perform: inspect).astraControlHover()
        }
    }
}

private struct SkillSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? AstraStyle.text : AstraStyle.selection)
                .overlay(Capsule().strokeBorder(AstraStyle.line))
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle()
                        .fill(configuration.isOn ? AstraStyle.base : AstraStyle.muted)
                        .padding(3)
                }
                .frame(width: 42, height: 23)
                .frame(height: 30)
                .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .opacity(enabled ? 1 : 0.45)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}
