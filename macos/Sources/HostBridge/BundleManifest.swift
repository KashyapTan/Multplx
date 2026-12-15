import CryptoKit
import Foundation
import Security

#if MULTPLX_DISTRIBUTION && MULTPLX_UI_TESTS
#error("The distribution app cannot include the UI fixture harness.")
#endif

/// Validate the sealed generation before creating a host process. No PATH, shell,
/// or other installation can supply a missing component.
public enum BundleManifest {
    private struct Manifest: Decodable {
        let identifier, channel, version: String
        let build, protocolMin, protocolMax, schemaMin, schemaMax: UInt64
        let files: [String: String]
    }

    private enum Failure: LocalizedError {
        case invalid

        var errorDescription: String? {
            "The Multplx installation changed or is incomplete. Reopen a verified copy of the app."
        }
    }

    // An embedded LaunchAgent can have the enclosing app as Bundle.main.
    // Check the process against its own sealed image in that same bundle.
    static func runningImage(in app: URL, executable: URL?) throws -> URL {
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        guard let executable else { throw Failure.invalid }
        if executable == macOS.appendingPathComponent("Multplx") { return app }
        if executable == macOS.appendingPathComponent("MultplxService") { return executable }
        throw Failure.invalid
    }

    private static func validate(_ url: URL, id: String, team: String?, release: Bool, running: URL?) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var rule = "identifier \"\(id)\""
        if let team {
            guard team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else {
                throw Failure.invalid
            }
            rule += " and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
        if release {
            guard team != nil else { throw Failure.invalid }
            rule += " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            rule += " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
            let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        else { throw Failure.invalid }

        // An app updated in place must reopen before using a different set of helpers.
        if url == running {
            var selfCode: SecCode?
            var info: CFDictionary?
            var exact: SecRequirement?
            guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
                SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
                hash.count == 20 else { throw Failure.invalid }
            let hex = hash.map { String(format: "%02x", $0) }.joined()
            let pin = "cdhash H\"\(hex)\""
            guard SecRequirementCreateWithString(pin as CFString, [], &exact) == errSecSuccess, let exact,
                SecCodeCheckValidity(selfCode, [], exact) == errSecSuccess else { throw Failure.invalid }
        }
    }

    public static func verify(_ bundle: Bundle = .main) throws {
        let root = bundle.bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let url = root.appendingPathComponent("Resources/RuntimeManifest.json")
        guard let file = try? FileHandle(forReadingFrom: url),
            let data = try? file.read(upToCount: 65_537), data.count <= 65_536,
            let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
            manifest.identifier == bundle.bundleIdentifier,
            manifest.version == bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
            manifest.build > 0, String(manifest.build) == bundle.infoDictionary?["CFBundleVersion"] as? String,
            manifest.channel == bundle.infoDictionary?["MultplxChannel"] as? String,
            manifest.protocolMin == 1, manifest.protocolMax == 1, manifest.schemaMin == 1, manifest.schemaMax == 1
        else { throw Failure.invalid }

        let product = "com.kashyaptan.multplx"
        let channels = ["development": ".dev", "testing": ".tests", "release": "", "homebrew": ".brew"]
        guard let suffix = channels[manifest.channel], manifest.identifier == product + suffix else {
            throw Failure.invalid
        }
        #if MULTPLX_DISTRIBUTION
        guard manifest.channel == "release" else { throw Failure.invalid }
        #elseif MULTPLX_UI_TESTS
        guard manifest.channel == "testing" else { throw Failure.invalid }
        #endif

        let team = bundle.infoDictionary?["MultplxTeamIdentifier"] as? String
        let release = manifest.channel == "release"
        let running = bundle.bundleURL == Bundle.main.bundleURL
            ? try runningImage(in: bundle.bundleURL, executable: Bundle.main.executableURL) : nil
        try validate(bundle.bundleURL, id: manifest.identifier, team: team, release: release, running: running)
        var roles = ["MacOS/multplx-host": "host", "MacOS/MultplxService": "service"]
        if manifest.channel != "homebrew" { roles["Helpers/git"] = "git" }
        guard Set(manifest.files.keys) == Set(roles.keys) else { throw Failure.invalid }
        for (path, role) in roles {
            let binary = root.appendingPathComponent(path)
            guard binary.resolvingSymlinksInPath() == root.resolvingSymlinksInPath().appendingPathComponent(path),
                FileManager.default.isExecutableFile(atPath: binary.path),
                let contents = try? Data(contentsOf: binary, options: .mappedIfSafe),
                SHA256.hash(data: contents).map({ String(format: "%02x", $0) }).joined() == manifest.files[path]
            else { throw Failure.invalid }
            try validate(binary, id: manifest.identifier + "." + role, team: team, release: release, running: running)
        }
    }
}
