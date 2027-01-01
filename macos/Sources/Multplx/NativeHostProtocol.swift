import Foundation

// The wire contract lives in multplx-host. Unknown capability and state names
// remain displayable. Only the host may mint a target, including optional IDs.
struct NativeTarget: Codable, Hashable, Sendable {
    let homeID, ownerID: String
    let epoch: UInt64
    let conversationID, taskID, attemptID: String
    let generation, revision: UInt64
    let executionID: String
    let sessionID, turnID: String?

    enum CodingKeys: String, CodingKey {
        case homeID = "home_id", ownerID = "owner_id", epoch
        case conversationID = "conversation_id", taskID = "task_id", attemptID = "attempt_id"
        case generation, revision, executionID = "execution_id", sessionID = "session_id", turnID = "turn_id"
    }
}

struct NativeEmpty: Codable, Equatable, Sendable {}
struct NativeTargetPayload: Codable, Equatable, Sendable { let target: NativeTarget }

struct NativeReceipt: Codable, Equatable, Sendable {
    let id: String
    let cursor: UInt64
    let status, message: String
    var attachmentID: String?
    var submissionState: String?
    enum CodingKeys: String, CodingKey {
        case id, cursor, status, message, attachmentID = "attachment_id", submissionState = "submission_state"
    }
}

struct NativeHostError: LocalizedError, Equatable, Sendable {
    let code, message: String
    var retryable = false
    var exitStatus: Int32?
    var signalled = false
    var errorDescription: String? { message }

    static let invalidFrame = Self(code: "invalid_frame",
        message: "The workspace replied with incompatible data. Check the app version and reconnect.")
    static let disconnected = Self(code: "disconnected",
        message: "The workspace connection closed. Check delivery before sending again.")
    static let timedOut = Self(code: "timeout",
        message: "The operation timed out. Check activity before trying again.")
    static let notSent = Self(code: "not_sent",
        message: "The request was not sent. Wait for the workspace to reconnect, then try again.")
    static let unresolved = Self(code: "uncertain",
        message: "The previous request is still unconfirmed. Review activity before retrying.")
    static let overloaded = Self(code: "overloaded",
        message: "The workspace is busy. Wait for pending requests to finish.", retryable: true)
    static let stale = Self(code: "stale_target",
        message: "This conversation changed. Review the latest activity before continuing.")
    static let tooLarge = Self(code: "frame_too_large",
        message: "This message is too large for the workspace connection.")
}

struct NativeHostSnapshot: Codable, Equatable, Sendable {
    let ownerID, homeID: String
    let cursor: UInt64
    let service: String
    let readOnly: Bool
    var observedAtMs: UInt64

    func sameContent(as other: Self) -> Bool {
        var copy = self
        copy.threadPreviews = other.threadPreviews
        copy.observedAtMs = other.observedAtMs
        return copy == other
    }

    @NativeList var agents: [NativeAgent] = []
    @NativeList var emptyWorkerThreads: [String] = []
    // Local editors are never authority for a host request or part of the
    // snapshot cache. Only their read-only preview returned by the host is kept.
    var threadPreviews: [NativeAgent] = []
    @NativeList var sideChats: [NativeAgent] = []
    @NativeList var sideQuestions: [NativeQuestion] = []
    @NativeList var secretRequests: [NativeSecretRequest] = []
    @NativeList var modelRequests: [NativeModelRequest] = []
    @NativeList var questions: [NativeQuestion] = []
    @NativeList var evidence: [NativeEvidence] = []
    @NativeList var providers: [NativeProviderInfo] = []
    @NativeList var projects: [NativeProject] = []
    @NativeList var groups: [NativeProjectGroup] = []
    var inboxCounts: NativeEventCounts?
    // Missing on pre-session hosts. Never infer switch authority from a provider session ID.
    var workspaceSessionID: String?
    @NativeList var workspaceSessions: [NativeWorkspaceSession] = []
    var workspaceSessionsBefore: String?
    var workspaceBackgroundActiveCount, workspaceBackgroundPendingCount: UInt64?
    var applicationRevision: UInt64?
    var nativeRevision: UInt64?
    var usageRevision: UInt64?
    var widgetRevision: UInt64?
    var widgetError: String?
    var promptSuggestionsEnabled: Bool?
    @NativeList var sessionPullRequests: [SessionPullRequest] = []
    var sessionPullRequestCount: Int?
    var sessionPullRequestRevision: String?

    enum CodingKeys: String, CodingKey {
        case ownerID = "owner_id", homeID = "home_id", cursor, service
        case readOnly = "read_only", observedAtMs = "observed_at_ms"
        case agents, questions, evidence, providers, projects, groups
        case emptyWorkerThreads = "empty_worker_threads"
        case sideChats = "side_chats", sideQuestions = "side_questions"
        case modelRequests = "model_requests", secretRequests = "secret_requests"
        case inboxCounts = "inbox_counts"
        case workspaceSessionID = "workspace_session_id", workspaceSessions = "workspace_sessions"
        case workspaceSessionsBefore = "workspace_sessions_before"
        case workspaceBackgroundActiveCount = "workspace_background_active_count"
        case workspaceBackgroundPendingCount = "workspace_background_pending_count"
        case applicationRevision = "application_revision", nativeRevision = "native_revision"
        case usageRevision = "usage_revision", widgetRevision = "widget_revision", widgetError = "widget_error"
        case promptSuggestionsEnabled = "prompt_suggestions_enabled"
        case sessionPullRequests = "session_pull_requests"
        case sessionPullRequestCount = "session_pull_request_count"
        case sessionPullRequestRevision = "session_pull_request_revision"
    }

    var main: NativeAgent? { agents.first { $0.target.taskID == "main" } }

    // Chat actions and drafts can address either surface. Portfolio, graph,
    // Inbox and notification readers continue to see only the main team.
    var chatAgents: [NativeAgent] { sideChats.isEmpty ? agents : agents + sideChats }
    var chatQuestions: [NativeQuestion] { sideQuestions.isEmpty ? questions : questions + sideQuestions }

    func validate() throws {
        guard !ownerID.isEmpty, !homeID.isEmpty, validSessionDirectory, validSessionPullRequests,
              Set(chatAgents.map(\.id)).count == agents.count + sideChats.count,
              sideChats.allSatisfy({ side in
                  side.role == "side_chat" && side.target.taskID == "side_chat" && !side.id.isEmpty &&
                      side.target.homeID == homeID && side.target.ownerID == ownerID &&
                      agents.contains(where: { $0.id == side.parentID })
              }),
              sideQuestions.allSatisfy({ question in
                  sideChats.contains { $0.id == question.target.conversationID }
              }),
              Set(modelRequests.map(\.id)).count == modelRequests.count,
              modelRequests.allSatisfy(\.isWellFormed),
              Set(providers.map(\.id)).count == providers.count,
              agents.filter({ $0.target.taskID == "main" }).count <= 1,
              agents.allSatisfy({ agent in
                  !agent.target.isWorkerThread || (agent.isIndividual && agent.target.homeID == homeID &&
                      agent.target.ownerID == ownerID && main != nil)
              }),
              agents.allSatisfy({ $0.role != "side_chat" && !$0.target.ownerID.isEmpty && !$0.target.homeID.isEmpty
                && ($0.target.taskID != "main" || ($0.target.homeID == homeID && $0.target.ownerID == ownerID))
                && !$0.target.conversationID.isEmpty && !$0.target.taskID.isEmpty }) else {
            throw NativeHostError.invalidFrame
        }
    }
}

/// Ephemeral provider output for one conversation. Never a message or delivery.
struct NativePromptSuggestion: Codable, Equatable, Sendable, Identifiable {
    let id, text: String
}

struct NativeWorkDetail: Codable, Equatable, Sendable {
    var name, input, output: String?
    var started, ended: UInt64?

    static func date(_ value: UInt64?) -> Date? {
        guard let value, value > 0, value < 253_402_300_800_000 else { return nil }
        return Date(timeIntervalSince1970: Double(value) / 1_000)
    }
}

struct NativeAgent: Codable, Equatable, Sendable, Identifiable {
    var id: String { target.conversationID }
    let target: NativeTarget
    let name, role: String
    var provider: String
    private(set) var state: String

    mutating func prepareForOfflineCache() {
        promptSuggestion = nil
        promptReplyAtMs = nil
        workLog = nil
        canResumeChat = false
        sentFilePreviews = nil
        if turnVerification == "awaiting_exit" {
            turnVerification = "unverified"
            if state == "idle", target.turnID != nil { state = "uncertain" }
        }
    }

    @NativeList var queue: [NativeQueueItem] = []
    @NativeList var messages: [NativeMessage] = []
    @NativeList var savedImages: [ChatImage] = []
    var reason, parentID, projectID, requestedModel, actualModel: String?
    var usage: NativeUsage?
    var reportedContext: NativeContextWindow?
    var promptSuggestion: NativePromptSuggestion?
    var promptReplyAtMs: UInt64?
    var workLog: [String: NativeWorkDetail]?
    // This address is for an eligible source. The dictionary belongs to
    // user rows in this destination, including messages still in the queue.
    var chatReference: ChatReference?
    var chatReferences: [String: [ChatReference]]?
    /// Live display hint only. Missing on older hosts and in the offline cache.
    var sentFilePreviews: Set<String>?
    /// Parent disposition at the snapshot cursor. Missing on older hosts.
    var parentDelivered: Bool?
    /// Completion of this revision only. Older hosts may not report a time.
    var completedAtMs: UInt64?
    /// Display hints from scoped host facts. They never authorize a decision.
    var reportedBlocker, pendingApplicationApproval: Bool?
    var acceptedByUser: Bool?
    /// Only supplied for the user Send which opened this exact revision.
    var followUpMessageID: String?
    @NativeFlag var paused: Bool = false
    /// Only offered after a confirmed Stop with no saved queue to release.
    @NativeFlag var canResumeChat: Bool = false
    @NativeFlag var archived: Bool = false
    @NativeFlag var graphHidden: Bool = false
    var retirementBlocker, completionBlocker, cancellationBlocker: String?
    /// A closed reporting chain blocks new work, while saved input remains editable.
    var reportingBlocker: String?
    var archiveBlocker: String?
    var canArchive: Bool?
    @NativeFlag var historyTruncated: Bool = false
    var hasPendingEffects: Bool?
    var turnVerification: String?
    var projectProfileOverlap: Bool?
    var needsSessionRecovery: Bool?
    /// Host capability for this exact live turn. Older hosts default to Queue.
    @NativeFlag var canSteer: Bool = false
    /// Cursor may instead offer a host-managed cancel and same-session follow-up.
    @NativeFlag var canInterruptAndFollowUp: Bool = false
    @NativeFlag var canCompact: Bool = false
    var compactUnavailable: String?
    var compaction: NativeCompaction?
    /// The receipt acknowledges the request. Only this projection proves a switch.
    @NativeFlag var canHandoff: Bool = false
    @NativeFlag var handoffPending: Bool = false
    @NativeFlag var handoffAccountChanged: Bool = false
    var handoffUnavailable, handoffID: String?
    /// A connected provider alone does not establish a question's recipient.
    var questionAccountMatches: Bool?
    var sideSourceUnavailable: Bool?
    var preferences: NativePreferences?

    enum CodingKeys: String, CodingKey {
        case target, name, role, provider, state, queue, messages, reason, usage, paused, archived, preferences
        case sideSourceUnavailable = "side_source_unavailable"
        case reportedContext = "context_window", savedImages = "saved_images"
        case workLog = "work_log"
        case promptSuggestion = "prompt_suggestion"
        case promptReplyAtMs = "prompt_reply_at_ms"
        case chatReference = "chat_reference", chatReferences = "chat_references"
        case sentFilePreviews = "sent_file_previews"
        case graphHidden = "graph_hidden", retirementBlocker = "retirement_blocker"
        case archiveBlocker = "archive_blocker", reportingBlocker = "reporting_blocker", canArchive = "can_archive"
        case completionBlocker = "completion_blocker", cancellationBlocker = "cancellation_blocker"
        case historyTruncated = "history_truncated", hasPendingEffects = "has_pending_effects"
        case turnVerification = "turn_verification"
        case projectProfileOverlap = "project_profile_overlap"
        case needsSessionRecovery = "needs_session_recovery"
        case canResumeChat = "can_resume_chat"
        case canSteer = "can_steer"
        case canInterruptAndFollowUp = "can_interrupt_and_follow_up"
        case canCompact = "can_compact", compactUnavailable = "compact_unavailable", compaction
        case canHandoff = "can_handoff", handoffPending = "handoff_pending"
        case handoffUnavailable = "handoff_unavailable", handoffID = "handoff_id"
        case handoffAccountChanged = "handoff_account_changed"
        case questionAccountMatches = "question_account_matches"
        case parentID = "parent_id", projectID = "project_id"
        case requestedModel = "requested_model", actualModel = "actual_model"
        case parentDelivered = "parent_delivered", followUpMessageID = "follow_up_message_id"
        case acceptedByUser = "accepted_by_user"
        case completedAtMs = "completed_at_ms"
        case reportedBlocker = "reported_blocker", pendingApplicationApproval = "pending_application_approval"
    }
}

struct NativePreferences: Codable, Equatable, Sendable {
    var model, effort: String?
    let permission: String
    let permissions: [String]
    let editable: Bool
    let revision: UInt64
    var reason: String?
    var providers: [String]?
    var canReduceAccess: Bool?
    var workerPermission, workerPermissionLimit: String?
    var options: [String: String]?

    enum CodingKeys: String, CodingKey {
        case model, effort, permission, permissions, editable, revision, reason, providers, options
        case canReduceAccess = "can_reduce_access"
        case workerPermission = "worker_permission", workerPermissionLimit = "worker_permission_limit"
    }
}

struct NativeQueueItem: Codable, Equatable, Sendable, Identifiable {
    let id, text: String
    let held: Bool
    /// Older hosts omit provenance. Only an explicit composer record is editable.
    var routed: Bool?
    var userEditable: Bool { routed == false }
    var clientMessageID: String?

    enum CodingKeys: String, CodingKey {
        case id, text, held, routed, attachments
        case clientMessageID = "client_message_id"
    }
    @NativeList var attachments: [String] = []
}

struct NativeMessage: Codable, Equatable, Sendable, Identifiable {
    let id, role, text, status: String
    @NativeList var attachments: [String] = []
    @NativeList var images: [ChatImage] = []
    var timestampMs: UInt64?
    var actualModel: String?

    enum CodingKeys: String, CodingKey {
        case id, role, text, status, attachments, images
        case timestampMs = "timestamp_ms", actualModel = "actual_model"
    }
}

struct NativeQuestion: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let target: NativeTarget
    let kind, text, status: String
    @NativeList var choices: [String] = []
}

struct NativeEvidence: Codable, Equatable, Sendable, Identifiable {
    let id, summary: String
    let path: String?
    let verified: Bool
    let target: NativeTarget?
}

struct NativeAccountUsage: Codable, Equatable, Sendable {
    let observedAtMs: UInt64
    let allowed: Bool?
    var details: UsageDetails?
    let primary, secondary, primaryResetAt, secondaryResetAt, primaryMinutes, secondaryMinutes: UInt64?

    enum CodingKeys: String, CodingKey {
        case primary, secondary, allowed, details, observedAtMs = "observed_at_ms"
        case primaryResetAt = "primary_reset_at", secondaryResetAt = "secondary_reset_at"
        case primaryMinutes = "primary_minutes", secondaryMinutes = "secondary_minutes"
    }

    var allowance: String {
        if let restriction = details?.restriction { return restriction }
        if allowed != false, let balance = details?.balance { return balance }
        if allowed == nil && details?.hasUsage == true { return "Provider-managed usage" }
        return switch allowed {
        case true: "Included usage available at last check"
        case false: "Included usage limit reached"
        case nil: "Included usage unverified"
        }
    }
}

/// An ephemeral, non-billable check from the host. Never cache the account binding or label.
struct NativeAccountPreview: Decodable, Equatable, Sendable {
    let account: String
    let accountDisplay, organization: String?
    let matchesLegacy: Bool?
    let verifiedAtMs: UInt64

    enum CodingKeys: String, CodingKey {
        case account, organization, accountDisplay = "account_display"
        case matchesLegacy = "matches_legacy", verifiedAtMs = "verified_at_ms"
    }
}

struct NativeProviderInfo: Codable, Equatable, Sendable, Identifiable {
    let id, state: String
    @NativeList var models: [String] = []
    var reason, loginURL, account, version, connectID, accountDisplay: String?
    var authSource: String?
    var supportsCLILogin = false
    var supportsPrivateLogin = false
    var canRetryPrivateLogin = false
    var cliProfile: Bool?
    var personalInstructionsApproved = false
    var manualApprovalsUnavailable = false
    var requiresPlanConsent = false
    var planApproved = false
    var roles: [String]?
    var usage: NativeAccountUsage?
    var verifiedAtMs: UInt64?
    var efforts: [String: [String]] = [:]
    var controls: [String: [ModelControl]] = [:]
    var preview: NativeAccountPreview?
    var executionBlocked = false
    var executionBlockReason, recoveryExpected: String?
    var verifiedFrom: String?
    // Ephemeral capabilities. Neither the installer token nor the host's
    // authorization to repair a binding may be restored from offline cache.
    var automaticUpdate: String?
    var providerUpdate: ProviderUpdates.Offer?
    enum CodingKeys: String, CodingKey {
        case verifiedAtMs = "verified_at_ms"
        case automaticUpdate = "automatic_update", providerUpdate = "provider_update"
        case id, state, models, reason, account, version, efforts, usage, controls, preview
        case loginURL = "login_url", connectID = "connect_id", accountDisplay = "account_display"
        case authSource = "auth_source", supportsCLILogin = "supports_cli_login"
        case requiresPlanConsent = "requires_plan_consent", planApproved = "plan_approved"
        case personalInstructionsApproved = "personal_instructions_approved"
        case manualApprovalsUnavailable = "manual_approvals_unavailable"
        case supportsPrivateLogin = "supports_private_login", roles
        case canRetryPrivateLogin = "can_retry_private_login"
        case executionBlockReason = "execution_block_reason", recoveryExpected = "recovery_expected"
        case cliProfile = "cli_profile", executionBlocked = "execution_blocked", verifiedFrom = "verified_from"
    }
}

extension NativeProviderInfo {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        state = try fields.decode(String.self, forKey: .state)
        reason = try fields.decodeIfPresent(String.self, forKey: .reason)
        account = try fields.decodeIfPresent(String.self, forKey: .account)
        accountDisplay = try fields.decodeIfPresent(String.self, forKey: .accountDisplay)
        authSource = try fields.decodeIfPresent(String.self, forKey: .authSource)
        supportsCLILogin = try fields.decodeIfPresent(Bool.self, forKey: .supportsCLILogin) ?? false
        supportsPrivateLogin = try fields.decodeIfPresent(Bool.self, forKey: .supportsPrivateLogin) ?? false
        canRetryPrivateLogin = try fields.decodeIfPresent(Bool.self, forKey: .canRetryPrivateLogin) ?? false
        cliProfile = try fields.decodeIfPresent(Bool.self, forKey: .cliProfile)
        personalInstructionsApproved = try fields.decodeIfPresent(Bool.self, forKey: .personalInstructionsApproved) ?? false
        manualApprovalsUnavailable = try fields.decodeIfPresent(Bool.self, forKey: .manualApprovalsUnavailable) ?? false
        requiresPlanConsent = try fields.decodeIfPresent(Bool.self, forKey: .requiresPlanConsent) ?? false
        planApproved = try fields.decodeIfPresent(Bool.self, forKey: .planApproved) ?? false
        roles = try fields.decodeIfPresent([String].self, forKey: .roles)
        verifiedAtMs = try fields.decodeIfPresent(UInt64.self, forKey: .verifiedAtMs)
        usage = try fields.decodeIfPresent(NativeAccountUsage.self, forKey: .usage)
        version = try fields.decodeIfPresent(String.self, forKey: .version)
        connectID = try fields.decodeIfPresent(String.self, forKey: .connectID)
        loginURL = try fields.decodeIfPresent(String.self, forKey: .loginURL)
        models = try fields.decodeIfPresent([String].self, forKey: .models) ?? []
        verifiedFrom = try fields.decodeIfPresent(String.self, forKey: .verifiedFrom)
        automaticUpdate = try fields.decodeIfPresent(String.self, forKey: .automaticUpdate)
        providerUpdate = try fields.decodeIfPresent(ProviderUpdates.Offer.self, forKey: .providerUpdate)
        executionBlockReason = try fields.decodeIfPresent(String.self, forKey: .executionBlockReason)
        recoveryExpected = try fields.decodeIfPresent(String.self, forKey: .recoveryExpected)
        executionBlocked = try fields.decodeIfPresent(Bool.self, forKey: .executionBlocked) ?? false
        preview = try fields.decodeIfPresent(NativeAccountPreview.self, forKey: .preview)
        controls = try fields.decodeIfPresent([String: [ModelControl]].self, forKey: .controls) ?? [:]
        efforts = try fields.decodeIfPresent([String: [String]].self, forKey: .efforts) ?? [:]
    }

    // Authorization links, retry offers, connection IDs, usage and masked labels stay in memory.
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(state, forKey: .state)
        try fields.encodeIfPresent(reason, forKey: .reason)
        try fields.encodeIfPresent(account, forKey: .account)
        try fields.encodeIfPresent(authSource, forKey: .authSource)
        if supportsCLILogin { try fields.encode(true, forKey: .supportsCLILogin) }
        if supportsPrivateLogin { try fields.encode(true, forKey: .supportsPrivateLogin) }
        if manualApprovalsUnavailable { try fields.encode(true, forKey: .manualApprovalsUnavailable) }
        if requiresPlanConsent { try fields.encode(true, forKey: .requiresPlanConsent) }
        if planApproved { try fields.encode(true, forKey: .planApproved) }
        try fields.encodeIfPresent(roles, forKey: .roles)
        try fields.encodeIfPresent(version, forKey: .version)
        try fields.encode(models, forKey: .models)
        try fields.encode(efforts, forKey: .efforts)
        if executionBlocked {
            try fields.encode(true, forKey: .executionBlocked)
            try fields.encodeIfPresent(executionBlockReason, forKey: .executionBlockReason)
        }
        if !controls.isEmpty { try fields.encode(controls, forKey: .controls) }
    }
}

struct NativeProjectGroup: Codable, Equatable, Sendable, Identifiable {
    let id, name: String
    @NativeList var projectIDs: [String] = []
    enum CodingKeys: String, CodingKey { case id, name, projectIDs = "project_ids" }
}

struct NativeProject: Codable, Equatable, Sendable, Identifiable {
    let id, name, path: String
}

// Protocol v1 can omit empty vectors and false flags. Never default an
// identity, clock, permission or receipt when its field is missing.
@propertyWrapper struct NativeList<Element: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    var wrappedValue: [Element]
    init(wrappedValue: [Element]) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try [Element](from: decoder) }
    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

@propertyWrapper struct NativeFlag: Codable, Equatable, Sendable {
    var wrappedValue: Bool
    init(wrappedValue: Bool) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try Bool(from: decoder) }
    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

private extension KeyedDecodingContainer {
    func decode<T>(_ type: NativeList<T>.Type, forKey key: Key) throws -> NativeList<T> {
        try NativeList(wrappedValue: decodeIfPresent([T].self, forKey: key) ?? [])
    }

    // Media is optional display data. A malformed reference must never
    // prevent a conversation, its controls or the next valid image loading.
    func decode(_ type: NativeList<ChatImage>.Type, forKey key: Key) -> NativeList<ChatImage> {
        let records = try? decode([ChatImage.Record].self, forKey: key)
        var seen = Set<String>()
        let images = (records ?? []).compactMap(\.image).filter { $0.isValid && seen.insert($0.id).inserted }
        return NativeList(wrappedValue: images)
    }

    func decode(_ type: NativeFlag.Type, forKey key: Key) throws -> NativeFlag {
        try NativeFlag(wrappedValue: decodeIfPresent(Bool.self, forKey: key) ?? false)
    }
}

struct NativeFrame: Decodable, Sendable {
    static let byteLimit = 1_048_576
    let v: UInt32
    let id: String?
    let type: String
    let cursor: UInt64?
    let ownerID, code, message: String?
    let retryable: Bool?
    let snapshot: NativeHostSnapshot?

    enum CodingKeys: String, CodingKey {
        case v, id, type, cursor, ownerID = "owner_id", code, message, retryable, snapshot
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= byteLimit, let frame = try? JSONDecoder().decode(Self.self, from: data),
              frame.v == 1 else { throw NativeHostError.invalidFrame }
        return frame
    }
}

struct NativeRequest<Payload: Encodable>: Encodable {
    let id: String
    let operation: String
    let payload: Payload

    enum CodingKeys: String, CodingKey { case v, id, op }

    func encode(to encoder: Encoder) throws {
        try payload.encode(to: encoder)
        var envelope = encoder.container(keyedBy: CodingKeys.self)
        try envelope.encode(1, forKey: .v)
        try envelope.encode(id, forKey: .id)
        try envelope.encode(operation, forKey: .op)
    }

    func bytes() throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(self)
        guard data.count <= NativeFrame.byteLimit else { throw NativeHostError.tooLarge }
        return data
    }
}

extension NativeHostSnapshot {
    // Both transitions require the host's full, pre-truncation accounting.
    // An uncertain message may be isolated history. Missing proof is not idle.
    var permitsIdleTransition: Bool {
        let idle = ["idle", "interrupted", "failed", "completed", "cancelled", "unavailable", "retired"]
        guard !otherSessionsNeedAttention, modelRequests.isEmpty, secretRequests.isEmpty,
              chatAgents.allSatisfy({ agent in
            agent.hasPendingEffects == false && agent.target.turnID == nil && agent.queue.isEmpty
                && idle.contains(agent.state)
        }), providers.allSatisfy({ $0.connectID == nil && $0.state != "connecting" }) else { return false }

        // Live decisions are reissued against the exact current target on restart.
        // A closed or replaced assignment retains its original target in history.
        guard !chatQuestions.isEmpty else { return true }
        let byConversation = Dictionary(grouping: chatAgents, by: \.id)
        return chatQuestions.allSatisfy { question in
            let source = question.target
            guard question.kind == "question", !question.id.isEmpty,
                  question.status == "answered" || question.status == "superseded",
                  let matches = byConversation[source.conversationID], matches.count == 1,
                  let agent = matches.first, agent.target.ownerID == ownerID,
                  source.homeID == agent.target.homeID, source.taskID == agent.target.taskID else { return false }
            let current = agent.target
            guard !source.ownerID.isEmpty, !source.attemptID.isEmpty,
                  source.epoch < current.epoch || (source.epoch == current.epoch && source.ownerID == current.ownerID)
            else { return false }
            if source.generation < current.generation {
                return source.attemptID != current.attemptID && source.revision <= current.revision
            }
            guard source.generation == current.generation, source.attemptID == current.attemptID else { return false }
            if source.revision < current.revision { return true }
            guard source.revision == current.revision else { return false }
            if agent.state == "cancelled" || agent.state == "retired" { return true }
            return source == current && question.status == "answered"
        }
    }

    var affectedAttempts: [NativeAgent] {
        chatAgents.filter {
            !$0.archived && ($0.target.turnID != nil || !$0.queue.isEmpty ||
                ["starting", "busy", "stopping", "uncertain", "queued", "waiting"].contains($0.state))
        }
    }
}
