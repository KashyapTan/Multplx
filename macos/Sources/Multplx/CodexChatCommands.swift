import Foundation

@MainActor
struct CodexChatCommands {
    let rpc: ChatRPC

    func models(provider: String?) async throws -> [CodexSlashModel] {
        var params: ChatObject = ["includeHidden": false]
        if let provider { params["modelProvider"] = provider }
        return try await pages("model/list", params: params, decode: CodexSlashModel.init)
    }

    func profiles(cwd: String) async throws -> [CodexPermissionProfile] {
        try await pages("permissionProfile/list", params: ["cwd": cwd], decode: CodexPermissionProfile.init)
    }

    func permissionChoices(cwd: String, current: CodexPermissionState) async throws -> CodexPermissionChoices {
        let profiles = try await profiles(cwd: cwd)
        let result = try await rpc.request("configRequirements/read")
        guard let raw = result["requirements"], raw is NSNull || raw is ChatObject else {
            throw ChatFailure.unavailable("Codex did not report the effective permission requirements.")
        }
        let requirements = raw as? ChatObject ?? [:]
        return CodexPermissionChoices(current: current, profiles: profiles, requirements: requirements)
    }

    func goal(thread: String) async throws -> NativeCommandReadout {
        let result = try await rpc.request("thread/goal/get", ["threadId": thread])
        if result["goal"] is NSNull {
            return NativeCommandReadout(title: "Codex goal", detail: "This conversation has no goal.")
        }
        guard let goal = result["goal"] as? ChatObject, goal["threadId"] as? String == thread,
              let objective = goal["objective"] as? String, let status = goal["status"] as? String else {
            throw ChatFailure.unavailable("Codex did not report a goal for the active conversation.")
        }
        let names = ["usageLimited": "Usage limited", "budgetLimited": "Budget limited"]
        var fields = [NativeCommandReadout.Field(label: "Status", value: names[status] ?? status.capitalized)]
        if let used = ChatSessionTelemetry.tokenCount(goal["tokensUsed"]) {
            let budget = ChatSessionTelemetry.tokenCount(goal["tokenBudget"], positive: true)
            fields.append(.init(label: "Tokens", value: budget.map { "\(used.formatted()) / \($0.formatted())" } ?? used.formatted()))
        }
        return NativeCommandReadout(title: "Codex goal", detail: objective, fields: fields)
    }

    func skills(cwd: String, disabledPlugins: Set<String> = [], reload: Bool = false) async throws -> [CodexSkill] {
        let result = try await rpc.request("skills/list", ["cwds": [cwd], "forceReload": reload])
        guard let groups = result["data"] as? [ChatObject] else {
            throw ChatFailure.unavailable("Codex returned an invalid skill inventory.")
        }
        let entries = groups.filter { sameChatDirectory($0["cwd"] as? String, cwd) }
        let skills = entries.flatMap { $0["skills"] as? [ChatObject] ?? [] }.compactMap(CodexSkill.init)
            .filter { $0.pluginID.map(disabledPlugins.contains) != true }
        let byName = Dictionary(grouping: skills, by: \.name)
        var paths = Set<String>()
        return skills.filter { skill in
            guard let matches = byName[skill.name],
                  matches.allSatisfy({ $0.id == skill.id }) else { return false }
            return paths.insert(skill.id).inserted
        }
    }

    private func pages<Row: Identifiable>(_ method: String, params: ChatObject,
                                          decode: (ChatObject) -> Row?) async throws -> [Row] {
        var rows: [Row] = []
        var ids = Set<Row.ID>()
        var cursors = Set<String>()
        var params = params
        params["limit"] = 100
        for _ in 0..<100 {
            try Task.checkCancellation()
            let result = try await rpc.request(method, params)
            guard let data = result["data"] as? [ChatObject] else {
                throw ChatFailure.unavailable("Codex returned an invalid option inventory.")
            }
            rows += data.compactMap(decode).filter { ids.insert($0.id).inserted }
            guard let cursor = result["nextCursor"] as? String else { return rows }
            guard !cursor.isEmpty, cursors.insert(cursor).inserted else { break }
            params["cursor"] = cursor
        }
        throw ChatFailure.unavailable("Codex did not return a complete option inventory.")
    }
}

func sameChatDirectory(_ actual: String?, _ expected: String) -> Bool {
    guard let actual, actual.hasPrefix("/"), expected.hasPrefix("/") else { return false }
    return URL(fileURLWithPath: actual).resolvingSymlinksInPath().standardizedFileURL.path
        == URL(fileURLWithPath: expected).resolvingSymlinksInPath().standardizedFileURL.path
}

struct CodexSkill: Identifiable, Equatable {
    let id: String
    let name: String
    let title: String
    let detail: String
    let pluginID: String?

    init?(_ row: ChatObject) {
        guard row["enabled"] as? Bool == true, let name = row["name"] as? String, !name.isEmpty,
              SlashInvocation.isCommand("/" + name), !name.contains(where: \.isWhitespace),
              let path = row["path"] as? String, path.hasPrefix("/") else { return nil }
        id = path
        self.name = name
        let interface = row["interface"] as? ChatObject
        title = interface?["displayName"] as? String ?? name
        detail = interface?["shortDescription"] as? String ?? row["shortDescription"] as? String
            ?? row["description"] as? String ?? ""
        pluginID = row["pluginId"] as? String
    }

    var input: ChatObject { ["type": "skill", "name": name, "path": id] }
}

struct CodexPermissionState: Equatable {
    let profile: String?
    let policy: String
    let reviewer: String
    let scope: String
    private let sandbox: Data
    private let granularApprovals: [String: Bool]?

    init?(_ settings: ChatObject) {
        let profile = settings["activePermissionProfile"] as? ChatObject
        self.profile = profile?["id"] as? String
        guard let reviewer = settings["approvalsReviewer"] as? String,
              reviewer == "user" || reviewer == "auto_review" || reviewer == "guardian_subagent",
              let sandbox = (settings["sandboxPolicy"] ?? settings["sandbox"]) as? ChatObject,
              let scope = Self.describeSandbox(sandbox),
              let digest = try? JSONSerialization.data(withJSONObject: sandbox, options: [.sortedKeys]) else { return nil }
        self.reviewer = reviewer == "guardian_subagent" ? "auto_review" : reviewer
        self.scope = scope
        self.sandbox = digest
        if let policy = settings["approvalPolicy"] as? String, CodexPermissionChoice.policyTitles[policy] != nil {
            self.policy = policy
            granularApprovals = nil
        } else if let policy = settings["approvalPolicy"] as? ChatObject, let granular = policy["granular"] as? [String: Bool] {
            self.policy = "granular"
            granularApprovals = granular
        } else {
            return nil
        }
    }

    private static func describeSandbox(_ sandbox: ChatObject) -> String? {
        let network = sandbox["networkAccess"] as? Bool == true ? "Network access allowed." : "Network access restricted."
        switch sandbox["type"] as? String {
        case "readOnly": return "Read-only filesystem. " + network
        case "workspaceWrite":
            let roots = sandbox["writableRoots"] as? [String] ?? []
            let additional = roots.isEmpty ? "" : " Additional writable roots: " + roots.joined(separator: ", ") + "."
            return "Workspace write access." + additional + " " + network
        case "dangerFullAccess": return "Full filesystem and network access."
        case "externalSandbox": return "Filesystem access controlled by an external sandbox."
        default: return nil
        }
    }

    var detail: String {
        let policyTitle = CodexPermissionChoice.policyTitles[policy] ?? "Custom approval policy"
        let reviewerTitle = CodexPermissionChoice.reviewerTitles[reviewer] ?? reviewer
        return [profile, scope, policyTitle + " · " + reviewerTitle].compactMap { $0 }.joined(separator: "\n")
    }
}

struct CodexPermissionProfile: Identifiable {
    let id: String
    let detail: String
    let allowed: Bool

    init?(_ row: ChatObject) {
        guard let id = row["id"] as? String, !id.isEmpty, let allowed = row["allowed"] as? Bool else { return nil }
        self.id = id
        self.allowed = allowed
        detail = row["description"] as? String ?? Self.builtInDetails[id] ?? ""
    }

    var title: String {
        switch id {
        case ":read-only": "Read only"
        case ":workspace": "Workspace"
        case ":danger-full-access": "Full access"
        default: id
        }
    }

    private static let builtInDetails = [
        ":read-only": "Read-only filesystem with restricted network access.",
        ":workspace": "Allows writes within the workspace and standard temporary directories. Network access is restricted.",
        ":danger-full-access": "Allows filesystem and network access without a Codex sandbox."
    ]
}

struct CodexPermissionChoice: Equatable {
    let key: String
    let value: String
    let title: String
    let detail: String
    let currentValue: String?
    let allowed: Bool
    let confirmation: String?

    var option: NativeSettingOption {
        NativeSettingOption(id: key + "-" + value, title: title,
                            detail: allowed ? detail : "Unavailable under the current Codex requirements. " + detail,
                            isSelected: value == currentValue, confirmation: confirmation, isEnabled: allowed)
    }

    func matches(_ state: CodexPermissionState?) -> Bool {
        guard let state else { return false }
        switch key {
        case "permissions": return state.profile == value
        case "approvalPolicy": return state.policy == value
        case "approvalsReviewer": return state.reviewer == value
        default: return false
        }
    }

    static let policyTitles = ["untrusted": "Ask for untrusted commands", "on-request": "Ask on request", "never": "Never ask"]
    static let reviewerTitles = ["user": "Ask you", "auto_review": "Automatic review"]
}

struct CodexPermissionChoices {
    let current: CodexPermissionState
    let profiles: [CodexPermissionChoice]
    let policies: [CodexPermissionChoice]
    let reviewers: [CodexPermissionChoice]

    init(current: CodexPermissionState, profiles: [CodexPermissionProfile], requirements: ChatObject) {
        self.current = current
        let nextTurn = "This setting applies to subsequent turns."
        let profileRules = requirements["allowedPermissionProfiles"] as? [String: Bool] ?? [:]
        self.profiles = profiles.map { profile in
            let detail = profile.detail.isEmpty
                ? "Uses the access rules configured for \(profile.id)." : profile.detail
            return CodexPermissionChoice(key: "permissions", value: profile.id, title: profile.title,
                detail: profile.id == current.profile ? current.scope : detail,
                currentValue: current.profile, allowed: profile.allowed && profileRules[profile.id] != false,
                confirmation: "Use \(profile.title)? \(detail) Current approval behavior is \(Self.approvalDescription(current)). \(nextTurn)")
        }
        let policyRules = Self.allowedValues(requirements["allowedApprovalPolicies"])
        let policyDetails = ["untrusted": "Codex asks before commands outside its trusted set.",
                             "on-request": "Codex can request approval when it needs broader access.",
                             "never": "Codex will attempt actions within its configured scope without prompting for escalation."]
        policies = ["untrusted", "on-request", "never"].compactMap { value in
            guard let title = CodexPermissionChoice.policyTitles[value], let detail = policyDetails[value] else { return nil }
            return CodexPermissionChoice(key: "approvalPolicy", value: value, title: title, detail: detail,
                currentValue: current.policy, allowed: policyRules?.contains(value) ?? true,
                confirmation: "\(detail) \(current.scope) \(nextTurn)")
        }
        let reviewerRules = Self.allowedValues(requirements["allowedApprovalsReviewers"])
        reviewers = [
            CodexPermissionChoice(key: "approvalsReviewer", value: "user", title: "Ask you",
                detail: "Send approval requests to you.", currentValue: current.reviewer,
                allowed: reviewerRules?.contains("user") ?? true, confirmation: nil),
            CodexPermissionChoice(key: "approvalsReviewer", value: "auto_review", title: "Automatic review",
                detail: "Codex reviews eligible approval requests automatically.", currentValue: current.reviewer,
                allowed: reviewerRules.map { $0.contains("auto_review") || $0.contains("guardian_subagent") } ?? true,
                confirmation: "Codex will review eligible requests automatically. \(current.scope) \(nextTurn)")
        ]
    }

    private static func allowedValues(_ raw: Any?) -> [String]? {
        guard let raw, !(raw is NSNull) else { return nil }
        return (raw as? [Any] ?? []).compactMap { $0 as? String }
    }

    private static func approvalDescription(_ state: CodexPermissionState) -> String {
        let policy = CodexPermissionChoice.policyTitles[state.policy] ?? "Custom approval policy"
        let reviewer = CodexPermissionChoice.reviewerTitles[state.reviewer] ?? state.reviewer
        return policy + " / " + reviewer
    }

    var effectiveDetail: String? {
        // The option rows already show any current setting that matches a listed choice.
        let unlisted = [
            profiles.contains { $0.matches(current) } ? nil : current.scope,
            policies.contains { $0.matches(current) } ? nil : "A custom approval policy is active."
        ].compactMap { $0 }
        return unlisted.isEmpty ? nil : unlisted.joined(separator: "\n")
    }

    var sections: [NativeSettingSection] {
        [NativeSettingSection(id: "profiles", title: "Access profile", options: profiles.map(\.option)),
         NativeSettingSection(id: "policies", title: "Approval policy", options: policies.map(\.option)),
         NativeSettingSection(id: "reviewers", title: "Approval reviewer", options: reviewers.map(\.option))]
    }

    func choice(_ id: String) -> CodexPermissionChoice? {
        (profiles + policies + reviewers).first { $0.option.id == id }
    }
}
