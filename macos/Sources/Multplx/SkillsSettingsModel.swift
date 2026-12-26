import Foundation

/// Only the host can identify an import it still owns. Source labels, paths
/// and the ability to attach a skill do not confer permission to change it.
struct ManagedSkill: Equatable, Sendable {
    let id: String
    let name: String
    let revision: String

    init?(_ skill: SkillCatalog.Skill) {
        guard skill.source == "custom", skill.available, skill.project == nil,
              let revision = skill.revision, revision.utf8.count == 64,
              revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        id = skill.id
        name = skill.name
        self.revision = revision
    }
}

struct SkillInstructions: Decodable, Sendable {
    let instructions: String
    let limit: Int
    enum CodingKeys: String, CodingKey { case instructions, limit = "max_instruction_bytes" }

    func problem(_ text: String) -> String? {
        if text.utf8.count > limit { return "Shorten the instructions to \(limit) bytes or fewer." }
        if text.utf8.contains(0) { return "Remove null characters from the instructions." }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter instructions to save this skill." }
        return nil
    }
}

struct SkillCatalog: Decodable, Equatable, Sendable {
    struct Skill: Decodable, Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let description: String
        let path: String
        let source: String
        let enabled: Bool
        let available: Bool
        let reason: String
        let providers: [String]
        let nativeProviders: [String]
        let explicitOnly: Bool?
        let project: String?
        let aliases: [String]
        let invocation: String?
        let revision: String?
        let conversationID: String?

        private enum CodingKeys: String, CodingKey {
            case id, name, description, path, source, enabled, available, reason, providers
            case nativeProviders, explicitOnly, project, aliases, invocation, revision
            case conversationID = "conversation_id"
        }

        var usableInvocation: String? {
            guard available, enabled, ["project", "custom", "library"].contains(source),
                  let invocation, ChatAttachment.skillName(invocation) == name else { return nil }
            return invocation
        }

        var sourceLabel: String {
            switch source {
            case "builtin": "Built-in"
            case "home": "Workspace"
            case "global": "Global"
            case "custom": "Imported"
            case "library": "Library"
            default: ChatHarness(rawValue: source)?.displayName ?? source.capitalized
            }
        }

        var controlID: String { "\(source)-\(name)-\(id)" }

        var providerNames: String { names(providers) }
        var nativeProviderNames: String { names(nativeProviders) }

        private func names(_ values: [String]) -> String {
            values.map { ChatHarness(rawValue: $0)?.displayName ?? $0 }.joined(separator: ", ")
        }

        func matches(_ query: String) -> Bool {
            query.isEmpty || ([name, description, sourceLabel, providerNames, nativeProviderNames, path, reason] + aliases)
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    let skills: [Skill]
    let warnings: [String]
    let notice: String

    var sources: [String] { Set(skills.map(\.sourceLabel)).sorted() }
    var enabledCount: Int { skills.filter { $0.available && $0.enabled }.count }

    /// Resolve namesakes against the full inventory so narrowing the search
    /// never changes the label for an individual skill.
    var checkoutLabels: [String: String] {
        let projects = skills.filter { $0.source == "project" && $0.project != nil }
        let groups = Dictionary(grouping: projects) { skill in
            skill.name + "/" + WorkspaceLocation.label(skill.project ?? "")
        }
        var labels = [String: String]()
        for group in groups.values {
            for skill in group {
                guard let path = skill.project else { continue }
                let leaf = WorkspaceLocation.label(path)
                labels[skill.id] = group.count == 1 ? leaf : WorkspaceLocation.distinguish(leaf, id: skill.id)
            }
        }
        return labels
    }
}

@MainActor @Observable final class SkillsSettingsModel {
    enum Action { case edit, remove }
    struct Review: Identifiable {
        let id = UUID()
        let skill: ManagedSkill
        let target: NativeTarget
        let action: Action
        let original: SkillInstructions?
    }
    private(set) var review: Review?
    private(set) var result: String?
    var draft = ""

    enum Filter: String, CaseIterable {
        case all = "All skills", enabled = "Enabled", disabled = "Disabled", unavailable = "Unavailable"

        func includes(_ skill: SkillCatalog.Skill) -> Bool {
            switch self {
            case .all: true
            case .enabled: skill.available && skill.enabled
            case .disabled: skill.available && !skill.enabled
            case .unavailable: !skill.available
            }
        }
    }

    private(set) var target: NativeTarget?
    private(set) var busy = false
    // Only the switch renders this intent. Filtering, counts and permission to
    // attach a skill still use the last authoritative inventory.
    private(set) var pendingSwitch: (id: String, enabled: Bool)?
    func proposedEnabled(for skill: SkillCatalog.Skill) -> Bool? {
        guard let pendingSwitch, pendingSwitch.id == skill.id else { return nil }
        return pendingSwitch.enabled
    }
    private(set) var catalog: SkillCatalog? {
        didSet {
            checkoutLabels = catalog?.checkoutLabels ?? [:]
            ordered = (catalog?.skills ?? []).sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
            filterRows()
        }
    }
    @ObservationIgnored private var ordered: [SkillCatalog.Skill] = []
    @ObservationIgnored private var catalogTarget: NativeTarget?
    @ObservationIgnored private var readID = UUID()
    private(set) var refreshing = false
    private(set) var mutationGeneration: UInt64?
    private(set) var error: String?
    private(set) var checkoutLabels = [String: String]()
    var search = "" { didSet { if search != oldValue { filterRows(reset: true) } } }
    var source: String? { didSet { if source != oldValue { filterRows(reset: true) } } }
    var filter = Filter.all { didSet { if filter != oldValue { filterRows(reset: true) } } }
    private(set) var visible: [SkillCatalog.Skill] = []
    private(set) var page = 0
    let pageSize = 11
    var lastPage: Int { max(0, visible.count - 1) / pageSize }
    var pageStart: Int { page * pageSize }
    var pageRows: ArraySlice<SkillCatalog.Skill> { visible.dropFirst(pageStart).prefix(pageSize) }
    func move(_ step: Int) {
        if step > 0 { page = min(lastPage, page + 1) }
        if step < 0 { page = max(0, page - 1) }
    }

    private func filterRows(reset: Bool = false) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        visible = ordered.filter {
            (source == nil || source == $0.sourceLabel) && filter.includes($0) && $0.matches(query)
        }
        page = reset ? 0 : min(page, lastPage)
    }

    func resetFilters() {
        search = ""
        source = nil
        filter = .all
    }

    func refresh(host: NativeHostStore) async {
        guard !busy, review == nil else { return }
        let request = UUID()
        readID = request
        refreshing = true
        defer { if request == readID { refreshing = false } }
        if !host.isReady { await host.refresh() }
        guard !Task.isCancelled, request == readID else { return }
        await load(host: host, read: request)
    }

    private func stopReading() {
        readID = UUID()
        refreshing = false
    }

    private func load(host: NativeHostStore, read: UUID? = nil) async {
        guard let current = ExtensionSettings.current(host) else {
            target = nil
            catalog = nil
            error = "Reconnect to the workspace to manage skills."
            return
        }
        if catalogTarget != current { target = nil }
        do {
            let next: SkillCatalog = try await ExtensionSettings.read(.skills, host: host, target: current)
            guard read == nil || (read == readID && !Task.isCancelled) else { return }
            guard Set(next.skills.map(\.id)).count == next.skills.count,
                  !next.skills.contains(where: { $0.id.isEmpty }) else { throw NativeHostError.invalidFrame }
            if catalog != next { catalog = next }
            catalogTarget = current
            target = current
            error = nil
        } catch {
            guard read == nil || (read == readID && !Task.isCancelled) else { return }
            target = nil
            let keep = read != nil && catalog != nil && catalogTarget == current
                && host.snapshot?.main?.target == current
            if !keep { catalog = nil }
            let explanation = ExtensionSettings.message(error, writing: false)
            self.error = keep ? "Showing the last skills list. \(explanation)" : explanation
        }
    }

    func use(_ skill: SkillCatalog.Skill, host: NativeHostStore, expected: NativeTarget?,
             place: @MainActor (String, String, NativeTarget) throws -> Void) {
        guard !busy, review == nil else { return }
        result = nil
        do {
            guard let expected, target == expected, expected == ExtensionSettings.current(host),
                  skill.source != "library" || skill.providers.contains(host.snapshot?.main?.provider ?? ""),
                  skill.conversationID == nil || skill.conversationID == expected.conversationID,
                  let invocation = skill.usableInvocation,
                  catalog?.skills.contains(skill) == true else {
                throw NativeHostError.stale
            }
            try place(skill.name, invocation, expected)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func begin(_ action: Action, skill: ManagedSkill, host: NativeHostStore, expected: NativeTarget?) async {
        guard !busy, review == nil else { return }
        stopReading()
        busy = true
        defer { busy = false }
        result = nil
        error = nil
        do {
            guard let expected, await host.readySnapshot(for: expected) != nil,
                  expected == target, expected == ExtensionSettings.current(host),
                  catalog?.skills.contains(where: { ManagedSkill($0) == skill }) == true else { throw NativeHostError.stale }
            var original: SkillInstructions?
            if action == .edit {
                let body = try await ExtensionSettings.reviewSkill(skill, host: host, target: expected)
                guard (1...65536).contains(body.limit), body.problem(body.instructions) == nil else {
                    throw NativeHostError.invalidFrame
                }
                original = body
            }
            draft = original?.instructions ?? ""
            review = Review(skill: skill, target: expected, action: action, original: original)
        } catch {
            target = nil
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func cancel() {
        guard !busy else { return }
        review = nil
        draft = ""
    }

    func confirm(_ pending: Review, host: NativeHostStore) async {
        guard !busy, review?.id == pending.id, target != nil else { return }
        let change: ExtensionSettings.Change
        switch pending.action {
        case .edit:
            guard let original = pending.original, original.problem(draft) == nil,
                  !draft.utf8.elementsEqual(original.instructions.utf8) else { return }
            change = .editSkill(pending.skill, draft)
        case .remove:
            change = .removeSkill(pending.skill)
        }
        await update(change, host: host, expected: pending.target)
    }

    func update(_ change: ExtensionSettings.Change, host: NativeHostStore, expected: NativeTarget?) async {
        guard !busy else { return }
        stopReading()
        busy = true
        defer { pendingSwitch = nil; busy = false }
        error = nil
        result = nil
        do {
            guard let expected, expected == target, await host.readySnapshot(for: expected) != nil,
                  expected == target, let catalog else { throw NativeHostError.stale }
            if Task.isCancelled { error = "Change cancelled before saving."; return }
            switch change {
            case .setSkill(let id, let enabled):
                guard review == nil else { return }
                guard catalog.skills.contains(where: { $0.id == id && $0.source != "library" && $0.available && $0.enabled != enabled }) else {
                    throw NativeHostError.stale
                }
                pendingSwitch = (id, enabled)
            case .importSkill: guard review == nil else { return }
            case .editSkill(let skill, let body):
                guard review?.skill == skill, review?.action == .edit, body == draft else { return }
            case .removeSkill(let skill):
                guard review?.skill == skill, review?.action == .remove else { return }
            default: return
            }
            try await ExtensionSettings.save(change, host: host, target: expected)
            host.toolDiscovery.didChange()
            mutationGeneration = host.toolDiscovery.changes
            if let review {
                result = review.action == .edit
                    ? "Saved \(review.skill.name). If it’s already in a draft, remove it and choose it again."
                    : "Removed \(review.skill.name). Remove any existing attachment from your draft."
                self.review = nil
                draft = ""
            }
            await load(host: host)
            if self.catalog == nil {
                error = "Saved. Refresh to see the updated skills."
            } else if let pendingSwitch,
                      self.catalog?.skills.first(where: { $0.id == pendingSwitch.id })?.enabled != pendingSwitch.enabled {
                error = "The skill changed again. Refresh to check its current availability."
            }
        } catch {
            target = nil
            self.catalog = nil
            self.error = ExtensionSettings.message(error, writing: true)
        }
    }
}
