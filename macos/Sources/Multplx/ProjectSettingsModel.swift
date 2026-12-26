import Foundation
import Observation

extension NativeProject {
    var displayName: String { WorkspaceLocation.label(name) }

    func label(in projects: [NativeProject]) -> String {
        let label = displayName
        let duplicate = projects.contains { $0.id != id && $0.displayName == label }
        return duplicate ? WorkspaceLocation.distinguish(label, id: id) : label
    }
}

struct ProjectRegistration: Encodable, Sendable {
    let target: NativeTarget
    let path: String
}

@MainActor @Observable final class ProjectSettingsModel {
    enum Edit: Equatable {
        case register, create
        case rename(NativeProjectGroup), delete(NativeProjectGroup)
        case remove(NativeProjectGroup, NativeProject)
        case alias(NativeProject), locate(NativeProject)
        case author(NativeProject), clearAuthor(NativeProject)

        var title: String {
            switch self {
            case .register: "Register"
            case .create: "Create"
            case .rename: "Rename"
            case .delete: "Delete group"
            case .remove: "Remove from group"
            case .alias: "Save alias"
            case .locate: "Update location"
            case .author: "Save author"
            case .clearAuthor: "Clear author"
            }
        }

        var destructive: Bool {
            switch self {
            case .delete, .remove, .clearAuthor: true
            default: false
            }
        }

        var initialInput: String {
            switch self {
            case .rename(let group): group.name
            case .alias(let project): project.name
            default: ""
            }
        }

        var pathEntry: Bool {
            switch self {
            case .register, .locate: true
            default: false
            }
        }
    }

    private struct ProjectAction: Encodable, Sendable {
        let target: NativeTarget
        let projectID: String
        var name: String?
        var path: String?
        var email: String?
    }

    private struct GroupAction: Encodable, Sendable {
        let target: NativeTarget
        var groupID: String?
        var name: String?
    }

    private struct Membership: Encodable, Sendable {
        let target: NativeTarget
        let groupID, projectID: String
        let member: Bool
    }

    private var host: NativeHostStore?
    private var editTarget: NativeTarget?
    private(set) var busy = false
    private var requiresRefresh = false
    private(set) var error: String?
    private(set) var notice: String?
    private(set) var edit: Edit?
    private(set) var inspectedID: String?
    var showingDetails: Bool { inspectedID != nil || edit != nil }
    var inspected: NativeProject? { catalog?.projects.first { $0.id == inspectedID } }

    func inspect(_ project: NativeProject) {
        guard !showingDetails, catalog?.projects.contains(project) == true else { return }
        inspectedID = project.id
        begin(nil)
    }

    func closeLayer() {
        guard !busy else { return }
        if edit != nil { begin(nil) }
        else { inspectedID = nil }
    }

    var input = ""
    var email = ""
    var search = "" { didSet { filteredCollapsed.removeAll() } }
    var filter = ProjectDirectory.Filter.all { didSet { filteredCollapsed.removeAll() } }
    // Unrelated activity also publishes host snapshots. Reuse the last
    // grouping and sort when the actual project inputs are unchanged.
    @ObservationIgnored private var cachedDirectory: (projects: [NativeProject], groups: [NativeProjectGroup],
                                                       selectedID: String?, search: String, filter: ProjectDirectory.Filter,
                                                       value: ProjectDirectory)?
    private var collapsed = Set<String?>()
    private var filteredCollapsed = Set<String?>()

    init(environment _: [String: String] = [:]) {}

    var catalog: NativeHostSnapshot? { host?.snapshot }
    var groups: [NativeProjectGroup] { catalog?.groups ?? [] }
    var target: NativeTarget? { host?.isReady == true ? availableTarget : nil }
    var availableTarget: NativeTarget? { requiresRefresh ? nil : displayedTarget }
    private var displayedTarget: NativeTarget? {
        guard host?.hasLiveSnapshot == true, let main = catalog?.main, !main.archived else { return nil }
        return main.target
    }
    var connectionIssue: String? {
        guard let host else { return "Connect a workspace to manage projects." }
        if requiresRefresh { return "Refresh projects to check the last change." }
        return host.problem?.message ?? (displayedTarget == nil ? "Projects are read-only until the workspace reconnects." : nil)
    }

    var directory: ProjectDirectory {
        let projects = catalog?.projects ?? []
        let selected = catalog?.main?.projectID
        if let cache = cachedDirectory, cache.search == search, cache.filter == filter,
           cache.selectedID == selected, cache.projects == projects, cache.groups == groups {
            return cache.value
        }
        let directory = ProjectDirectory(projects: projects, groups: groups, selectedID: selected,
                                         search: search, filter: filter)
        cachedDirectory = (projects, groups, selected, search, filter, directory)
        return directory
    }

    var filtering: Bool { filter != .all || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func isCollapsed(_ id: String?) -> Bool {
        (filtering ? filteredCollapsed : collapsed).contains(id)
    }

    func toggle(_ id: String?) {
        if filtering { filteredCollapsed.formSymmetricDifference([id]) }
        else { collapsed.formSymmetricDifference([id]) }
    }

    var hasDraft: Bool { edit != nil && (input != edit?.initialInput || !email.isEmpty) }

    func checkoutName(_ project: NativeProject) -> String {
        project.label(in: catalog?.projects ?? [])
    }

    func bind(home: URL?, host: NativeHostStore) {
        let next = home?.path == host.home.path ? host : nil
        if next !== self.host {
            self.host = next
            requiresRefresh = false
            inspectedID = nil
            cachedDirectory = nil
            collapsed.removeAll()
            filter = .all
            search = ""
            begin(nil)
        }
    }

    func refresh() async {
        guard !busy, let host else { return }
        busy = true
        defer { busy = false }
        await host.refresh()
        guard host === self.host else { return }
        guard host.isReady else { return }
        requiresRefresh = false
        error = nil
        notice = nil
    }

    func begin(_ edit: Edit?) {
        self.edit = edit
        editTarget = edit == nil ? nil : availableTarget
        error = nil
        notice = nil
        email = ""
        input = edit?.initialInput ?? ""
    }

    // A pending confirmation stays bound to the exact group, member, and
    // conversation that the user saw, even when a new snapshot arrives.
    var needsReview: Bool { edit != nil && (requiresRefresh || editTarget != displayedTarget || !matchesCurrentCatalog) }

    private var matchesCurrentCatalog: Bool {
        switch edit {
        case .rename(let group), .delete(let group): groups.contains(group)
        case .remove(let group, let project): groups.contains(group) && catalog?.projects.contains(project) == true
        case .alias(let project), .locate(let project), .author(let project), .clearAuthor(let project):
            catalog?.projects.contains(project) == true
        default: true
        }
    }

    func reviewChanges() {
        guard matchesCurrentCatalog else {
            error = "The project or group changed. Cancel and review the latest details before continuing."
            return
        }
        editTarget = availableTarget
        error = nil
    }

    func submit() async {
        guard !busy, !requiresRefresh, let edit else { return }
        guard let target = editTarget, target == availableTarget, !needsReview else {
            error = "The workspace changed. Review your edit before continuing."
            return
        }
        if edit.pathEntry && !input.hasPrefix("/") {
            error = "Choose a local Git folder or enter its absolute path."
            return
        }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch edit {
        case .register:
            await perform("add_project", ProjectRegistration(target: target, path: input), target: target)
        case .create:
            await perform("create_group", GroupAction(target: target, name: value), target: target)
        case .rename(let group):
            await perform("rename_group", GroupAction(target: target, groupID: group.id, name: value), target: target)
        case .delete(let group):
            await perform("delete_group", GroupAction(target: target, groupID: group.id), target: target)
        case .remove(let group, let project):
            await membership(group, project, member: false, target: target)
        case .alias(let project):
            await perform("rename_project", ProjectAction(target: target, projectID: project.id, name: value), target: target)
        case .author(let project):
            let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty && !address.isEmpty else {
                error = "Enter both a name and an email address."
                return
            }
            await perform("set_commit_identity",
                          ProjectAction(target: target, projectID: project.id, name: value, email: address), target: target)
        case .clearAuthor(let project):
            await perform("set_commit_identity",
                          ProjectAction(target: target, projectID: project.id, name: "", email: ""), target: target)
        case .locate(let project):
            await perform("locate_project", ProjectAction(target: target, projectID: project.id, path: input), target: target)
        }
    }

    func use(_ project: NativeProject, target: NativeTarget, review: Bool = false) async {
        await perform(review ? "review_project" : "select_project",
                      ProjectAction(target: target, projectID: project.id), target: target) {
            self.edit == nil && self.catalog?.projects.contains(project) == true
        }
    }

    func membership(_ group: NativeProjectGroup, _ project: NativeProject, member: Bool, target: NativeTarget) async {
        await perform("set_group_member",
                      Membership(target: target, groupID: group.id, projectID: project.id, member: member), target: target) {
            self.edit == (member ? nil : .remove(group, project)) && self.groups.contains(group)
                && self.catalog?.projects.contains(project) == true && group.projectIDs.contains(project.id) != member
        }
    }

    private func perform<Payload: Encodable & Sendable>(_ operation: String, _ payload: Payload, target: NativeTarget,
                                                      valid: () -> Bool = { true }) async {
        guard !busy else { return }
        guard let host, availableTarget == target, valid() else { error = NativeHostError.stale.message; return }
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        let submitted = edit
        let previousSearch = search
        let draft = (input, email)
        let ready = await host.readySnapshot(for: target)
        guard host === self.host else { return }
        guard ready != nil, self.target == target, edit == submitted, draft == (input, email),
              !needsReview, valid() else {
            error = "Projects changed. Review the latest details and try again."
            return
        }
        do {
            let receipt: NativeReceipt = try await host.request(operation, payload)
            guard host === self.host else { return }
            guard receipt.status == "saved" else {
                requiresRefresh = true
                error = "Change unconfirmed. Refresh projects before trying again."
                return
            }
            begin(nil)
            switch submitted {
            case .register: if search == previousSearch { search = "" }
            case .author: notice = "Commit author saved for future implementation tasks."
            case .clearAuthor: notice = "Commit author override cleared for future implementation tasks."
            case .create:
                if filtering { notice = "Group created. Clear filters to see all groups." }
            case .delete(let group):
                collapsed.remove(group.id)
                if filter == .group(group.id) { filter = .all }
            default: break
            }
            if operation == "review_project" { notice = receipt.message }
        } catch {
            guard host === self.host else { return }
            if MutationOutcome.afterDispatch(error) == .uncertain {
                requiresRefresh = true
                self.error = "Change unconfirmed. Refresh projects to check the saved changes before trying again."
            } else { self.error = error.localizedDescription }
        }
    }
}
