import Foundation
import CryptoKit

/// IDs select controls. Category and group labels are for presentation only.
struct ModelControl: Codable, Hashable, Identifiable, Sendable {
    let id, name: String
    var category, current: String?
    let values: [String]
    var groups: [String: [String]]?

    func title(_ value: String) -> String {
        ((groups?[value] ?? []) + [value]).joined(separator: " › ")
    }

    var defaultLabel: String {
        if let current, values.contains(current) { return "Provider default (\(title(current)))" }
        return "Provider default"
    }

    static func supports(_ options: [String: String]?, controls: [Self]?) -> Bool {
        (options ?? [:]).allSatisfy { id, value in
            let matches = (controls ?? []).filter { $0.id == id }
            return matches.count == 1 && matches.first?.values.contains(value) == true
        }
    }
}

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
    var options: [String: String]?
    var binding: String?

    // Only the native account/team comparison token travels with role defaults.
    static func binding(for provider: NativeProviderInfo?) -> String? {
        guard let account = provider?.account, account.hasPrefix("cli:") else { return nil }
        return SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func changedAccount(_ provider: NativeProviderInfo?) -> Bool {
        binding != nil && binding != Self.binding(for: provider)
    }

    mutating func setOption(_ id: String, _ value: String?) {
        var selection = options ?? [:]
        selection[id] = value
        options = selection.isEmpty ? nil : selection
    }

    func supportsOptions(in provider: NativeProviderInfo) -> Bool {
        ModelControl.supports(options, controls: provider.controls[model])
    }

    var description: String {
        var parts = [harness.displayName, model]
        if effort != "default" { parts.append(Self.effortName(effort)) }
        return parts.joined(separator: " · ")
    }

    static func effortName(_ effort: String) -> String {
        effort == "xhigh" ? "Extra high" : effort.capitalized
    }

    /// Order only the options advertised by this model. Keep the wire values
    /// and the provider's ordering for all other efforts.
    static func orderedEfforts(_ values: [String], providerID: String) -> [String] {
        var seen: Set<String> = ["default"]
        var levels = values.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard providerID == ChatHarness.codex.rawValue,
              let index = levels.firstIndex(of: "persistent") else { return levels }
        let persistent = levels.remove(at: index)
        let position = levels.firstIndex(of: "ultra").map { $0 + 1 } ?? levels.endIndex
        levels.insert(persistent, at: position)
        return levels
    }

    func efforts(in provider: NativeProviderInfo) -> [String] {
        guard provider.id == harness.rawValue else { return [] }
        return Self.orderedEfforts(provider.efforts[model] ?? [], providerID: provider.id)
    }

    func allowed(in provider: NativeProviderInfo, role: ModelRole) -> Bool {
        provider.id == harness.rawValue && provider.models(for: role.assignmentRole).contains(model)
            && supportsOptions(in: provider) && (role != .current || options == nil)
            && (effort == "default" || (role != .current && efforts(in: provider).contains(effort)))
    }
}

extension NativeProviderInfo {
    /// Healthy account reads update counters and timestamps while a picker
    /// is open. Keep every authority and capability field in the comparison,
    /// including future additions, and never normalize a usage restriction.
    func matchesModelReview(_ other: Self) -> Bool {
        var candidate = other
        candidate.verifiedAtMs = verifiedAtMs
        if usage?.allowed != false, other.usage?.allowed != false,
           usage?.details?.restriction == nil, other.usage?.details?.restriction == nil {
            candidate.usage = usage
        }
        return candidate == self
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
                  host.snapshot?.providers.first(where: { $0.id == provider.id })?.matchesModelReview(provider) == true
            else { throw NativeHostError.stale }
        }
        let unconfirmed = NativeHostError(code: "unconfirmed",
            message: "The model change couldn’t be confirmed. Check the current selection before trying again.")
        if role == .current {
            guard let choice, main.queue.isEmpty, target.turnID == nil,
                  main.provider == choice.harness.rawValue || target.sessionID == nil else { throw NativeHostError.stale }
            let receipt: NativeReceipt = try await host.request("set_model",
                Selection(target: target, provider: choice.harness.rawValue, model: choice.model))
            guard receipt.status == "saved", host.isReady, let confirmed = host.snapshot?.main,
                  confirmed.target.homeID == target.homeID, confirmed.target.ownerID == target.ownerID,
                  confirmed.target.conversationID == target.conversationID,
                  confirmed.provider == choice.harness.rawValue, confirmed.requestedModel == choice.model
            else { throw unconfirmed }
            return self
        }
        var next = self
        var reviewed = choice
        reviewed?.binding = ModelChoice.binding(for: provider)
        next[role] = reviewed
        let request = Request(target: target, action: .init(kind: "save_models", defaults: next, expected: self))
        let receipt: NativeReceipt = try await host.request("settings", request)
        guard receipt.status == "saved", (try? await Self.load(host: host, target: target)) == next else { throw unconfirmed }
        if let reviewed {
            guard let provider, let current = host.snapshot?.providers.first(where: { $0.id == provider.id }),
                  provider.matchesModelReview(current), reviewed.allowed(in: current, role: role) else { throw unconfirmed }
        }
        return next
    }
}
