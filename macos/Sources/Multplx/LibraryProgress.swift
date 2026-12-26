import Foundation
import SwiftUI

/// Progress reads are small even when the directory spans many frames.
struct LibraryProgress: Decodable, Sendable {
    let nativeDiscovery: [String: String]
    let nativeRevision: String

    enum CodingKeys: String, CodingKey {
        case nativeDiscovery = "native_discovery", nativeRevision = "native_revision"
    }

    @MainActor static func read(host: NativeHostStore, target: NativeTarget) async throws -> Self {
        struct Request: Encodable, Sendable {
            let target: NativeTarget
            let action = ["kind": "native_progress"]
        }
        struct Reply: Decodable, Sendable { let value: LibraryProgress }
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        let reply: Reply = try await host.request("settings", Request(target: target))
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        return reply.value
    }

    static func label(_ status: String) -> String {
        switch status {
        case "discovering": "Discovering…"
        case "slow": "Slow · Still checking"
        case "available": "Available"
        case "connected": "Connected"
        case "partial": "Some tools unavailable"
        case "needs_authentication", "auth_required": "Sign-in required"
        case "temporarily_unavailable": "Temporarily unavailable"
        case "failed": "Discovery failed"
        default: "Not verified"
        }
    }
}

/// Only host-reported access counts. Display names never establish identity.
struct LibraryAccess: View {
    let effective: [String: [String]]
    let agents: [NativeAgent]
    var liveChats: [String]?

    nonisolated static func reason(_ status: String) -> String {
        switch status {
        case "available": "Available through provider"
        case "assigned": "Assigned for future turns"
        case "excluded": "Excluded"
        case "disabled": "Disabled"
        case "needs_assignment": "Needs assignment"
        case "restricted": "Restricted by provider or permissions"
        case "unknown": "Access unverified"
        case "limited": "Only selected tools assigned"
        case "ambiguous": "Conflicting provider names"
        case "configured": "Configured · Connection unverified"
        case "failed": "Connection failed"
        default: LibraryProgress.label(status)
        }
    }

    var body: some View {
        let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        VStack(alignment: .leading, spacing: 5) {
            if effective.values.allSatisfy(\.isEmpty) {
                Text("No matching active chats reported.")
            }
            ForEach(effective.keys.sorted(), id: \.self) { status in
                let ids = effective[status] ?? []
                if !ids.isEmpty {
                    Text(Self.reason(status)).fontWeight(.medium)
                    ForEach(ids, id: \.self) { id in
                        if let agent = byID[id] {
                            let live = liveChats?.contains(id) == true ? " · Connected this turn" : ""
                            Text("\(agent.name) · \(LibraryAudience.label(agent.provider)) · \(LibraryAudience.label(agent.role))\(live)")
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Chat no longer listed")
                        }
                    }
                }
            }
        }.font(.astra(.callout))
    }
}
