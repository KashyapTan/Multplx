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
    var input = ""
    var email = ""
    var groupsExpanded = false {
        didSet { if !groupsExpanded { selection = nil } }
    }
    var selection: String?
    var search = ""

    init(environment _: [String: String] = [:]) {}

    var catalog: NativeHostSnapshot? { host?.snapshot }
    var groups: [NativeProjectGroup] { catalog?.groups ?? [] }
    var selected: NativeProjectGroup? { groups.first { $0.id == selection } }
    var target: NativeTarget? {
        !requiresRefresh && host?.isReady == true ? displayedTarget : nil
    }
    private var displayedTarget: NativeTarget? {
        guard host?.hasLiveSnapshot == true, let main = catalog?.main, !main.archived else { return nil }
        return main.target
    }
    var connectionIssue: String? {
        guard let host else { return "Connect a workspace to manage projects." }
        if requiresRefresh { return "Refresh projects to check the last change." }
        return host.problem?.message ?? (displayedTarget == nil ? "Projects are read-only until the workspace reconnects." : nil)
    }

    var visibleProjects: [NativeProject] {
        let members = Set(selected?.projectIDs ?? [])
        return (catalog?.projects ?? []).filter { project in
            search.isEmpty || project.id == search || [project.name, project.path].contains { $0.localizedCaseInsensitiveContains(search) }
        }.sorted { first, second in
            if members.contains(first.id) != members.contains(second.id) { return members.contains(first.id) }
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
    }

    func checkoutName(_ project: NativeProject) -> String {
        project.label(in: catalog?.projects ?? [])
    }

    func bind(home: URL?, host: NativeHostStore) {
        let next = home?.path == host.home.path ? host : nil
        if next !== self.host {
            self.host = next
            requiresRefresh = false
            groupsExpanded = false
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
        if selected == nil { selection = nil }
        error = nil
        notice = nil
    }

    func begin(_ edit: Edit?) {
        self.edit = edit
        editTarget = edit == nil ? nil : target
        error = nil
        notice = nil
        email = ""
        switch edit {
        case .rename(let group): input = group.name
        case .alias(let project): input = project.name
        default: input = ""
        }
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
        editTarget = target
        error = nil
    }

    func submit() async {
        guard !busy, !requiresRefresh, let edit else { return }
        guard let target = editTarget, target == self.target, !needsReview else {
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
        guard edit == nil, catalog?.projects.contains(project) == true else { error = NativeHostError.stale.message; return }
        await perform(review ? "review_project" : "select_project",
                      ProjectAction(target: target, projectID: project.id), target: target)
    }

    func membership(_ group: NativeProjectGroup, _ project: NativeProject, member: Bool, target: NativeTarget) async {
        guard edit == (member ? nil : .remove(group, project)),
              selected == group, catalog?.projects.contains(project) == true,
              group.projectIDs.contains(project.id) != member else { error = NativeHostError.stale.message; return }
        await perform("set_group_member",
                      Membership(target: target, groupID: group.id, projectID: project.id, member: member), target: target)
    }

    private func perform<Payload: Encodable & Sendable>(_ operation: String, _ payload: Payload, target: NativeTarget) async {
        guard !busy else { return }
        guard let host, self.target == target else { error = NativeHostError.stale.message; return }
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        let submitted = edit
        let previousSearch = search
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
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
            case .create: selection = groups.first { $0.name == name }?.id
            case .rename(let group): selection = group.id
            case .delete: selection = nil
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
