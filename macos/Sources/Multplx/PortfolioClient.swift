import Darwin
import Foundation
import ImageIO

enum PortfolioRuntime {
    static var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        var paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            .filter { $0.hasPrefix("/") }
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let userPaths = [".local/bin", ".bun/bin", ".npm-global/bin", "bin"].map { home + "/" + $0 }
        let pathsToAdd = [environment["XDG_BIN_HOME"]].compactMap { $0 } + userPaths
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        for path in pathsToAdd {
            if path.hasPrefix("/"), !paths.contains(path) {
                paths.append(path)
            }
        }
        environment["PATH"] = paths.joined(separator: ":")
        return environment
    }

    static func defaultExecutable(environment: [String: String] = PortfolioRuntime.environment) throws -> URL {
        if let override = environment["MX_MACOS_EXECUTABLE"] {
            guard override.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: override) else {
                throw PortfolioError.runtimeMissing
            }
            return URL(fileURLWithPath: override)
        }
        // A Homebrew build carries its exact launchers. A PATH lookup could
        // select a previous install or the unrelated Homebrew mx formula.
        if let bundled = Bundle.main.url(forResource: "mx", withExtension: nil) {
            return bundled
        }
        for path in (environment["PATH"] ?? "").split(separator: ":") {
            let executable = URL(fileURLWithPath: String(path), isDirectory: true).appendingPathComponent("mx")
            if FileManager.default.isExecutableFile(atPath: executable.path) {
                return executable
            }
        }
        throw PortfolioError.runtimeMissing
    }

    static func vizURL(executable: URL, environment: [String: String]) async throws -> URL {
        let operation = Task.detached(priority: .utility) {
            try startViz(executable: executable, environment: environment)
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    private static func startViz(executable: URL, environment: [String: String]) throws -> URL {
        try Task.checkCancellation()
        let command = Process()
        command.executableURL = executable
        command.arguments = ["viz", "--no-open"]
        command.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        command.environment = environment
        command.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        command.standardOutput = stdout
        command.standardError = stderr
        let stdoutFD = stdout.fileHandleForReading.fileDescriptor
        let stderrFD = stderr.fileHandleForReading.fileDescriptor
        guard fcntl(stdoutFD, F_SETFL, O_NONBLOCK) != -1,
              fcntl(stderrFD, F_SETFL, O_NONBLOCK) != -1 else {
            throw PortfolioError.runtimeFailed("Multplx could not capture the Viz endpoint.")
        }

        do {
            try command.run()
        } catch {
            throw PortfolioError.runtimeFailed("Multplx could not run mx. \(error.localizedDescription)")
        }
        defer {
            // This is the short-lived launcher, never the shared Viz server.
            if command.isRunning {
                command.terminate()
            }
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        var output = Data()
        var errors = Data()
        repeat {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw PortfolioError.runtimeTimedOut }
            try drain(stdoutFD, into: &output)
            try drain(stderrFD, into: &errors)
            if command.isRunning { Thread.sleep(forTimeInterval: 0.02) }
        } while command.isRunning
        try drain(stdoutFD, into: &output)
        try drain(stderrFD, into: &errors)
        guard command.terminationStatus == 0 else {
            let detail = String(decoding: errors.isEmpty ? output : errors, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw PortfolioError.runtimeFailed(String(detail.prefix(1_000)))
        }
        let address = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = PortfolioEndpoint.serviceURL(address) else { throw PortfolioError.invalidEndpoint }
        return url
    }

    private static func drain(_ descriptor: Int32, into data: inout Data) throws {
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 || (count == -1 && (errno == EAGAIN || errno == EWOULDBLOCK)) { return }
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { throw PortfolioError.runtimeFailed("Multplx could not read the Viz endpoint.") }
            guard data.count + count <= 64 * 1024 else { throw PortfolioError.responseTooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

enum PortfolioEndpoint {
    static func serviceURL(_ address: String) -> URL? {
        guard let components = URLComponents(string: address), components.scheme == "http",
              components.host == "127.0.0.1", let port = components.port, (1...65_535).contains(port),
              components.percentEncodedPath == "/", components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return components.url
    }

    static func isArtifactRoute(_ route: String) -> Bool {
        let segments = route.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 4, segments[0].isEmpty, segments[1] == "artifact" else { return false }
        if segments[2] == "ref" {
            let token = segments[3]
            return segments.count == 4 && token.utf8.count == 64 && token.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
        guard segments[2] == "data" || segments[2] == "docs" else { return false }
        return segments.dropFirst(3).allSatisfy { segment in
            guard segment.utf8.allSatisfy(isEncodedComponentByte),
                  let decoded = segment.removingPercentEncoding, !decoded.isEmpty,
                  decoded != ".", decoded != ".." else { return false }
            return !decoded.unicodeScalars.contains {
                $0 == "/" || $0 == "\\" || CharacterSet.controlCharacters.contains($0)
            }
        }
    }

    private static func isEncodedComponentByte(_ value: UInt8) -> Bool {
        switch value {
        case 48...57, 65...90, 97...122, 33, 37, 39...42, 45...46, 95, 126: true
        default: false
        }
    }

    static func url(_ path: String, from base: URL) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.percentEncodedPath = path
        return components.url
    }
}

private final class PortfolioNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct PortfolioPoll: Sendable {
    let snapshot: PortfolioSnapshot?
    let isStale: Bool
    let observationAge: TimeInterval?
    let error: String?
}

actor PortfolioClient {
    private let executable: URL?
    private let environment: [String: String]
    private let endpoint: URL?
    private let session: URLSession
    private var baseURL: URL?
    private var etag: String?
    private var identity: (home: String, state: String?)?
    private var catalog: Set<PortfolioArtifact> = []

    init(executable: URL? = nil, environment: [String: String] = PortfolioRuntime.environment, endpoint: URL? = nil) {
        self.executable = executable
        self.environment = environment
        self.endpoint = endpoint
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        session = URLSession(configuration: configuration, delegate: PortfolioNoRedirect(), delegateQueue: nil)
    }

    func poll() async throws -> PortfolioPoll {
        if baseURL == nil {
            if let endpoint {
                guard let validated = PortfolioEndpoint.serviceURL(endpoint.absoluteString) else {
                    throw PortfolioError.invalidEndpoint
                }
                baseURL = validated
            } else {
                let runtime = try executable ?? PortfolioRuntime.defaultExecutable(environment: environment)
                baseURL = try await PortfolioRuntime.vizURL(executable: runtime, environment: environment)
            }
        }
        guard let baseURL, let url = PortfolioEndpoint.url("/api/state", from: baseURL) else {
            throw PortfolioError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }

        do {
            let (file, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse else { throw PortfolioError.invalidEndpoint }
            let isStale = http.value(forHTTPHeaderField: "X-Multplx-Cache") == "stale"
            let age = http.value(forHTTPHeaderField: "X-Multplx-Observation-Age-Ms")
                .flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 ? $0 / 1_000 : nil }
            let refreshError = http.value(forHTTPHeaderField: "X-Multplx-Refresh-Error")
            switch http.statusCode {
            case 304 where etag != nil:
                return PortfolioPoll(snapshot: nil, isStale: isStale, observationAge: age, error: refreshError)
            case 200:
                let snapshot = try PortfolioSnapshot.decode(boundedData(file, limit: 40 * 1024 * 1024))
                if let identity, identity.home != snapshot.home || identity.state != snapshot.statePath {
                    throw PortfolioError.serviceUnavailable("Viz returned a different Multplx home or state directory.")
                }
                identity = (snapshot.home, snapshot.statePath)
                catalog = Set(snapshot.artifacts + snapshot.tasks.flatMap(\.artifacts))
                etag = http.value(forHTTPHeaderField: "ETag")
                return PortfolioPoll(snapshot: snapshot, isStale: isStale, observationAge: age, error: refreshError)
            case 503:
                let message = refreshError ?? "Viz is still collecting the portfolio."
                throw PortfolioError.serviceUnavailable(message)
            default:
                throw PortfolioError.serviceUnavailable("Viz returned HTTP \(http.statusCode).")
            }
        } catch let error as URLError where error.code != .cancelled {
            // The disposable server can expire while the app is asleep.
            self.baseURL = nil
            etag = nil
            throw error
        }
    }

    func artifactPreview(_ artifact: PortfolioArtifact) async throws -> ArtifactPreview {
        guard catalog.contains(artifact), let route = artifact.route, PortfolioEndpoint.isArtifactRoute(route),
              let baseURL, let url = PortfolioEndpoint.url(route, from: baseURL) else {
            throw PortfolioError.artifactUnavailable
        }
        let (file, response) = try await session.download(for: URLRequest(url: url))
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw PortfolioError.artifactUnavailable
        }
        let data = try boundedData(file, limit: 4 * 1024 * 1024)
        let mimeType = http.mimeType ?? ""
        let source = artifact.sourcePath ?? route
        let extensionName = URL(fileURLWithPath: source).pathExtension.lowercased()
        let isText = mimeType.hasPrefix("text/") || ["application/json", "application/xml"].contains(mimeType)
            || ["txt", "md", "markdown", "json", "jsonl", "html", "htm", "csv", "log", "yaml", "yml"].contains(extensionName)
        if ["png", "jpg", "jpeg"].contains(extensionName) {
            return try ArtifactPreview.thumbnail(data)
        }
        guard isText, !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw PortfolioError.artifactIsBinary
        }
        return .text(text)
    }

    private func boundedData(_ file: URL, limit: Int) throws -> Data {
        let values = try file.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size <= limit else { throw PortfolioError.responseTooLarge }
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }
}

enum ArtifactPreview: Sendable {
    case text(String)
    case image(CGImage)

    static func thumbnail(_ data: Data) throws -> Self {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg"].contains(type),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { throw PortfolioError.artifactIsBinary }
        return .image(image)
    }
}
