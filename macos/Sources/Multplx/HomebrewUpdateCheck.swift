import Foundation

/// A tap build is a first-parent count, unrelated to CFBundleVersion.
struct HomebrewUpdateCheck: Equatable, Sendable {
    struct Release: Equatable, Sendable {
        let version: UInt64
        let revision: String
        let archiveSHA: String
    }

    static let channel = "homebrew"
    static let channelName = ProviderScan.location(channel)
    static let byteLimit = 64 * 1024
    let installed: UInt64
    let isKeg: Bool
    let isRelease: Bool
    private var runningKeg: URL?

    init?(channel: String?, identifier: String?, app: URL, sourceVersion: String? = nil) {
        guard app.isFileURL, let channel, let identifier else { return nil }
        isKeg = channel == Self.channel
        isRelease = channel == "release"
        let version: String?
        switch (channel, identifier) {
        case (Self.channel, MacAppRelease.product + ".brew"):
            let path = app.pathComponents.suffix(5)
            guard path.prefix(2) == ["Cellar", "multplx"],
                  path.suffix(2) == ["libexec", "Multplx.app"] else { return nil }
            version = path.dropFirst(2).first
        case ("release", MacAppRelease.product), ("development", MacAppRelease.product + ".dev"):
            version = sourceVersion
        default:
            return nil
        }
        guard let version, let build = UInt64(version), build > 0, String(build) == version else { return nil }
        installed = build
    }

    static let current = running(.main)

    static func running(_ bundle: Bundle) -> Self? {
        let app = bundle.bundleURL.resolvingSymlinksInPath()
        guard var check = Self(channel: bundle.infoDictionary?["MultplxChannel"] as? String,
                               identifier: bundle.bundleIdentifier, app: app,
                               sourceVersion: bundle.infoDictionary?["MultplxTapVersion"] as? String)
        else { return nil }
        if check.isKeg { check.runningKeg = app }
        return check
    }

    func fetch(using transport: any GitHubTransport = GitHubTransportSession(limit: byteLimit)) async throws -> Release {
        try await fetchFormula(using: transport).release
    }

    func runningInstallation() async throws -> HomebrewInstallation? {
        try runningKeg.map { try HomebrewInstallation(app: $0, version: installed) }
    }

    // Only the fixed first-party URL is read. The installer compares the original bytes.
    func fetchFormula(using transport: any GitHubTransport = GitHubTransportSession(limit: byteLimit))
        async throws -> (release: Release, data: Data) {
        guard let url = URL(string: "https://raw.githubusercontent.com/KashyapTan/homebrew-multplx/tap/Formula/multplx.rb")
        else { throw GitHubError.invalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        try Task.checkCancellation()
        // Another updater can relink the package while this copy is open.
        // Keep receipt reads off the UI thread and suppress stale offers.
        let installation = try await runningInstallation()
        let result = try await transport.send(request)
        try Task.checkCancellation()
        try installation?.current()
        guard result.code == 200 else { throw GitHubError.invalid }
        return (try Self.parseFormula(result.payload), result.payload)
    }

    static func parseFormula(_ data: Data) throws -> Release {
        guard data.count <= byteLimit, let text = String(data: data, encoding: .utf8),
              text.hasPrefix("class Multplx < Formula\n") else { throw GitHubError.invalid }
        let lines = text.split(separator: "\n")
        guard lines.last == "end" else { throw GitHubError.invalid }
        func field(_ name: String) throws -> String {
            let matches = lines.filter { $0.hasPrefix("  \(name) ") }
            let start = "  \(name) \""
            guard matches.count == 1, let line = matches.first,
                  line.hasPrefix(start), line.last == "\"" else { throw GitHubError.invalid }
            return String(line.dropFirst(start.count).dropLast())
        }
        let archive = try field("url")
        let prefix = "https://github.com/KashyapTan/Multplx/archive/"
        let revision = String(archive.dropFirst(prefix.count).prefix(40))
        let version = try field("version")
        let sha = try field("sha256")
        guard revision.range(of: "^[a-f0-9]{40}$", options: .regularExpression) != nil,
              archive == prefix + revision + ".tar.gz",
              sha.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let number = UInt64(version), number > 0, version == String(number)
        else { throw GitHubError.invalid }
        return Release(version: number, revision: revision, archiveSHA: sha)
    }

    func status(_ latest: UInt64) -> String {
        if latest > installed { return "Build \(latest) is available." }
        return latest == installed ? "Up to date with the \(Self.channelName) tap." : "This build is newer than the published formula."
    }
}
