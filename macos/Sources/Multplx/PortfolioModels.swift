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
}

struct PortfolioFreshness: Sendable {
    let status: String
    let partial: Bool
    let reasons: [String]
    let ageSeconds: TimeInterval?
}

struct PortfolioProject: Identifiable, Sendable {
    let id: String
    let name: String
    let path: String?
    let aliases: [String]
    let checkouts: [String]
    let registered: Bool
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

    var chatRoute: ManagedChatRoute? {
        guard !isHistory, let ownerHome, let ownerState, let attemptID, let attemptGeneration,
              let briefRevision, ownerHome.hasPrefix("/"), ownerState.hasPrefix("/"),
              key == "\(ownerHome)#task:\(taskID)" else { return nil }
        let current = sessions.filter { $0.current && $0.source != "native-observation" }
        guard current.count == 1, let session = current.first,
              session.attemptID == attemptID, let endpoint = session.endpoint,
              let backend = session.provider, ["tmux", "herdr", "cmux"].contains(backend) else { return nil }
        return ManagedChatRoute(task: taskID, ownerHome: ownerHome, ownerState: ownerState,
                                attempt: attemptID, generation: attemptGeneration, revision: briefRevision,
                                backend: backend, endpoint: endpoint)
    }
}

enum ChatRecipient {
    case orchestrator
    case managedTask(PortfolioTask)
}

struct ManagedChatRoute: Encodable, Equatable, Sendable {
    let task: String
    let ownerHome: String
    let ownerState: String
    let attempt: String
    let generation: Int
    let revision: Int
    let backend: String
    let endpoint: String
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
}

struct PortfolioArtifact: Identifiable, Hashable, Sendable {
    var id: String { route ?? sourcePath ?? title }
    let title: String
    let kind: String
    let sourcePath: String?
    let route: String?
}

struct PortfolioPrimary: Sendable {
    let home: String
    let statePath: String
    let status: String
    let reason: String?
    let provider: String?
    let identityVerified: Bool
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
    case runtimeMissing
    case runtimeFailed(String)
    case runtimeTimedOut
    case invalidEndpoint
    case invalidSnapshot
    case unsupportedSnapshot(String)
    case serviceUnavailable(String)
    case responseTooLarge
    case artifactUnavailable
    case artifactIsBinary

    var errorDescription: String? {
        switch self {
        case .runtimeMissing:
            return "Multplx could not find the mx command. Install Multplx or launch the app with MX_MACOS_EXECUTABLE set to the full path to mx."
        case .runtimeFailed(let detail):
            return detail.isEmpty ? "Multplx could not connect to Viz." : detail
        case .runtimeTimedOut:
            return "The mx command timed out while connecting to Viz."
        case .invalidEndpoint:
            return "mx did not return a valid localhost Viz address."
        case .invalidSnapshot:
            return "Viz returned an incomplete or invalid portfolio snapshot."
        case .unsupportedSnapshot(let schema):
            return "This app does not support the portfolio schema \(schema)."
        case .serviceUnavailable(let detail):
            return detail
        case .responseTooLarge:
            return "Viz returned more data than the app can display."
        case .artifactUnavailable:
            return "This artifact has no current Viz preview."
        case .artifactIsBinary:
            return "This artifact is available as a download from Viz."
        }
    }
}
