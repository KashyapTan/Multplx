import Foundation
import Observation

/// A host-issued batch contains only unresolved assignments. Chat text is
/// never a source of choices, recipients, identifiers or authority.
struct NativeModelRequest: Codable, Hashable, Identifiable, Sendable {
    struct Item: Codable, Hashable, Identifiable, Sendable {
        let id, name, role, reason: String
        var suggested: [String]?
        var projectName, suggestedEffort: String?
        enum CodingKeys: String, CodingKey {
            case id = "task_id", name, role, reason, suggested
            case projectName = "project_name", suggestedEffort = "suggested_effort"
        }

        func initialChoice(for option: Option) -> ModelResponse.Choice {
            let effort = suggestedEffort.flatMap { option.efforts.contains($0) ? $0 : nil }
            return .init(taskID: id, optionID: option.id, effort: effort)
        }
    }

    struct Option: Codable, Hashable, Identifiable, Sendable {
        let id, provider, model: String
        let efforts: [String]
        var controls: [ModelControl]?
    }

    let id, revision: String
    let target: NativeTarget
    let items: [Item]
    let options: [Option]

    var isWellFormed: Bool {
        !id.isEmpty && !revision.isEmpty && !items.isEmpty &&
            Set(items.map(\.id)).count == items.count && Set(options.map(\.id)).count == options.count &&
            items.allSatisfy { !$0.id.isEmpty && !$0.name.isEmpty } &&
            options.allSatisfy { !$0.id.isEmpty && !$0.provider.isEmpty && !$0.model.isEmpty &&
                Set($0.efforts).count == $0.efforts.count }
    }

    // Keep duplicate names distinguishable after a selection replaces the
    // role subtitle. Ordinals describe the displayed rows, never routing.
    func title(for item: Item) -> String {
        let matches = items.filter { $0.name == item.name }
        guard matches.count > 1 else { return item.name }
        let projects = Set(matches.compactMap(\.projectName).filter { !$0.isEmpty })
        var label = item.name
        if projects.count > 1, let project = item.projectName, !project.isEmpty {
            label = project + " · " + label
        }
        guard projects.count != matches.count,
              let index = matches.firstIndex(where: { $0.id == item.id }) else { return label }
        return "\(index + 1) · \(label)"
    }

    var title: String { items.count == 1 ? "Choose a model" : "Choose models for \(items.count) tasks" }
}

/// Pin account identity without retaining sign-in links, credentials or
/// changing usage counters. Only a validated masked projection is displayed.
struct ModelReview: Identifiable, Equatable {
    private struct Account: Equatable {
        let binding, source, version, label: String?
        let state: String
    }

    let request: NativeModelRequest
    let sender: String
    private let accounts: [String: Account]
    var id: NativeModelRequest { request }

    init?(_ request: NativeModelRequest, in snapshot: NativeHostSnapshot?) {
        guard let snapshot, request.target.ownerID == snapshot.ownerID,
              snapshot.modelRequests.filter({ $0.id == request.id }) == [request],
              let agent = snapshot.agents.first(where: { $0.target == request.target }), !agent.archived else { return nil }
        self.request = request
        sender = agent.name
        let providers = Set(request.options.map(\.provider))
        accounts = snapshot.providers.filter { providers.contains($0.id) }.reduce(into: [:]) { labels, info in
            labels[info.id] = Account(binding: info.account, source: info.authSource, version: info.version,
                                      label: ProviderAccount.maskedLabel(info.accountDisplay, provider: info.id),
                                      state: info.state)
        }
    }

    func detail(_ option: NativeModelRequest.Option) -> String {
        let provider = option.provider.capitalized
        guard let label = accounts[option.provider]?.label else { return provider }
        return provider + " · " + label
    }

    func matches(for item: NativeModelRequest.Item, search: String) -> [NativeModelRequest.Option] {
        let suggested = Set(item.suggested ?? [])
        let words = search.lowercased().split { !$0.isLetter && !$0.isNumber }
        let matches = request.options.filter { option in
            let line = (option.model + " " + detail(option)).lowercased()
            return words.allSatisfy { line.contains($0) }
        }
        return matches.filter { suggested.contains($0.id) } + matches.filter { !suggested.contains($0.id) }
    }
}

struct ModelResponse: Encodable, Sendable {
    struct Choice: Encodable, Equatable, Sendable {
        let taskID, optionID: String
        var effort: String?
        var options: [String: String]?

        mutating func setOption(_ id: String, _ value: String?) {
            var selection = options ?? [:]
            selection[id] = value
            options = selection.isEmpty ? nil : selection
        }
    }
    let target: NativeTarget
    let requestID, revision: String
    let cancel: Bool
    let choices: [Choice]

    init?(_ request: NativeModelRequest, choices: [Choice], cancel: Bool) {
        guard request.isWellFormed else { return nil }
        if cancel {
            guard choices.isEmpty else { return nil }
        } else {
            guard choices.count == request.items.count, Set(choices.map(\.taskID)) == Set(request.items.map(\.id)),
                  choices.allSatisfy({ choice in
                      guard let option = request.options.first(where: { $0.id == choice.optionID }) else { return false }
                      return ModelControl.supports(choice.options, controls: option.controls) &&
                          (choice.effort.map(option.efforts.contains) ?? true)
                  }) else { return nil }
        }
        self.choices = choices
        self.cancel = cancel
        target = request.target
        requestID = request.id
        revision = request.revision
    }
}

/// One in-flight action across the home dock, conversation and Inbox. A
/// fresh snapshot is required before a lost receipt can be retried.
@MainActor @Observable final class ModelDecisionState {
    private weak var host: NativeHostStore?
    private(set) var sending = Set<NativeModelRequest>()
    private(set) var unconfirmed = Set<NativeModelRequest>()

    func bind(_ host: NativeHostStore) {
        self.host = host
        host.addObserver { [weak self] snapshot in
            self?.unconfirmed.formIntersection(snapshot.modelRequests)
        }
    }

    func isCurrent(_ review: ModelReview) -> Bool {
        host?.isReady == true && ModelReview(review.request, in: host?.snapshot) == review
    }

    func reconcile(_ review: ModelReview) async {
        await host?.refresh()
        if isCurrent(review) { unconfirmed.remove(review.request) }
    }

    func send(_ review: ModelReview, choices: [ModelResponse.Choice], cancel: Bool) async -> Bool {
        let request = review.request
        guard let host, isCurrent(review), !unconfirmed.contains(request),
              let response = ModelResponse(request, choices: choices, cancel: cancel),
              sending.insert(request).inserted else { return false }
        defer { sending.remove(request) }
        do {
            let receipt: NativeReceipt = try await host.request("choose_models", response)
            if receipt.status == "saved", host.isReady,
               host.snapshot?.modelRequests.contains(where: { $0.id == request.id }) == false { return true }
        } catch {
            // Never relay provider diagnostics or raw transport text into the decision.
            await host.refresh()
        }
        if host.snapshot?.modelRequests.contains(request) == true { unconfirmed.insert(request) }
        return false
    }
}
