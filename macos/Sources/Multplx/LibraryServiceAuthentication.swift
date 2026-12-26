import AppKit
import SwiftUI

// Only the one-time browser URL comes up the private pipe. The host owns
// the loopback callback, PKCE verifier, code exchange and session credential.
struct LibraryServiceAuthentication: View {
    let workspace: Workspace
    let item: LibraryItem
    let model: LibraryModel

    let protection: LibraryDraftProtection
    @State private var waiting = false
    @State private var message: String?
    @State private var review: Result?
    @State private var attempt: String?
    @State private var clientID = ""
    @State private var operation = UUID()

    struct Request: Encodable, Sendable {
        let target: NativeTarget
        let action: Action
        struct Action: Encodable, Sendable {
            let kind = "library_auth"
            let id, revision: String
            let step: Step
        }
        struct Step: Encodable, Sendable {
            let action: String
            var attempt, clientID: String?
        }
    }

    private struct Reply: Decodable, Sendable { let value: Result }
    struct Result: Decodable, Sendable {
        let status: String
        let attempt, message, resource, issuer, url: String?
        let scopes: [String]?
        let registration, revoked: Bool?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let review {
                consent(review)
            } else if protection.authenticating {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(waiting ? "Finish signing in with your browser." : "Contacting the service…")
                    if attempt != nil { Button("Skip") { cancel() } }
                }
            } else if item.serviceAuth == "connected" {
                HStack {
                    AstraLabel("Signed in for this session", icon: "credentials")
                    Button("Disconnect") { start("disconnect") }
                }
            } else {
                HStack {
                    Button(message == nil ? (item.serviceAuth == "required" ? "Reconnect" : "Sign in") : "Retry") {
                        start("review")
                    }
                    ToolEndpoint(address: item.detail)
                }
            }
            if let message { Text(verbatim: message).textSelection(.enabled) }
        }
        .font(.astra(.callout))
        .onDisappear { cancel() }
        .onChange(of: item.revision) { _, _ in cancel() }
    }

    @ViewBuilder private func consent(_ details: Result) -> some View {
        if let resource = details.resource, let issuer = details.issuer, let scopes = details.scopes {
            Text("Service · \(resource)").textSelection(.enabled)
            Text("Sign in with \(issuer)").textSelection(.enabled)
            Text(scopes.isEmpty ? "Review the service’s default permissions in your browser."
                 : "Requested permissions · " + scopes.joined(separator: ", ")).textSelection(.enabled)
            Text("Access ends when the host stops or the token expires (within 24 hours). The host can run in the background.")
            if details.registration == true {
                Text("Leave blank to register a new public desktop client.")
            } else {
                Text("Use a public desktop client registered for the local callback.")
            }
            HStack {
                TextField("Public client ID", text: Binding(get: { clientID }, set: { value in
                    clientID = value
                    protection.hasClientID = !value.isEmpty
                })).textFieldStyle(.roundedBorder)
                AstraInfoButton("Local callback URL") {
                    Text(verbatim: "http://127.0.0.1:<port>/callback").textSelection(.enabled)
                }
            }
            Text("Never enter a token or client secret.").foregroundStyle(AstraStyle.muted)
            HStack {
                Button("Continue in browser") { start("authorize") }
                    .disabled(details.registration != true && clientID.isEmpty)
                Button("Skip") { cancel() }
            }
        }
    }

    private func send(_ step: Request.Step, target: NativeTarget) async throws -> Result {
        try await Self.exchange(step, host: workspace.host, target: target, id: item.id, revision: item.revision)
    }

    static func exchange(_ step: Request.Step, host: NativeHostStore, target: NativeTarget,
                         id: String, revision: String) async throws -> Result {
        guard await host.readySnapshot(for: target) != nil, ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        let action = Request.Action(id: id, revision: revision, step: step)
        let reply: Reply = try await host.request("settings", Request(target: target, action: action))
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        return reply.value
    }

    static func refresh(_ result: Result, name: String, model: LibraryModel, host: NativeHostStore) async {
        let notice = result.revoked == false
            ? "Disconnected \(name) here. Remove remaining permission in the service’s account settings."
            : nil
        model.notifyChange(host)
        await model.scan(host: host, project: model.projectID, serviceNotice: notice)
    }

    private func cancel() {
        operation = UUID()
        protection.authenticating = false
        waiting = false
        review = nil
        clientID = ""
        protection.hasClientID = false
        guard let id = attempt, let target = ExtensionSettings.current(workspace.host) else { return }
        attempt = nil
        Task { _ = try? await send(.init(action: "cancel", attempt: id), target: target) }
    }

    private func start(_ action: String) {
        guard !protection.authenticating, let target = model.target, model.displaysLive(workspace.host) else { return }
        let generation = UUID()
        operation = generation
        protection.authenticating = true
        waiting = false
        message = nil
        review = nil
        let step = Request.Step(action: action, attempt: attempt, clientID: clientID.isEmpty ? nil : clientID)
        clientID = ""
        protection.hasClientID = false
        Task {
            defer { if generation == operation { protection.authenticating = false } }
            do {
                var result = try await send(step, target: target)
                while generation == operation {
                    if let id = result.attempt { attempt = id }
                    switch result.status {
                    case "review":
                        review = result
                        return
                    case "busy", "browser":
                        if let raw = result.url {
                            guard let url = URL(string: raw), url.scheme == "https",
                                  url.user == nil, url.password == nil, NSWorkspace.shared.open(url) else {
                                cancel()
                                message = "Couldn’t open the browser. Try again."
                                return
                            }
                            waiting = true
                        }
                        try await Task.sleep(for: .milliseconds(750))
                        guard generation == operation, let attempt else { return }
                        result = try await send(.init(action: "poll", attempt: attempt), target: target)
                    case "ready":
                        // Only accept the staged grant for this visible attempt.
                        // Once submitted, completion replaces the Skip action.
                        guard let id = attempt else { return }
                        attempt = nil
                        waiting = false
                        result = try await send(.init(action: "confirm", attempt: id), target: target)
                    case "connected", "disconnected":
                        attempt = nil
                        await Self.refresh(result, name: item.name, model: model, host: workspace.host)
                        return
                    default:
                        attempt = nil
                        message = result.message ?? "Sign-in ended. Try again."
                        return
                    }
                }
            } catch {
                guard generation == operation else { return }
                cancel()
                message = ExtensionSettings.message(error, writing: false)
            }
        }
    }
}
