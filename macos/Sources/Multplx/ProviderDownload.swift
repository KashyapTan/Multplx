import CryptoKit
import Foundation

/// A download is temporary input. Only the workspace owner can verify the
/// extracted package, install it or designate a build for execution.
struct ProviderDownload: Sendable {
    static let codex = Self(
        url: URL(string: "https://github.com/openai/codex/releases/download/rust-v0.174.0/codex-package-aarch64-apple-darwin.tar.gz")!,
        size: 167_025_079,
        digest: "60613f4f92d319ffc3065b8c07bb1339069eaec7b8e29050c69aed1f59224ef5"
    )
    let url: URL
    let size: Int64
    let digest: String

    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { "The Codex download couldn’t be verified. Check your connection and try again." }
    }

    static func permitsRedirect(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "release-assets.githubusercontent.com"
            && url.port == nil && url.user == nil && url.password == nil
    }

    private final class Policy: NSObject, URLSessionDownloadDelegate {
        let expectedSize: Int64
        init(expectedSize: Int64) { self.expectedSize = expectedSize }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(request.url.map(permitsRedirect) == true ? request : nil)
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

    func fetch() async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (temp, response) = try await session.download(from: url, delegate: Policy(expectedSize: size))
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.expectedContentLength == size, let final = response.url,
              final == url || Self.permitsRedirect(final) else { throw Failure.invalid }
        try verify(temp)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let path = directory.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: temp, to: path)
            return path
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}
