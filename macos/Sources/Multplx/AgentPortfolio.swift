import Foundation

extension NativeTarget {
    // Only for grouping records. Writes always compare the full current target.
    func belongsToAssignment(_ other: NativeTarget) -> Bool {
        homeID == other.homeID && conversationID == other.conversationID && taskID == other.taskID
            && attemptID == other.attemptID && generation == other.generation && revision == other.revision
    }
}

extension NativeAgent {
    // Direct threads share the workspace home on the wire, but their
    // children report to the thread's own lease.
    var assignmentHome: String { isIndividual ? id : target.homeID }

    var awaitingModel: Bool { provider == "pending" && state == "blocked" }

    var allowsConversation: Bool {
        !archived && !awaitingModel && ["idle", "queued", "waiting", "starting", "busy", "blocked", "interrupted",
                      "completed", "failed"].contains(state)
    }

    // A live terminal still fences writes. Never use this display hint to
    // authorize Send, Stop, session replacement or queue changes.
    var isSettling: Bool {
        state == "uncertain" && turnVerification == "awaiting_exit" && target.turnID?.isEmpty == false
    }

    enum RecoveryStatus { case exited, exitedBeforeAcknowledgement, needsCheck, unavailable }

    // Only the host can establish whether the previous run ended. A failure
    // description or an unfinished tool is never proof of exit.
    var recoveryStatus: RecoveryStatus? {
        guard state == "uncertain", !isSettling else { return nil }
        let identified = !target.executionID.isEmpty && target.sessionID?.isEmpty == false
        switch turnVerification {
        case "exited_unconfirmed" where identified && target.turnID?.isEmpty == false:
            return .exited
        case "exited_before_ack" where identified && target.turnID == nil:
            // Only this explicit host capability can identify a submitted
            // run that ended before the provider returned a turn ID.
            return .exitedBeforeAcknowledgement
        case "owner_lost", nil:
            // Older hosts check ownership and process absence in Reconcile.
            return .needsCheck
        default:
            return .unavailable
        }
    }

    var offersRecovery: Bool {
        guard !archived, !handoffPending, let recoveryStatus else { return false }
        return recoveryStatus != .unavailable
    }

    var needsReconciliation: Bool {
        switch state {
        case "uncertain" where isSettling: false
        case "idle", "queued", "waiting", "starting", "busy", "blocked", "stopping",
             "interrupted", "completed", "cancelled", "retired": false
        default: true
        }
    }

    // A failed worker can still resume a routed brief that never started.
    // This is a display hint only. The host still authorizes every retry.
    var hasPausedAssignment: Bool {
        isFailedWorker && !archived && target.turnID == nil && canResumeQueue && !queue.isEmpty &&
            (queue.first?.routed == true || projectProfileOverlap == true)
    }

    var portfolioLabel: String {
        let label: String = switch state {
        case "idle" where !queue.isEmpty: queue.first?.held == true ? "Editing queued message" : "Queued"
        case "idle": "Idle"
        case "starting": "Starting"
        case "queued": "Queued"
        case "busy": "Working"
        case "uncertain" where isSettling: paused ? "Stopping" : "Working"
        case "waiting": "Waiting"
        case "blocked" where awaitingModel: "Awaiting model"
        case "blocked" where !queue.isEmpty && target.turnID == nil: "Waiting · \(queue.count) queued"
        case "blocked": "Blocked"
        case "stopping": "Stopping"
        case "interrupted": "Interrupted"
        case "uncertain" where recoveryStatus == .exited || recoveryStatus == .exitedBeforeAcknowledgement:
            "Needs recovery"
        case "uncertain": "Needs verification"
        case "failed": "Failed"
        case "completed": "Task complete"
        case "cancelled": "Cancelled"
        case "unavailable": "Unavailable"
        case "retired": "Retired"
        default: "Unknown state"
        }
        if archived { return "Archived · " + label }
        if state == "cancelled" && queue.isEmpty { return label }
        return paused ? label + " · Queue paused" : label
    }
}

extension PortfolioSnapshot {
    // Resolve names once across the session, before a view hides any siblings.
    // Task IDs can repeat under different parents. The conversation ID is unique
    // in this snapshot and survives new turns. Individual threads use it as their task ID.
    static func threadSuffixes(_ agents: some Sequence<NativeAgent>) -> [String: String] {
        var titles = [String: [String]]()
        for agent in agents { titles[agent.name, default: []].append(agent.id) }
        var suffixByID = [String: String]()
        for (title, group) in titles where group.count > 1 || title == GraphModel.rootTitle {
            var pending = group
            var width = 4
            while !pending.isEmpty {
                let suffixes = Dictionary(grouping: pending) { $0.suffix(width) }
                pending.removeAll(keepingCapacity: true)
                for (suffix, matches) in suffixes {
                    if matches.count == 1 {
                        suffixByID[matches[0]] = String(suffix)
                    } else if matches.contains(where: { $0.count > width }) {
                        pending += matches
                    }
                }
                width += 1
            }
        }
        return suffixByID
    }

    /// The host binds parentDelivered to the current assignment. An older report,
    /// a user's read receipt and a worker's completion alone cannot settle it.
    private static func graphCandidates(in snapshot: NativeHostSnapshot,
                                           agents: [String: NativeAgent]) -> Set<String> {
        let decisions = Set(snapshot.questions.compactMap { question -> String? in
            guard let agent = agents[question.target.conversationID],
                  !["answered", "superseded", "unavailable"].contains(question.status),
                  question.answerBlocker(for: agent) == nil,
                  question.target.belongsToAssignment(agent.target) else { return nil }
            return agent.id
        })
        var current = Set<String>()
        for agent in agents.values where agent.target.ownerID == snapshot.ownerID && agent.target.taskID != "main" {
            let pending = !agent.queue.isEmpty || agent.target.turnID != nil
                || agent.hasPendingEffects == true || decisions.contains(agent.id)
            let accepted = agent.state == "completed" && agent.parentDelivered == true && agent.hasPendingEffects == false
            if !pending && (accepted || agent.archived || agent.state == "cancelled" || agent.state == "retired") {
                continue
            }
            current.insert(PortfolioTask.key(for: agent.target))
        }
        return current
    }

    /// Keep parent context only while visible work needs it. A hidden
    /// coordinator breaks the drawn edge, never its actual delegation.
    static func graphMembership(_ tasks: [PortfolioTask], candidates: Set<String>,
                                overrides: [NativeTarget: Bool] = [:]) -> Set<String> {
        let visible = Dictionary(uniqueKeysWithValues: tasks.compactMap { task -> (String, PortfolioTask)? in
            guard let agent = task.nativeAgent, !(overrides[agent.target] ?? agent.graphHidden) else { return nil }
            return (task.id, task)
        })
        var current = Set<String>()
        for key in candidates {
            var next = visible[key]
            while let node = next, current.insert(node.id).inserted {
                next = node.parentKey.flatMap { visible[$0] }
            }
        }
        return current
    }

    /// Project exactly one row per host conversation. The main agent owns the
    /// graph root. Archived rows keep their original target for inspection.
    init(native: NativeHostSnapshot, home: URL) throws {
        try native.validate()
        // Individual threads share the workspace home. The host reserves
        // each thread under its conversation ID, separately from delegation.
        let liveHomes = native.agents.filter {
            !$0.archived && $0.target.ownerID == native.ownerID
        }.map(\.assignmentHome)
        guard Set(native.projects.map(\.id)).count == native.projects.count,
              native.projects.allSatisfy({ !$0.id.isEmpty }),
              Set(liveHomes).count == liveHomes.count else { throw PortfolioError.invalidSnapshot }

        let agents = Dictionary(uniqueKeysWithValues: native.agents.map { ($0.target.conversationID, $0) })
        let candidates = Self.graphCandidates(in: native, agents: agents)
        var groups = [String: [String]]()
        for group in native.groups {
            for project in group.projectIDs { groups[project, default: []].append(group.name) }
        }
        var projects = native.projects.map {
            PortfolioProject(id: $0.id, name: $0.name, path: $0.path, aliases: [], checkouts: [$0.path],
                             registered: true, groupNames: groups[$0.id] ?? [])
        }
        var catalog = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        var unassigned = "unassigned"
        while catalog[unassigned] != nil { unassigned += "-" }
        let observed = Date(timeIntervalSince1970: Double(native.observedAtMs) / 1_000)
        let partial = native.readOnly || native.service == "recovery" || native.main == nil
        let fresh = PortfolioFreshness(status: partial ? "unavailable" : "fresh", partial: partial,
            reasons: partial ? ["Workspace ownership is unverified."] : [], ageSeconds: max(0, -observed.timeIntervalSinceNow))
        let questions = Dictionary(grouping: native.questions.filter { $0.kind == "question" }, by: \.target.conversationID)
        // Permission prompts use their own decision protocol. Never put one
        // into the answerable question list or route it to the reply editor.
        let approvals = Set(native.questions.filter {
            $0.kind == "permission" && $0.status == "pending" && !$0.id.isEmpty
        }.map(\.target))
        let evidence = Dictionary(grouping: native.evidence, by: \.target?.conversationID)
        var tasks = [PortfolioTask]()
        var attention = [PortfolioAttention]()
        var artifacts = [PortfolioArtifact]()
        var primary: PortfolioPrimary?

        for agent in native.agents {
            if native.isEmptyThread(agent) { continue }
            let target = agent.target
            let key = PortfolioTask.key(for: target)
            let parent = agent.parentID.flatMap { agents[$0] }
            let parentKey = parent.map { $0.target.taskID == "main" ? GraphModel.rootID : PortfolioTask.key(for: $0.target) }
            let revision = Int(exactly: target.revision)
            let live = !agent.archived && !partial && target.ownerID == native.ownerID
            let records = evidence[target.conversationID] ?? []
            var files = [PortfolioArtifact]()
            var unavailable = [PortfolioArtifact]()
            var seen = Set<String>()
            for record in records {
                guard let source = record.target, source.homeID == target.homeID, source.taskID == target.taskID else { continue }
                guard !record.id.isEmpty, seen.insert(record.id).inserted else { throw PortfolioError.invalidSnapshot }
                let past = !source.belongsToAssignment(target)
                let title = record.summary.isEmpty ? record.id : record.summary
                let file = PortfolioArtifact(title: title, kind: record.verified ? "Evidence" : "Unverified",
                    sourcePath: record.path, route: nil, nativeTarget: target, evidenceTarget: source,
                    evidenceID: record.id, isHistorical: past)
                if record.verified {
                    files.append(file)
                    artifacts.append(file)
                } else {
                    unavailable.append(file)
                }
            }
            // Chat images are saved files, never verified task evidence.
            let images = agent.savedImageArtifacts
            files.append(contentsOf: images)
            artifacts.append(contentsOf: images)
            let decisions = (questions[target.conversationID] ?? []).filter { $0.target.belongsToAssignment(target) }
            guard Set(decisions.map(\.id)).count == decisions.count else { throw PortfolioError.invalidSnapshot }
            let decisionRows = decisions.map { question in
                let state = question.answerBlocker(for: agent) == nil ? question.status : "unavailable"
                let open = state == "pending" && live && question.target == target
                    && !question.id.isEmpty && agent.allowsConversation
                let decision = PortfolioDecision(id: question.id, question: question.text, answer: nil,
                    state: state, source: "coordination", briefRevision: revision, workflowRevision: nil,
                    waitingSince: nil, isOpen: open, parentRoute: parentKey)
                if open {
                    let destination = target.taskID == "main" ? GraphModel.rootID : key
                    attention.append(PortfolioAttention(id: "\(key)#\(question.id.utf8.count):\(question.id)",
                        taskKey: destination, title: agent.name, text: question.text, kind: .question,
                        decision: decision, url: nil, nativeQuestion: question))
                }
                return decision
            }

            if target.taskID == "main" {
                primary = PortfolioPrimary(home: home.path, statePath: home.path, status: agent.state,
                    reason: agent.reason, provider: agent.provider, identityVerified: live, nativeAgent: agent)
                continue
            }

            let projectID = agent.projectID ?? unassigned
            let project: PortfolioProject
            if let known = catalog[projectID] {
                project = known
            } else {
                project = PortfolioProject(id: projectID, name: agent.projectID == nil ? "No project" : "Project unavailable",
                    path: nil, aliases: [], checkouts: [], registered: false)
                catalog[projectID] = project
                projects.append(project)
            }

            // A failed turn can leave an open assignment with a paused queue.
            // Older hosts did not project delivery or lifecycle eligibility.
            let unfinished = candidates.contains(key) && (agent.hasLifecycleProjection || agent.paused
                || !agent.queue.isEmpty || agent.hasPendingEffects == true || target.turnID != nil)
            let history = target.ownerID != native.ownerID || agent.archived || agent.state == "retired"
                || (!unfinished && ["completed", "cancelled", "failed"].contains(agent.state))
            let sessions = target.sessionID.map {
                [PortfolioSession(attemptID: target.attemptID, provider: agent.provider, sessionID: $0,
                    endpoint: nil, state: agent.state, current: live, source: "host")]
            } ?? []
            let latest = agent.messages.last { $0.role == "assistant" || $0.role == "system" }
            tasks.append(PortfolioTask(key: key, taskID: target.taskID, title: agent.name, role: agent.role,
                state: agent.state, statusLabel: target.ownerID == native.ownerID ? agent.portfolioLabel : "Historical owner", project: project, priority: 0,
                ownerHome: agent.assignmentHome, parentID: parent?.target.taskID, parentHome: parent?.assignmentHome,
                rootID: native.homeID, freshness: fresh, provider: agent.provider, decisions: decisionRows,
                summary: agent.reason, artifacts: files, unavailableEvidence: unavailable, reviewURL: nil,
                isHistory: history, isReconciliation: agent.needsReconciliation, briefRevision: revision,
                scope: nil, attemptID: target.attemptID, workflowName: nil, workflowStage: nil,
                latestChange: latest?.text, observationState: agent.state,
                observationQuality: live ? "current" : "historical", completionKind: nil, dependencies: [],
                sessions: sessions, deliveryCommit: nil, deliveryStatus: nil, recordedPRURL: nil,
                attemptGeneration: Int(exactly: target.generation), harness: ChatHarness(rawValue: agent.provider),
                nativeAgent: agent, parentKey: parentKey,
                needsApproval: !history && agent.state != "cancelled"
                    && (approvals.contains(target) || agent.pendingApplicationApproval == true)))
        }

        let suffixes = Self.threadSuffixes(tasks.lazy.compactMap(\.nativeAgent))
        for index in tasks.indices {
            tasks[index].threadSuffix = tasks[index].nativeAgent.flatMap { suffixes[$0.id] }
        }
        self.init(home: home.path, statePath: nil, generatedAt: observed, freshness: fresh, tasks: tasks,
                  projects: projects, attention: attention, artifacts: artifacts, primary: primary,
                  descendants: [], domains: [], nativeChildren: [],
                  currentGraphAgents: Self.graphMembership(tasks, candidates: candidates),
                  graphCandidates: candidates)
    }
}
