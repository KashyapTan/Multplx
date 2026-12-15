import Foundation

struct SkillCatalog: Decodable, Sendable {
    struct Skill: Decodable, Identifiable, Sendable {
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

        var usableInvocation: String? {
            guard available, enabled, source == "project" || source == "custom",
                  let invocation, ChatAttachment.skillName(invocation) == name else { return nil }
            return invocation
        }

        var sourceLabel: String {
            switch source {
            case "builtin": "Built-in"
            case "home": "Workspace"
            case "global": "Global"
            case "custom": "Imported"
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
    private(set) var catalog: SkillCatalog? {
        didSet { checkoutLabels = catalog?.checkoutLabels ?? [:] }
    }
    private(set) var error: String?
    private(set) var checkoutLabels = [String: String]()
    var search = ""
    var source: String?
    var filter = Filter.all

    var visible: [SkillCatalog.Skill] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (catalog?.skills ?? []).filter {
            (source == nil || source == $0.sourceLabel) && filter.includes($0) && $0.matches(query)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func resetFilters() {
        search = ""
        source = nil
        filter = .all
    }

    func refresh(host: NativeHostStore) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        await load(host: host)
    }

    private func load(host: NativeHostStore) async {
        target = nil
        guard let current = ExtensionSettings.current(host) else {
            catalog = nil
            error = "Reconnect to the workspace to manage skills."
            return
        }
        do {
            let next: SkillCatalog = try await ExtensionSettings.read(.skills, host: host, target: current)
            guard Set(next.skills.map(\.id)).count == next.skills.count,
                  !next.skills.contains(where: { $0.id.isEmpty }) else { throw NativeHostError.invalidFrame }
            catalog = next
            target = current
            if let source, !next.sources.contains(source) { self.source = nil }
        } catch {
            catalog = nil
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func use(_ skill: SkillCatalog.Skill, host: NativeHostStore, expected: NativeTarget?,
             place: @MainActor (String, String, NativeTarget) throws -> Void) {
        guard !busy else { return }
        do {
            guard let expected, target == expected, expected == ExtensionSettings.current(host),
                  let invocation = skill.usableInvocation,
                  catalog?.skills.contains(where: { $0.id == skill.id && $0.usableInvocation == invocation }) == true else {
                throw NativeHostError.stale
            }
            try place(skill.name, invocation, expected)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func update(_ change: ExtensionSettings.Change, host: NativeHostStore, expected: NativeTarget?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            guard let expected, expected == target, let catalog else { throw NativeHostError.stale }
            switch change {
            case .setSkill(let id, let enabled):
                guard catalog.skills.contains(where: { $0.id == id && $0.available && $0.enabled != enabled }) else {
                    throw NativeHostError.stale
                }
            case .importSkill: break
            default: return
            }
            try await ExtensionSettings.save(change, host: host, target: expected)
            if case .importSkill = change { resetFilters() }
            await load(host: host)
            if self.catalog == nil { error = "Saved. Refresh to see the updated skills." }
        } catch {
            target = nil
            self.catalog = nil
            self.error = ExtensionSettings.message(error, writing: true)
        }
    }
}
