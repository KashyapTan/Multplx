import CryptoKit
import Darwin
import Foundation

/// The Pi extension runs inside the current TUI. A receipt identifies its private
/// socket but never grants permission to connect to a different process or session.
@MainActor
struct ProviderNativeSession {
    struct Receipt: Decodable, Equatable {
        let schema: String
        let pid: UInt32
        let home: String
        let sessionID: String
        let token: UUID
        let socketPath: String
        var supportsSend: Bool? = nil

        func matches(home: URL, pid: UInt32) -> Bool {
            schema == "mx-pi-native-control.v1" && self.pid == pid && pid > 1
                && self.home == home.path && UUID(uuidString: sessionID) != nil
                && socketPath.range(of: #"^/tmp/mxpi-[a-zA-Z0-9]{6}/s$"#, options: .regularExpression) != nil
        }

        var hasPrivateSocket: Bool {
            let directory = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
            var info = stat()
            guard lstat(directory, &info) == 0, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { return false }
            return lstat(socketPath, &info) == 0 && info.st_uid == getuid() && info.st_mode & S_IFMT == S_IFSOCK
        }
    }

    private struct Snapshot: Decodable {
        struct Option: Decodable {
            let id: String
            let title: String
            let detail: String?
        }

        struct Command: Decodable {
            let name: String
            let detail: String?

            var suggestion: SlashSuggestion? {
                guard let invocation = try? SlashInvocation("/" + name), invocation.name == name else { return nil }
                return SlashSuggestion(name: name, detail: detail)
            }
        }

        let sessionID: String
        let model: String?
        let effort: String?
        let models: [Option]?
        let efforts: [String]?
        let commands: [Command]?
        let mcpTools: [String: [String]]?
        let profileDigest: String?
        let canRegister: Bool?
        let accepted: Bool?
        let transcriptPath: String?
        let leafID: String?
        let submitted: String?
        let contextWindow: Int?
    }

    private struct Response: Decodable {
        let result: Snapshot?
        let error: String?
    }

    private let receipt: Receipt
    private let home: URL
    private let environment: [String: String]
    private var registration: (add: [String: String]?, remove: [String: String]?)?

    static func connect(provider: ChatHarness, home: URL, environment: [String: String]) async throws -> Self? {
        guard provider == .pi else { return nil }
        let home = try ChatRuntime.canonicalSlashHome(home)
        guard let receipt = readReceipt(home: home), receipt.hasPrivateSocket else { return nil }
        let session = Self(receipt: receipt, home: home, environment: environment)
        try await session.verify()
        return session
    }

    var agentBinding: AgentPrimaryBinding {
        AgentPrimaryBinding(provider: .pi, session: receipt.sessionID, generation: receipt.token.uuidString,
                            supportsSend: receipt.supportsSend == true)
    }

    func send(_ text: String, to destination: AgentPrimaryBinding) async throws {
        guard destination == agentBinding, destination.supportsSend, !SlashInvocation.isCommand(text) else {
            throw ChatFailure.unavailable("The Pi session changed. Reopen the conversation.")
        }
        let activity = try await request("activity")
        let requestID = UUID().uuidString.lowercased()
        _ = try await request("send", expected: activity, text: text, requestID: requestID)
    }

    func activity() async throws -> (source: ProviderActivitySource?, telemetry: ChatSessionTelemetry) {
        let snapshot = try await request("activity")
        let telemetry = ChatSessionTelemetry(model: snapshot.model, effort: snapshot.effort,
                                             contextLimit: ChatSessionTelemetry.tokenCount(snapshot.contextWindow, positive: true))
        guard let path = snapshot.transcriptPath, path.hasPrefix("/"), let leaf = snapshot.leafID else { return (nil, telemetry) }
        return (ProviderActivitySource(provider: .pi, session: receipt.sessionID, url: URL(fileURLWithPath: path),
                                       generation: receipt.token.uuidString, leaf: leaf), telemetry)
    }

    func capabilities() async throws -> NativeSlashCapabilities {
        let snapshot = try await request("capabilities")
        var commands = (snapshot.commands ?? []).compactMap(\.suggestion)
        if snapshot.models?.isEmpty == false { commands.insert(SlashSuggestion(name: "model", detail: "Choose the current Pi model"), at: 0) }
        if snapshot.efforts?.isEmpty == false {
            commands.insert(SlashSuggestion(name: "thinking", detail: "Set the current Pi thinking level"), at: 0)
            commands.insert(SlashSuggestion(name: "effort", detail: "Set the current Pi thinking level"), at: 0)
        }
        var names: Set<String> = []
        return NativeSlashCapabilities(sessionID: receipt.sessionID, version: nil,
                                       commands: commands.filter { names.insert($0.name).inserted })
    }

    func execute(_ invocation: SlashInvocation) async throws -> SlashResult? {
        guard invocation.arguments.isEmpty, ["model", "thinking", "effort"].contains(invocation.name) else {
            return nil
        }
        let snapshot = try await request("capabilities")
        let isModel = invocation.name == "model"
        let method = isModel ? "model" : "effort"
        let title = isModel ? "Pi model" : "Pi thinking level"
        let options = isModel ? (snapshot.models ?? []).map {
            NativeSettingOption(id: $0.id, title: $0.title, detail: $0.detail ?? "", isSelected: $0.id == snapshot.model)
        } : (snapshot.efforts ?? []).map { NativeSettingOption(id: $0, title: $0, isSelected: $0 == snapshot.effort) }
        guard !options.isEmpty else { return nil }
        return .setting(NativeSettingRequest(title: title, sections: [NativeSettingSection(id: method, options: options)]) { id in
            guard options.contains(where: { $0.id == id }) else {
                throw ChatFailure.unavailable("That option is no longer available in Pi.")
            }
            _ = try await request(method, option: id, expected: snapshot)
        })
    }

    var isCurrent: Bool { Self.readReceipt(home: home) == receipt && receipt.hasPrivateSocket }

    func mcpInventory(add: [String: String]?, remove: [String: String]?) async throws -> (MCPLiveSnapshot, Bool) {
        // Scope the registration to this one request. Neither browsing the
        // inventory nor subsequent session controls should replay an edit.
        var query = self
        query.registration = (add, remove)
        let response = try await query.request("mcp")
        guard let tools = response.mcpTools else {
            throw ChatFailure.unavailable("Pi did not provide an MCP inventory.")
        }
        var inventory = MCPLiveSnapshot.pi(tools)
        let defaultProfile = (environment["HOME"] ?? NSHomeDirectory()) + "/.pi/agent"
        let path = URL(fileURLWithPath: environment["PI_CODING_AGENT_DIR"] ?? defaultProfile)
            .appendingPathComponent("mcp.json").path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        inventory.matchesProfile = response.profileDigest == digest
        if !inventory.matchesProfile {
            inventory.detail = "The Pi session uses a different or unverified profile. New sessions load saved changes."
        } else if add != nil || remove != nil {
            if response.accepted == true {
                inventory.detail = "Pi accepted the registration change. Refresh to check advertised tools."
            } else {
                inventory.detail = "Change saved. Run /reload in Pi when idle to update this session."
            }
        }
        return (inventory, inventory.matchesProfile && response.canRegister == true)
    }

    private static func readReceipt(home: URL) -> Receipt? {
        let state = home.appendingPathComponent("state")
        guard let lock = ChatRuntime.readRegular(state.appendingPathComponent(".lock"), limit: 32),
              let pid = UInt32(String(decoding: lock, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
              let data = ChatRuntime.readRegular(state.appendingPathComponent(".pi-native-control.\(pid).json"), limit: 8_192),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.matches(home: home, pid: pid)
        else { return nil }
        return receipt
    }

    private func verify() async throws {
        let primary = try await ChatRuntime.primary(home: home, environment: environment)
        guard primary.identityVerified, primary.provider == ChatHarness.pi.rawValue,
              Self.readReceipt(home: home) == receipt, receipt.hasPrivateSocket else {
            throw ChatFailure.unavailable("The Pi session changed. Reopen its controls.")
        }
        try Task.checkCancellation()
    }

    private func request(_ method: String, option: String? = nil, expected: Snapshot? = nil,
                         text: String? = nil, requestID: String? = nil) async throws -> Snapshot {
        try await verify()
        var payload: ChatObject = ["token": receipt.token.uuidString.lowercased(), "sessionID": receipt.sessionID, "method": method]
        if method == "mcp", let registration {
            payload["add"] = registration.add
            payload["remove"] = registration.remove
        }
        payload["id"] = option
        payload["expectedModel"] = expected?.model
        payload["expectedEffort"] = expected?.effort
        if let text, let requestID {
            payload["text"] = text
            payload["requestID"] = requestID
            payload["leafID"] = expected?.leafID
        }
        let unconfirmed = ChatFailure.managedDeliveryUnconfirmed("Pi did not confirm this message. Check the conversation before retrying.")
        let data: Data
        do {
            data = try await ChatRuntime.command(URL(fileURLWithPath: "/usr/bin/nc"), ["-U", receipt.socketPath],
                                                 environment: environment, input: JSONSerialization.data(withJSONObject: payload) + Data([10]))
        } catch {
            if requestID != nil { throw unconfirmed }
            let detail = method == "capabilities" ? "Reconnect to Pi and reopen its controls."
                : "Check the current Pi settings and reopen the picker before retrying."
            throw ChatFailure.unavailable("Pi did not respond. \(detail)")
        }
        guard data.count <= 4 * 1024 * 1024, let response = try? JSONDecoder().decode(Response.self, from: data) else {
            if requestID != nil { throw unconfirmed }
            throw ChatFailure.unavailable("Pi returned an invalid native control response.")
        }
        if let error = response.error { throw ChatFailure.unavailable(error) }
        if let requestID {
            guard let result = response.result, result.sessionID == receipt.sessionID,
                  result.submitted == requestID else { throw unconfirmed }
            do { try await verify() } catch { throw unconfirmed }
            return result
        }
        guard let snapshot = response.result, snapshot.sessionID == receipt.sessionID,
              option == nil || (method == "model" ? snapshot.model : snapshot.effort) == option else {
            throw ChatFailure.unavailable("Pi did not confirm the current session or selection.")
        }
        try await verify()
        return snapshot
    }
}
