import SwiftUI

/// Read on demand. No launch, capacity adjustment or local fallback on open.
struct ConcurrencyLimit: Decodable, Sendable, Equatable {
    let limit, active, min, max: Int

    var valid: Bool { min >= 1 && min <= limit && limit <= max && max <= 20 && active >= 0 }

    private struct Reply: Decodable, Sendable { let value: ConcurrencyLimit }
    private struct Request: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind: String
            var expected: Int?
            var limit: Int?
        }
        let target: NativeTarget
        let action: Action
    }

    @MainActor static func load(_ host: NativeHostStore, target: NativeTarget) async throws -> Self {
        let request = Request(target: target, action: .init(kind: "concurrency"))
        let result: Reply = try await host.request("settings", request)
        guard result.value.valid, host.snapshot?.main?.target == target else { throw NativeHostError.stale }
        return result.value
    }

    @MainActor func save(_ proposed: Int, host: NativeHostStore, target: NativeTarget) async throws -> Self {
        guard valid, (min...max).contains(proposed), proposed != limit,
              host.isReady, host.snapshot?.main?.target == target else { throw NativeHostError.stale }
        let action = Request.Action(kind: "save_concurrency", expected: limit, limit: proposed)
        let result: NativeReceipt = try await host.request("settings", Request(target: target, action: action))
        guard result.status == "saved", let confirmed = try? await Self.load(host, target: target),
              confirmed.limit == proposed else {
            throw NativeHostError(code: "unconfirmed", message: "Check the saved limit before trying again.")
        }
        return confirmed
    }
}

struct ConcurrencySettings: View {
    let host: NativeHostStore
    @State private var reviewed: ConcurrencyLimit?
    @State private var target: NativeTarget?
    @State private var proposed = 0
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        AstraSettingRow(title: "Simultaneous turns", detail: detail, icon: "workflow") {
            if busy {
                ProgressView().controlSize(.small)
            } else if let reviewed, issue == nil {
                HStack {
                    Stepper(value: $proposed, in: reviewed.min...reviewed.max) {
                        Text(proposed.formatted()).monospacedDigit()
                    }
                    .accessibilityLabel("Simultaneous turns")
                    .accessibilityValue(proposed.formatted())
                    .accessibilityIdentifier("settings-concurrency")
                    if reviewed.limit != proposed {
                        Button("Save") { Task { await check(save: true) } }
                            .accessibilityIdentifier("settings-save-concurrency")
                    }
                }.disabled(!host.isReady)
            } else {
                AstraIconButton("Check again", icon: "retry") { Task { await check() } }.disabled(!host.isReady)
            }
        }
        .task { await check() }
    }

    private var detail: String {
        if busy, reviewed?.limit != proposed, reviewed != nil, issue == nil { return "Saving limit of \(proposed)…" }
        if let issue { return issue }
        guard let reviewed else { return "Checking the workspace limit…" }
        let allocation = proposed == 1 ? "Chat and agents take turns." : "One slot stays open for Chat."
        if proposed < reviewed.limit { return "Running turns continue. \(allocation)" }
        if proposed > reviewed.limit { return "More turns may increase usage. Provider limits still apply." }
        return "\(reviewed.active) active at last check · \(allocation)"
    }

    private func check(save: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result: ConcurrencyLimit
            if save {
                guard let target, let reviewed else { throw NativeHostError.stale }
                result = try await reviewed.save(proposed, host: host, target: target)
            } else {
                guard let target = host.snapshot?.main?.target else { throw NativeHostError.disconnected }
                result = try await ConcurrencyLimit.load(host, target: target)
                self.target = target
            }
            reviewed = result
            proposed = result.limit
            issue = nil
        } catch {
            if !save {
                issue = "Couldn’t read the workspace limit."
            } else if MutationOutcome.afterDispatch(error) == .failed {
                issue = "Couldn’t apply this limit. Check the current value and try again."
            } else {
                issue = "Change unconfirmed. Check the limit before trying again."
            }
        }
    }
}
