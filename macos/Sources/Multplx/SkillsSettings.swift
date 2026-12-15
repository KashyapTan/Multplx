import SwiftUI

struct SkillsSettings: View {
    let workspace: Workspace

    var body: some View {
        if !workspace.demo, workspace.home == workspace.host.home {
            SkillsSettingsPane(host: workspace.host, useInChat: { name, invocation, target in
                try workspace.useSkillInChat(name: name, invocation: invocation, expected: target)
            }).id(workspace.host.home)
        } else {
            Text("Connect a workspace to manage skills.").foregroundStyle(AstraStyle.muted)
        }
    }
}

struct SkillsSettingsPane: View {
    let host: NativeHostStore
    @State var model = SkillsSettingsModel()
    var pasteboard: NSPasteboard = .general
    var chooseSkill: (@MainActor () -> URL?)?
    var useInChat: (@MainActor (String, String, NativeTarget) throws -> Void)?
    @State private var showNotice = false
    @State private var panel: NSOpenPanel?

    private var editable: Bool {
        !model.busy && model.target != nil && model.target == ExtensionSettings.current(host)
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
        panel.message = "Choose a trusted SKILL.md to copy just the instructions, or its folder to include supporting files. The original stays in place."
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
        GeometryReader { bounds in
            let compact = bounds.size.height < 470
            VStack(alignment: .leading, spacing: compact ? 8 : 14) {
                header
                if let catalog = model.catalog { filters(catalog, narrow: bounds.size.width < 460) }
                if let message = model.error {
                    AstraLabel(message, icon: "circle-alert")
                        .font(.system(size: 13)).lineLimit(3).textSelection(.enabled)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(message).accessibilityIdentifier("skills-error")
                        .help(message).padding(12).astraCard()
                }
                if let catalog = model.catalog {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) { rows(catalog) }.astraCard()
                    }
                    .scrollBounceBehavior(.basedOnSize)
                } else {
                    Spacer()
                }
            }
        }
        .task(id: host.snapshot?.main?.target) {
            if host.hasLiveSnapshot && !host.isReady { await host.refresh() }
            guard !Task.isCancelled else { return }
            dismissPicker()
            await model.refresh(host: host)
        }
        .onDisappear(perform: dismissPicker)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Skills").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let catalog = model.catalog {
                scope(catalog)
                ViewThatFits(in: .horizontal) {
                    Text("\(catalog.enabledCount) of \(catalog.skills.count) enabled").fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }.font(.callout).foregroundStyle(AstraStyle.muted).monospacedDigit()
            }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Button {
                Task {
                    if !host.isReady { await host.refresh() }
                    await model.refresh(host: host)
                }
            } label: { AstraIcon("rotate-cw") }
                .accessibilityIdentifier("skills-refresh")
                .accessibilityLabel("Refresh skills").help("Refresh skills").disabled(panel != nil || model.busy)
            Button(action: addSkill) { AstraLabel("Add skill", icon: "plus") }
            .buttonStyle(AstraButtonStyle(primary: true))
            .fixedSize().accessibilityIdentifier("skills-add")
            .help("Import a local SKILL.md file or skill folder")
            .disabled(!editable || panel != nil)
        }
    }

    private func scope(_ catalog: SkillCatalog) -> some View {
        Button { showNotice.toggle() } label: {
            AstraIcon("circle-info").frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).astraSelection(showNotice)
        .help("How skills are discovered and shared").accessibilityLabel("How skills are discovered and shared")
        .popover(isPresented: $showNotice) {
            VStack(alignment: .leading, spacing: 10) {
                Text("How skills work").fontWeight(.semibold)
                Text("Multplx shows the skills discovered by this workspace.")
                Text("Project skills apply only in their own checkout.")
                Text(verbatim: catalog.notice)
                Text("Turning a skill off here keeps its files intact. Providers can still find it independently.")
            }.fixedSize(horizontal: false, vertical: true).padding(16).frame(width: 340).astraPanel()
        }
        .foregroundStyle(AstraStyle.muted)
    }

    private func filters(_ catalog: SkillCatalog, narrow: Bool) -> some View {
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 8) {
                AstraIcon("search").foregroundStyle(AstraStyle.muted)
                TextField("Search skills", text: $model.search).textFieldStyle(.plain)
                    .accessibilityIdentifier("skills-search")
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { AstraIcon("circle-x") }
                        .buttonStyle(.plain).accessibilityLabel("Clear skill search").help("Clear search")
                }
            }.padding(.horizontal, 10).frame(height: 36).astraCard(radius: 9)
            HStack(spacing: 8) {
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
        let expected = model.target
        ForEach(skills) { skill in
            SkillSettingsRow(skill: skill, checkout: model.checkoutLabels[skill.id], pasteboard: pasteboard,
                             busy: !editable || panel != nil, useInChat: {
                if let useInChat {
                    model.use(skill, host: host, expected: expected, place: useInChat)
                }
            }) { enabled in
                Task { await model.update(.setSkill(skill.id, enabled), host: host, expected: expected) }
            }
            if skill.id != skills.last?.id { Divider().padding(.horizontal, 14) }
        }
    }
}

struct SkillSettingsRow: View {
    let skill: SkillCatalog.Skill
    let checkout: String?
    let pasteboard: NSPasteboard
    let busy: Bool
    let useInChat: @MainActor () -> Void
    let setEnabled: @MainActor @Sendable (Bool) -> Void
    @State var expanded = false
    private var title: String { checkout.map { skill.name + " · " + $0 } ?? skill.name }

    private var status: String? {
        if !skill.available { return "Unavailable" }
        if !skill.reason.isEmpty { return "Review" }
        return skill.explicitOnly == true ? "On request" : nil
    }

    var rowLabel: String {
        ["\(title) from \(skill.sourceLabel).", skill.available ? (skill.enabled ? "Enabled." : "Disabled.") : "Unavailable.",
         skill.reason.isEmpty ? nil : "Needs attention.",
         skill.explicitOnly == true ? "Requires an explicit request." : nil]
            .compactMap { $0 }.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ExtensionDisclosure(name: title, status: status, attention: !skill.available || !skill.reason.isEmpty,
                                    expanded: expanded) { expanded.toggle() }
                    .accessibilityIdentifier("skills-row-" + skill.controlID)
                    .accessibilityLabel(rowLabel)
                Toggle("Enable \(title)", isOn: Binding(get: { skill.enabled && skill.available }, set: { setEnabled($0) }))
                    .labelsHidden().toggleStyle(SkillSwitchStyle()).disabled(!skill.available || busy)
                    .accessibilityIdentifier("skills-toggle-" + skill.controlID)
                    .accessibilityLabel("Enable \(title) from \(skill.sourceLabel)")
                    .help(skill.available ? "Offer \(title) on eligible assignments at next launch" : skill.reason)
            }
            if expanded { details.padding(.leading, 29).padding(.bottom, 8) }
        }.padding(.leading, 8).padding(.trailing, 16).padding(.vertical, 6)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !skill.reason.isEmpty {
                AstraLabel(skill.reason, icon: "circle-alert").foregroundStyle(AstraStyle.text)
            }
            if skill.explicitOnly == true { Text("Requires an explicit request.") }
            if skill.usableInvocation != nil {
                Button("Use in main chat", action: useInChat)
                    .disabled(busy)
                    .help("Add this skill to your main chat draft without sending it")
                    .accessibilityIdentifier("skills-use-" + skill.controlID)
                    .accessibilityHint("Adds this skill to the main chat draft. You can remove it before sending.")
            }
            if !skill.description.isEmpty {
                ExtensionDetailText(text: skill.description, subject: "description")
            }
            HStack {
                Text(verbatim: skill.sourceLabel)
                if !skill.path.isEmpty {
                    WorkspacePathButton(path: skill.path, actionLabel: "Copy \(title) path", pasteboard: pasteboard)
                }
            }
            if skill.available && !skill.providers.isEmpty {
                AstraLabel("Supported providers · " + skill.providerNames, icon: "network")
            }
            if !skill.nativeProviders.isEmpty {
                Text("May also be discovered independently by \(skill.nativeProviderNames).")
            }
            if skill.source == "project" {
                if let project = skill.project, let checkout {
                    HStack {
                        Text("Only for assignments in the \(checkout) checkout")
                        if project.hasPrefix("/") {
                            WorkspacePathButton(path: project, actionLabel: "Copy \(checkout) checkout path", pasteboard: pasteboard)
                        }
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
        }.font(.callout).foregroundStyle(AstraStyle.muted)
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
