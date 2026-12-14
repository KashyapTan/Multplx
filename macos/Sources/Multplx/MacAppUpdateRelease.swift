import CryptoKit
import Foundation
import HostBridge
import Security

enum UpdateIssue: String, LocalizedError {
    case unsupported = "Local updates require a signed standalone release in Applications that you own. Managed installations use their original installer."
    case identity = "Couldn’t verify the release, its notarization or the bundled runtime. Choose an intact release from the same developer."
    case order = "Choose a newer compatible release. The build number and version must advance together or the version must stay the same."
    case changed = "The installation or update changed. Check both copies again."
    case busy = "Finish active work, queued messages, approvals and sign-in before updating. Review any uncertain deliveries first."
    case ownership = "Close other copies and turn off background work in Settings before updating."
    case interrupted = "An update needs review. Both copies have been kept. Quit and reopen this installation to review it."
    case restored = "The new app couldn’t start. The previous release is back in place. Quit and reopen it to reconnect."
    case reopen = "The workspace stopped and the app hasn’t been replaced. Quit and reopen Multplx to reconnect."

    var errorDescription: String? { rawValue }
}

struct MacAppRelease: Codable, Equatable, Sendable {
    static let product = "com.kashyaptan.multplx"
    let version: String
    let build: UInt64
    let team, codeHash, manifestHash, runtimeHash: String

    var label: String { "\(version) (\(build))" }

    func accepts(_ candidate: Self) throws {
        guard candidate.team == team else { throw UpdateIssue.identity }
        guard candidate.build > build,
              candidate.version.compare(version, options: .numeric) != .orderedAscending else {
            throw UpdateIssue.order
        }
    }

    static func installation(_ app: URL) throws {
        let manager = FileManager.default
        let parent = app.deletingLastPathComponent()
        let applications = manager.homeDirectoryForCurrentUser.appending(path: "Applications")
        var st = stat()
        guard geteuid() != 0, ["/Applications", applications.path].contains(parent.path),
              app.path == app.resolvingSymlinksInPath().path, app.pathExtension == "app",
              lstat(app.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o022 == 0,
              manager.isWritableFile(atPath: parent.path) else { throw UpdateIssue.unsupported }
    }

    private static func digest(_ url: URL) throws -> String {
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    // Use fresh bytes after an atomic exchange. Bundle(url:) can retain the
    // previous generation's Info.plist at the destination until the app quits.
    static func read(_ app: URL) throws -> Self {
        guard app.isFileURL, app.pathExtension == "app", app.path == app.resolvingSymlinksInPath().path else {
            throw UpdateIssue.identity
        }
        let contents = app.appending(path: "Contents")
        let infoURL = contents.appending(path: "Info.plist")
        let manifest = contents.appending(path: "Resources/RuntimeManifest.json")
        let host = contents.appending(path: "MacOS/multplx-host")
        guard let data = try? Data(contentsOf: infoURL),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == product, info["CFBundleExecutable"] as? String == "Multplx",
              info["MultplxChannel"] as? String == "release", info["MultplxUpdateProtocol"] as? String == "1",
              let team = info["MultplxTeamIdentifier"] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              let version = info["CFBundleShortVersionString"] as? String,
              version.range(of: "^[0-9]+([.][0-9]+){1,2}$", options: .regularExpression) != nil,
              let number = info["CFBundleVersion"] as? String, let build = UInt64(number),
              build > 0, String(build) == number else { throw UpdateIssue.identity }

        var requirement: SecRequirement?
        var code: SecStaticCode?
        var details: CFDictionary?
        let rule = "notarized and anchor apple generic and identifier \"\(product)\""
            + " and certificate leaf[subject.OU] = \"\(team)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess,
              let hash = (details as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else {
            throw UpdateIssue.identity
        }
        return try Self(version: version, build: build, team: team,
                        codeHash: hash.map { String(format: "%02x", $0) }.joined(),
                        manifestHash: digest(manifest), runtimeHash: digest(host))
    }

    static func validated(_ app: URL, running: Bool = false) throws -> Self {
        let release = try read(app)
        guard let bundle = Bundle(url: app) else { throw UpdateIssue.identity }
        try BundleManifest.verify(bundle)
        if running {
            var code: SecCode?
            var requirement: SecRequirement?
            let rule = "cdhash H\"\(release.codeHash)\""
            guard app.path == Bundle.main.bundleURL.path, SecCodeCopySelf([], &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
                  let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
                throw UpdateIssue.changed
            }
        }
        return release
    }
}
