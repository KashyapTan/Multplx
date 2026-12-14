import Foundation
import SwiftUI

struct ChatWorker: Identifiable, Equatable {
    let id: String
    let title: String
    let status: String
    let provider: String?
    var statePath: String? = nil
    var taskID: String? = nil
}

struct ChatConnectionStatus: Equatable {
    let label: String
    let detail: String?
    var canSend = false
    var isStarting = false
    var canStart = false
    var needsTerminal = false
    var hasConsoleRetry = false

    static let locating = Self(label: "Locating orchestrator", detail: nil, isStarting: true)
    static let connecting = Self(label: "Connecting", detail: nil, isStarting: true)
    static let starting = Self(label: "Starting orchestrator", detail: "Open the console for provider sign-in or setup.", isStarting: true, needsTerminal: true)
    static let ready = Self(label: "Connected", detail: nil, canSend: true)
}

struct ChatMessage: Identifiable, Equatable {
    enum Role { case user, assistant }
    let id: String
    let role: Role
    var text: String
    var attachments: [ChatAttachment] = []
    var model: String? = nil
    var timestamp: Date? = nil
    var hasUnrestorableInput = false
    var historicalImages: [ChatHistoricalImage] = []
    var activity: ChatTurnActivity? = nil
    var turnID: String? = nil
}

struct ChatPrompt: Identifiable {
    struct Choice: Identifiable {
        let id: String
        let label: String
        let detail: String
    }

    struct Question: Identifiable {
        let id: String
        let text: String
        let choices: [Choice]
        let allowsOther: Bool
        let isSecret: Bool
    }

    enum Kind {
        case approval(allowsAccept: Bool)
        case questions([Question])
        case console
    }

    var id: String {
        requestID is String ? "s:\(requestID)" : "n:\(requestID)"
    }
    let requestID: Any
    fileprivate let token = UUID()
    let title: String
    let detail: String?
    let kind: Kind
    let method: String
    var permissions: ChatObject = [:]

    init?(method: String, id: Any, params: ChatObject) {
        guard id is String || id is Int else { return nil }
        self.requestID = id
        self.method = method
        let reason = params["reason"] as? String
        switch method {
        case "item/commandExecution/requestApproval":
            title = params["kind"] as? String == "humanCommand" ? "Required command approval" : "Command approval"
            detail = [params["command"] as? String, reason].compactMap { $0 }.joined(separator: "\n\n")
            let decisions = params["availableDecisions"] as? [Any]
            kind = .approval(allowsAccept: decisions?.contains { ($0 as? String) == "accept" } ?? true)
        case "item/fileChange/requestApproval":
            title = "File change approval"
            detail = [params["grantRoot"] as? String, reason].compactMap { $0 }.joined(separator: "\n\n")
            kind = .console
        case "item/permissions/requestApproval":
            title = "Permission request"
            permissions = params["permissions"] as? ChatObject ?? [:]
            let data = try? JSONSerialization.data(withJSONObject: permissions, options: [.prettyPrinted, .sortedKeys])
            detail = [reason, data.map { String(decoding: $0, as: UTF8.self) }].compactMap { $0 }.joined(separator: "\n\n")
            kind = .approval(allowsAccept: true)
        case "item/tool/requestUserInput":
            title = "Codex needs your input"
            detail = nil
            let questions = (params["questions"] as? [ChatObject] ?? []).compactMap { question -> Question? in
                guard let id = question["id"] as? String, let text = question["question"] as? String else { return nil }
                let choices = (question["options"] as? [ChatObject] ?? []).compactMap { option -> Choice? in
                    guard let label = option["label"] as? String else { return nil }
                    return Choice(id: label, label: label, detail: option["description"] as? String ?? "")
                }
                return Question(id: id, text: text, choices: choices,
                    allowsOther: (question["isOther"] as? Bool ?? false) || choices.isEmpty,
                    isSecret: question["isSecret"] as? Bool ?? false)
            }
            kind = questions.isEmpty ? .console : .questions(questions)
        case "mcpServer/elicitation/request":
            title = "An integration needs your input"
            detail = params["message"] as? String
            kind = .console
        case "multplx/consoleApproval":
            title = "Review a Codex approval in Console"
            detail = reason
            kind = .console
        default: return nil
        }
    }
}

@MainActor
final class ChatController: ObservableObject {
    private struct NativeCodexScope {
        let rpc: ChatRPC
        let target: ChatTarget
        let home: URL
    }

    private enum NativeHistoryKind {
        case items, turns
    }

    private struct NativeHistoryPage {
        let messages: [ChatMessage]
        let nextCursor: String?
    }

    private static let messagePageSize = 200
    private struct StartupFailure {
        let launch: ChatRuntime.Launch?
        let reason: String

        var status: ChatConnectionStatus {
            ChatConnectionStatus(label: "Orchestrator startup needs attention", detail: reason,
                canStart: true, needsTerminal: true, hasConsoleRetry: launch != nil)
        }
    }

    @Published private(set) var status = ChatConnectionStatus.locating
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var hasEarlierMessages = false
    @Published private(set) var isLoadingEarlierMessages = false
    @Published private(set) var sessionTelemetry = ChatSessionTelemetry()
    @Published private(set) var conversationName: String?
    @Published private(set) var pendingPrompts: [ChatPrompt] = []
    @Published private(set) var isWorking = false
    @Published private(set) var needsNativeInput = false
    @Published private(set) var queuedCount = 0
    @Published private(set) var error: String?
    @Published private(set) var liveMCP = MCPLiveSnapshot()
    @Published private(set) var codexUsageSession = UUID()
    private var mcpRequest = UUID()
    private var mcpUpdates: Task<Void, Never>?
    @Published private(set) var canReloadPiMCP = false
    private var mcpPiSession: ProviderNativeSession?
    @Published private(set) var primaryProvider: ChatHarness? {
        didSet { if oldValue != primaryProvider { resetMCP() } }
    }
    @Published private(set) var detectedHarnesses: Set<ChatHarness> = []
    @Published private(set) var preferredModel: ModelChoice?

    private(set) var home: URL?
    private let environment: [String: String]
    private var target: ChatTarget?
    private var rpc: ChatRPC?
    private var rollout: ChatRolloutObserver?
    private var workerHistory: (identity: WorkerTranscriptIdentity, reader: ChatRolloutObserver)?
    private var observer: Task<Void, Never>?
    private var startingUntil: Date?
    @Published private var detachedStartup: ChatRuntime.Launch?
    private var managedStartup: ChatRuntime.Launch?
    private var startupFailure: StartupFailure?
    private var transcript = ChatTranscript()
    private var providerActivity: ProviderActivitySource.Snapshot?
    @Published private(set) var agentPrimaryBinding: AgentPrimaryBinding?
    @Published private(set) var providerTelemetry = ChatSessionTelemetry()
    private var rolloutMessages: [ChatMessage] = []
    private var firstVisibleMessageID: String?
    private var nativeHistoryKind: NativeHistoryKind = .items
    private var nativeHistoryCursor: String?
    private var nativeHistoryCursors = Set<String>()
    private var activeTurn: String?
    private var activeTurnModel: String?
    private var activeItemTimes: [String: Date] = [:]
    private var completedTurn: String?
    private var turnActivityRevision = 0
    @Published private(set) var sendingMessage = false
    @Published private(set) var changingConversation = false
    private var replayConnection = UUID()
    private var lastThread: String?
    private var slashModel: String?
    private var slashModelProvider: String?
    private var slashEffort: String?
    private var slashSettingsAvailable: Bool?
    private var settingsRevision = 0
    private var nameRevision = 0
    @Published private var slashInventoryRevision = 0
    @Published private var slashPermissionState: CodexPermissionState?
    @Published private var changingNativeSettings = false
    private var slashCwd: String?
    private var slashVersion: String?
    private var slashDisabledPlugins = Set<String>()
    private var nativeUsesRPCContext = false
    private var nativeRecordedMetadata: [String: ChatMessageMetadata] = [:]

    init(environment: [String: String] = PortfolioRuntime.environment) {
        self.environment = environment
    }

    var suggestedHarness: ChatHarness? {
        if let home, let preferred = ChatRuntime.preferredHarness(in: home), detectedHarnesses.contains(preferred) {
            return preferred
        }
        return ChatHarness.allCases.first(where: detectedHarnesses.contains)
    }

    var inlineProvider: ChatHarness? {
        let provider = primaryProvider ?? detachedStartup?.provider
        return provider == .codex ? nil : provider
    }

    func configure(home: URL?) {
        let exactHome = home?.resolvingSymlinksInPath().standardizedFileURL
        guard self.home != exactHome else { return }
        closeWorkerHistory()
        self.home = exactHome
        lastThread = nil
        resetMessageHistory()
        startingUntil = nil
        detachedStartup = nil
        managedStartup = nil
        startupFailure = nil
        reconnect()
    }

    func loadEarlierMessages() async {
        guard hasEarlierMessages, !isLoadingEarlierMessages else { return }
        let allMessages = rpc == nil ? rolloutMessages : transcript.messages
        if revealEarlierMessages(in: allMessages) { return }
        guard let rpc, let target else { return }
        isLoadingEarlierMessages = true
        defer { if self.rpc === rpc { isLoadingEarlierMessages = false } }
        do {
            while let cursor = nativeHistoryCursor {
                let page = try await nativeHistoryPage(rpc: rpc, target: target, kind: nativeHistoryKind, cursor: cursor)
                guard self.rpc === rpc, !Task.isCancelled else { return }
                installHistoryCursor(page.nextCursor)
                transcript.mergeHistory(page.messages)
                transcript.enrich(nativeRecordedMetadata)
                if revealEarlierMessages(in: transcript.messages) { return }
            }
            publishMessages(transcript.messages)
        } catch {
            guard self.rpc === rpc, !Task.isCancelled else { return }
            self.error = error.localizedDescription
            publishMessages(transcript.messages)
        }
    }

    private func resetMessageHistory() {
        transcript = ChatTranscript()
        rolloutMessages = []
        firstVisibleMessageID = nil
        hasEarlierMessages = false
        messages = []
    }

    private func visibleStart(in allMessages: [ChatMessage]) -> Int {
        if let firstVisibleMessageID, let index = allMessages.firstIndex(where: { $0.id == firstVisibleMessageID }) {
            return index
        }
        return max(0, allMessages.count - Self.messagePageSize)
    }

    private func revealEarlierMessages(in allMessages: [ChatMessage]) -> Bool {
        let start = visibleStart(in: allMessages)
        guard start > 0 else { return false }
        firstVisibleMessageID = allMessages[max(0, start - Self.messagePageSize)].id
        publishMessages(allMessages)
        return true
    }

    private func publishMessages(_ allMessages: [ChatMessage]) {
        let start = visibleStart(in: allMessages)
        firstVisibleMessageID = allMessages.dropFirst(start).first?.id
        let earlier = start > 0 || nativeHistoryCursor != nil
        if hasEarlierMessages != earlier { hasEarlierMessages = earlier }
        let visible = Array(allMessages.dropFirst(start))
        if messages != visible { messages = visible }
    }

    /// Update launch choices without disconnecting the active conversation.
    func refreshLaunchChoices() {
        let currentHarnesses = ChatRuntime.detectedHarnesses(environment: environment)
        if currentHarnesses != detectedHarnesses { detectedHarnesses = currentHarnesses }
        let preferred = home.flatMap(ModelDefaults.primary(in:))
        if preferred != preferredModel { preferredModel = preferred }
    }

    func reconnect() {
        observer?.cancel()
        disconnect()
        error = nil
        primaryProvider = nil
        refreshLaunchChoices()
        guard let home else {
            status = .locating
            return
        }
        status = startupFailure?.status ?? (startingUntil != nil ? .starting : .connecting)
        observer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.observe(home: home)
                do { try await Task.sleep(for: .seconds(self.target == nil ? 2 : 5)) } catch { return }
            }
        }
    }

    func reconnectFromWorkspace() {
        guard !changingConversation else { return }
        reconnect()
    }

    func start() { launch(threadID: nil, managedCodex: true) }

    func start(provider: String) { launch(threadID: nil, provider: provider, managedCodex: true) }

    func start(provider: ChatHarness, replacing current: ManagedConversation? = nil) {
        launch(threadID: nil, provider: provider.rawValue, managedCodex: true, replacing: current)
    }

    func resume(provider: ChatHarness) {
        launch(threadID: nil, provider: provider.rawValue, resumePicker: true)
    }

    func resume(threadID: String, codexHome: URL? = nil, managedCodex: Bool = false,
                replacing current: ManagedConversation? = nil) {
        guard UUID(uuidString: threadID) != nil else {
            error = "This saved Codex conversation does not have a valid thread ID."
            return
        }
        launch(threadID: threadID, codexHome: codexHome, managedCodex: managedCodex, replacing: current)
    }

    func terminalCommand(existingOnly: Bool = false) async throws -> (executable: URL, arguments: [String], environment: [String: String]) {
        guard !changingConversation else {
            throw ChatFailure.unavailable("Wait for Chat to connect before opening Console.")
        }
        guard let home else { throw ChatFailure.unavailable("The Multplx home is still being located.") }
        if let target = ChatRuntime.target(home: home), target.socket != nil,
           try await target.verified(in: home.appendingPathComponent("state"), environment: environment) {
            return try await managedTerminalCommand(home: home, expected: target)
        }
        if existingOnly {
            guard let primaryProvider else {
                throw ChatFailure.unavailable("The primary session has exited. Return to Chat to choose a conversation.")
            }
            return try await ChatRuntime.existingPrimaryConsole(provider: primaryProvider, home: home, environment: environment)
        }
        if status.canStart, !(await ChatRuntime.hasOwnedConsole(home: home, environment: environment)) {
            // Keep console-only or setup paths under the same detached owner as native chat.
            let primary = try await ChatRuntime.primary(home: home, environment: environment)
            if !primary.identityVerified, let retry = startupFailure?.launch, retry.home == home {
                return retry.consoleCommand
            }
            if !primary.identityVerified,
               ChatRuntime.findExecutable("tmux", environment: environment) != nil {
                startingUntil = Date().addingTimeInterval(25)
                startupFailure = nil
                status = .starting
                let launch: ChatRuntime.Launch
                do {
                    launch = try ChatRuntime.launchCommand(home: home, environment: environment)
                } catch {
                    failStartup(launch: nil, reason: error.localizedDescription)
                    throw error
                }
                do {
                    try await start(launch)
                    if detachedStartup?.id == launch.id, !(await ChatRuntime.hasOwnedConsole(home: home, environment: environment)) {
                        failDetachedStartup(launch)
                        return launch.command
                    }
                } catch {
                    failStartup(launch: launch, reason: error.localizedDescription)
                    return launch.command
                }
            }
        }
        return try await ChatRuntime.terminalCommand(home: home, provider: primaryProvider, environment: environment)
    }

    private func managedTerminalCommand(home: URL, expected: ChatTarget) async throws -> ConsoleCommand {
        guard expected.socket != nil, ChatRuntime.target(home: home) == expected,
              let command = try await ChatRuntime.managedConsoleCommand(home: home, environment: environment),
              self.home == home, ChatRuntime.target(home: home) == expected else {
            throw ChatFailure.unavailable("The managed Codex conversation changed. Reconnect before opening Console.")
        }
        guard !sendingMessage, !changingNativeSettings, !changingConversation else {
            throw ChatFailure.unavailable("Wait for the current Codex operation to finish before opening Console.")
        }
        observer?.cancel()
        observer = nil
        disconnect()
        status = ChatConnectionStatus(label: "Console active", detail: "Close Console to reconnect Chat.", needsTerminal: true)
        return command
    }

    func inlineConsoleCommand(for provider: ChatHarness) async throws -> ConsoleCommand {
        guard let home else { throw ChatFailure.unavailable("The Multplx home is still being located.") }
        if primaryProvider == provider {
            return try await terminalCommand(existingOnly: true)
        }
        if let launch = detachedStartup, launch.provider == provider,
           let command = await ChatRuntime.ownedConsoleCommand(home: home, environment: environment),
           detachedStartup?.id == launch.id || primaryProvider == provider {
            return command
        }
        throw ChatFailure.unavailable("The Multplx console for \(provider.displayName) closed. Reconnect to check the session.")
    }

    func inlineCommandCapabilities(for provider: ChatHarness) async throws -> NativeSlashCapabilities? {
        guard let home, primaryProvider == provider else {
            throw ChatFailure.unavailable("Open the provider’s commands after it connects.")
        }
        let generation = replayConnection
        let capability: NativeSlashCapabilities?
        switch provider {
        case .claude:
            capability = try await ChatRuntime.claudeTerminalCommands(home: home, environment: environment)
        case .pi:
            let session = try await ProviderNativeSession.connect(provider: provider, home: home, environment: environment)
            capability = try await session?.capabilities()
        case .cursor:
            capability = try await ChatRuntime.cursorTerminalCommands(home: home, environment: environment)
        case .codex:
            return nil
        }
        guard self.home == home, primaryProvider == provider, replayConnection == generation else {
            throw ChatFailure.unavailable("The orchestrator session changed. Reopen its command menu.")
        }
        return capability
    }

    func showInlineCommands(for provider: ChatHarness, invocation: SlashInvocation? = nil) async throws {
        guard let home, primaryProvider == provider else {
            throw ChatFailure.unavailable("Open the provider’s commands after it connects.")
        }
        let generation = replayConnection
        let session = try await ChatRuntime.primarySlashConsole(provider: provider, home: home, environment: environment)
        guard self.home == home, primaryProvider == provider, replayConnection == generation else {
            throw ChatFailure.unavailable("The orchestrator session changed. Reopen its command menu.")
        }
        let command = try invocation ?? SlashInvocation("/")
        guard command.isBrowser || command.opensSettingsPicker(for: provider) else {
            throw ChatFailure.unavailable("Enter \(command.text) in the provider console to continue.")
        }
        try await session.activate?(command)
    }

    func openTerminal() {
        do {
            guard let home else { throw ChatFailure.unavailable("The Multplx home is still being located.") }
            try ChatRuntime.openTerminal(home: home, attach: true, environment: environment)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func send(_ text: String, attachments: [ChatAttachment] = []) async throws {
        try await sendPrimary(text, attachments: attachments)
    }

    struct PrimaryReplayDestination: Equatable {
        fileprivate let connection: UUID
        fileprivate let target: ChatTarget
        fileprivate let home: URL
    }

    struct ManagedConversation: Equatable {
        fileprivate let connection: UUID
        fileprivate let target: ChatTarget
        fileprivate let home: URL
    }

    struct NewChatConfirmation {
        let current: ManagedConversation
        let preferred: ModelChoice?

        var provider: ChatHarness { preferred?.harness ?? .codex }
    }

    func prepareNewChat() -> NewChatConfirmation? {
        refreshLaunchChoices()
        return managedConversation.map { NewChatConfirmation(current: $0, preferred: preferredModel) }
    }

    func confirmNewChat(_ request: NewChatConfirmation) {
        refreshLaunchChoices()
        guard preferredModel == request.preferred else {
            error = "The default model changed. Choose New Chat again to review it."
            return
        }
        start(provider: request.provider, replacing: request.current)
    }

    var managedConversation: ManagedConversation? {
        guard let target, let home, target.socket != nil, rpc != nil, status.canSend else { return nil }
        return ManagedConversation(connection: replayConnection, target: target, home: home)
    }

    var canSendPrimary: Bool { status.canSend && !sendingMessage && !changingNativeSettings && !changingConversation }

    var showsTurnActivity: Bool {
        status.canSend && isWorking && !needsNativeInput && pendingPrompts.isEmpty
    }

    /// Never insert transient status rows in the transcript, history or replay source.
    var primaryDisplayMessages: [ChatMessage] {
        ChatTurnActivity.display(messages, active: status.canSend && isWorking,
                                 waiting: needsNativeInput || !pendingPrompts.isEmpty,
                                 turnID: activeTurn, startedAt: activeTurn.flatMap { transcript.activity($0)?.startedAt })
    }

    var conversationChangeUnavailable: String? {
        if changingConversation || status.isStarting { return "Wait for Chat to connect." }
        if status.canStart { return nil }
        guard managedConversation != nil else {
            return "Finish and exit the current session in its provider console before changing conversations."
        }
        if !canSendPrimary || isWorking || needsNativeInput || !pendingPrompts.isEmpty || queuedCount > 0 {
            return "Finish the active turn, queued messages and pending requests before changing conversations."
        }
        return nil
    }

    func isCurrentConversation(threadID: String, codexHome: URL) -> Bool {
        guard status.canSend, let target else { return false }
        return target.thread == threadID && sameChatDirectory(target.codexHome, codexHome.path)
    }

    var primaryReplayDestination: PrimaryReplayDestination? {
        guard status.canSend, let target, let home else { return nil }
        return PrimaryReplayDestination(connection: replayConnection, target: target, home: home)
    }

    func replayAvailability(for message: ChatMessage, destination: PrimaryReplayDestination?) -> String? {
        if let reason = ChatReplay.unavailableReason(for: message) { return reason }
        if destination == nil { return "Connect to this conversation to send the message again." }
        if sendingMessage { return "A message is still being sent." }
        return nil
    }

    func replay(_ action: ChatReplay, to destination: PrimaryReplayDestination?) async throws {
        guard let destination else {
            throw ChatFailure.unavailable("Connect to this conversation to send the message again.")
        }
        try await sendPrimary(action.validatedContent(), attachments: action.original.attachments,
                              replay: (action, destination))
    }

    private func verifyReplay(_ replay: (ChatReplay, PrimaryReplayDestination)?) throws {
        guard let (action, destination) = replay else { return }
        guard primaryReplayDestination == destination, messages.contains(where: action.matches) else {
            throw ChatFailure.unavailable("The message or conversation changed. Reopen the message action.")
        }
    }

    private func sendPrimary(_ text: String, attachments: [ChatAttachment],
                             replay: (ChatReplay, PrimaryReplayDestination)? = nil) async throws {
        try verifyReplay(replay)
        guard !SlashInvocation.isCommand(text) else {
            throw ChatFailure.unavailable("Run slash commands through the selected provider’s command menu.")
        }
        let input = try ChatInput(text, attachments: attachments)
        let restoresImages = replay?.0.original.historicalImages.isEmpty == false
        guard !input.isEmpty || restoresImages else { return }
        guard let target, let home, status.canSend else {
            throw ChatFailure.unavailable(status.detail ?? "Connect to the Multplx orchestrator first.")
        }
        let rpc = self.rpc
        guard canSendPrimary else {
            throw ChatFailure.unavailable("Wait for the current Codex operation to finish before sending.")
        }
        sendingMessage = true
        defer { sendingMessage = false }
        func verifyConnection() async throws {
            guard try await target.verified(in: home.appendingPathComponent("state"), environment: environment),
                  self.rpc === rpc, self.target == target, self.home == home, ChatRuntime.target(home: home) == target else {
                if self.home == home, self.rpc === rpc, self.target == target { reconnect() }
                throw ChatFailure.unavailable("The orchestrator connection changed. Reconnect before sending.")
            }
            try verifyReplay(replay)
            try Task.checkCancellation()
        }
        try await verifyConnection()

        if let (action, _) = replay, restoresImages {
            try await action.deliver { text, attachments in
                try await verifyConnection()
                let input = try ChatInput(text, attachments: attachments)
                try await transmit(input, to: target, rpc: rpc, isReplay: true)
            }
        } else {
            try await transmit(input, to: target, rpc: rpc, isReplay: replay != nil)
        }
    }

    private func transmit(_ input: ChatInput, to target: ChatTarget, rpc: ChatRPC?, isReplay: Bool) async throws {
        guard let rpc else {
            try await ChatRuntime.queue(input.renderedText(nativeImages: false), target: target, environment: environment)
            return
        }
        var blocks = try input.nativeInput()
        let text = blocks.first?["text"] as? String ?? ""
        if let cwd = slashCwd, let home,
           let token = text.split(whereSeparator: \.isWhitespace).first, token.hasPrefix("$"),
           SlashInvocation.isCommand("/" + token.dropFirst()), token.count > 1,
           let skills = try? await CodexChatCommands(rpc: rpc).skills(cwd: cwd, disabledPlugins: slashDisabledPlugins),
           let skill = skills.first(where: { $0.name == token.dropFirst() }) {
            try await verifySlashThread(NativeCodexScope(rpc: rpc, target: target, home: home))
            blocks.append(skill.input)
        }
        guard self.rpc === rpc, self.target == target else {
            throw ChatFailure.unavailable("The Codex session changed. Reconnect before sending.")
        }
        try Task.checkCancellation()
        let method = isWorking ? "thread/queue/add" : "turn/start"
        let params: ChatObject = [
            "threadId": target.thread,
            "clientUserMessageId": UUID().uuidString,
            "input": blocks
        ]
        let result: ChatObject
        let earlierActivity = turnActivityRevision
        do {
            result = try await rpc.request(method, params)
        } catch ChatFailure.wire where isReplay {
            throw ChatFailure.uncertain
        }
        if method == "turn/start", self.rpc === rpc,
           let turn = result["turn"] as? ChatObject, let id = turn["id"] as? String,
           turn["status"] as? String == "inProgress", completedTurn != id, activeTurn == nil,
           turnActivityRevision == earlierActivity || isWorking {
            activeTurn = id
            if let work = ChatTurnActivity.codex(turn, status: .running) { transcript.lifecycle(work) }
            activeTurnModel = slashModel
            isWorking = true
        }
    }

    func send(_ text: String, attachments: [ChatAttachment], to route: ManagedChatRoute, home: URL) async throws {
        guard !SlashInvocation.isCommand(text) else {
            throw ChatFailure.unavailable("Run slash commands through the selected provider’s command menu.")
        }
        let input = try ChatInput(text, attachments: attachments)
        guard !input.isEmpty else { return }
        guard self.home == home else { throw ChatFailure.unavailable("The selected agent belongs to a different workspace.") }
        guard !sendingMessage, !changingConversation else {
            throw ChatFailure.unavailable("Wait for the current chat operation to finish before sending.")
        }
        sendingMessage = true
        defer { sendingMessage = false }
        try Task.checkCancellation()
        try await ChatRuntime.send(input, to: route, home: home, environment: environment)
    }

    var primarySlashContext: ComposerSlashContext? {
        guard let provider = primaryProvider, let home else { return nil }
        let generation = replayConnection
        let terminalTarget = target
        let scope = provider == .codex && status.canSend ? rpc.flatMap { rpc in
            target.map { NativeCodexScope(rpc: rpc, target: $0, home: home) }
        } : nil
        let discover: (() async throws -> NativeSlashCapabilities)?
        if let scope {
            discover = { [weak self] in
                guard let self else { throw ChatFailure.unavailable("The Codex connection closed.") }
                return try await self.codexCapabilities(scope)
            }
        } else if provider == .pi {
            discover = { [weak self] in
                guard let self, self.replayConnection == generation,
                      let session = try await ProviderNativeSession.connect(provider: provider, home: home,
                                                                            environment: self.environment) else {
                    throw ChatFailure.unavailable("Pi is using its terminal command menu.")
                }
                return try await session.capabilities()
            }
        } else {
            discover = nil
        }
        let consoleCommands: (() async throws -> [SlashSuggestion])?
        if provider == .codex, let target {
            consoleCommands = { [weak self] in
                guard let self, self.replayConnection == generation, self.target == target,
                      ChatRuntime.target(home: home) == target,
                      try await target.verified(in: home.appendingPathComponent("state"), environment: self.environment) else {
                    return []
                }
                let executable = try target.providerExecutable(environment: self.environment)
                let commands = await CodexTUIInventory.commands(executable: executable)
                guard self.replayConnection == generation, self.target == target else { return [] }
                return commands.map { command in
                    var command = command
                    command.consoleOnly = true
                    return command
                }
            }
        } else {
            consoleCommands = nil
        }
        return ComposerSlashContext(provider: provider, capabilities: discover, consoleCommands: consoleCommands,
                                    terminalSuggestions: provider != .codex,
                                    sourceID: generation, revision: slashInventoryRevision,
                                    supportsPermissions: provider == .cursor || (scope != nil && slashPermissionState != nil)) { [weak self] invocation in
            guard let self, self.home == home, self.primaryProvider == provider, self.replayConnection == generation else {
                throw ChatFailure.unavailable("The orchestrator session changed. Reopen its command menu.")
            }
            var manualReason: String?
            if let scope {
                do {
                    if let result = try await self.executeNativeCodex(invocation, scope: scope) { return result }
                    manualReason = "Continue in the provider console to use this command."
                } catch let failure as ChatFailure where failure.isMethodMissing {
                    manualReason = (failure.errorDescription ?? "This action is unavailable in Codex Chat.")
                        + " You can use the provider console."
                }
            } else if provider == .claude,
                      let result = try await ChatRuntime.claudeTerminalSetting(invocation, home: home,
                                                                             environment: self.environment) {
                return self.scopeProviderSetting(result, provider: provider, home: home, generation: generation)
            } else if provider == .cursor,
                      let result = try await ChatRuntime.cursorTerminalSetting(invocation, home: home,
                                                                              environment: self.environment) {
                return self.scopeProviderSetting(result, provider: provider, home: home, generation: generation)
            } else if provider == .pi,
                      let session = try await ProviderNativeSession.connect(provider: provider, home: home,
                                                                           environment: self.environment) {
                if let result = try await session.execute(invocation) {
                    return self.scopeProviderSetting(result, provider: provider, home: home, generation: generation)
                }
                manualReason = "Continue in the provider console to use this Pi command."
            } else if invocation.name == "permissions" {
                manualReason = "Review permission changes in the live provider console."
            } else if !invocation.isBrowser, !invocation.opensSettingsPicker(for: provider) {
                manualReason = "Continue in the live \(provider.displayName) console to use this command."
            }
            let fallback: SlashInvocation
            if invocation.name == "effort", invocation.arguments.isEmpty, provider == .cursor || provider == .pi {
                fallback = try SlashInvocation(provider == .cursor ? "/model" : "/thinking")
            } else {
                fallback = invocation
            }
            let manual = manualReason != nil
            return .console(SlashConsoleRequest(invocation: fallback, title: "\(provider.displayName) CLI",
                                               manualReason: manualReason) {
                guard self.home == home, self.primaryProvider == provider, self.replayConnection == generation else {
                    throw ChatFailure.unavailable("The orchestrator session changed. Reopen its command menu.")
                }
                if let terminalTarget, terminalTarget.socket != nil {
                    let command = try await self.managedTerminalCommand(home: home, expected: terminalTarget)
                    return SlashConsoleSession(command: command, onClose: { [weak self] in self?.reconnect() })
                }
                if provider == .codex, let terminalTarget {
                    guard ChatRuntime.target(home: home) == terminalTarget,
                          try await terminalTarget.verified(in: home.appendingPathComponent("state"),
                                                           environment: self.environment) else {
                        throw ChatFailure.unavailable("The Codex session changed. Reopen the command menu.")
                    }
                }
                let session = try await ChatRuntime.primarySlashConsole(provider: provider, home: home,
                                                                      environment: self.environment)
                if manual {
                    return SlashConsoleSession(command: session.command, openExternal: session.openExternal)
                }
                return session
            })
        }
    }

    private func scopeProviderSetting(_ result: SlashResult, provider: ChatHarness, home: URL, generation: UUID) -> SlashResult {
        guard case .setting(let request) = result else { return result }
        return .setting(NativeSettingRequest(title: request.title, detail: request.detail, sections: request.sections) { [weak self] id in
            guard let self, self.home == home, self.primaryProvider == provider, self.replayConnection == generation else {
                throw ChatFailure.unavailable("The orchestrator session changed. Reopen its settings.")
            }
            try await request.apply(id)
        })
    }

    func slashContext(for recipient: ChatRecipient, workspaceHome: String? = nil) -> ComposerSlashContext? {
        if let workspaceHome {
            guard workspaceHome.hasPrefix("/") else { return nil }
            let exactHome = URL(fileURLWithPath: workspaceHome).resolvingSymlinksInPath().standardizedFileURL
            guard exactHome.path == home?.path else { return nil }
        }
        switch recipient {
        case .orchestrator:
            return primarySlashContext
        case .managedTask(let task):
            guard let provider = task.harness, let route = task.chatRoute, let home else { return nil }
            return ComposerSlashContext(provider: provider) { [weak self] invocation in
                guard let self, self.home == home else {
                    throw ChatFailure.unavailable("The selected agent belongs to a different workspace.")
                }
                let pane = try await ManagedSlashPane.connect(route: route, provider: provider, home: home,
                                                               environment: self.environment)
                let manual = !invocation.isBrowser && !invocation.opensSettingsPicker(for: provider)
                return .console(SlashConsoleRequest(invocation: invocation, title: "\(task.title) · \(provider.displayName) CLI",
                    manualReason: manual ? "Continue in the live \(provider.displayName) console to use this command." : nil) {
                    guard self.home == home else {
                        throw ChatFailure.unavailable("The selected agent belongs to a different workspace.")
                    }
                    let session = try await pane.session()
                    return manual ? SlashConsoleSession(command: session.command, openExternal: session.openExternal) : session
                })
            }
        }
    }

    /// Explicit Settings refresh only. Never reconnect or fall back to the server's
    /// default account, which can differ from the loaded thread's provider.
    func currentCodexUsage(home: URL) async throws -> CodexUsageSnapshot? {
        try Task.checkCancellation()
        guard let current = self.home, sameChatDirectory(home.path, current.path),
              primaryProvider == .codex, status.canSend, let rpc, let target else { return nil }
        let scope = NativeCodexScope(rpc: rpc, target: target, home: current)
        let session = codexUsageSession
        func stillCurrent() async throws -> Bool {
            try Task.checkCancellation()
            let verified: Void? = try? await verifySlashThread(scope)
            try Task.checkCancellation()
            return verified != nil && codexUsageSession == session && primaryProvider == .codex
                && target.ownsLock(in: current.appendingPathComponent("state"))
        }
        guard try await stillCurrent() else { return nil }
        let reply = try? await rpc.request("account/rateLimits/read", ["threadId": target.thread])
        guard try await stillCurrent() else { return nil }
        guard let reply, let snapshot = CodexUsageSnapshot(reply: reply) else {
            throw ChatFailure.unavailable("The connected Codex session did not report subscription limits.")
        }
        return snapshot
    }

    /// Read the verified account's catalog without probing or changing thread settings.
    func modelsForSettings(home: URL) async -> [CodexSlashModel] {
        guard self.home == home, primaryProvider == .codex, let rpc, let target else { return [] }
        let scope = NativeCodexScope(rpc: rpc, target: target, home: home)
        let revision = slashInventoryRevision
        do {
            try await verifySlashThread(scope)
            let models = try await CodexChatCommands(rpc: rpc).models(provider: slashModelProvider)
            try await verifySlashThread(scope)
            return revision == slashInventoryRevision ? models : []
        } catch {
            return []
        }
    }

    private func supportsCodexSettings(_ scope: NativeCodexScope) async throws -> Bool {
        // The protocol treats omitted settings as unchanged. Older app servers can list
        // models without implementing thread settings, so test the method before showing Apply.
        if slashSettingsAvailable == nil {
            do {
                _ = try await scope.rpc.request("thread/settings/update", ["threadId": scope.target.thread])
                try await verifySlashThread(scope)
                slashSettingsAvailable = true
            } catch let error as ChatFailure where error.isMethodMissing {
                if self.rpc === scope.rpc {
                    slashSettingsAvailable = false
                    slashInventoryRevision += 1
                }
            }
        }
        return slashSettingsAvailable == true
    }

    private func codexCapabilities(_ scope: NativeCodexScope) async throws -> NativeSlashCapabilities {
        try await verifySlashThread(scope)
        let commands = CodexChatCommands(rpc: scope.rpc)
        var suggestions: [SlashSuggestion] = []
        if slashSettingsAvailable != false {
            if let models = try? await commands.models(provider: slashModelProvider), !models.isEmpty {
                suggestions.append(SlashSuggestion(name: "model", detail: "Choose a Codex model and reasoning effort"))
                if models.contains(where: { $0.id == slashModel && !$0.efforts.isEmpty }) {
                    suggestions.append(SlashSuggestion(name: "effort", detail: "Set reasoning effort"))
                }
            }
            if let cwd = slashCwd, slashPermissionState != nil,
               let profiles = try? await commands.profiles(cwd: cwd), !profiles.isEmpty {
                suggestions.append(SlashSuggestion(name: "permissions", detail: "Review access and approval behavior"))
            }
        }
        suggestions.append(SlashSuggestion(name: "compact", detail: "Summarize the conversation"))
        suggestions.append(SlashSuggestion(name: "status", detail: "View the current Codex session"))
        suggestions.append(SlashSuggestion(name: "rename", detail: "Change the conversation name"))
        if (try? await commands.goal(thread: scope.target.thread)) != nil {
            suggestions.append(SlashSuggestion(name: "goal", detail: "View the current conversation goal"))
        }
        if let cwd = slashCwd, let skills = try? await commands.skills(cwd: cwd, disabledPlugins: slashDisabledPlugins),
           !skills.isEmpty {
            suggestions.append(SlashSuggestion(name: "skills", detail: "Choose a skill for the next message"))
        }
        try await verifySlashThread(scope)
        return NativeSlashCapabilities(sessionID: scope.target.thread, version: slashVersion, commands: suggestions)
    }

    private func executeNativeCodex(_ invocation: SlashInvocation, scope: NativeCodexScope) async throws -> SlashResult? {
        if invocation.name == "rename" {
            return try await renameCodexConversation(scope, name: invocation.arguments)
        }
        guard invocation.arguments.isEmpty else { return nil }
        switch invocation.name {
        case "model", "effort":
            return .model(try await codexModelRequest(scope, effortOnly: invocation.name == "effort"))
        case "permissions":
            return .setting(try await codexPermissionRequest(scope))
        case "skills":
            return .setting(try await codexSkillsRequest(scope))
        case "status":
            return .readout(try await codexStatus(scope))
        case "goal":
            _ = try await verifiedCodexThread(scope)
            let result = try await CodexChatCommands(rpc: scope.rpc).goal(thread: scope.target.thread)
            try await verifySlashThread(scope)
            return .readout(result)
        case "compact":
            try await withNativeMutation(scope, idle: true) {
                let params = ["threadId": scope.target.thread]
                let queue = try await scope.rpc.request("thread/queue/list", params)
                _ = try await verifiedCodexThread(scope, idle: true)
                guard let pending = queue["data"] as? [ChatObject], pending.isEmpty else {
                    throw ChatFailure.unavailable("Wait for the Codex message queue before compacting this conversation.")
                }
                do { _ = try await scope.rpc.request("thread/compact/start", params) }
                catch ChatFailure.uncertain {
                    throw ChatFailure.unavailable("Codex did not confirm compaction. Check the conversation before trying again.")
                }
            }
            return .completed()
        default:
            return nil
        }
    }

    private func codexStatus(_ scope: NativeCodexScope) async throws -> NativeCommandReadout {
        let thread = try await verifiedCodexThread(scope)
        var fields: [NativeCommandReadout.Field] = []
        if let name = thread["name"] as? String { fields.append(.init(label: "Name", value: name)) }
        if let cwd = thread["cwd"] as? String { fields.append(.init(label: "Working directory", value: cwd)) }
        if let model = thread["model"] as? String ?? slashModel { fields.append(.init(label: "Model", value: model)) }
        if let effort = thread["reasoningEffort"] as? String ?? slashEffort {
            fields.append(.init(label: "Reasoning effort", value: effort == "xhigh" ? "Extra High" : effort.capitalized))
        }
        if let type = (thread["status"] as? ChatObject)?["type"] as? String {
            fields.append(.init(label: "Status", value: type == "systemError" ? "System error" : type.capitalized))
        }
        if let permissions = slashPermissionState { fields.append(.init(label: "Permissions", value: permissions.detail)) }
        if let used = sessionTelemetry.contextUsed, let limit = sessionTelemetry.contextLimit {
            fields.append(.init(label: "Context tokens", value: "\(used.formatted()) / \(limit.formatted())"))
        }
        fields.append(.init(label: "Thread ID", value: scope.target.thread))
        return NativeCommandReadout(title: "Codex session", fields: fields)
    }

    private func renameCodexConversation(_ scope: NativeCodexScope, name: String) async throws -> SlashResult {
        let thread = try await verifiedCodexThread(scope)
        let current = thread["name"] as? String
        if !name.isEmpty {
            try await applyCodexName(name, previous: current, scope: scope)
            return .completed()
        }
        return .text(NativeTextRequest(title: "Rename conversation", placeholder: "Conversation name",
                                       initialValue: current ?? "") { [weak self] value in
            guard let self else { throw ChatFailure.unavailable("The Codex connection closed.") }
            try await self.applyCodexName(value, previous: current, scope: scope)
        })
    }

    private func applyCodexName(_ input: String, previous: String?, scope: NativeCodexScope) async throws {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 4_088,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ChatFailure.unavailable("Enter a single-line conversation name under 4 KB.")
        }
        try await withNativeMutation(scope) {
            let thread = try await verifiedCodexThread(scope)
            guard thread["name"] as? String == previous else { throw staleCodexOptions }
            if previous == name { return }
            do {
                _ = try await scope.rpc.request("thread/name/set", ["threadId": scope.target.thread, "name": name])
            } catch ChatFailure.uncertain {
                throw ChatFailure.unavailable("Codex did not confirm the name change. Check the conversation before trying again.")
            }
            let renamed = try await verifiedCodexThread(scope)
            guard renamed["name"] as? String == name else {
                throw ChatFailure.unavailable("Codex did not report the requested conversation name.")
            }
            conversationName = name
        }
    }

    private func codexModelRequest(_ scope: NativeCodexScope, effortOnly: Bool) async throws -> CodexModelRequest {
        try await verifySlashThread(scope)
        guard try await supportsCodexSettings(scope) else {
            throw ChatFailure.rpc(code: -32601, message: "This Codex app server has no thread settings method.")
        }
        let revision = slashInventoryRevision
        let commands = CodexChatCommands(rpc: scope.rpc)
        let models = try await commands.models(provider: slashModelProvider)
        try await verifySlashThread(scope)
        guard slashInventoryRevision == revision else { throw staleCodexOptions }
        let available = effortOnly ? models.filter { $0.id == slashModel && !$0.efforts.isEmpty } : models
        guard !available.isEmpty else {
            throw ChatFailure.unavailable("Codex returned no choices for this session. Use the Codex console to review its model settings.")
        }
        return CodexModelRequest(models: available, currentModel: slashModel, currentEffort: slashEffort,
                                 effortOnly: effortOnly) { [weak self] model, effort in
            guard let self else { throw ChatFailure.unavailable("The Codex connection closed.") }
            try await self.withNativeMutation(scope) {
                let refreshed = try await commands.models(provider: self.slashModelProvider)
                try await self.verifySlashThread(scope)
                guard self.slashInventoryRevision == revision, available.contains(model),
                      refreshed.contains(model), effort.map({ value in model.efforts.contains { $0.id == value } }) ?? true else {
                    throw self.staleCodexOptions
                }
                var params: ChatObject = ["threadId": scope.target.thread]
                if !effortOnly { params["model"] = model.id }
                if let effort { params["effort"] = effort }
                let previousSettings = self.settingsRevision
                _ = try await scope.rpc.request("thread/settings/update", params)
                let thread = try await self.verifiedCodexThread(scope)
                if self.settingsRevision != previousSettings, self.slashModel == model.id,
                   effort.map({ $0 == self.slashEffort }) ?? true { return }
                guard thread["model"] as? String == model.id,
                      effort.map({ $0 == thread["reasoningEffort"] as? String }) ?? true else {
                    throw ChatFailure.unavailable("Codex did not confirm that model and reasoning effort. Reopen the picker to check the current settings.")
                }
                self.applyNativeSettings(model: model.id, effort: thread["reasoningEffort"] as? String)
            }
        }
    }

    private func codexPermissionRequest(_ scope: NativeCodexScope) async throws -> NativeSettingRequest {
        _ = try await verifiedCodexThread(scope)
        guard try await supportsCodexSettings(scope), let cwd = slashCwd, let current = slashPermissionState else {
            throw ChatFailure.rpc(code: -32601, message: "Codex did not report the effective permissions for this conversation.")
        }
        let revision = slashInventoryRevision
        let commands = CodexChatCommands(rpc: scope.rpc)
        let choices = try await commands.permissionChoices(cwd: cwd, current: current)
        try await verifySlashThread(scope)
        guard slashInventoryRevision == revision, slashPermissionState == current else { throw staleCodexOptions }
        return NativeSettingRequest(title: "Codex permissions", detail: choices.effectiveDetail, sections: choices.sections) { [weak self] id in
            guard let self else { throw ChatFailure.unavailable("The Codex connection closed.") }
            try await self.withNativeMutation(scope, idle: true) {
                guard let choice = choices.choice(id), choice.allowed, !choice.matches(current) else {
                    throw self.staleCodexOptions
                }
                let latest = try await commands.permissionChoices(cwd: cwd, current: current)
                _ = try await self.verifiedCodexThread(scope, idle: true)
                guard self.slashInventoryRevision == revision, self.slashPermissionState == current,
                      latest.choice(id) == choice else { throw self.staleCodexOptions }
                do {
                    _ = try await scope.rpc.request("thread/settings/update",
                                                    ["threadId": scope.target.thread, choice.key: choice.value])
                } catch ChatFailure.uncertain {
                    self.invalidatePermissions(after: scope)
                    throw ChatFailure.unavailable("Codex did not confirm the permission change. Check the effective settings before trying again.")
                }
                for _ in 0..<10 {
                    try await self.verifySlashThread(scope)
                    if choice.matches(self.slashPermissionState) {
                        return
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                self.invalidatePermissions(after: scope)
                throw ChatFailure.unavailable("Codex did not report the requested permission as effective. Reopen the picker before trying again.")
            }
        }
    }

    private func codexSkillsRequest(_ scope: NativeCodexScope) async throws -> NativeSettingRequest {
        _ = try await verifiedCodexThread(scope)
        guard let cwd = slashCwd else {
            throw ChatFailure.unavailable("Codex did not report this conversation’s working directory.")
        }
        let commands = CodexChatCommands(rpc: scope.rpc)
        let skills = try await commands.skills(cwd: cwd, disabledPlugins: slashDisabledPlugins, reload: true)
        try await verifySlashThread(scope)
        guard !skills.isEmpty else { throw ChatFailure.unavailable("Codex returned no enabled skills for this workspace.") }
        let options = skills.map {
            NativeSettingOption(id: $0.name, title: $0.title, detail: $0.detail, draftInsertion: "$" + $0.name + " ")
        }
        return NativeSettingRequest(title: "Codex skills", detail: "Select a skill to add to your next message.",
                                    sections: [NativeSettingSection(id: "skills", options: options)]) { [weak self] name in
            guard let self else { throw ChatFailure.unavailable("The Codex connection closed.") }
            _ = try await self.verifiedCodexThread(scope)
            let current = try await commands.skills(cwd: cwd, disabledPlugins: self.slashDisabledPlugins, reload: true)
            try await self.verifySlashThread(scope)
            guard let selected = skills.first(where: { $0.name == name }), current.contains(selected) else {
                throw self.staleCodexOptions
            }
        }
    }

    private var staleCodexOptions: ChatFailure {
        .unavailable("The Codex settings or available choices changed. Reopen the picker.")
    }

    private func invalidatePermissions(after scope: NativeCodexScope) {
        guard rpc === scope.rpc, target == scope.target else { return }
        slashPermissionState = nil
        slashInventoryRevision += 1
    }

    private func withNativeMutation(_ scope: NativeCodexScope, idle: Bool = false,
                                    _ action: () async throws -> Void) async throws {
        guard !changingNativeSettings, !sendingMessage, !changingConversation else {
            throw ChatFailure.unavailable("Wait for the current Codex operation to finish.")
        }
        changingNativeSettings = true
        defer { changingNativeSettings = false }
        _ = try await verifiedCodexThread(scope, idle: idle)
        try await action()
    }

    private func verifiedCodexThread(_ scope: NativeCodexScope, idle: Bool = false) async throws -> ChatObject {
        try await verifySlashThread(scope)
        let result = try await scope.rpc.request("thread/read", ["threadId": scope.target.thread, "includeTurns": false])
        try await verifySlashThread(scope)
        guard let thread = result["thread"] as? ChatObject, thread["id"] as? String == scope.target.thread,
              (scope.target.cwd ?? slashCwd).map({ sameChatDirectory(thread["cwd"] as? String, $0) }) ?? true else {
            throw ChatFailure.unavailable("Codex did not confirm the active conversation and workspace.")
        }
        if idle {
            let status = (thread["status"] as? ChatObject)?["type"] as? String
            guard status == "idle", !isWorking, !needsNativeInput, pendingPrompts.isEmpty else {
                throw ChatFailure.unavailable("Wait for the Codex turn and any pending approvals to finish.")
            }
        }
        return thread
    }

    private func verifySlashThread(_ scope: NativeCodexScope) async throws {
        let (rpc, target, home) = (scope.rpc, scope.target, scope.home)
        guard try await target.verified(in: home.appendingPathComponent("state"), environment: environment),
              status.canSend, self.home == home, self.rpc === rpc, self.target == target, ChatRuntime.target(home: home) == target else {
            throw ChatFailure.unavailable("The Codex session changed. Reopen the command menu.")
        }
        try Task.checkCancellation()
    }

    func resolve(_ prompt: ChatPrompt, approve: Bool) {
        let result: ChatObject
        if prompt.method == "item/permissions/requestApproval" {
            result = ["permissions": approve ? prompt.permissions : [:], "scope": "turn"]
        } else {
            result = ["decision": approve ? "accept" : "decline"]
        }
        answer(prompt, result: result)
    }

    func resolve(_ prompt: ChatPrompt, answers: [String: String]) {
        answer(prompt, result: ["answers": answers.mapValues { ["answers": [$0]] }])
    }

    struct WorkerReplayDestination: Equatable {
        fileprivate let home: URL
        fileprivate let route: ManagedChatRoute
        fileprivate let session: String
        fileprivate let transcript: String
    }

    private struct WorkerTranscriptIdentity: Equatable {
        let home: URL
        let file: URL
        let session: String
    }

    /// Only identity fields, independent of activity updates and the current Pi leaf.
    var primarySessionID: String? { target?.thread ?? agentPrimaryBinding?.session ?? providerActivity?.source.session }

    var primaryWorkingDirectory: String? { status.canSend ? target?.cwd : nil }
    var providerUsage: ProviderActivitySource.Usage? { providerActivity?.usage }

    var agentConsoleDestination: AgentConsoleDestination? {
        guard let provider = primaryProvider, provider != .codex else { return nil }
        return AgentConsoleDestination(connection: replayConnection, provider: provider, binding: agentPrimaryBinding)
    }

    func sendAgentPrimary(_ text: String, attachments: [ChatAttachment], to destination: AgentPrimaryBinding,
                          workspace: URL) async throws {
        guard !sendingMessage, !changingConversation, !changingNativeSettings, let home, home == workspace,
              primaryProvider == destination.provider, agentPrimaryBinding == destination, destination.supportsSend,
              !SlashInvocation.isCommand(text) else {
            throw WorkspaceFailure("The agent session changed or is busy. Check the conversation.")
        }
        let input = try ChatInput(text, attachments: attachments)
        let message = try input.renderedText(nativeImages: false)
        guard !input.isEmpty else { return }
        sendingMessage = true
        defer { sendingMessage = false }
        if destination.provider == .pi {
            guard let session = try await ProviderNativeSession.connect(provider: .pi, home: home, environment: environment),
                  self.home == home, agentPrimaryBinding == destination else {
                throw WorkspaceFailure("The Pi session changed. Reopen the conversation.")
            }
            try await session.send(message, to: destination)
        } else {
            let expected = agentConsoleDestination
            let direct = !destination.requiresConsole(text: text, files: attachments)
            let submitted = direct ? try await destination.submitTerminal(message, home: home, environment: environment) : false
            if !submitted {
                guard let expected, self.home == home, agentConsoleDestination == expected else {
                    throw WorkspaceFailure("The selected console changed. Reopen its conversation.")
                }
                throw ConsoleDraft(text: message, destination: expected)
            }
        }
        if self.home == home, agentPrimaryBinding == destination {
            await observeProviderActivity(destination.provider, home: home)
        }
    }

    func agentConsoleCommand(for destination: AgentConsoleDestination) async throws -> ConsoleCommand {
        guard let home, destination == agentConsoleDestination else {
            throw WorkspaceFailure("The agent session changed. Reopen its conversation.")
        }
        let command = try await ChatRuntime.existingPrimaryConsole(provider: destination.provider,
                                                                   home: home, environment: environment)
        guard self.home == home, destination == agentConsoleDestination else {
            throw WorkspaceFailure("The agent session changed. Reopen its conversation.")
        }
        return command
    }

    func agentReceipt(_ worker: ChatWorker, workspace: URL) async throws -> ChatRuntime.WorkerReceipt {
        guard home == workspace else { throw WorkspaceFailure("Connect to this workspace to read its conversations.") }
        let receipt = try await ChatRuntime.workerReceipt(worker, home: workspace, environment: environment)
        try Task.checkCancellation()
        guard home == workspace else { throw WorkspaceFailure("The workspace changed.") }
        return receipt
    }

    func closeWorkerHistory() {
        workerHistory?.reader.close()
        workerHistory = nil
    }

    private func readWorkerHistory(_ identity: WorkerTranscriptIdentity) async throws -> [ChatMessage] {
        guard home == identity.home else {
            throw ChatFailure.unavailable("The selected agent belongs to a different workspace.")
        }
        try Task.checkCancellation()

        if let cached = workerHistory, cached.identity == identity {
            do {
                return try await cached.reader.readLatest().messages
            } catch {
                try Task.checkCancellation()
                // Reopen a verified path if the provider replaced its transcript.
                guard workerHistory?.reader === cached.reader else { throw error }
            }
        }
        closeWorkerHistory()
        let reader = try ChatRolloutObserver(url: identity.file, threadID: identity.session)
        workerHistory = (identity, reader)
        return try await reader.readLatest().messages
    }

    func workerConversation(_ worker: ChatWorker, route: ManagedChatRoute?, preview: Bool = false) async throws
        -> (messages: [ChatMessage], replayDestination: WorkerReplayDestination?) {
        guard let home else { throw ChatFailure.unavailable("The Multplx home is still being located.") }
        let receipt = try await agentReceipt(worker, workspace: home)
        guard receipt.transcriptAvailable, let path = receipt.binding.transcriptPath, path.hasPrefix("/") else {
            throw ChatFailure.unavailable("This worker has no verified transcript.")
        }
        let identity = WorkerTranscriptIdentity(home: home, file: URL(fileURLWithPath: path),
                                                session: receipt.binding.sessionID)
        let messages: [ChatMessage]
        if let name = receipt.binding.provider, name != ChatHarness.codex.rawValue {
            guard let route, receipt.matches(route), let harness = ChatHarness(rawValue: name),
                  harness != .pi || receipt.binding.leafID != nil else {
                throw ChatFailure.unavailable("The selected agent’s session changed. Reopen its conversation.")
            }
            let source = ProviderActivitySource(provider: harness, session: identity.session, url: identity.file,
                                                generation: route.attempt, leaf: receipt.binding.leafID)
            guard let snapshot = await Task.detached(priority: .utility, operation: { source.read(previous: nil) }).value else {
                throw ChatFailure.unavailable("This worker has no verified transcript.")
            }
            messages = snapshot.messages
        } else if preview {
            // A compose sheet may be open over another worker's live transcript reader.
            guard let route, receipt.matches(route) else {
                throw ChatFailure.unavailable("The selected agent’s session changed. Reopen its conversation.")
            }
            let reader = try ChatRolloutObserver(url: identity.file, threadID: identity.session)
            defer { reader.close() }
            messages = try await reader.readLatest().messages
        } else {
            messages = try await readWorkerHistory(identity)
        }
        try Task.checkCancellation()
        guard self.home == home else { throw ChatFailure.unavailable("The selected agent belongs to a different workspace.") }
        let destination = route.flatMap { route in
            receipt.matches(route) ? WorkerReplayDestination(home: home, route: route, session: receipt.binding.sessionID,
                                                            transcript: path) : nil
        }
        return (messages, destination)
    }

    func replay(_ action: ChatReplay, worker: ChatWorker, to destination: WorkerReplayDestination?,
                onSend: (String, [ChatAttachment]) async throws -> Void) async throws {
        _ = try action.validatedContent()
        guard let destination, home == destination.home else {
            throw ChatFailure.unavailable("This message has no verified live agent connection.")
        }
        func verifyConversation() async throws {
            let snapshot = try await workerConversation(worker, route: destination.route)
            guard snapshot.replayDestination == destination, snapshot.messages.contains(where: action.matches) else {
                throw ChatFailure.unavailable("The agent’s conversation changed. Reopen it before sending.")
            }
        }
        try await verifyConversation()
        try await action.deliver { text, attachments in
            if !action.original.historicalImages.isEmpty { try await verifyConversation() }
            try await onSend(text, attachments)
        }
    }

    private func launch(threadID: String?, provider: String? = nil, codexHome: URL? = nil,
                        resumePicker: Bool = false, managedCodex: Bool = false, replacing current: ManagedConversation? = nil) {
        guard let home, !changingConversation else { return }
        if let current {
            guard managedConversation == current else {
                error = "The active conversation changed. Choose the conversation again."
                return
            }
        } else if !status.canStart { return }
        if let reason = conversationChangeUnavailable { error = reason; return }

        changingConversation = true
        error = nil
        if current == nil { prepareForLaunch() }
        Task {
            defer { changingConversation = false }
            var command: ChatRuntime.Launch?
            var readyToLaunch = current == nil
            do {
                let launch = try ChatRuntime.launchCommand(home: home, threadID: threadID, provider: provider,
                    codexHome: codexHome ?? current.map { URL(fileURLWithPath: $0.target.codexHome) },
                    resumePicker: resumePicker, managedCodex: managedCodex, environment: environment)
                command = launch
                if let current {
                    try await endManagedConversation(current)
                    guard self.home == home else { return }
                    readyToLaunch = true
                    prepareForLaunch()
                }
                let primary = try await ChatRuntime.primary(home: home, environment: environment)
                guard self.home == home else { return }
                guard !primary.identityVerified else {
                    throw ChatFailure.unavailable("The orchestrator is already running. Connect to the live session first.")
                }
                try await start(launch)
                guard self.home == home else { return }
                reconnect()
            } catch {
                guard self.home == home else { return }
                if readyToLaunch {
                    failStartup(launch: command, reason: error.localizedDescription)
                    if observer == nil { reconnect() }
                } else {
                    if observer == nil { reconnect() }
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private func endManagedConversation(_ current: ManagedConversation) async throws {
        guard let rpc, managedConversation == current else {
            throw ChatFailure.unavailable("The active conversation changed. Choose the conversation again.")
        }
        let scope = NativeCodexScope(rpc: rpc, target: current.target, home: current.home)
        _ = try await verifiedCodexThread(scope, idle: true)
        guard managedConversation == current, queuedCount == 0 else {
            throw ChatFailure.unavailable("The conversation changed or has queued messages. Try again once it is idle.")
        }
        observer?.cancel()
        observer = nil
        disconnect()
        status = ChatConnectionStatus(label: "Ending Codex session", detail: nil, isStarting: true)
        try await ChatRuntime.stopManaged(home: current.home, target: current.target, environment: environment)
        // The owner exits before the detached launcher pane necessarily closes.
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while home == current.home, await ChatRuntime.hasOwnedConsole(home: current.home, environment: environment) {
            guard ContinuousClock.now < deadline else {
                throw ChatFailure.unavailable("Wait for the previous Console to close, then choose the conversation again.")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func prepareForLaunch() {
        startingUntil = Date().addingTimeInterval(25)
        startupFailure = nil
        detachedStartup = nil
        managedStartup = nil
        status = .starting
    }

    private func start(_ launch: ChatRuntime.Launch) async throws {
        let transport = try await ChatRuntime.start(launch)
        guard home == launch.home else { return }
        if launch.isManagedCodex { managedStartup = launch }
        if case .detached = transport { detachedStartup = launch }
    }

    private func failDetachedStartup(_ launch: ChatRuntime.Launch) {
        failStartup(launch: launch, reason: "The provider exited during startup. Retry in Console to see its error.")
    }

    private func failStartup(launch: ChatRuntime.Launch?, reason: String) {
        startingUntil = nil
        detachedStartup = nil
        managedStartup = nil
        startupFailure = StartupFailure(launch: launch, reason: reason)
        if let startupFailure { status = startupFailure.status }
    }

    private func observe(home: URL) async {
        guard !Task.isCancelled, self.home == home else { return }
        do {
            let state = home.appendingPathComponent("state")
            if let target, rpc != nil || rollout != nil {
                if ChatRuntime.target(home: home) == target,
                   try await target.verified(in: state, environment: environment) {
                    if rpc == nil, let rollout, isWorking || needsNativeInput {
                        let reason = await ChatRuntime.consoleApproval(home: home, target: target, environment: environment)
                        guard !Task.isCancelled, self.target == target, self.rollout === rollout else { return }
                        updateConsoleApproval(isWorking ? reason : nil, threadID: target.thread)
                    }
                    return
                }
                guard !Task.isCancelled, self.home == home else { return }
                disconnect()
            }
            let primary = try await ChatRuntime.primary(home: home, environment: environment)
            guard !Task.isCancelled, self.home == home else { return }
            if let launch = managedStartup, let reason = ChatRuntime.managedStartFailure(home: home) {
                failStartup(launch: launch, reason: reason)
                return
            }
            guard primary.identityVerified, primary.status == "live" else {
                clearProviderActivity()
                if primaryProvider != nil { primaryProvider = nil }
                if let launch = detachedStartup {
                    let running = await ChatRuntime.hasOwnedConsole(home: home, environment: environment)
                    guard !Task.isCancelled, self.home == home, detachedStartup?.id == launch.id else { return }
                    if !running {
                        failDetachedStartup(launch)
                        return
                    }
                    // Managed Codex publishes its startup error or exact chat
                    // route. The pane is still starting while it does neither.
                    if launch.isManagedCodex {
                        status = .starting
                        return
                    }
                }
                if let startupFailure {
                    status = startupFailure.status
                } else if let deadline = startingUntil, deadline > Date() {
                    status = .starting
                } else if await ChatRuntime.hasOwnedConsole(home: home, environment: environment) {
                    guard !Task.isCancelled, self.home == home else { return }
                    status = ChatConnectionStatus(label: "Orchestrator setup",
                        detail: "Open the console to complete provider startup.", needsTerminal: true)
                } else {
                    guard !Task.isCancelled, self.home == home else { return }
                    startingUntil = nil
                    let normalExit = primary.status == "unregistered" || primary.status == "stale"
                        || primary.reason.hasPrefix("Recorded primary process is absent")
                    status = ChatConnectionStatus(label: normalExit ? "Choose a conversation" : "Orchestrator unavailable",
                        detail: normalExit ? nil : primary.reason, canStart: true, needsTerminal: !normalExit)
                }
                return
            }
            let provider = primary.provider.flatMap(ChatHarness.init(rawValue:))
            if primaryProvider != provider {
                clearProviderActivity()
                if provider != .codex {
                    resetMessageHistory()
                    lastThread = nil
                }
                primaryProvider = provider
            }
            if managedStartup == nil { detachedStartup = nil }
            startupFailure = nil
            guard primary.provider == "codex" else {
                startingUntil = nil
                status = ChatConnectionStatus(label: "Connected via console",
                    detail: "\(provider?.displayName ?? "This provider") uses its native console.", needsTerminal: true)
                if let provider { await observeProviderActivity(provider, home: home) }
                return
            }
            let ready = ChatRuntime.target(home: home)
            if managedStartup != nil, detachedStartup != nil, ready?.ownsLock(in: state) != true {
                status = .starting
                return
            }
            guard let target = ready else {
                status = ChatConnectionStatus(label: "Codex setup required",
                    detail: "Open the console and complete any sign-in, folder or hook review. Then reconnect.",
                    isStarting: startingUntil.map { $0 > Date() } ?? false, needsTerminal: true)
                return
            }
            guard try await target.verified(in: state, environment: environment) else {
                throw ChatFailure.unavailable("Codex is running, but the recorded native chat route could not be verified. Use the console to check the live conversation.")
            }
            guard !Task.isCancelled, self.home == home else { return }
            if target.socket != nil {
                try await attach(target: target, home: home)
                managedStartup = nil
                detachedStartup = nil
                return
            }
            let socket = URL(fileURLWithPath: target.codexHome).appendingPathComponent("app-server-control/app-server-control.sock")
            if FileManager.default.fileExists(atPath: socket.path) {
                do {
                    try await attach(target: target, home: home)
                    return
                } catch {
                    guard !Task.isCancelled, self.home == home else { return }
                    disconnect()
                }
            }
            try await attachEmbedded(target: target, home: home)
        } catch {
            guard !Task.isCancelled, self.home == home else { return }
            disconnect()
            status = ChatConnectionStatus(label: "Conversation unavailable", detail: error.localizedDescription, needsTerminal: true)
        }
    }

    private func clearProviderActivity(retainingBinding: Bool = false) {
        if !retainingBinding, agentPrimaryBinding != nil {
            agentPrimaryBinding = nil
            providerTelemetry = ChatSessionTelemetry()
        }
        guard providerActivity != nil else { return }
        providerActivity = nil
        resetMessageHistory()
    }

    private func observeProviderActivity(_ provider: ChatHarness, home: URL) async {
        let source: ProviderActivitySource?
        let binding: AgentPrimaryBinding?
        var telemetry = ChatSessionTelemetry()
        if provider == .pi {
            if let mcpPiSession, !mcpPiSession.isCurrent { resetMCP() }
            let pi = try? await ProviderNativeSession.connect(provider: provider, home: home, environment: environment)
            let activity = try? await pi?.activity()
            source = activity?.source
            if let activity { telemetry = activity.telemetry }
            binding = pi?.agentBinding
        } else {
            source = ProviderActivitySource.hook(provider, home: home)
            binding = source.map { AgentPrimaryBinding(provider: provider, session: $0.session,
                                                       generation: $0.generation, supportsSend: true) }
        }
        guard !Task.isCancelled, self.home == home, primaryProvider == provider else { return }
        if binding != agentPrimaryBinding {
            clearProviderActivity()
            agentPrimaryBinding = binding
        }
        if telemetry != providerTelemetry { providerTelemetry = telemetry }
        guard let source else { clearProviderActivity(retainingBinding: true); return }
        let previous = providerActivity
        let snapshot = await Task.detached(priority: .utility) { source.read(previous: previous) }.value
        guard !Task.isCancelled, self.home == home, primaryProvider == provider, binding == agentPrimaryBinding else { return }
        guard let snapshot, provider == .pi || ProviderActivitySource.hook(provider, home: home) == source
        else { clearProviderActivity(retainingBinding: true); return }
        installProviderActivity(snapshot)
    }

    func installProviderActivity(_ snapshot: ProviderActivitySource.Snapshot) {
        let previous = providerActivity?.source
        let source = snapshot.source
        if previous?.provider != source.provider || previous?.session != source.session || previous?.generation != source.generation {
            resetMessageHistory()
        }
        providerActivity = snapshot
        rolloutMessages = snapshot.messages
        publishMessages(snapshot.messages)
    }

    private func attachEmbedded(target: ChatTarget, home: URL) async throws {
        let codexHome = URL(fileURLWithPath: target.codexHome, isDirectory: true)
        let reader = ChatRPC(executable: try target.providerExecutable(environment: environment),
                             codexHome: codexHome, environment: environment, stdio: true)
        defer { reader.close() }
        try await reader.connect()
        let info = try await reader.request("initialize", [
            "clientInfo": ["name": "multplx-macos", "title": "Multplx", "version": "1.0"],
            "capabilities": ["experimentalApi": true]
        ])
        guard let actualHome = info["codexHome"] as? String,
              URL(fileURLWithPath: actualHome).resolvingSymlinksInPath().path == codexHome.resolvingSymlinksInPath().path
        else { throw ChatFailure.unavailable("The Codex reader belongs to a different home.") }
        try reader.notify("initialized")
        let response = try await reader.request("thread/read", ["threadId": target.thread, "includeTurns": false])
        guard let thread = response["thread"] as? ChatObject,
              thread["id"] as? String == target.thread,
              let path = thread["path"] as? String, path.hasPrefix("/") else {
            throw ChatFailure.unavailable("The managed Codex thread has no verified readable transcript.")
        }
        let settings = ChatSessionTelemetry(model: thread["model"] as? String, effort: thread["reasoningEffort"] as? String)
        try await activateRollout(URL(fileURLWithPath: path), target: target, home: home, initialSettings: settings)
    }

    private func activateRollout(_ url: URL, target: ChatTarget, home: URL, initialSettings: ChatSessionTelemetry) async throws {
        guard ChatRuntime.reliableTranscript(url, target: target),
              try await target.verified(in: home.appendingPathComponent("state"), environment: environment),
              ChatRuntime.target(home: home) == target, self.home == home, !Task.isCancelled else {
            throw ChatFailure.unavailable("The session owner or its transcript changed while connecting.")
        }
        let observer = try ChatRolloutObserver(url: url, target: target)
        rollout = observer
        self.target = target
        if lastThread != target.thread { resetMessageHistory() }
        lastThread = target.thread
        startingUntil = nil
        status = ChatConnectionStatus(label: "Connected",
            detail: "Codex approvals and provider prompts appear in Console.", canSend: true, needsTerminal: true)
        observer.start { [weak self, weak observer] snapshot in
            guard let self, let observer, self.rollout === observer else { return }
            guard let snapshot else {
                self.reconnect()
                return
            }
            self.rolloutMessages = snapshot.messages
            self.publishMessages(snapshot.messages)
            var telemetry = snapshot.telemetry
            if telemetry.model == nil {
                telemetry.model = initialSettings.model
                telemetry.effort = initialSettings.effort
            }
            if self.sessionTelemetry != telemetry { self.sessionTelemetry = telemetry }
            if self.isWorking != snapshot.isWorking { self.isWorking = snapshot.isWorking }
            if !snapshot.isWorking, self.needsNativeInput { self.updateConsoleApproval(nil, threadID: target.thread) }
            if self.error != snapshot.error { self.error = snapshot.error }
        }
    }

    private func attach(target: ChatTarget, home: URL) async throws {
        let codexHome = URL(fileURLWithPath: target.codexHome, isDirectory: true)
        let rpc = ChatRPC(executable: try target.providerExecutable(environment: environment),
                          codexHome: codexHome, environment: environment, socket: target.socket,
                          managedProxy: try target.managedProxy(home: home, environment: environment))
        self.rpc = rpc
        self.target = target
        status = .connecting

        let newThread = lastThread != target.thread
        if newThread {
            resetMessageHistory()
            lastThread = target.thread
        }
        let previouslyLoaded = transcript.rows.count

        rpc.onEvent = { [weak self, weak rpc] message in
            guard let self, let rpc, self.rpc === rpc else { return }
            self.receive(message, target: target)
        }
        rpc.onClose = { [weak self, weak rpc] reason in
            guard let self, let rpc, self.rpc === rpc else { return }
            self.disconnect()
            self.status = ChatConnectionStatus(label: "Disconnected", detail: reason, needsTerminal: true)
        }

        try await rpc.connect()
        var capabilities: ChatObject = ["experimentalApi": true]
        if target.socket != nil { capabilities["requiredHumanApproval"] = true }
        let info = try await rpc.request("initialize", [
            "clientInfo": ["name": "multplx-macos", "title": "Multplx", "version": "1.0"],
            "capabilities": capabilities
        ])
        guard let actualHome = info["codexHome"] as? String,
              URL(fileURLWithPath: actualHome).resolvingSymlinksInPath().path == codexHome.resolvingSymlinksInPath().path
        else { throw ChatFailure.unavailable("The Codex server belongs to a different home.") }
        try rpc.notify("initialized")

        // Only attach to an already loaded thread. Never load a saved thread here,
        // because resume outside the managed launcher would bypass its session owner.
        var cursor: String?
        var loaded = false
        for _ in 0..<8 {
            var params: ChatObject = ["limit": 200]
            if let cursor { params["cursor"] = cursor }
            let page = try await rpc.request("thread/loaded/list", params)
            if (page["data"] as? [String])?.contains(target.thread) == true { loaded = true; break }
            cursor = page["nextCursor"] as? String
            if cursor == nil { break }
        }
        guard loaded else {
            throw ChatFailure.unavailable("The managed Codex thread is unavailable on the local daemon. Check the console for provider startup or compatibility issues.")
        }
        guard try await target.verified(in: home.appendingPathComponent("state"), environment: environment),
              ChatRuntime.target(home: home) == target, self.rpc === rpc, !Task.isCancelled
        else { throw ChatFailure.unavailable("The Codex session owner changed while connecting.") }

        let earlierSettings = settingsRevision
        let earlierName = nameRevision
        let earlierActivity = turnActivityRevision
        let resumed = try await rpc.request("thread/resume", ["threadId": target.thread, "excludeTurns": true])
        guard let thread = resumed["thread"] as? ChatObject, thread["id"] as? String == target.thread,
              target.cwd.map({ sameChatDirectory(thread["cwd"] as? String, $0) && sameChatDirectory(resumed["cwd"] as? String, $0) }) ?? true,
              self.rpc === rpc, !Task.isCancelled else {
            throw ChatFailure.unavailable("The Codex daemon did not subscribe to the expected conversation and workspace.")
        }
        if settingsRevision == earlierSettings {
            applyNativeSettings(model: resumed["model"] as? String ?? thread["model"] as? String,
                                effort: resumed["reasoningEffort"] as? String ?? thread["reasoningEffort"] as? String)
            slashModelProvider = resumed["modelProvider"] as? String
            slashPermissionState = CodexPermissionState(resumed)
            slashDisabledPlugins = Set(resumed["disabledPluginIds"] as? [String] ?? [])
        }
        if nameRevision == earlierName { conversationName = thread["name"] as? String }
        slashCwd = slashCwd ?? (resumed["cwd"] as? String ?? thread["cwd"] as? String)
        let userAgent = (info["userAgent"] as? String)?.split(separator: " ").first
        if let userAgent, userAgent.hasPrefix("multplx-macos/") {
            slashVersion = String(userAgent.dropFirst("multplx-macos/".count))
        } else {
            slashVersion = thread["cliVersion"] as? String
        }
        followNativeRollout(thread: thread, target: target)
        // A newer lifecycle notification can arrive in the same read as this response.
        if turnActivityRevision == earlierActivity { applyThreadStatus(thread["status"] as? ChatObject) }
        guard self.rpc === rpc else { return }
        startingUntil = nil
        status = .ready
        await loadHistory(rpc: rpc, target: target, previouslyLoaded: previouslyLoaded)
        await updateQueueCount(rpc: rpc, target: target)
    }

    private func followNativeRollout(thread: ChatObject, target: ChatTarget) {
        guard let path = thread["path"] as? String, path.hasPrefix("/") else { return }
        let url = URL(fileURLWithPath: path)
        guard ChatRuntime.reliableTranscript(url, target: target),
              let observer = try? ChatRolloutObserver(url: url, target: target, includeMessages: false) else { return }
        rollout = observer
        observer.start { [weak self, weak observer] snapshot in
            guard let self, let observer, self.rollout === observer, self.rpc != nil else { return }
            guard let snapshot else {
                observer.close()
                self.rollout = nil
                self.nativeRecordedMetadata = [:]
                return
            }
            self.nativeRecordedMetadata = snapshot.metadata
            self.transcript.enrich(snapshot.metadata)
            self.publishMessages(self.transcript.messages)
            if !self.nativeUsesRPCContext, snapshot.telemetry.model == self.sessionTelemetry.model {
                self.sessionTelemetry.applyUsage(used: snapshot.telemetry.contextUsed, limit: snapshot.telemetry.contextLimit,
                                                 total: snapshot.telemetry.totalTokens)
            }
        }
    }

    private func applyNativeSettings(model: String?, effort: String?) {
        // The resume response and its first usage notification can arrive in one
        // RPC read. The notification is handled before the response's await resumes.
        let firstUsage = slashModel == nil && status == .connecting && nativeUsesRPCContext ? sessionTelemetry : nil
        if slashModel != model, firstUsage == nil { nativeUsesRPCContext = false }
        if slashModel != model || slashEffort != effort { slashInventoryRevision += 1 }
        slashModel = model
        slashEffort = effort
        settingsRevision += 1
        sessionTelemetry.applySettings(model: model, effort: effort)
        if let firstUsage {
            sessionTelemetry.applyUsage(used: firstUsage.contextUsed, limit: firstUsage.contextLimit, total: firstUsage.totalTokens)
        }
    }

    private func nativeHistoryPage(rpc: ChatRPC, target: ChatTarget, kind: NativeHistoryKind,
                                   cursor: String? = nil) async throws -> NativeHistoryPage {
        var params: ChatObject = ["threadId": target.thread, "sortDirection": "desc"]
        if let cursor { params["cursor"] = cursor }
        let method: String
        switch kind {
        case .items:
            method = "thread/items/list"
            params["limit"] = Self.messagePageSize
        case .turns:
            method = "thread/turns/list"
            params["limit"] = 30
            params["itemsView"] = "full"
        }
        let response = try await rpc.request(method, params)
        let rows = (response["data"] as? [ChatObject] ?? []).reversed()
        let items: [ChatMessage]
        switch kind {
        case .items:
            items = ChatTranscript.itemRows(Array(rows))
        case .turns:
            items = rows.flatMap(ChatTranscript.turnRows)
        }
        return NativeHistoryPage(messages: items, nextCursor: response["nextCursor"] as? String)
    }

    private func installHistoryCursor(_ cursor: String?) {
        nativeHistoryCursor = cursor.flatMap { nativeHistoryCursors.insert($0).inserted ? $0 : nil }
    }

    private func loadHistory(rpc: ChatRPC, target: ChatTarget, previouslyLoaded: Int) async {
        do {
            // Whole turns carry lifecycle state and timing, and avoid splitting
            // work from its answer. Older servers may only offer item pages.
            var kind: NativeHistoryKind = .turns
            var page: NativeHistoryPage
            do {
                page = try await nativeHistoryPage(rpc: rpc, target: target, kind: kind)
            } catch {
                guard self.rpc === rpc else { return }
                kind = .items
                page = try await nativeHistoryPage(rpc: rpc, target: target, kind: kind)
            }
            guard self.rpc === rpc, !Task.isCancelled else { return }
            nativeHistoryKind = kind
            installHistoryCursor(page.nextCursor)
            while page.messages.isEmpty, transcript.messages.isEmpty, let cursor = nativeHistoryCursor {
                page = try await nativeHistoryPage(rpc: rpc, target: target, kind: kind, cursor: cursor)
                guard self.rpc === rpc, !Task.isCancelled else { return }
                installHistoryCursor(page.nextCursor)
            }
            transcript.mergeHistory(page.messages, discardUnmatchedPrefix: previouslyLoaded)
            transcript.enrich(nativeRecordedMetadata)
            if previouslyLoaded == 0 { firstVisibleMessageID = nil }
            publishMessages(transcript.messages)
        } catch {
            guard self.rpc === rpc else { return }
            // A new thread may have no persisted items until its first turn.
            publishMessages(transcript.messages)
        }
    }

    private func disconnect() {
        resetMCP()
        clearProviderActivity()
        replayConnection = UUID()
        codexUsageSession = UUID()
        let previous = rpc
        rpc = nil
        target = nil
        slashModel = nil
        slashModelProvider = nil
        slashEffort = nil
        slashSettingsAvailable = nil
        conversationName = nil
        slashPermissionState = nil
        slashCwd = nil
        slashVersion = nil
        slashDisabledPlugins = []
        slashInventoryRevision += 1
        settingsRevision = 0
        nameRevision = 0
        sessionTelemetry = ChatSessionTelemetry()
        nativeUsesRPCContext = false
        nativeRecordedMetadata = [:]
        nativeHistoryCursor = nil
        nativeHistoryCursors = []
        isLoadingEarlierMessages = false
        hasEarlierMessages = false
        previous?.onClose = nil
        previous?.close()
        rollout?.close()
        rollout = nil
        activeTurn = nil
        activeTurnModel = nil
        activeItemTimes = [:]
        completedTurn = nil
        isWorking = false
        needsNativeInput = false
        pendingPrompts = []
        queuedCount = 0
    }

    private func answer(_ prompt: ChatPrompt, result: ChatObject) {
        guard pendingPrompts.contains(where: { $0.token == prompt.token }), let rpc, let home,
              let target, ChatRuntime.target(home: home) == target,
              target.ownsLock(in: home.appendingPathComponent("state")) else { return }
        do {
            try rpc.reply(prompt.requestID, result: result)
            pendingPrompts.removeAll { $0.id == prompt.id }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func updateQueueCount(rpc: ChatRPC, target: ChatTarget) async {
        let result = try? await rpc.request("thread/queue/list", ["threadId": target.thread, "limit": 200])
        guard self.rpc === rpc, let rows = result?["data"] as? [ChatObject] else { return }
        queuedCount = rows.count
    }

    private func updateConsoleApproval(_ reason: String?, threadID: String) {
        needsNativeInput = reason != nil
        let method = "multplx/consoleApproval"
        if let reason {
            if pendingPrompts.contains(where: { $0.method == method && $0.detail == reason }) { return }
            pendingPrompts.removeAll { $0.method == method }
            if let prompt = ChatPrompt(method: method, id: threadID, params: ["reason": reason]) {
                pendingPrompts.append(prompt)
            }
        } else if pendingPrompts.contains(where: { $0.method == method }) {
            pendingPrompts.removeAll { $0.method == method }
        }
    }

    private func applyThreadStatus(_ current: ChatObject?) {
        guard let type = current?["type"] as? String else { return }
        turnActivityRevision += 1
        let flags = current?["activeFlags"] as? [String] ?? []
        isWorking = type == "active"
        needsNativeInput = isWorking && (flags.contains("waitingOnApproval") || flags.contains("waitingOnUserInput"))
        if type == "notLoaded" { reconnect() }
    }

    private func finishTurn(_ id: String) {
        turnActivityRevision += 1
        activeTurn = nil
        activeTurnModel = nil
        activeItemTimes = [:]
        if sessionTelemetry.model != slashModel {
            sessionTelemetry.applySettings(model: slashModel, effort: slashEffort)
            nativeUsesRPCContext = false
        }
        completedTurn = id
        isWorking = false
        needsNativeInput = false
        pendingPrompts = []
    }

    private func receive(_ message: ChatObject, target: ChatTarget) {
        guard let method = message["method"] as? String else { return }
        if ["skills/changed", "account/login/completed", "account/updated"].contains(method) {
            if method.hasPrefix("account/") { codexUsageSession = UUID() }
            slashInventoryRevision += 1
            return
        }
        guard let params = message["params"] as? ChatObject, params["threadId"] as? String == target.thread else { return }
        if let id = message["id"], let prompt = ChatPrompt(method: method, id: id, params: params) {
            pendingPrompts.removeAll { $0.id == prompt.id }
            pendingPrompts.append(prompt)
            return
        }
        switch method {
        case "mcpServer/startupStatus/updated", "mcpServer/oauthLogin/completed":
            receiveMCP(method, params)
        case "item/reasoning/summaryPartAdded":
            guard let index = params["summaryIndex"] as? Int, index > 0 else { return }
            var next = params
            next["delta"] = "\n\n"
            transcript.delta("item/reasoning/summaryTextDelta", params: next, turnID: params["turnId"] as? String ?? activeTurn,
                             model: nil, timestamp: nil)
        case "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/fileChange/outputDelta",
             "item/reasoning/summaryTextDelta", "item/plan/delta":
            guard let id = params["itemId"] as? String else { return }
            let metadata = nativeRecordedMetadata[id]
            transcript.delta(method, params: params, turnID: params["turnId"] as? String ?? activeTurn,
                             model: metadata?.model ?? activeModel(for: params), timestamp: activeItemTimes[id] ?? metadata?.timestamp)
            publishMessages(transcript.messages)
        case "item/started", "item/completed":
            guard let row = params["item"] as? ChatObject else { return }
            if method == "item/completed", row["type"] as? String == "contextCompaction" {
                invalidateNativeContext(for: params)
            }
            guard let id = row["id"] as? String else { return }
            if method == "item/started", row["type"] as? String == "agentMessage" || row["type"] as? String == "userMessage",
               let timestamp = ChatTranscript.itemTimestamp(row) ?? ChatTranscript.itemTimestamp(params) {
                activeItemTimes[id] = timestamp
            }
            transcript.item(row, turnID: params["turnId"] as? String ?? activeTurn, envelope: params,
                            started: method == "item/started", model: activeModel(for: params),
                            metadata: nativeRecordedMetadata[id], timestamp: activeItemTimes[id])
            if method == "item/completed" { activeItemTimes.removeValue(forKey: id) }
            publishMessages(transcript.messages)
        case "turn/started":
            guard let turn = params["turn"] as? ChatObject, let id = turn["id"] as? String,
                  id != completedTurn else { return }
            turnActivityRevision += 1
            activeTurn = id
            if let work = ChatTurnActivity.codex(turn, status: .running) { transcript.lifecycle(work) }
            activeTurnModel = slashModel
            activeItemTimes = [:]
            isWorking = true
            error = nil
        case "turn/completed":
            guard let turn = params["turn"] as? ChatObject, let id = turn["id"] as? String,
                  activeTurn == nil || activeTurn == id else { return }
            for row in turn["items"] as? [ChatObject] ?? [] {
                transcript.item(row, turnID: id, envelope: row, model: activeTurnModel)
            }
            if let work = ChatTurnActivity.codex(turn, status: .completed) { transcript.lifecycle(work) }
            publishMessages(transcript.messages)
            finishTurn(id)
            if let failure = turn["error"] as? ChatObject { error = failure["message"] as? String }
        case "thread/status/changed":
            applyThreadStatus(params["status"] as? ChatObject)
        case "thread/name/updated":
            conversationName = params["threadName"] as? String
            nameRevision += 1
        case "thread/compacted":
            invalidateNativeContext(for: params)
        case "thread/settings/updated":
            if let settings = params["threadSettings"] as? ChatObject, let model = settings["model"] as? String {
                applyNativeSettings(model: model, effort: settings["effort"] as? String)
                let modelProvider = settings["modelProvider"] as? String ?? slashModelProvider
                let cwd = settings["cwd"] as? String ?? slashCwd
                let permissions = CodexPermissionState(settings)
                let plugins = Set(settings["disabledPluginIds"] as? [String] ?? Array(slashDisabledPlugins))
                if modelProvider != slashModelProvider || cwd != slashCwd || permissions != slashPermissionState
                    || plugins != slashDisabledPlugins {
                    slashInventoryRevision += 1
                }
                slashModelProvider = modelProvider
                slashCwd = cwd
                slashPermissionState = permissions
                slashDisabledPlugins = plugins
            }
        case "thread/tokenUsage/updated":
            guard let usage = params["tokenUsage"] as? ChatObject,
                  activeTurn == nil || params["turnId"] as? String == activeTurn,
                  activeTurnModel == nil || activeTurnModel == sessionTelemetry.model else { return }
            let last = usage["last"] as? ChatObject
            let total = usage["total"] as? ChatObject
            nativeUsesRPCContext = true
            sessionTelemetry.applyUsage(used: ChatSessionTelemetry.tokenCount(last?["totalTokens"]),
                                        limit: ChatSessionTelemetry.tokenCount(usage["modelContextWindow"], positive: true),
                                        total: ChatSessionTelemetry.tokenCount(total?["totalTokens"]))
        case "model/rerouted":
            guard let activeTurn, params["turnId"] as? String == activeTurn,
                  let model = params["toModel"] as? String else { return }
            activeTurnModel = model
            sessionTelemetry.applySettings(model: model, effort: nil)
            nativeUsesRPCContext = false
        case "thread/queue/changed":
            if let rpc {
                Task { await updateQueueCount(rpc: rpc, target: target) }
            }
        case "serverRequest/resolved":
            guard let id = params["requestId"] else { return }
            let key = id is String ? "s:\(id)" : "n:\(id)"
            pendingPrompts.removeAll { $0.id == key }
        case "error":
            guard params["willRetry"] as? Bool != true else { return }
            if let id = params["turnId"] as? String {
                guard activeTurn == nil || activeTurn == id else { return }
                transcript.lifecycle(.begin(id, at: nil, status: .failed))
                publishMessages(transcript.messages)
                finishTurn(id)
            }
            error = (params["error"] as? ChatObject)?["message"] as? String
        default: break
        }
    }

    private func activeModel(for params: ChatObject) -> String? {
        guard let activeTurn,
              (params["turnId"] as? String).map({ $0 == activeTurn }) ?? true else { return nil }
        return activeTurnModel
    }

    private func invalidateNativeContext(for params: ChatObject) {
        guard activeTurn == nil || (params["turnId"] as? String).map({ $0 == activeTurn }) ?? true else { return }
        sessionTelemetry.contextUsed = nil
        nativeUsesRPCContext = true
    }
}

extension ChatController {
    var canReloadMCP: Bool {
        guard primaryProvider == .codex, status.canSend, rpc != nil, let target,
              MCPLiveSnapshot.supportsThreadScope(slashVersion) else { return false }
        let defaultHome = environment["HOME"].map { $0 + "/.codex" } ?? NSHomeDirectory() + "/.codex"
        return sameChatDirectory(environment["CODEX_HOME"] ?? defaultHome, target.codexHome)
    }

    private func resetMCP() {
        mcpRequest = UUID()
        mcpUpdates?.cancel()
        mcpUpdates = nil
        mcpPiSession = nil
        canReloadPiMCP = false
        liveMCP = MCPLiveSnapshot()
    }

    func refreshMCP(home: URL, reload: Bool = false,
                    piAdd: [String: String]? = nil, piRemove: [String: String]? = nil) async {
        guard let current = self.home, sameChatDirectory(home.path, current.path) else { return }
        let request = UUID()
        mcpRequest = request
        var snapshot: MCPLiveSnapshot
        do {
            switch primaryProvider {
            case .codex:
                guard let rpc, let target, status.canSend,
                      MCPLiveSnapshot.supportsThreadScope(slashVersion) else {
                    liveMCP = MCPLiveSnapshot(detail: "Live MCP status requires a recent Codex app server. Reopen Codex to load changes.")
                    return
                }
                let scope = NativeCodexScope(rpc: rpc, target: target, home: current)
                _ = try await verifiedCodexThread(scope)
                guard mcpRequest == request else { return }
                var message = ""
                if !canReloadMCP {
                    message = " This conversation uses a different Codex home. Changes here apply to new launches."
                } else if reload {
                    // Codex queues the refresh for loaded threads. No turn,
                    // approval or terminal input is required.
                    do {
                        _ = try await rpc.request("config/mcpServer/reload")
                        message = " Codex accepted the reload request."
                    } catch {
                        message = " Reload unconfirmed. Check Codex or reopen it to apply changes."
                    }
                }
                snapshot = try await MCPLiveSnapshot.codex(thread: target.thread) { params in
                    try await self.verifySlashThread(scope)
                    guard self.mcpRequest == request else { throw CancellationError() }
                    return try await rpc.request("mcpServerStatus/list", params)
                }
                try await verifySlashThread(scope)
                snapshot.matchesProfile = canReloadMCP
                snapshot.detail += message
            case .pi:
                guard let session = try await ProviderNativeSession.connect(provider: .pi, home: current, environment: environment) else {
                    throw ChatFailure.unavailable("Pi native controls unavailable.")
                }
                guard mcpRequest == request else { return }
                let (inventory, canRegister) = try await session.mcpInventory(add: piAdd, remove: piRemove)
                guard mcpRequest == request else { return }
                snapshot = inventory
                mcpPiSession = session
                canReloadPiMCP = canRegister
                if canRegister, let name = piAdd?["name"], !inventory.servers.contains(where: { $0.name == name }) {
                    // Registration is synchronous but Pi starts the server in
                    // the background. Take one follow-up snapshot without
                    // repeating the mutation or replacing a pending notice.
                    mcpUpdates?.cancel()
                    mcpUpdates = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard self?.mcpRequest == request, session.isCurrent,
                              let (updated, _) = try? await session.mcpInventory(add: nil, remove: nil),
                              self?.mcpRequest == request, updated.servers.contains(where: { $0.name == name }) else { return }
                        self?.liveMCP = updated
                    }
                }
            case .claude, .cursor:
                snapshot = MCPLiveSnapshot(detail: "This console session does not report live connections. Check /mcp there or reopen it to load changes.")
            case nil:
                snapshot = MCPLiveSnapshot(detail: "No verified primary session. New sessions load saved servers.")
            }
        } catch {
            guard mcpRequest == request else { return }
            canReloadPiMCP = false
            snapshot = MCPLiveSnapshot(detail: "Could not verify live MCP status. Refresh or reopen the session to check changes.")
        }
        guard mcpRequest == request, !Task.isCancelled else { return }
        liveMCP = snapshot
    }

    // receive() already checks the RPC identity and thread. Coalesce startup
    // notifications before reading the new tool catalog, with no polling.
    private func receiveMCP(_ method: String, _ params: ChatObject) {
        guard let home, status.canSend, MCPLiveSnapshot.supportsThreadScope(slashVersion),
              params["environmentId"] == nil || params["environmentId"] is NSNull,
              let server = MCPLiveServer.codex(params, startup: true) else { return }
        if method == "mcpServer/startupStatus/updated" {
            liveMCP.matchesProfile = canReloadMCP
            liveMCP.servers.removeAll { $0.name == server.name }
            liveMCP.servers.append(server)
            liveMCP.servers.sort { $0.name < $1.name }
            guard server.status == "connected" else { return }
        }
        let observed = mcpRequest
        mcpUpdates?.cancel()
        mcpUpdates = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, self.mcpRequest == observed else { return }
            await self.refreshMCP(home: home)
        }
    }
}
