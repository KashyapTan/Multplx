import SwiftUI

extension WidgetExtensionItem {
    /// A pending update must be decided first. Failed or rejected proposals
    /// cannot substitute their own destinations for those of the active code.
    var restorableRelease: WidgetExtensionRelease? {
        guard ["active", "disabled", "failed", "rejected"].contains(state), let active,
              active.manifest.permissions.contains(where: { $0 != "storage" && !grants.contains($0) })
        else { return nil }
        return active
    }
}

/// Approval is all-or-nothing for this exact release. Require an explicit
/// choice for each permission, even one previously granted to older code.
struct WidgetAccessReview {
    let reviewed: WidgetExtensionItem
    var checked: Set<String> = []
    var project: NativeProject?
    var jira: WidgetExtensionJiraReview?

    mutating func clearConnector() {
        checked.remove("jira.assigned")
        jira = nil
    }

    static let descriptions = [
        "storage": "Read and save this widget’s data",
        "nba.liveScores": "Read live NBA scores",
        "jira.assigned": "Read your open Jira issues, including titles and status",
        "git.changes": "Read staged change counts in one project",
        "workspace.summary": "Read workspace activity counts",
        "agent.draft": "Suggest a message for you to review",
        "window.open": "Ask to open a window",
        "notifications.propose": "Suggest a notification for you to review"
    ]

    func approval(for item: WidgetExtensionItem, projects: [NativeProject]) -> WidgetExtensionAction? {
        let pending = item.state == "pending"
        let release = pending ? item.candidate : item.restorableRelease
        guard reviewed == item, let manifest = release?.manifest,
              manifest.id == item.id, checked == Set(manifest.permissions),
              checked.count == manifest.permissions.count else { return nil }
        let sources = manifest.sources ?? []
        let names = Set(sources.map(\.name))
        guard names.count == sources.count, names == checked.filter({ $0.hasPrefix("public.") }),
              sources.allSatisfy({ !$0.url.isEmpty }),
              checked.allSatisfy({ Self.descriptions[$0] != nil || names.contains($0) }) else { return nil }
        var projectID: String?
        if checked.contains("git.changes") {
            guard let project, projects.contains(project) else { return nil }
            projectID = project.id
        }
        var jiraPin: String?
        if checked.contains("jira.assigned") {
            guard let jira, !jira.destination.isEmpty, jira.pin.utf8.count == 64,
                  jira.pin.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }) else { return nil }
            jiraPin = jira.pin
        }
        return pending ? .approve(projectID: projectID, jiraPin: jiraPin)
                       : .regrant(projectID: projectID, jiraPin: jiraPin)
    }
}

struct WidgetPermissionLabel: View {
    let permission: String
    let manifest: WidgetExtensionManifest

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: WidgetAccessReview.descriptions[permission] ?? permission)
            if let source = manifest.sources?.first(where: { $0.name == permission }) {
                Text(verbatim: source.url).textSelection(.enabled)
                    .environment(\.layoutDirection, .leftToRight)
                    .foregroundStyle(AstraStyle.muted)
            }
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct WidgetCandidateReview: View {
    let item: WidgetExtensionItem
    let release: WidgetExtensionRelease
    let registry: WidgetExtensionRegistry
    let projects: [NativeProject]
    let perform: (WidgetExtensionAction) -> Void
    @State private var review: WidgetAccessReview
    @State private var checking = false
    @State private var connectorError: String?

    init(item: WidgetExtensionItem, release: WidgetExtensionRelease, registry: WidgetExtensionRegistry,
         projects: [NativeProject], perform: @escaping (WidgetExtensionAction) -> Void) {
        self.item = item
        self.release = release
        self.registry = registry
        self.projects = projects
        self.perform = perform
        _review = State(initialValue: WidgetAccessReview(reviewed: item))
    }

    var body: some View {
        let manifest = release.manifest
        let approval = review.approval(for: item, projects: projects)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Text(verbatim: manifest.name + " · v" + String(release.version))
                    .fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if item.state == "pending" {
                    Button("Reject") { perform(.reject) }.accessibilityIdentifier("widget-reject-" + item.id)
                }
            }
            if manifest.sources?.isEmpty == false {
                Text("Public requests send your IP address to each site. Refreshes are at least five minutes apart.")
                    .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(manifest.permissions, id: \.self) { permission in
                if permission == "jira.assigned" { connector }
                Toggle(isOn: checked(permission)) {
                    WidgetPermissionLabel(permission: permission, manifest: manifest)
                }
                .toggleStyle(.checkbox)
                .disabled(permission == "jira.assigned" && review.jira == nil)
                .accessibilityIdentifier("widget-grant-" + item.id + "-" + permission)
                if permission == "git.changes" { projectChoice }
            }
            Button("Approve v" + String(release.version)) {
                if let approval { perform(approval) }
            }
            .buttonStyle(AstraButtonStyle(primary: true))
            .disabled(approval == nil).accessibilityIdentifier("widget-approve-" + item.id)
        }
        .padding(12)
        .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 10))
    }

    private var connector: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let jira = review.jira {
                let identity = jira.identity ?? String(jira.pin.prefix(12))
                Text(verbatim: (jira.name ?? "widget-jira") + " · Connection " + identity).fontWeight(.medium)
                Text(verbatim: jira.destination).textSelection(.enabled)
                    .environment(\.layoutDirection, .leftToRight)
                Text("This widget uses the same Jira sign-in everywhere it appears. Allow jira_search to read up to 25 issue keys, titles and statuses every five minutes.")
                    .foregroundStyle(AstraStyle.muted)
            }
            if let connectorError { Text(verbatim: connectorError).foregroundStyle(AstraStyle.muted) }
            Button(checking ? "Checking…" : review.jira == nil ? "Review Jira connection" : "Refresh connection") {
                review.clearConnector()
                connectorError = nil
                checking = true
            }
            .disabled(checking)
            .accessibilityIdentifier("widget-jira-" + item.id)
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: checking) {
            guard checking else { return }
            defer { checking = false }
            do {
                let details = try await registry.jiraReview()
                if !Task.isCancelled { review.jira = details }
            } catch {
                if !Task.isCancelled { connectorError = error.localizedDescription }
            }
        }
    }

    private func checked(_ permission: String) -> Binding<Bool> {
        Binding(get: { review.checked.contains(permission) }, set: { granted in
            if granted { review.checked.insert(permission) } else { review.checked.remove(permission) }
        })
    }

    @ViewBuilder private var projectChoice: some View {
        if projects.isEmpty {
            Text("Register a project to allow Git access.").foregroundStyle(AstraStyle.muted)
        } else {
            AstraMenu("Choose project", value: review.project?.name, items: projects.map { project in
                AstraMenuItem(project.name + " · " + project.path, selected: review.project == project,
                              id: "widget-project-" + project.id) { review.project = project }
            })
            if let project = review.project {
                Text(verbatim: project.path).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(AstraStyle.muted)
            }
        }
    }
}
