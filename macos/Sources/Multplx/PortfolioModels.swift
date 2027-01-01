import Foundation

struct PortfolioSnapshot: Sendable {
    // Identifies this immutable decode across asynchronous view projections.
    let revision = UUID()
    let home: String
    let statePath: String?
    let generatedAt: Date?
    let freshness: PortfolioFreshness
    let tasks: [PortfolioTask]
    let projects: [PortfolioProject]
    let attention: [PortfolioAttention]
    let artifacts: [PortfolioArtifact]
    let primary: PortfolioPrimary?
    let descendants: [PortfolioDescendant]
    let domains: [PortfolioDomain]
    let nativeChildren: [PortfolioNativeChild]
    var orbitIndices: [String: Int]? = nil
    /// Native graph membership, independent of the task browser's completion filter.
    var currentGraphAgents: Set<String>?
    /// Current work before visibility preferences and parent context.
    var graphCandidates: Set<String>?
}

struct PortfolioFreshness: Sendable {
    let status: String
    let partial: Bool
    let reasons: [String]
    let ageSeconds: TimeInterval?
}

struct PortfolioProject: Identifiable, Sendable {
    var displayName: String { WorkspaceLocation.label(name) }

    let id: String
    let name: String
    let path: String?
    let aliases: [String]
    let checkouts: [String]
    let registered: Bool
    var groupNames: [String] = []
}

struct PortfolioTask: Identifiable, Sendable {
    var id: String { key }
    let key: String
    let taskID: String
    let title: String
    let role: String
    let state: String
    let statusLabel: String
    let project: PortfolioProject
    let priority: Int
    let ownerHome: String?
    let parentID: String?
    let parentHome: String?
    let rootID: String?
    let freshness: PortfolioFreshness
    let provider: String?
    let decisions: [PortfolioDecision]
    let summary: String?
    let artifacts: [PortfolioArtifact]
    let unavailableEvidence: [PortfolioArtifact]
    let reviewURL: URL?
    let isHistory: Bool
    let isReconciliation: Bool
    let briefRevision: Int?
    let scope: String?
    let attemptID: String?
    let workflowName: String?
    let workflowStage: String?
    let latestChange: String?
    let observationState: String?
    let observationQuality: String?
    let completionKind: String?
    let dependencies: [PortfolioDependency]
    let sessions: [PortfolioSession]
    let deliveryCommit: String?
    let deliveryStatus: String?
    let recordedPRURL: URL?
    var ownerState: String? = nil
    var attemptGeneration: Int? = nil
    var harness: ChatHarness? = nil
    var updatedAt: Date? = nil

    var nativeAgent: NativeAgent?
    // This label is presentation only. Commands and grants always use the exact target.
    var threadSuffix: String?
    var threadTitle: String { threadSuffix.map { title + " · " + $0 } ?? title }
    var nativeTarget: NativeTarget? { nativeAgent?.target }
    var parentKey: String?
    var needsApproval = false
    var requestedModel: String? { nativeAgent?.requestedModel }
    var actualModel: String? { nativeAgent?.actualModel }
    var canMessage: Bool { observationQuality == "current" && nativeAgent?.allowsConversation == true }

    // Stable across host restarts and turn changes. A short task name is
    // unique only within its own scope. This display key grants no authority.
    static func key(for target: NativeTarget) -> String {
        "agent:\(target.homeID.utf8.count):\(target.homeID)\(target.conversationID)"
    }
}

enum ChatRecipient {
    case orchestrator
    case managedTask(PortfolioTask)
}

struct PortfolioDependency: Identifiable, Sendable {
    var id: String { taskKey }
    let taskKey: String
    let taskID: String
    let state: String?
    let blocking: Bool
}

struct PortfolioSession: Sendable {
    let attemptID: String?
    let provider: String?
    let sessionID: String?
    let endpoint: String?
    let state: String?
    let current: Bool
    let source: String?
}

struct PortfolioDecision: Identifiable, Sendable {
    let id: String
    let question: String
    let answer: String?
    let state: String
    let source: String?
    let briefRevision: Int?
    let workflowRevision: String?
    let waitingSince: Date?
    let isOpen: Bool
    let parentRoute: String?
}

struct PortfolioAttention: Identifiable, Sendable {
    enum Kind: Sendable {
        case question
        case pullRequest
    }

    let id: String
    let taskKey: String
    let title: String
    let text: String
    let kind: Kind
    let decision: PortfolioDecision?
    let url: URL?
    var nativeQuestion: NativeQuestion?
}

struct PortfolioArtifact: Identifiable, Hashable, Sendable {
    var id: String {
        if let chatImage { return "\(PortfolioTask.key(for: chatImage.target))#image:\(chatImage.id)" }
        if let nativeTarget, let evidenceID {
            return "\(PortfolioTask.key(for: nativeTarget))#\(evidenceID.utf8.count):\(evidenceID)"
        }
        return route ?? sourcePath ?? title
    }
    let title: String
    let kind: String
    let sourcePath: String?
    let route: String?
    var nativeTarget: NativeTarget?
    var evidenceTarget: NativeTarget?
    var evidenceID: String?
    var isHistorical = false
    var chatImage: ChatImageItem?
}

struct PortfolioPrimary: Sendable {
    let home: String
    let statePath: String
    let status: String
    let reason: String?
    let provider: String?
    let identityVerified: Bool
    var nativeAgent: NativeAgent?
    var nativeTarget: NativeTarget? { nativeAgent?.target }
}

struct PortfolioDescendant: Sendable {
    let home: String?
    let validatedHome: String?
    let parentTaskKey: String?
    let parentHome: String?
    let ownershipVerified: Bool
    let valid: Bool
    let reason: String?
}

struct PortfolioDomain: Identifiable, Sendable {
    let id: String
    let coordinatorID: String?
    let coordinatorKey: String?
    let ownerHome: String?
    let runtimeHome: String?
    let validatedHome: String?
    let scope: String?
}

struct PortfolioNativeChild: Identifiable, Sendable {
    var id: String { key }
    let key: String
    let childID: String
    let parentTaskKey: String
    let parentNativeKey: String?
    let provider: String?
    let state: String
    let attemptID: String?
    let historical: Bool
}

enum PortfolioError: LocalizedError {
    case invalidSnapshot
    case unsupportedSnapshot(String)
    case serviceUnavailable(String)
    case responseTooLarge
    case artifactUnavailable
    case artifactIsBinary

    var errorDescription: String? {
        switch self {
        case .invalidSnapshot:
            return "The workspace returned an incomplete or invalid portfolio snapshot."
        case .unsupportedSnapshot(let schema):
            return "This app does not support the portfolio schema \(schema)."
        case .serviceUnavailable(let detail):
            return detail
        case .responseTooLarge:
            return "The workspace returned more data than the app can display."
        case .artifactUnavailable:
            return "This artifact has no verified preview."
        case .artifactIsBinary:
            return "This artifact cannot be displayed as text."
        }
    }
}
