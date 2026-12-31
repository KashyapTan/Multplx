import SwiftUI

struct SkillPreview: Decodable, Sendable {
    struct Reference: Decodable, Identifiable, Sendable {
        let path: String
        let text: String
        var id: String { path }
    }

    let document: String
    let references: [Reference]
    let limited: Bool

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        document = try data.decode(String.self, forKey: .document)
        references = try data.decode([Reference].self, forKey: .references)
        limited = try data.decode(Bool.self, forKey: .limited)
        guard document.utf8.count <= 65_536, references.count <= 512,
              Set(references.map(\.id)).count == references.count,
              references.allSatisfy({ file in
                  file.text.utf8.count <= 262_144 && file.path.utf8.count <= 256 &&
                  !file.path.contains("\\") && !file.path.contains(where: \.isNewline) &&
                  file.path.split(separator: "/", omittingEmptySubsequences: false)
                      .allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
              }) else { throw NativeHostError.invalidFrame }
    }

    private enum CodingKeys: CodingKey { case document, references, limited }
}

/// The viewer has no path-based reader, link handler, Markdown renderer or
/// invocation capability. Selection in the library only updates its draft.
struct SkillViewer: View {
    let host: NativeHostStore
    private let name: String
    private let origin: String
    private let request: ExtensionSettings.Preview?
    private let target: NativeTarget?
    private let skill: SkillCatalog.Skill?
    private let model: SkillsSettingsModel?
    private let item: LibraryItem?
    private let pasteboard: NSPasteboard
    private let selectionTitle: String?
    private let select: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var preview: SkillPreview?
    @State private var issue: String?
    @State private var references = false
    @State private var file = ""
    @State private var discard = false

    init(host: NativeHostStore, item: LibraryItem, projectID: String? = nil,
         selectionTitle: String? = nil, select: (() -> Void)? = nil) {
        self.host = host
        self.item = item
        name = item.name
        origin = item.originLabel
        request = item.kind == "skill" && item.native == nil
            ? .init(skillID: item.id, revision: item.revision, library: true, projectID: projectID ?? item.projectID) : nil
        target = ExtensionSettings.liveTarget(host)
        skill = nil
        model = nil
        pasteboard = .general
        self.selectionTitle = selectionTitle
        self.select = select
    }

    init(host: NativeHostStore, skill: SkillCatalog.Skill, model: SkillsSettingsModel, pasteboard: NSPasteboard) {
        self.host = host
        self.skill = skill
        name = skill.name
        origin = "Skill · " + skill.sourceLabel
        request = skill.available
            ? .init(skillID: skill.id, revision: skill.revision, library: skill.source == "library", projectID: nil) : nil
        target = model.target
        self.model = model
        self.pasteboard = pasteboard
        item = nil
        selectionTitle = nil
        select = nil
    }

    private var busy: Bool { model?.busy == true }
    private var stale: Bool { target == nil || ExtensionSettings.liveTarget(host) != target }

    private func close() {
        guard !busy else { return }
        if let model, let original = model.review?.original, !original.instructions.utf8.elementsEqual(model.draft.utf8) {
            discard = true
        } else {
            finish()
        }
    }

    private func finish() {
        model?.cancel()
        dismiss()
        if let model, stale || model.target == nil {
            Task { await model.refresh(host: host) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AstraIcon("skill", size: 17).frame(width: 30, height: 30).astraCard(radius: 8)
                Text(verbatim: name).font(SettingsLayout.sectionFont).lineLimit(2)
                    .truncationMode(.middle).help(name).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                AstraIconButton("Close skill", icon: "x", action: close)
                    .keyboardShortcut(.cancelAction).disabled(busy).accessibilityIdentifier("skill-viewer-close")
            }.padding(.horizontal, 22).frame(minHeight: 64)
            Divider()
            if let model, let review = model.review {
                SkillReviewView(review: review, model: model, host: host, cancel: close)
                    .padding(24)
            } else {
                reader.padding(24)
                footer
            }
        }
        .frame(minWidth: 360, idealWidth: 660, maxWidth: 920, minHeight: 340, idealHeight: 518, maxHeight: 820, alignment: .topLeading)
        .font(.astra(.body))
        .background(AstraStyle.card).foregroundStyle(AstraStyle.text)
        .buttonStyle(AstraButtonStyle()).interactiveDismissDisabled(busy || model?.review != nil)
        .astraModalClose(disabled: busy || discard, close: close)
        .astraAlert("Discard your changes?", isPresented: $discard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard", role: .destructive) { finish() }
        } message: {
            Text("Your changes to this skill haven’t been saved.")
        }
        .onChange(of: model?.review?.id) { previous, current in
            if previous != nil, current == nil { dismiss() }
        }
        .task {
            guard let request, let target else {
                issue = item?.native != nil
                    ? "This provider exposes only a description. Inspect the full skill in the provider."
                    : "This skill is unavailable. Check the original SKILL.md file."
                return
            }
            do {
                let result = try await ExtensionSettings.viewSkill(request, host: host, target: target)
                guard !Task.isCancelled else { return }
                file = result.references.first?.id ?? ""
                preview = result
            } catch {
                issue = "Couldn’t read this skill safely. Check the source files and reopen it."
            }
        }
    }

    private var reader: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 6) {
                Text(verbatim: origin).foregroundStyle(AstraStyle.muted).lineLimit(2)
                if let skill {
                    AstraInfoButton("Skill details") { details(skill) }
                    if !skill.path.isEmpty {
                        WorkspacePathButton(path: skill.path, actionLabel: "Copy \(name) path", pasteboard: pasteboard)
                    }
                }
                if let preview, preview.limited {
                    AstraInfoButton("Some supporting files are hidden",
                                    detail: "Only safe text files within the preview size limit are shown.")
                }
            }.font(SettingsLayout.secondaryFont)
            if let issue {
                AstraLabel(issue, icon: "circle-alert").fixedSize(horizontal: false, vertical: true)
                if let item, !item.summary.isEmpty { Text(verbatim: item.summary).textSelection(.enabled) }
                Spacer()
            } else if let preview {
                if !preview.references.isEmpty {
                    Picker("Skill files", selection: $references) {
                        Text("SKILL.md").tag(false)
                        Text("References · \(preview.references.count)").tag(true)
                    }.font(SettingsLayout.secondaryFont).pickerStyle(.segmented).astraControlHover().labelsHidden().fixedSize().accessibilityIdentifier("skill-viewer-tabs")
                }
                if references {
                    HStack {
                        Text("File")
                        AstraPicker("File", selection: $file,
                                    options: preview.references.map { AstraChoice($0.id, $0.path) })
                            .help(file)
                            .accessibilityIdentifier("skill-viewer-files")
                    }
                    .font(SettingsLayout.secondaryFont)
                }
                let source = references ? preview.references.first { $0.id == file }?.text ?? "" : preview.document
                SkillSourceText(source: source)
                    .id(references ? file : "SKILL.md")
            } else {
                ProgressView("Reading skill…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if stale || model?.error != nil {
                Text(model?.error ?? "The workspace changed. Close and reopen this skill.")
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            }
        }
    }

    @ViewBuilder private func details(_ skill: SkillCatalog.Skill) -> some View {
        if !skill.reason.isEmpty { Text(verbatim: skill.reason) }
        if skill.explicitOnly == true { Text("Requires an explicit request.") }
        if !skill.description.isEmpty { Text(verbatim: skill.description) }
        if !skill.providers.isEmpty { Text(verbatim: "For " + skill.providerNames) }
        if !skill.nativeProviders.isEmpty {
            Text(verbatim: skill.nativeProviderNames + " may discover this skill independently.")
        }
        if skill.source == "library" { Text("Manage access in Tool library.") }
        if skill.source == "project" {
            Text("Only agents in this checkout can use the skill. Edit it in the project.")
        }
    }

    @ViewBuilder private var footer: some View {
        if let skill, let model, let copy = ManagedSkill(skill) {
            Divider()
            HStack {
                Button("Remove…", role: .destructive) {
                    Task { await model.begin(.remove, skill: copy, host: host, expected: target) }
                }.accessibilityIdentifier("skills-remove-" + skill.controlID)
                Spacer()
                Button("Edit skill") {
                    Task { await model.begin(.edit, skill: copy, host: host, expected: target) }
                }.buttonStyle(AstraButtonStyle(primary: true)).accessibilityIdentifier("skills-edit-" + skill.controlID)
            }
            .padding(.horizontal, 22).frame(minHeight: 64).disabled(busy || stale || model.target != target || (preview == nil && issue == nil))
        } else if let select, let selectionTitle {
            Divider()
            HStack {
                Spacer()
                Button(selectionTitle) { select(); dismiss() }
                    .buttonStyle(AstraButtonStyle(primary: true)).disabled(stale)
                    .accessibilityIdentifier("skill-viewer-select")
            }.padding(.horizontal, 22).frame(minHeight: 64)
        }
    }
}

/// Preserve every character, including Markdown, code fences and indentation.
/// Emphasize headings with native text attributes only. No attachment or URL
/// parsing occurs, even for HTML, image syntax or custom application schemes.
struct SkillSourceText: View {
    let source: String

    static func formatted(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        guard text.utf8.count <= 65_536 else { return value }
        var start = value.startIndex
        var fenced = false
        while start < value.endIndex {
            let characters = value.characters[start...]
            let end = characters.firstIndex(where: \.isNewline) ?? value.endIndex
            let prefix = String(characters.prefix(4))
            let fence = prefix.hasPrefix("```") || prefix.hasPrefix("~~~")
            if fence { fenced.toggle() }
            // Keep both delimiters and literal code at fixed advances.
            if fence || fenced || prefix.hasPrefix("    ") || prefix.hasPrefix("\t") {
                value[start..<end][AttributeScopes.SwiftUIAttributes.FontAttribute.self] = .system(.body, design: .monospaced)
            } else if prefix.hasPrefix("# ") || prefix.hasPrefix("## ") || prefix.hasPrefix("### ") {
                value[start..<end][AttributeScopes.SwiftUIAttributes.FontAttribute.self] = SettingsLayout.sectionFont
            }
            if end == value.endIndex { break }
            start = value.characters.index(after: end)
        }
        return value
    }

    var body: some View {
        AstraScrollView {
            Text(Self.formatted(source)).font(SettingsLayout.rowFont).lineSpacing(5).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("skill-viewer-content")
        }
    }
}

private struct SkillReviewView: View {
    let review: SkillsSettingsModel.Review
    @Bindable var model: SkillsSettingsModel
    let host: NativeHostStore
    let cancel: () -> Void

    private var stale: Bool {
        !model.busy && (review.target != ExtensionSettings.liveTarget(host) || model.target != review.target)
    }

    private var editing: Bool { review.action == .edit }

    var body: some View {
        if editing {
            content
        } else {
            AstraScrollView {
                content.frame(maxWidth: 480).frame(maxWidth: .infinity, alignment: .leading)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private var content: some View {
        let problem = review.original?.problem(model.draft)
        return VStack(alignment: .leading, spacing: 12) {
            Text(editing ? "Edit skill" : "Remove skill?")
                .font(.astra(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if editing {
                Text(verbatim: review.skill.name).fontWeight(.semibold).lineLimit(2)
                    .truncationMode(.middle).help(review.skill.name)
                Text("Changes affect only the imported copy.")
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                TextEditor(text: $model.draft).astraScrollbars().autocorrectionDisabled().astraKeyboardFocus()
                    .font(.astra(size: 13))
                    .scrollContentBackground(.hidden).padding(8).astraCard()
                    .accessibilityLabel("Skill instructions").accessibilityIdentifier("skills-instructions")
                    .disabled(model.busy)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: review.skill.name).fontWeight(.semibold)
                    Text("Multplx archives the imported copy and supporting files. The original stays in place.")
                        .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16).astraCard()
            }
            if let issue = model.error ?? (stale ? "The workspace changed. Refresh to review the latest skills." : problem) {
                AstraLabel(issue, icon: "circle-alert").font(.astra(.callout)).accessibilityIdentifier("skills-error")
            }
            HStack {
                Button("Cancel", action: cancel).accessibilityIdentifier("skills-cancel")
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if !stale {
                    Button(editing ? "Save" : "Remove", role: editing ? nil : .destructive) {
                        Task { await model.confirm(review, host: host) }
                    }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(problem != nil || review.original?.instructions.utf8.elementsEqual(model.draft.utf8) == true)
                    .accessibilityIdentifier(editing ? "skills-save" : "skills-confirm-remove")
                }
            }.disabled(model.busy)
        }
    }
}
