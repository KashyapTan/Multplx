import Foundation

private typealias Row = [String: Any]

extension PortfolioSnapshot {
    static func decode(_ data: Data) throws -> PortfolioSnapshot {
        guard let payload = try JSONSerialization.jsonObject(with: data) as? Row,
              let snapshot = payload["snapshot"] as? Row,
              let home = snapshot.text("mx_home"), home.hasPrefix("/"),
              let portfolio = snapshot["portfolio"] as? Row,
              let schema = portfolio.text("schema") else {
            throw PortfolioError.invalidSnapshot
        }
        guard schema == "mx-portfolio.v1" else {
            throw PortfolioError.unsupportedSnapshot(schema)
        }
        guard let taskRows = portfolio["tasks"] as? [Row] else {
            throw PortfolioError.invalidSnapshot
        }

        let roots = snapshot.row("roots")
        let statePath = roots.text("state")
        let dataRoot = roots.text("data")
        let artifacts = payload.rows("artifacts").compactMap(portfolioArtifact)
        let byPath = Dictionary(artifacts.compactMap { artifact in
            artifact.sourcePath.map { ($0, artifact) }
        }, uniquingKeysWith: { first, _ in first })
        let byRoute = Dictionary(artifacts.compactMap { artifact in
            artifact.route.map { ($0, artifact) }
        }, uniquingKeysWith: { first, _ in first })
        let forge = Dictionary(payload.rows("forge_observations").compactMap { row in
            row.text("url").map { ($0, row) }
        }, uniquingKeysWith: { first, _ in first })
        let dateParser = ISO8601DateFormatter()
        let fractionalDateParser = ISO8601DateFormatter()
        fractionalDateParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func date(_ value: String?) -> Date? {
            value.flatMap { dateParser.date(from: $0) ?? fractionalDateParser.date(from: $0) }
        }

        let tasks = taskRows.compactMap { row in
            let cataloguedPlan = legacyTaskPlan(row, home: home, dataRoot: dataRoot, artifacts: byPath)
            return portfolioTask(
                row, byPath: byPath, byRoute: byRoute, forge: forge,
                hasForgeObservations: payload["forge_observations"] is [Row],
                cataloguedPlan: cataloguedPlan, date: date
            )
        }
        let projects = Dictionary(
            (portfolio.rows("projects").map(portfolioProject) + tasks.map(\.project))
                .map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        ).values.sorted { left, right in
            if left.name == right.name { return left.id < right.id }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
        let orderedTasks = tasks.sorted { left, right in
            if left.priority == right.priority { return left.key < right.key }
            return left.priority > right.priority
        }
        let attention = orderedTasks.flatMap { task in
            portfolioAttention(task, forge: forge)
        }
        return PortfolioSnapshot(
            home: home,
            statePath: statePath,
            generatedAt: date(portfolio.text("generated") ?? snapshot.text("generated")),
            freshness: portfolioFreshness(portfolio.row("freshness"), invalidTasks: taskRows.count - tasks.count),
            tasks: orderedTasks,
            projects: projects,
            attention: attention,
            artifacts: artifacts,
            primary: portfolioPrimary(snapshot.row("primary"), home: home, statePath: statePath),
            descendants: snapshot.row("descendants").rows("records").map(portfolioDescendant),
            domains: snapshot.row("domains").rows("records").compactMap(portfolioDomain),
            nativeChildren: portfolio.row("native_children").rows("records").compactMap(portfolioNativeChild)
        )
    }
}

private extension Dictionary where Key == String, Value == Any {
    func text(_ key: String) -> String? {
        guard let value = self[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return value
    }

    func row(_ key: String) -> Row { self[key] as? Row ?? [:] }
    func rows(_ key: String) -> [Row] { self[key] as? [Row] ?? [] }
    func boolean(_ key: String) -> Bool { self[key] as? Bool == true }
}

private func portfolioFreshness(_ row: Row, invalidTasks: Int = 0) -> PortfolioFreshness {
    var reasons = row["reasons"] as? [String] ?? []
    if invalidTasks > 0 {
        reasons.append("\(invalidTasks) task records did not have a usable identity.")
    }
    return PortfolioFreshness(
        status: invalidTasks > 0 ? "partial" : row.text("status") ?? "unknown",
        partial: row.boolean("partial") || invalidTasks > 0,
        reasons: reasons,
        ageSeconds: row["age_seconds"] as? TimeInterval
    )
}

private func portfolioProject(_ row: Row) -> PortfolioProject {
    let path = row.text("path")
    let checkouts = row.rows("checkouts").compactMap { $0.text("canonical_path") }
    let id = row.text("id") ?? path ?? "unassigned"
    let label = row.text("display_name") ?? path ?? (id == "unassigned" ? "Unassigned" : id)
    let name = WorkspaceLocation.label(label)
    return PortfolioProject(
        id: id, name: name, path: path ?? checkouts.first, aliases: row["aliases"] as? [String] ?? [],
        checkouts: checkouts, registered: row.boolean("registered")
    )
}

private func portfolioArtifact(_ row: Row) -> PortfolioArtifact? {
    guard let route = row.text("url"), PortfolioEndpoint.isArtifactRoute(route) else { return nil }
    let path = row.text("source_path") ?? row.text("path")
    let title = row.text("label") ?? path.map(WorkspaceLocation.pathLabel) ?? "Artifact"
    return PortfolioArtifact(title: title, kind: row.text("kind") ?? "artifact", sourcePath: path, route: route)
}

private func legacyTaskPlan(_ row: Row, home: String, dataRoot: String?, artifacts: [String: PortfolioArtifact]) -> PortfolioArtifact? {
    guard row.row("owner").text("home") == home,
          let dataRoot, let id = row.text("id"), !id.contains("/"), id != ".", id != ".." else { return nil }
    let directory = (dataRoot as NSString).appendingPathComponent(id)
    let path = (directory as NSString).appendingPathComponent("plan.html")
    guard let plan = artifacts[path], plan.kind == "task-plan" else { return nil }
    return plan
}

private func portfolioPrimary(_ row: Row, home: String, statePath: String?) -> PortfolioPrimary? {
    guard row.text("schema") == "mx-primary-observation.v1", row.text("home") == home,
          let statePath, row.text("state") == statePath else { return nil }
    let verified = row.boolean("identity_verified")
    let observed = row.text("status") ?? "unknown"
    let supported = ["live", "stale", "unavailable", "unregistered"].contains(observed)
    let status = supported && (observed != "live" || verified) ? observed : "unknown"
    return PortfolioPrimary(
        home: home, statePath: statePath, status: status, reason: row.text("reason"),
        provider: row.text("provider"), identityVerified: verified
    )
}

private func portfolioDescendant(_ row: Row) -> PortfolioDescendant {
    PortfolioDescendant(
        home: row.text("home"), validatedHome: row.text("validated_home"),
        parentTaskKey: row.text("parent_task_key"), parentHome: row.text("parent_home"),
        ownershipVerified: row["ownership_verified"] as? Bool ?? row.boolean("valid"),
        valid: row.boolean("valid"), reason: row.text("reason")
    )
}

private func portfolioDomain(_ row: Row) -> PortfolioDomain? {
    let coordinator = row.row("coordinator")
    guard let id = row.text("domain_id") ?? coordinator.text("qualified_id") else { return nil }
    return PortfolioDomain(
        id: id, coordinatorID: coordinator.text("id"), coordinatorKey: coordinator.text("qualified_id"),
        ownerHome: coordinator.text("owner_home"), runtimeHome: coordinator.text("runtime_home"),
        validatedHome: coordinator.text("validated_home"), scope: row.text("scope")
    )
}

private func portfolioNativeChild(_ row: Row) -> PortfolioNativeChild? {
    guard let key = row.text("key"), let childID = row.text("child_id"),
          let ownerKey = row.text("parent_task_key") else { return nil }
    return PortfolioNativeChild(
        key: key, childID: childID, parentTaskKey: ownerKey,
        parentNativeKey: row.text("parent_native_key"), provider: row.text("provider"),
        state: row.text("state") ?? "unknown", attemptID: row.row("parent_attempt").text("id"),
        historical: !row.boolean("current_attempt")
    )
}

private func portfolioTask(
    _ row: Row,
    byPath: [String: PortfolioArtifact],
    byRoute: [String: PortfolioArtifact],
    forge: [String: Row],
    hasForgeObservations: Bool,
    cataloguedPlan: PortfolioArtifact?,
    date: (String?) -> Date?
) -> PortfolioTask? {
    guard let taskID = row.text("id"), let key = row.text("key") else { return nil }
    let owner = row.row("owner")
    let brief = row.row("brief")
    let revision = brief["revision"] as? Int
    let dependencies = row.rows("dependencies").compactMap { dependency -> PortfolioDependency? in
        guard let id = dependency.text("task_id"), let key = dependency.text("task_key") else { return nil }
        return PortfolioDependency(taskKey: key, taskID: id, state: dependency.text("state"), blocking: dependency.boolean("blocking"))
    }
    let decisions = row.rows("decisions").compactMap { decision -> PortfolioDecision? in
        guard let id = decision.text("id"),
              let question = decision.text("question") ?? decision.text("summary") else { return nil }
        let state = decision.text("state") ?? "unknown"
        let source = decision.text("source")
        let decisionRevision = decision["brief_revision"] as? Int
        return PortfolioDecision(
            id: id, question: question, answer: decision["answer"] as? String, state: state, source: source,
            briefRevision: decisionRevision, workflowRevision: decision.text("workflow_revision"),
            waitingSince: date(decision.text("waiting_since")),
            isOpen: source == "coordination" && decisionRevision != nil && decisionRevision == revision
                && state == "open" && decision["answer"] is NSNull,
            parentRoute: decision.text("parent_route")
        )
    }
    let sessions = row.rows("sessions").map { session in
        PortfolioSession(
            attemptID: session.text("attempt_id"), provider: session.text("provider"),
            sessionID: session.text("session_id"), endpoint: session.text("endpoint"),
            state: session.text("state"), current: session.boolean("current"), source: session.text("source")
        )
    }
    let evidence = row.row("evidence")
    let review = evidence.row("review_queue")
    let recordedPR = review.text("pr_url") ?? evidence.row("pr").text("url")
    let observation = row.row("observation")
    let currentState = row.text("state") ?? "unknown"
    let completion = row.row("completion").text("kind")
    let freshness = portfolioFreshness(row.row("freshness"))
    let deliveryCommit = evidence.row("delivery").text("commit") ?? review.text("commit")
    let forgeRow = recordedPR.flatMap { forge[$0] }
    let forgeState = forgeRow?.text("state")
    let matchingForge = deliveryCommit != nil && forgeRow?.text("head") == deliveryCommit
        && forgeRow?.text("freshness") == "fresh"
    let forgeUnknown = recordedPR != nil && hasForgeObservations
        && (!matchingForge || !["open", "merged", "closed"].contains(forgeState ?? ""))
    let observedClosedState = matchingForge && ["merged", "closed"].contains(forgeState ?? "") ? forgeState : nil
    let deliveryState = observedClosedState ?? review.text("state")
    let reviewURL = review.text("state") == "ready" && review.boolean("pr_ready")
        && (!hasForgeObservations || (matchingForge && forgeState == "open"))
        ? webURL(review.text("pr_url")) : nil
    let status = portfolioTaskStatus(
        state: currentState, decisionOpen: decisions.contains(where: \.isOpen),
        reviewReady: reviewURL != nil, blocked: dependencies.contains(where: \.blocking),
        completion: completion, delivery: deliveryState, forgeUnknown: forgeUnknown,
        freshness: freshness.status, observation: observation
    )
    let report = evidence.row("report")
    let latest = row.row("latest_change").text("summary")
    let workflow = row.row("workflow")
    var pointers: [(String, String, String)] = []
    if let path = brief.text("path") { pointers.append((path, "Accepted brief", "brief")) }
    for path in brief["research"] as? [String] ?? [] {
        pointers.append((path, (path as NSString).lastPathComponent, "research"))
    }
    if report["present"] as? Bool != false, let path = report.text("path") ?? evidence.text("report") {
        pointers.append((path, "Report", "report"))
    }
    for path in row.rows("native_observations").compactMap({ $0.text("artifact") }) {
        pointers.append((path, (path as NSString).lastPathComponent, "native-artifact"))
    }
    var seen: Set<String> = []
    let evidencePointers = pointers.compactMap { path, title, kind -> PortfolioArtifact? in
        guard seen.insert(path).inserted else { return nil }
        let catalog = byPath[path] ?? byRoute[path]
        return PortfolioArtifact(title: title, kind: kind, sourcePath: catalog?.sourcePath ?? path, route: catalog?.route)
    }
    var artifacts = evidencePointers.filter { $0.route != nil }
    if let cataloguedPlan, !artifacts.contains(where: { $0.id == cataloguedPlan.id }) {
        artifacts.append(cataloguedPlan)
    }
    let provider = sessions.first { $0.current && $0.source != "native-observation" }?.provider
        ?? sessions.first { $0.source != "native-observation" }?.provider
    return PortfolioTask(
        key: key, taskID: taskID, title: row.text("title") ?? taskID, role: row.text("role") ?? "assignment",
        state: currentState, statusLabel: status.label,
        project: portfolioProject(row.row("project")), priority: row["priority"] as? Int ?? 0,
        ownerHome: owner.text("home"), parentID: row.text("parent_id") ?? owner.text("parent_id") ?? owner.text("coordinator"),
        parentHome: owner.text("parent_home") ?? row.text("parent_home"), rootID: row.text("root_id"),
        freshness: freshness, provider: provider, decisions: decisions,
        summary: row.text("description") ?? latest, artifacts: artifacts,
        unavailableEvidence: evidencePointers.filter { $0.route == nil }, reviewURL: reviewURL,
        isHistory: status.history, isReconciliation: status.reconciliation, briefRevision: revision,
        scope: brief.text("scope"), attemptID: row.row("attempt").text("id"),
        workflowName: workflow.text("name"), workflowStage: workflow.text("current_stage"), latestChange: latest,
        observationState: observation.text("state"), observationQuality: observation.text("quality"),
        completionKind: completion, dependencies: dependencies, sessions: sessions,
        deliveryCommit: deliveryCommit, deliveryStatus: deliveryState, recordedPRURL: webURL(recordedPR),
        ownerState: owner.text("state"), attemptGeneration: row.row("attempt")["generation"] as? Int,
        harness: row.text("harness").flatMap(ChatHarness.init(rawValue:)),
        updatedAt: date(row.row("latest_change").text("observed_at"))
    )
}

private func portfolioTaskStatus(
    state: String, decisionOpen: Bool, reviewReady: Bool, blocked: Bool, completion: String?,
    delivery: String?, forgeUnknown: Bool, freshness: String, observation: Row
) -> (label: String, history: Bool, reconciliation: Bool) {
    if decisionOpen { return ("Answer needed", false, false) }
    if reviewReady { return ("Review PR", false, false) }
    if blocked { return ("Blocked", false, false) }
    if !forgeUnknown, let delivery, ["merged", "closed"].contains(delivery) {
        return (delivery.capitalized, true, false)
    }
    let deliveryLabels = [
        "needs-checks": "Checks needed", "blocked-by-dependencies": "Blocked",
        "review-findings": "Review findings", "publication-failed": "Publication failed",
        "stale-revision": "Revision needs review"
    ]
    if let delivery, let label = deliveryLabels[delivery] { return (label, false, false) }
    if completion == "worker-reported-done" { return ("Awaiting parent verification", false, false) }

    let historical = ["done", "complete", "completed", "cancelled", "canceled", "retired"].contains(state)
    let quality = observation.text("quality") ?? "unknown"
    let observed = observation.text("state")
    let reconciliation = forgeUnknown || (!historical && (
        state == "unknown" || ["session-turn-ended", "validation-complete"].contains(completion ?? "")
        || (quality == "current" && observed == "done")
        || (["runnable", "running", "working"].contains(state)
            && (["stale", "unknown"].contains(freshness) || ["unknown", "historical"].contains(quality)))
    ))
    if reconciliation { return ("Needs reconciliation", false, true) }
    if quality == "current", !historical {
        if ["working", "running"].contains(observed ?? "") { return ("In progress", false, false) }
        if observed == "blocked" { return ("Blocked", false, false) }
    }
    if completion == "implementation-complete" { return ("Implementation complete", historical, false) }
    let labels = [
        "done": "Completed", "complete": "Completed", "completed": "Completed",
        "running": "In progress", "working": "In progress", "runnable": "Ready to start",
        "queued-request": "Queued", "accepted-request": "Accepted",
        "waiting-external": "Waiting", "waiting-human": "Waiting for answer",
        "waiting-dependency": "Waiting for dependency"
    ]
    return (labels[state] ?? state.replacingOccurrences(of: "-", with: " ").capitalized, historical, false)
}

private func portfolioAttention(_ task: PortfolioTask, forge: [String: Row]) -> [PortfolioAttention] {
    var items = task.decisions.filter(\.isOpen).map { decision in
        PortfolioAttention(
            id: "\(task.key)#decision:\(decision.id):\(decision.briefRevision ?? 0)",
            taskKey: task.key, title: task.title, text: decision.question, kind: .question, decision: decision, url: nil
        )
    }
    if let url = task.reviewURL {
        items.append(PortfolioAttention(
            id: "\(task.key)#pull-request:\(url.absoluteString)", taskKey: task.key, title: task.title,
            text: forge[url.absoluteString]?.text("title") ?? task.title, kind: .pullRequest, decision: nil, url: url
        ))
    }
    return items
}

private func webURL(_ value: String?) -> URL? {
    guard let value, let url = URL(string: value), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
          url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
    return url
}
