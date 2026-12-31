import SwiftUI

/// Read on demand. No launch, capacity adjustment or local fallback on open.
struct ConcurrencyLimit: Decodable, Sendable, Equatable {
    let limit: UInt
    let active: Int

    var valid: Bool { limit > 0 && active >= 0 }

    enum Input: Equatable {
        case value(UInt), invalid, overflow

        init(_ draft: String) {
            let digits = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else {
                self = .invalid
                return
            }
            guard let number = UInt(digits) else { self = .overflow; return }
            self = number > 0 ? .value(number) : .invalid
        }
    }

    private struct Reply: Decodable, Sendable { let value: ConcurrencyLimit }
    private struct Request: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            let kind: String
            var expected: UInt?
            var limit: UInt?
        }
        let target: NativeTarget
        let action: Action
    }

    @MainActor static func load(_ host: NativeHostStore, target: NativeTarget) async throws -> Self {
        guard await host.readySnapshot(for: target)?.main?.target == target else { throw NativeHostError.stale }
        let request = Request(target: target, action: .init(kind: "concurrency"))
        let result: Reply = try await host.request("settings", request)
        guard result.value.valid, host.snapshot?.main?.target == target else { throw NativeHostError.stale }
        return result.value
    }

    @MainActor func save(_ proposed: UInt, host: NativeHostStore, target: NativeTarget) async throws -> Self {
        guard valid, proposed > 0, proposed != limit,
              await host.readySnapshot(for: target)?.main?.target == target else { throw NativeHostError.stale }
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
    @Environment(\.settingsPageActive) private var active
    @State private var reviewed: ConcurrencyLimit?
    @State private var target: NativeTarget?
    @State private var draft = ""
    @State private var busy = false
    @State private var issue: String?

    private static let help = "How many background agents can work at once. Extra work waits for a free spot. The main orchestrator stays available separately."

    private var edited: Bool {
        guard let reviewed else { return false }
        return draft != String(reviewed.limit)
    }

    private var proposed: UInt? {
        guard let reviewed, case let .value(value) = ConcurrencyLimit.Input(draft),
              value != reviewed.limit else { return nil }
        return value
    }

    private var hint: String? {
        guard host.hasLiveSnapshot else { return "Reconnect to check the saved number." }
        if let issue { return issue }
        guard let reviewed, edited else { return nil }
        switch ConcurrencyLimit.Input(draft) {
        case .invalid: return "Enter a whole number greater than zero."
        case .overflow: return "This number is too large for this Mac. Enter a smaller number."
        case .value(let value) where value != reviewed.limit: return "Saved value \(reviewed.limit)"
        default: return nil
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 1) {
                    Text("Concurrent agents").fixedSize(horizontal: false, vertical: true)
                    AstraInfoButton("About concurrent agents", detail: Self.help)
                }
                if let hint {
                    Text(verbatim: hint).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings-concurrency-detail")
                }
            }
            Spacer(minLength: 0)
            AstraRefreshIndicator(refreshing: busy, label: "Checking concurrent agents")
            if issue != nil {
                AstraIconButton("Check again", icon: "retry") { Task { await check() } }
                    .accessibilityIdentifier("settings-reload-concurrency")
                    .disabled(!host.hasLiveSnapshot || busy)
            } else if proposed != nil {
                Button("Save", action: submit)
                    .accessibilityIdentifier("settings-save-concurrency")
                    .disabled(!host.hasLiveSnapshot || busy)
            }
            TextField("Concurrent agents", text: $draft, prompt: Text("—"))
                .textFieldStyle(.plain).astraKeyboardFocus().multilineTextAlignment(.trailing).monospacedDigit()
                .onSubmit { submit() }
                .disabled(!host.hasLiveSnapshot || busy || reviewed == nil)
                .padding(.horizontal, 10).frame(width: 102, height: 36)
                .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(AstraStyle.line))
                .accessibilityLabel("Concurrent agents")
                .accessibilityHint(Text(verbatim: hint ?? Self.help))
                .accessibilityIdentifier("settings-concurrency")
        }
        .padding(.vertical, 6)
        .frame(minHeight: SettingsLayout.rowHeight)
        .settingsTarget("preferences.concurrent")
        .task(id: active && host.hasLiveSnapshot) {
            guard active, host.hasLiveSnapshot, !edited else { return }
            await check()
        }
    }

    private func submit() {
        guard !busy, issue == nil, let proposed else { return }
        Task { await check(save: proposed) }
    }

    /// A failed or stale write always requires another explicit save. A read
    /// refreshes the reviewed value and keeps a differing proposal editable.
    private func check(save value: UInt? = nil) async {
        guard !busy, value == nil || (value == proposed && issue == nil) else { return }
        busy = true
        defer { busy = false }
        let retainEdit = edited && value == nil
        do {
            let result: ConcurrencyLimit
            if let value {
                guard let target, let reviewed else { throw NativeHostError.stale }
                result = try await reviewed.save(value, host: host, target: target)
            } else {
                guard let target = host.snapshot?.main?.target else { throw NativeHostError.disconnected }
                result = try await ConcurrencyLimit.load(host, target: target)
                self.target = target
            }
            reviewed = result
            if !retainEdit || ConcurrencyLimit.Input(draft) == .value(result.limit) {
                draft = String(result.limit)
            }
            issue = nil
        } catch {
            if value == nil {
                issue = "Couldn’t read the saved number. Check again."
            } else if MutationOutcome.afterDispatch(error) == .failed {
                issue = "Couldn’t save. Check the current number and retry."
            } else {
                issue = "Change unconfirmed. Check the saved number before retrying."
            }
        }
    }
}
