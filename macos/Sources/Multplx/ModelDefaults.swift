import Foundation

enum ModelRole: String, CaseIterable, Identifiable {
    case current, primary, worker, researcher

    var id: Self { self }

    var assignmentRole: String {
        switch self {
        case .current, .primary: "orchestrator"
        case .worker: "implementer"
        case .researcher: "researcher"
        }
    }

    var title: String {
        switch self {
        case .current: "Current chat"
        case .primary: "Orchestrator"
        case .worker: "Workers"
        case .researcher: "Researchers"
        }
    }

    var detail: String {
        switch self {
        case .current: "Next turn in this conversation"
        case .primary: "New conversations in Chat"
        case .worker: "New agent assignments"
        case .researcher: "Research-only tasks"
        }
    }

    var automatic: String {
        switch self {
        case .current: "Choose model"
        case .primary: "Automatic"
        case .worker: "Workspace default"
        case .researcher: "Same as workers"
        }
    }
}

struct ModelChoice: Codable, Equatable, Sendable {
    let harness: ChatHarness
    var model: String
    var effort = "default"

    var description: String {
        var parts = [harness.displayName, model]
        if effort != "default" { parts.append(Self.effortName(effort)) }
        return parts.joined(separator: " · ")
    }

    static func effortName(_ effort: String) -> String {
        effort == "xhigh" ? "Extra high" : effort.capitalized
    }

    func efforts(in provider: NativeProviderInfo) -> [String] {
        let available = provider.efforts[model] ?? []
        return ["off", "none", "minimal", "low", "medium", "high", "xhigh", "max"].filter(available.contains)
    }

    func allowed(in provider: NativeProviderInfo, role: ModelRole) -> Bool {
        provider.id == harness.rawValue && provider.models(for: role.assignmentRole).contains(model)
            && (effort == "default" || (role != .current && efforts(in: provider).contains(effort)))
    }
}

struct ModelDefaults: Codable, Equatable, Sendable {
    var primary: ModelChoice?
    var worker: ModelChoice?
    var researcher: ModelChoice?

    subscript(role: ModelRole) -> ModelChoice? {
        get {
            switch role {
            case .current: nil
            case .primary: primary
            case .worker: worker
            case .researcher: researcher
            }
        }
        set {
            switch role {
            case .current: break
            case .primary: primary = newValue
            case .worker: worker = newValue
            case .researcher: researcher = newValue
            }
        }
    }

    private struct Request: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind: String
            var defaults: ModelDefaults?
            var expected: ModelDefaults?
        }
        let target: NativeTarget
        let action: Action
    }
    private struct Reply: Decodable, Sendable { let value: ModelDefaults }
    private struct Selection: Encodable, Sendable {
        let target: NativeTarget
        let provider: String
        let model: String
    }

    @MainActor static func load(host: NativeHostStore, target: NativeTarget) async throws -> Self {
        let reply: Reply = try await host.request("settings", Request(target: target, action: .init(kind: "models")))
        guard host.snapshot?.main?.target == target else { throw NativeHostError.stale }
        return reply.value
    }

    @MainActor func saving(_ choice: ModelChoice?, for role: ModelRole, host: NativeHostStore,
                           target: NativeTarget, provider: NativeProviderInfo?) async throws -> Self {
        guard host.isReady, let main = host.snapshot?.main, main.target == target else { throw NativeHostError.stale }
        if let choice {
            guard let provider, choice.allowed(in: provider, role: role),
                  host.snapshot?.providers.first(where: { $0.id == provider.id }) == provider
            else { throw NativeHostError.stale }
        }
        let unconfirmed = NativeHostError(code: "unconfirmed",
            message: "The model change couldn’t be confirmed. Check the current selection before trying again.")
        if role == .current {
            guard let choice, main.queue.isEmpty, target.turnID == nil,
                  main.provider == choice.harness.rawValue || target.sessionID == nil else { throw NativeHostError.stale }
            let receipt: NativeReceipt = try await host.request("set_model",
                Selection(target: target, provider: choice.harness.rawValue, model: choice.model))
            guard receipt.status == "saved", let confirmed = host.snapshot?.main,
                  confirmed.target.conversationID == target.conversationID,
                  confirmed.provider == choice.harness.rawValue, confirmed.requestedModel == choice.model
            else { throw unconfirmed }
            return self
        }
        var next = self
        next[role] = choice
        let request = Request(target: target, action: .init(kind: "save_models", defaults: next, expected: self))
        let receipt: NativeReceipt = try await host.request("settings", request)
        guard receipt.status == "saved", try await Self.load(host: host, target: target) == next else { throw unconfirmed }
        return next
    }
}
