import CryptoKit
import Foundation
import Security

public enum BridgeFailure: LocalizedError, Sendable {
    case signature, location, identity, unavailable, interrupted, invalid, busy, permission, shutdown, timeout

    case exited(Int32, Bool)

    public var errorDescription: String? {
        switch self {
        case .exited: "The background workspace stopped. Check delivery before trying again."
        case .timeout: "This operation took too long. Check activity before trying again."
        case .signature: "Background work needs a verified, team-signed Multplx installation."
        case .location: "To enable background work, install Multplx in Applications and reopen it."
        case .identity: "The background service does not match this installation or user session."
        case .unavailable: "Background work is unavailable. Check the service in Settings."
        case .interrupted: "Lost contact with the host. Check activity before sending again."
        case .invalid: "The host returned an incompatible message. Reconnect to check activity."
        case .busy: "The service is busy or still running. Check activity before switching modes."
        case .permission: "Allow Multplx in Login Items & Extensions, then retry the connection."
        case .shutdown: "The host has not confirmed shutdown. Keep Multplx open and check activity."
        }
    }
}

struct ServiceIdentity: Sendable {
    static let production = "com.kashyaptan.multplx"
    static let development = production + ".dev"
    let appID: String
    let fingerprint: String
    let appRequirement: String
    let serviceRequirement: String
    let executable: URL
    let home: URL
    let bundleURL: URL

    var label: String { appID + ".service" }

    static func accepts(_ connection: NSXPCConnection) -> Bool {
        var audit = auditinfo_addr()
        return geteuid() != 0 && connection.effectiveUserIdentifier == geteuid()
            && getaudit_addr(&audit, Int32(MemoryLayout<auditinfo_addr>.size)) == 0
            && audit.ai_asid > 0 && connection.auditSessionIdentifier == audit.ai_asid
    }

    // Match the exact on-demand job sealed by this application. A missing
    // service registration is different from a missing or altered plist.
    static func validAgent(_ plist: URL, label: String) -> Bool {
        guard let data = try? Data(contentsOf: plist), data.count <= 16_384,
              let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              Set(job.keys) == ["Label", "BundleProgram", "MachServices", "LimitLoadToSessionType"],
              job["Label"] as? String == label,
              job["BundleProgram"] as? String == "Contents/MacOS/MultplxService",
              job["LimitLoadToSessionType"] as? String == "Aqua",
              let services = job["MachServices"] as? [String: Any], services.count == 1,
              let enabled = services[label] as? NSNumber
        else { return false }
        return CFGetTypeID(enabled) == CFBooleanGetTypeID() && enabled.boolValue
    }

    // Run independently in both executables. Never take the bundle or the home from IPC.
    static func load(service: Bool) throws -> Self {
        let mainURL = Bundle.main.bundleURL
        let url = service && mainURL.pathExtension != "app"
            ? mainURL.deletingLastPathComponent().deletingLastPathComponent() : mainURL
        guard let bundle = Bundle(url: url), let appID = bundle.bundleIdentifier,
              [production, development].contains(appID),
              let team = bundle.object(forInfoDictionaryKey: "MultplxTeamIdentifier") as? String,
              let app = bundle.executableURL else { throw BridgeFailure.signature }
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent().path
        guard url.path == url.resolvingSymlinksInPath().path,
              ["/Applications", manager.homeDirectoryForCurrentUser.appending(path: "Applications").path]
                .contains(directory) else { throw BridgeFailure.location }

        let host = url.appending(path: "Contents/MacOS/multplx-host")
        let agent = url.appending(path: "Contents/MacOS/MultplxService")
        let plist = url.appending(path: "Contents/Library/LaunchAgents/\(appID).service.plist")
        guard [app, host, agent, plist].allSatisfy({
            manager.fileExists(atPath: $0.path) && $0.path == $0.resolvingSymlinksInPath().path
        }), validAgent(plist, label: appID + ".service") else { throw BridgeFailure.signature }

        let appRule = try pinnedRule(url: url, identifier: appID, team: team, dev: appID == development)
        let agentRule = try pinnedRule(url: agent, identifier: appID + ".service", team: team, dev: appID == development)
        _ = try pinnedRule(url: host, identifier: appID + ".host", team: team, dev: appID == development)
        var running: SecCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, [], try compile(service ? agentRule : appRule)) == errSecSuccess
        else { throw BridgeFailure.signature }

        let base = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let folder = appID == development ? "Multplx Development" : "Multplx"
        let home = base.appending(path: "\(folder)/Workspace", directoryHint: .isDirectory).resolvingSymlinksInPath()
        let identity = ["v1", url.path, home.path, appRule, agentRule].joined(separator: "\0")
        return Self(appID: appID, fingerprint: Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString(),
                    appRequirement: appRule, serviceRequirement: agentRule,
                    executable: host, home: home, bundleURL: url)
    }

    func verifyInstallation(service: Bool) throws {
        guard let bundle = Bundle(url: bundleURL),
              try Self.load(service: service).fingerprint == fingerprint else { throw BridgeFailure.identity }
        try BundleManifest.verify(bundle)
    }

    static func rule(identifier: String, team: String, dev: Bool) throws -> String {
        guard team.utf8.count == 10, team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) })
        else { throw BridgeFailure.signature }
        // Apple WWDR CPS §4.11.23 identifies the Mac development
        // extension as 1.12. Keep Developer ID Application separate.
        let (issuer, leaf) = dev ? ("2.1", "1.12") : ("2.6", "1.13")
        return "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
            + " and certificate 1[field.1.2.840.113635.100.6.\(issuer)] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.\(leaf)] exists"
    }

    static func compile(_ rule: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw BridgeFailure.signature }
        return requirement
    }

    private static func pinnedRule(url: URL, identifier: String, team: String, dev: Bool) throws -> String {
        let requirement = try rule(identifier: identifier, team: team, dev: dev)
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], try compile(requirement)) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, hash.count == 20
        else { throw BridgeFailure.signature }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        let pinned = requirement + " and cdhash H\"\(hex)\""
        _ = try compile(pinned)
        return pinned
    }
}
