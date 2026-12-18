import CryptoKit
import Foundation

/// A download is temporary input. Only the workspace owner can verify the
/// extracted package, install it or designate a build for execution.
struct ProviderDownload: Sendable {
    // Mirror the supported macOS package in providers/registry/package.rs.
    static let version = "0.179.0"
    static func canUpdate(_ installed: String?) -> Bool {
        guard let installed, ProviderCandidate.valid(installed, for: .codex) else { return false }
        return installed.compare(version, options: .numeric) == .orderedAscending
    }

    static var codex: Self {
        get throws {
            let origin = "https://github.com/openai/codex/releases/download/rust-v\(version)"
            guard let url = URL(string: origin + "/codex-package-aarch64-apple-darwin.tar.gz") else {
                throw Failure.invalid
            }
            return Self(url: url, size: 175_895_402,
                        digest: "f5ddaf7d46079c0129c96a7f338aaa45720dc01ff0c27354c211e7beeecc9333")
        }
    }
    static let claudeVersion = "2.1.352"
    static let cursorVersion = "2026.12.15-99da7c2"

    static func version(for provider: ChatHarness) -> String {
        switch provider {
        case .codex: version
        case .claude: claudeVersion
        case .cursor: cursorVersion
        }
    }

    // These versions pin only the optional first-install downloads. Local
    // packages go through the host's compatibility and integrity checks.
    static func package(for provider: ChatHarness) throws -> Self {
        switch provider {
        case .codex: return try codex
        case .claude:
            // darwin-arm64 checksum from the release's manifest.json
            let path = "https://downloads.claude.ai/claude-code-releases/\(claudeVersion)/darwin-arm64/claude"
            guard let url = URL(string: path) else { throw Failure.invalid }
            return Self(url: url, size: 332_306_800,
                        digest: "366bea1a9845844a54b928f99fb746a1c1924c3eaceac684b9f601e7a65d5148")
        case .cursor:
            let path = "https://downloads.cursor.com/lab/\(cursorVersion)/darwin/arm64/agent-cli-package.tar.gz"
            guard let url = URL(string: path) else { throw Failure.invalid }
            return Self(url: url, size: 169_836_000,
                        digest: "d2b3a158776ff32817672cce28e516bf9a0d0e589c7ee37e93ff5c7cf6f1a9dd")
        }
    }

    let url: URL
    let size: Int64
    let digest: String

    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { "The download couldn’t be verified. Check your connection and try again." }
    }

    static func permitsRedirect(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "release-assets.githubusercontent.com"
            && url.port == nil && url.user == nil && url.password == nil
    }

    private final class Policy: NSObject, URLSessionDownloadDelegate {
        let expectedSize: Int64
        let github: Bool
        init(_ download: ProviderDownload) {
            expectedSize = download.size
            github = download.url.host == "github.com"
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(github && request.url.map(permitsRedirect) == true ? request : nil)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > expectedSize || totalBytesExpectedToWrite != expectedSize {
                downloadTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {}
    }

    func verify(_ file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var count: Int64 = 0
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            count += Int64(data.count)
            guard count <= size else { throw Failure.invalid }
            hash.update(data: data)
        }
        guard count == size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest
        else { throw Failure.invalid }
    }

    struct Staged: Sendable {
        let directory, executable: URL
        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    static func fetch(_ provider: ChatHarness) async throws -> Staged {
        try await package(for: provider).fetch(provider)
    }

    private func fetch(_ provider: ChatHarness) async throws -> Staged {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (temp, response) = try await session.download(from: url, delegate: Policy(self))
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.expectedContentLength == size, let final = response.url,
              final == url || (provider == .codex && Self.permitsRedirect(final)) else { throw Failure.invalid }
        try verify(temp)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let path = directory.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: temp, to: path)
            let entry = try prepareVerified(path, provider: provider)
            try Task.checkCancellation()
            return Staged(directory: directory, executable: entry)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    // Only a byte-for-byte match with the pinned archive reaches tar.
    // Extract into a new private directory and never run an installer.
    private func prepareVerified(_ path: URL, provider: ChatHarness) throws -> URL {
        if provider == .codex { return path }
        let release = path.deletingLastPathComponent().appendingPathComponent(Self.version(for: provider))
        let files = FileManager.default
        try files.createDirectory(at: release, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        if provider == .claude {
            let entry = release.appendingPathComponent("claude")
            try files.moveItem(at: path, to: entry)
            try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: entry.path)
            return entry
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xzf", path.path, "--strip-components=1", "--no-same-owner", "-C", release.path]
        tar.environment = ["COPYFILE_DISABLE": "1"]
        tar.standardInput = FileHandle.nullDevice
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationReason == .exit, tar.terminationStatus == 0 else { throw Failure.invalid }
        return release.appendingPathComponent("cursor-agent")
    }
}
