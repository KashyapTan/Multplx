import SwiftUI

/// A review is transient and bound to both the host target and the exact
/// conversation. Replacing a worker or switching accounts invalidates consent.
struct CursorWorkspaceReview: Equatable {
    struct Binding: Equatable {
        let main, chat: NativeTarget
        let account, version: String
    }

    private struct Action: Encodable, Sendable {
        let kind: String
        let provider = "cursor"
        let conversationID: String
        var token: String?
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let action: Action
    }

    private struct Destination: Decodable, Sendable, Equatable {
        let path, account, token: String
        let scratch: Bool
    }

    let binding: Binding
    private let destination: Destination
    var path: String { destination.path }
    var scratch: Bool { destination.scratch }

    static func binding(in snapshot: NativeHostSnapshot?, for chat: NativeTarget) -> Binding? {
        guard let snapshot, let main = snapshot.main?.target,
              snapshot.agents.contains(where: { !$0.archived && $0.provider == "cursor" && $0.target == chat }),
              let info = snapshot.providers.first(where: { $0.id == "cursor" }),
              info.accountSource == .cli, ProviderAccount(info).status == .connected,
              let account = info.account, let version = info.version else { return nil }
        return Binding(main: main, chat: chat, account: account, version: version)
    }

    @MainActor static func inspect(host: NativeHostStore, chat: NativeTarget) async throws -> Self {
        struct Reply: Decodable, Sendable { let value: Destination }
        guard host.isReady, let context = binding(in: host.snapshot, for: chat) else { throw NativeHostError.stale }
        let request = Request(target: context.main, action: .init(kind: "review_workspace", conversationID: chat.conversationID))
        let reply: Reply = try await host.request("settings", request)
        let path = reply.value.path
        guard host.isReady, context == binding(in: host.snapshot, for: chat),
              reply.value.account == context.account, !reply.value.token.isEmpty,
              path.hasPrefix("/"), path != "/", path.rangeOfCharacter(from: .controlCharacters) == nil,
              !path.contains("/../"), !path.hasSuffix("/..") else { throw NativeHostError.stale }
        return Self(binding: context, destination: reply.value)
    }

    @MainActor func approve(host: NativeHostStore) async throws {
        guard host.isReady, Self.binding(in: host.snapshot, for: binding.chat) == binding else {
            throw NativeHostError.stale
        }
        let request = Request(target: binding.main, action: .init(kind: "trust_workspace",
                              conversationID: binding.chat.conversationID, token: destination.token))
        let receipt: NativeReceipt = try await host.request("settings", request)
        guard receipt.status == "saved", host.isReady, Self.binding(in: host.snapshot, for: binding.chat) == binding else {
            throw NativeHostError(code: "unconfirmed", message: "Workspace trust is unconfirmed. Review the current conversation before retrying.")
        }
    }
}

struct CursorTrustView: View {
    let host: NativeHostStore
    let selected: NativeTarget?
    @State private var chosen: String?
    @State private var review: CursorWorkspaceReview?
    @State private var working = false
    @State private var notice: String?

    private var chats: [NativeAgent] {
        host.snapshot?.agents.filter { $0.provider == "cursor" && !$0.archived } ?? []
    }

    private var target: NativeTarget? {
        let agents = chats
        return agents.first(where: { $0.id == chosen })?.target ??
            agents.first(where: { $0.target == selected })?.target ??
            agents.first(where: { $0.paused })?.target ?? agents.first?.target
    }

    var body: some View {
        if let target {
            AstraDisclosure("Workspace trust") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Conversation")
                        AstraPicker("Conversation", selection: Binding(get: { target.conversationID }, set: { chosen = $0 }),
                                    options: chats.map { AstraChoice($0.id, $0.name + ($0.paused ? " · Paused" : "")) })
                            .disabled(working)
                            .accessibilityIdentifier("cursor-trust-conversation")
                    }
                    if let review, review.binding == CursorWorkspaceReview.binding(in: host.snapshot, for: target) {
                        Text(review.scratch ? "Multplx working folder" : "Project folder").fontWeight(.medium)
                        HStack {
                            Text(verbatim: review.path).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            WorkspacePathButton(path: review.path, actionLabel: "Copy Cursor workspace path")
                        }
                        Text("Cursor saves trust across accounts for this folder, its subfolders and possibly folders with similar paths. Disconnecting Multplx leaves this trust in place. Ask Cursor support or your administrator about removing it. This approval does not send messages or approve tool actions.")
                        Text("You can also copy this exact path, navigate to that folder in your terminal and run cursor-agent interactively to review its prompt. Avoid granting trust to a parent folder.")
                            .foregroundStyle(AstraStyle.muted)
                        HStack {
                            Button("Trust this folder") { approve(review) }
                                .accessibilityIdentifier("cursor-trust-approve")
                            Button("Cancel") { self.review = nil }
                        }
                        .disabled(working || !host.hasLiveSnapshot)
                    } else {
                        Button("Review folder…") { inspect(target) }
                            .disabled(working || !host.hasLiveSnapshot)
                            .accessibilityIdentifier("cursor-trust-review")
                    }
                    if working { ProgressView().controlSize(.small) }
                    if let notice { Text(verbatim: notice).textSelection(.enabled) }
                }
                .font(.astra(.callout))
                .onChange(of: target) { _, _ in review = nil; notice = nil }
            }
            .accessibilityIdentifier("cursor-workspace-trust")
        }
    }

    private func inspect(_ chat: NativeTarget) {
        guard !working else { return }
        working = true
        notice = nil
        Task {
            defer { working = false }
            do {
                guard let reviewed = CursorWorkspaceReview.binding(in: host.snapshot, for: chat),
                      let current = await host.readySnapshot(for: chat),
                      reviewed == CursorWorkspaceReview.binding(in: current, for: chat), chat == target else {
                    throw NativeHostError.stale
                }
                let result = try await CursorWorkspaceReview.inspect(host: host, chat: chat)
                if chat == target { review = result }
            } catch {
                notice = (error as? NativeHostError)?.message ?? "Couldn’t check the folder. Review the connection and retry."
            }
        }
    }

    private func approve(_ reviewed: CursorWorkspaceReview) {
        guard !working, reviewed == review, reviewed.binding.chat == target else { return }
        working = true
        review = nil
        Task {
            defer { working = false }
            do {
                guard await host.readySnapshot(for: reviewed.binding.chat) != nil,
                      reviewed.binding.chat == target else { throw NativeHostError.stale }
                try await reviewed.approve(host: host)
                notice = "Approved for the next turn. Resume saved messages in the conversation when ready."
            } catch {
                notice = (error as? NativeHostError)?.message ?? "Trust couldn’t be confirmed. Review the folder again."
            }
        }
    }
}
