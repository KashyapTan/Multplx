import CryptoKit
import Foundation
import HostBridge

enum HomebrewUpdateIssue: String, LocalizedError {
    case unsupported = "Open the linked Homebrew app to update it."
    case changed = "The linked installation changed. Reopen Multplx and check again."
    case refresh = "Couldn’t refresh the Multplx tap. Check your connection and try again."
    case refreshing = "Homebrew is still refreshing. The workspace is open. Wait for Homebrew to finish before trying again."
    case upgrading = "Homebrew is still installing. Quit Multplx and wait for Homebrew to finish, then reopen the linked app."
    case stale = "The tap and the offered build differ. Check for updates again."
    case upgrade = "Homebrew couldn’t confirm the upgrade. Check the linked installation before reopening Multplx."
    case reopen = "The workspace has stopped. Reopen the linked app."
    case review = "Check Multplx in Updates & recovery before continuing."
    case retry = "Homebrew couldn’t upgrade Multplx. Your workspace reconnected. Check Homebrew and try again."
    case drafts = "Save your drafts and answers and finish pending chat actions before updating."
    case saving = "Finish saving notes and Copy Tray items before updating."
    case awake = "Stop Stay Awake before updating."

    var errorDescription: String? { rawValue }
}

/// Trust the running formula's actual keg and the package manager's link,
/// never an app name found by Launch Services or a brew found on PATH.
struct HomebrewInstallation: Equatable, Sendable {
    static let identifier = MacAppRelease.product + ".brew"
    static let formula = "kashyaptan/multplx/multplx"
    let app, prefix, brew, keg: URL
    let version: UInt64

    private struct Receipt: Decodable {
        struct Source: Decodable {
            struct Versions: Decodable { let stable: String }
            let tap, spec: String
            let versions: Versions
        }
        let source: Source
    }

    static func smallFile(_ url: URL, limit: Int = 65536) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              url.resolvingSymlinksInPath().path == url.path else { throw HomebrewUpdateIssue.changed }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
            throw HomebrewUpdateIssue.changed
        }
        return data
    }

    init(app source: URL, version: UInt64) throws {
        let app = source.resolvingSymlinksInPath()
        guard source.isFileURL, version > 0,
              app.pathComponents.suffix(5) == ["Cellar", "multplx", String(version), "libexec", "Multplx.app"]
        else { throw HomebrewUpdateIssue.unsupported }
        let keg = app.deletingLastPathComponent().deletingLastPathComponent()
        let prefix = keg.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = prefix.appending(path: "bin/brew")
        let tool = path.resolvingSymlinksInPath()
        let receipt = try? Self.smallFile(keg.appending(path: "INSTALL_RECEIPT.json"), limit: 1024 * 1024)
        guard !prefix.path.contains(":"), prefix.path != "/",
              prefix.appending(path: "opt/multplx").resolvingSymlinksInPath().path == keg.path,
              [path.path, prefix.appending(path: "Homebrew/bin/brew").path].contains(tool.path),
              (try? tool.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: tool.path),
              let receipt, let entry = try? JSONDecoder().decode(Receipt.self, from: receipt),
              entry.source.tap.lowercased() == "kashyaptan/multplx",
              entry.source.spec == "stable", entry.source.versions.stable == String(version)
        else { throw HomebrewUpdateIssue.unsupported }
        self.app = app
        self.prefix = prefix
        self.keg = keg
        self.version = version
        brew = path
    }

    func current() throws {
        guard try Self(app: app, version: version) == self else { throw HomebrewUpdateIssue.changed }
    }

    var tapFormula: URL {
        brew.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Library/Taps/kashyaptan/homebrew-multplx/Formula/multplx.rb")
    }

    func requireFormula(_ expected: Data) throws {
        guard !expected.isEmpty, (try? Self.smallFile(tapFormula)) == expected else {
            throw HomebrewUpdateIssue.stale
        }
    }

    func successor(_ release: HomebrewUpdateCheck.Release) throws -> Self {
        let next = try Self(app: prefix.appending(path: "opt/multplx/libexec/Multplx.app"), version: release.version)
        let file = try Self.smallFile(next.keg.appending(path: ".brew/multplx.rb"))
        // Bottles retain the source formula before its bottle block was
        // published. Compare its archive, revision and version, not that block.
        guard next.prefix.path == prefix.path, next.version > version,
              (try? HomebrewUpdateCheck.parseFormula(file)) == release
        else { throw HomebrewUpdateIssue.changed }
        return next
    }
}

struct HomebrewImage: Equatable, Sendable {
    let label: String
    let build: UInt64
    let appSHA, runtimeSHA: String

    static func read(_ installation: HomebrewInstallation, running: Bool) throws -> Self {
        try installation.current()
        let app = installation.app
        let loaded = running ? Bundle.main : Bundle(url: app)
        guard let bundle = loaded, bundle.bundleURL.resolvingSymlinksInPath().path == app.path,
              bundle.bundleIdentifier == HomebrewInstallation.identifier,
              bundle.infoDictionary?["MultplxChannel"] as? String == HomebrewUpdateCheck.channel,
              let number = bundle.infoDictionary?["CFBundleVersion"] as? String, let build = UInt64(number),
              let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String
        else { throw HomebrewUpdateIssue.changed }
        try BundleManifest.verify(bundle)
        let mac = app.appending(path: "Contents/MacOS")
        let manifest = try HomebrewInstallation.smallFile(app.appending(path: "Contents/Resources/RuntimeManifest.json"))
        func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let binary = digest(try Data(contentsOf: mac.appending(path: "Multplx"), options: .mappedIfSafe))
        return try Self(label: "\(version) (\(build))", build: build,
                        appSHA: digest(Data(binary.utf8) + manifest),
                        runtimeSHA: digest(Data(contentsOf: mac.appending(path: "multplx-host"), options: .mappedIfSafe)))
    }
}
