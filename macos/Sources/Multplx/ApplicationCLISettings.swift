import HostBridge
import SwiftUI

struct ApplicationCLISettings: View {
    let host: NativeHostStore
    @Environment(\.settingsPageActive) private var active
    @State private var code = ""
    @State private var status = ""
    @State private var session: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session == nil {
                Text("Run mx app session and enter its one-time code. Pair only with a command you started. Keep this pane open for up to five minutes.")
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                HStack {
                    SecureField("One-time code", text: $code)
                        .astraField()
                        .accessibilityIdentifier("settings-cli-code")
                    Button("Connect") { start() }
                        .disabled(!ApplicationCLIConnection.valid(code) || !host.hasLiveSnapshot || host.snapshot?.readOnly != false)
                        .accessibilityIdentifier("settings-cli-connect")
                }
            } else {
                Button("Disconnect") { stop() }.accessibilityIdentifier("settings-cli-disconnect")
            }
            if !status.isEmpty { Text(status).font(.astra(.callout)) }
        }
        .onDisappear { stop() }
        .onChange(of: active) { _, active in if !active { stop() } }
    }

    private func stop() {
        session?.cancel()
        session = nil
        code = ""
        status = ""
    }

    private func start() {
        guard active, session == nil, let target = host.snapshot?.main?.target,
              let connection = try? ApplicationCLIConnection(code: code) else { return }
        code = ""
        status = "Connecting to mx…"
        session = Task { @MainActor in
            var paired = false
            let expires = ContinuousClock.now + .seconds(300)
            let timer = Task {
                try await Task.sleep(until: expires, clock: .continuous)
                connection.cancel()
            }
            defer { timer.cancel() }
            do {
                try await withTaskCancellationHandler {
                    guard let snapshot = await host.readySnapshot(for: target), !snapshot.readOnly,
                          ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
                    try await connection.open()
                    guard await host.readySnapshot(for: target) != nil,
                          ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
                    paired = true
                    status = "Connected to mx for up to five minutes. Review each change in Inbox."
                    while true {
                        let input = try await connection.request()
                        try Task.checkCancellation()
                        guard ContinuousClock.now < expires else { break }
                        let response = try await ApplicationCLIBridge.respond(input, host: host, target: target)
                        try await connection.respond(response)
                    }
                } onCancel: { connection.cancel() }
            } catch ApplicationCLIConnection.Failure.closed where paired {
                // One-shot requests and an interactive EOF close the session.
            } catch {
                guard !Task.isCancelled else { return }
                status = paired ? "Connection ended. Check pending changes before retrying."
                                : "Couldn’t verify this command. Run mx app again for a new code."
                session = nil
                return
            }
            guard !Task.isCancelled else { return }
            status = "Disconnected from mx."
            session = nil
        }
    }
}

/// Never accept a host operation, identity, approval or target from the CLI.
/// Untrusted input can only occupy the inner request of an external action.
enum ApplicationCLIBridge {
    struct Payload: Encodable, Sendable {
        struct Action: Encodable, Sendable {
            struct External: Encodable, Sendable {
                let action = "external"
                let request: ApplicationValues
            }
            let kind = "application"
            let request: External
        }
        let target: NativeTarget
        let action: Action
    }

    struct Result: Decodable, Sendable {
        let type: String
        let value: ApplicationValue?
        let status, message: String?

        func projected() throws -> ApplicationValue {
            if type == "settings", let value { return value }
            guard type == "receipt", status == "saved", let message else { throw NativeHostError.invalidFrame }
            return .object(["status": .string("pending"), "message": .string(message)])
        }
    }

    static func payload(_ input: Data, target: NativeTarget) throws -> Payload {
        guard input.count <= 32 * 1024 else { throw NativeHostError.tooLarge }
        let fields = try JSONDecoder().decode(ApplicationValues.self, from: input)
        guard case .string(let action) = fields["action"],
              ["discover", "read", "inspect", "validate", "preview", "invoke", "set", "reset", "undo"].contains(action)
        else { throw ApplicationCLIConnection.Failure.invalid }
        return Payload(target: target, action: .init(request: .init(request: fields)))
    }

    @MainActor static func respond(_ input: Data, host: NativeHostStore, target: NativeTarget) async throws -> Data {
        guard let snapshot = await host.readySnapshot(for: target), !snapshot.readOnly,
              ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        let request = try payload(input, target: target)
        let value: ApplicationValue
        do {
            let result: Result = try await host.request("settings", request)
            value = try result.projected()
        } catch let error as NativeHostError where error.code == "invalid_state" {
            value = .object(["error": .string(error.message)])
        } catch let error as NativeHostError {
            let input = request.action.request.request
            guard case .string(let action) = input["action"], case .string(let operation) = input["operation"],
                  HostOperation.isApplicationInspection(action: action, operation: operation) else { throw error }
            // Complete this turn in the paired stream. A late host reply is
            // bound to its original request ID and cannot answer another turn.
            switch error.code {
            case "inspection_timeout", "timeout":
                value = .object(["error": .string("Inspection timed out. Try again later.")])
            case "busy", "overloaded":
                value = .object(["error": .string("Inspection is busy. Try again shortly.")])
            default: throw error
            }
        }
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        return try JSONEncoder().encode(value)
    }
}
