import SwiftUI

struct SkillsSettings: View {
    let workspace: Workspace
    @State private var model: SkillsSettingsModel
    let pasteboard: NSPasteboard
    let chooseSkill: @MainActor () -> URL?
    @State private var showNotice = false
    private var home: URL? { workspace.demo ? nil : workspace.home }

    init(workspace: Workspace, model: SkillsSettingsModel? = nil, pasteboard: NSPasteboard = .general,
         chooseSkill: (@MainActor () -> URL?)? = nil) {
        self.workspace = workspace
        _model = State(initialValue: model ?? SkillsSettingsModel(environment: workspace.settingsEnvironment))
        self.pasteboard = pasteboard
        self.chooseSkill = chooseSkill ?? Self.pickSkill
    }

    private static func pickSkill() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Add skill"
        panel.prompt = "Add skill"
        panel.message = "Choose a trusted SKILL.md to copy just the instructions, or its folder to include supporting files. The original stays in place."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    var body: some View {
        GeometryReader { bounds in
            let compact = bounds.size.height < 470
            VStack(alignment: .leading, spacing: compact ? 8 : 14) {
                header
                if let catalog = model.catalog {
                    scope(catalog)
                    filters(catalog)
                }
                if let message = model.error {
                    AstraLabel(message, icon: "circle-alert")
                        .font(.system(size: 13)).lineLimit(3).textSelection(.enabled)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(message).accessibilityIdentifier("skills-error")
                        .help(message).padding(12).astraCard()
                }
                if let catalog = model.catalog {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) { rows(catalog) }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .astraCard()
                } else {
                    Spacer()
                }
            }
        }
        .task(id: home) { await model.run(home: home) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Skills").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let catalog = model.catalog {
                Text("\(catalog.enabledCount) of \(catalog.skills.count) enabled")
                    .font(.system(size: 13)).foregroundStyle(AstraStyle.muted).monospacedDigit()
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Button { Task { await model.run(home: home) } } label: { AstraIcon("rotate-cw") }
                .accessibilityIdentifier("skills-refresh")
                .accessibilityLabel("Refresh skills").help("Refresh skills").disabled(home == nil || model.busy)
            Button {
                let destination = home
                if let url = chooseSkill(), destination == home {
                    Task { await model.run(home: destination, action: .add(url)) }
                }
            } label: { AstraLabel("Add skill", icon: "plus") }
            .buttonStyle(AstraButtonStyle(primary: true))
            .accessibilityIdentifier("skills-add")
            .help("Import a local SKILL.md file or skill folder")
            .disabled(model.catalog == nil || model.busy)
        }
    }

    private func scope(_ catalog: SkillCatalog) -> some View {
        HStack(spacing: 6) {
            Text("Choose skills for the orchestrator and subagents. At launch, availability depends on the assignment, checkout and provider settings.")
                .fixedSize(horizontal: false, vertical: true)
            Button { showNotice.toggle() } label: {
                AstraIcon("circle-info").frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain).astraSelection(showNotice)
            .help("How skills are discovered and shared").accessibilityLabel("How skills are discovered and shared")
            .popover(isPresented: $showNotice) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("How skills work").fontWeight(.semibold)
                    Text("Multplx looks for skills in the workspace, ~/.agents/skills, registered projects and provider folders.")
                    Text("The list includes registered projects. Agents decide when to use eligible skills.")
                    Text(verbatim: catalog.notice)
                    Text("Turning a skill off here keeps its files intact. Providers can still find it independently.")
                }.fixedSize(horizontal: false, vertical: true).padding(16).frame(width: 340).astraPanel()
            }
        }.font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
    }

    private func filters(_ catalog: SkillCatalog) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                AstraIcon("search").foregroundStyle(AstraStyle.muted)
                TextField("Search skills", text: $model.search).textFieldStyle(.plain)
                    .accessibilityIdentifier("skills-search")
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { AstraIcon("circle-x") }
                        .buttonStyle(.plain).accessibilityLabel("Clear skill search").help("Clear search")
                }
            }.padding(.horizontal, 10).frame(height: 36).astraCard(radius: 9)
            Picker("Source", selection: $model.source) {
                Text("All sources").tag(String?.none)
                ForEach(catalog.sources, id: \.self) { source in
                    Text(verbatim: source).tag(Optional(source))
                }
            }.labelsHidden().accessibilityIdentifier("skills-source").frame(width: 126)
            Picker("Availability", selection: $model.filter) {
                ForEach(SkillsSettingsModel.Filter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }.labelsHidden().accessibilityIdentifier("skills-availability").frame(width: 120)
        }
    }

    @ViewBuilder private func rows(_ catalog: SkillCatalog) -> some View {
        if !catalog.warnings.isEmpty {
            DisclosureGroup(catalog.warnings.count == 1 ? "1 discovery warning" : "\(catalog.warnings.count) discovery warnings") {
                ForEach(catalog.warnings.indices, id: \.self) { index in
                    let warning = catalog.warnings[index]
                    if let separator = warning.range(of: " /") {
                        let path = String(warning[warning.index(after: separator.lowerBound)...])
                        HStack {
                            Text(verbatim: String(warning[..<separator.lowerBound]) + " " + WorkspaceLocation.label(path))
                            WorkspacePathButton(path: path, actionLabel: "Copy affected path", pasteboard: pasteboard)
                        }
                    } else {
                        Text(verbatim: warning).textSelection(.enabled)
                    }
                }
            }.padding(14)
            Divider()
        }
        let skills = model.visible
        if skills.isEmpty {
            VStack(spacing: 12) {
                if catalog.skills.isEmpty {
                    Text("No skills found. Add a local SKILL.md file or a skill folder.")
                } else {
                    Text("No skills match these filters.")
                    Button("Clear filters") { model.resetFilters() }
                }
            }.foregroundStyle(AstraStyle.muted).padding(22).frame(maxWidth: .infinity)
        }
        ForEach(skills) { skill in
            SkillSettingsRow(skill: skill, checkout: model.checkoutLabels[skill.id], pasteboard: pasteboard, busy: model.busy) { enabled in
                Task { await model.run(home: home, action: .set(skill.id, enabled)) }
            }
            if skill.id != skills.last?.id { Divider().padding(.horizontal, 14) }
        }
    }
}

private struct SkillSettingsRow: View {
    let skill: SkillCatalog.Skill
    let checkout: String?
    let pasteboard: NSPasteboard
    let busy: Bool
    let setEnabled: @MainActor @Sendable (Bool) -> Void
    @State private var expanded = false
    private var title: String { checkout.map { skill.name + " · " + $0 } ?? skill.name }
    private var rowLabel: String {
        ["\(title) from \(skill.sourceLabel).", skill.description,
         skill.explicitOnly == true ? "Requires an explicit request." : "", skill.reason]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 10) {
                        AstraIcon(expanded ? "chevron-down" : "chevron-right", size: 14)
                            .foregroundStyle(AstraStyle.muted)
                        summary
                        Text(verbatim: skill.sourceLabel)
                            .font(.system(size: 13)).foregroundStyle(AstraStyle.muted).fixedSize()
                    }.padding(6).contentShape(Rectangle())
                }
                .buttonStyle(.plain).astraSelection(false)
                .multilineTextAlignment(.leading)
                .accessibilityIdentifier("skills-row-" + skill.controlID)
                .accessibilityLabel(rowLabel)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityHint(expanded ? "Hide skill details" : "Show skill details")
                WorkspacePathButton(path: skill.path, actionLabel: "Copy \(title) path", pasteboard: pasteboard)
                Toggle("Enable \(title)", isOn: Binding(get: { skill.enabled && skill.available }, set: { setEnabled($0) }))
                    .labelsHidden().toggleStyle(SkillSwitchStyle()).disabled(!skill.available || busy)
                    .accessibilityIdentifier("skills-toggle-" + skill.controlID)
                    .accessibilityLabel("Enable \(title) from \(skill.sourceLabel)")
                    .help(skill.available ? "Offer \(title) on eligible assignments at next launch" : skill.reason)
            }
            if expanded { details.padding(.leading, 30).padding(.bottom, 6) }
        }.padding(.leading, 8).padding(.trailing, 16).padding(.vertical, 7)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).fontWeight(.semibold).lineLimit(expanded ? nil : 1).truncationMode(.middle)
            if !skill.description.isEmpty {
                Text(verbatim: skill.description).font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                    .lineLimit(expanded ? nil : 2)
            }
            if skill.explicitOnly == true {
                Text("Requires an explicit request").font(.system(size: 13, weight: .medium))
            }
            if !skill.reason.isEmpty || !skill.available {
                AstraLabel(skill.reason.isEmpty ? "Unavailable" : skill.reason, icon: "circle-alert")
                    .font(.system(size: 13)).lineLimit(expanded ? nil : 2)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            if skill.available && !skill.providers.isEmpty {
                AstraLabel("Supported providers · " + skill.providerNames, icon: "network")
            }
            if !skill.nativeProviders.isEmpty {
                Text("May also be discovered independently by \(skill.nativeProviderNames).")
            }
            if skill.source == "global" {
                Text("Discovered in ~/.agents/skills.")
            } else if skill.source == "project" {
                if let project = skill.project, let checkout {
                    HStack {
                        Text("Only for assignments in the \(checkout) checkout")
                        WorkspacePathButton(path: project, actionLabel: "Copy \(checkout) checkout path", pasteboard: pasteboard)
                    }
                } else {
                    Text("Only applies to agents working in this checkout.")
                }
            }
            ForEach(skill.aliases.indices, id: \.self) { index in
                HStack {
                    Text("Linked location \(index + 1)")
                    WorkspacePathButton(path: skill.aliases[index], actionLabel: "Copy linked path \(index + 1)",
                                        pasteboard: pasteboard)
                }
            }
        }.font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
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
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.45)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}
