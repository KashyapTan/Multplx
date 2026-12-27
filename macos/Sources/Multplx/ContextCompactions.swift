import Foundation
import Observation

/// Home and conversation popovers share the same reservation. Once the host
/// projects its request ID, only the provider's status describes the outcome.
@Observable @MainActor final class ContextCompactions {
    private enum Request {
        case sending
        case saved
        case unconfirmed
        case rejected(String)

        var message: String {
            switch self {
            case .sending: "Requesting compaction…"
            case .saved, .unconfirmed: "Compaction is unconfirmed. Check the connection and review activity."
            case .rejected(let reason): reason
            }
        }
    }

    private var requests: [NativeTarget: (id: String, previous: String?, state: Request)] = [:]

    func reconcile(_ snapshot: NativeHostSnapshot, verified: Set<String> = []) {
        guard !requests.isEmpty else { return }
        for (target, request) in requests {
            guard let agent = snapshot.settingsAgent(target), agent.compaction?.id == request.previous else {
                requests[target] = nil
                continue
            }
            // Only a read started after transport loss may clear the fence.
            // A known receipt or an in-flight write never takes this path.
            if case .unconfirmed = request.state, verified.contains(request.id) {
                requests[target]?.state = .rejected("No compaction was recorded. Try again.")
            }
        }
    }

    func message(for agent: NativeAgent) -> String? {
        requests[agent.target]?.state.message ?? agent.compaction?.message
    }

    private func eligible(_ reviewed: NativeAgent, in host: NativeHostStore) -> Bool {
        guard host.hasLiveSnapshot, let snapshot = host.snapshot,
              let live = snapshot.settingsAgent(reviewed.target), live.provider == reviewed.provider,
              live.canCompact, !live.archived, live.target.sessionID?.isEmpty == false,
              live.compaction == reviewed.compaction, live.compaction?.status != "running",
              live.questionAccountMatches != false else { return false }
        return ProviderAccount(snapshot.providers.first { $0.id == live.provider }).status == .connected
    }

    func canStart(_ agent: NativeAgent, in host: NativeHostStore) -> Bool {
        if let request = requests[agent.target]?.state {
            guard case .rejected = request else { return false }
        }
        return eligible(agent, in: host)
    }

    @discardableResult
    func start(_ agent: NativeAgent, in host: NativeHostStore) -> Task<Void, Never>? {
        guard canStart(agent, in: host) else { return nil }
        let target = agent.target
        let id = UUID().uuidString
        requests[target] = (id, agent.compaction?.id, .sending)
        return Task {
            do {
                guard await host.readySnapshot(for: target) != nil, requests[target]?.id == id,
                      eligible(agent, in: host) else {
                    throw NativeHostError.stale
                }
                // A saved receipt only confirms intake. Never infer a smaller
                // token count, a completed operation or a new conversation.
                let _: NativeReceipt = try await host.request("compact", NativeTargetPayload(target: target), id: id)
                if requests[target]?.id == id { requests[target]?.state = .saved }
            } catch {
                guard requests[target]?.id == id else { return }
                let code = (error as? NativeHostError)?.code
                if code == "timeout" || code == "disconnected" || code == "invalid_frame" || code == "uncertain" {
                    requests[target]?.state = .unconfirmed
                    host.verifyAfterLoss(id)
                } else {
                    requests[target]?.state = .rejected(error.localizedDescription)
                }
            }
        }
    }
}
