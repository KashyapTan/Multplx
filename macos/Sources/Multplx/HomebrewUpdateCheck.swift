import Foundation

/// The tap and the app use different version sequences. Compare the published
/// formula only to the installed keg version. Never execute the Ruby or follow
/// links from it. Only the package manager installs updates.
struct HomebrewUpdateCheck: Equatable, Sendable {
    static let channel = "homebrew"
    static let channelName = ProviderScan.location(channel)
    let installed: UInt64

    init?(channel: String?, identifier: String?, app: URL) {
        guard channel == Self.channel, identifier == MacAppRelease.product + ".brew", app.isFileURL else { return nil }
        let path = app.pathComponents.suffix(5)
        guard path.prefix(2) == ["Cellar", "multplx"], path.suffix(2) == ["libexec", "Multplx.app"],
              let version = path.dropFirst(2).first, let build = UInt64(version),
              build > 0, String(build) == version else { return nil }
        installed = build
    }

    static let current = running(.main)

    static func running(_ bundle: Bundle) -> Self? {
        guard bundle.infoDictionary?["MultplxChannel"] as? String == Self.channel else { return nil }
        return Self(channel: Self.channel, identifier: bundle.bundleIdentifier,
                    app: bundle.bundleURL.resolvingSymlinksInPath())
    }

    func latest(using transport: any GitHubTransport = GitHubTransportSession()) async throws -> UInt64 {
        guard let url = URL(string: "https://raw.githubusercontent.com/KashyapTan/homebrew-multplx/tap/Formula/multplx.rb")
        else { throw GitHubError.invalid }
        let result = try await transport.send(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        guard result.code == 200, result.payload.count <= 64 * 1024,
              let text = String(data: result.payload, encoding: .utf8),
              text.hasPrefix("class Multplx < Formula\n") else { throw GitHubError.invalid }
        let lines = text.split(separator: "\n")
        let versionPrefix = "  version \""
        let versions = lines.filter { $0.hasPrefix("  version ") }
        let archives = lines.filter { $0.hasPrefix("  url ") }
        guard archives.count == 1, let archive = archives.first,
              archive.range(of: #"^  url "https://github\.com/KashyapTan/Multplx/archive/[0-9a-f]{40}\.tar\.gz"$"#,
                            options: .regularExpression) != nil,
              versions.count == 1, let line = versions.first, line.hasPrefix(versionPrefix), line.last == "\"",
              let latest = UInt64(line.dropFirst(versionPrefix.count).dropLast()), latest > 0,
              line == "  version \"\(latest)\"" else { throw GitHubError.invalid }
        return latest
    }

    func status(_ latest: UInt64) -> String {
        if latest > installed {
            return "Build \(latest) is available. Finish active work, quit Multplx, then run brew update and brew upgrade multplx."
        }
        return latest == installed ? "Up to date with the \(Self.channelName) tap." : "This build is newer than the published formula."
    }
}
