import CryptoKit
import Foundation
import Security

// A Finder launch has no access to exports in a shell's startup files.
// Only a confirmed, unchanged public PEM file can supply a missing setting.
// The foreground app and its signed background helper share the app domain.
public enum NativeCertificate {
    private static let key = "NativeProviderCertificate"

    private static var domain: String? {
        #if MULTPLX_UI_TESTS
        return nil
        #else
        let main = Bundle.main.bundleURL
        let app = main.pathExtension == "app" ? main : main.deletingLastPathComponent().deletingLastPathComponent()
        guard let id = Bundle(url: app)?.bundleIdentifier,
              [ServiceIdentity.development, ServiceIdentity.production, ServiceIdentity.production + ".brew"].contains(id)
        else { return nil }
        return id
        #endif
    }

    public static var available: Bool {
        domain != nil && ProcessInfo.processInfo.environment["NODE_EXTRA_CA_CERTS", default: ""].isEmpty
    }

    private static var record: [String: String]? {
        guard let domain else { return nil }
        return UserDefaults.standard.persistentDomain(forName: domain)?[key] as? [String: String]
    }

    public static var selected: URL? {
        record?["path"].map { URL(fileURLWithPath: $0) }
    }

    public static var needsReview: Bool {
        selected != nil && verifiedSelection == nil
    }

    static var verifiedSelection: (path: String, digest: String)? {
        guard let record, let path = record["path"], let digest = record["sha256"],
              (try? fingerprint(URL(fileURLWithPath: path))) == digest else { return nil }
        return (path, digest)
    }

    public static func set(_ url: URL?) throws {
        guard let domain, let defaults = UserDefaults(suiteName: domain), url == nil || available else {
            throw BridgeFailure.unavailable
        }
        if let url {
            let digest = try fingerprint(url)
            defaults.set(["path": url.path, "sha256": digest], forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    enum SelectionError: LocalizedError {
        case invalid

        var errorDescription: String? {
            "Choose a readable local PEM file containing only trusted public certificates. Check its ownership and permissions."
        }
    }

    static func fingerprint(_ url: URL) throws -> String {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { throw SelectionError.invalid }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw SelectionError.invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 4 * 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_uid == 0 || info.st_uid == geteuid(), info.st_size > 0, info.st_size <= limit,
              let data = try file.read(upToCount: limit + 1), data.count == info.st_size,
              let text = String(data: data, encoding: .utf8) else { throw SelectionError.invalid }
        var certificates = 0
        var body: String?
        for line in text.components(separatedBy: .newlines) {
            let part = line.trimmingCharacters(in: .whitespaces)
            if part.isEmpty || (body == nil && part.hasPrefix("#")) { continue }
            if part == "-----BEGIN CERTIFICATE-----", body == nil {
                body = ""
            } else if part == "-----END CERTIFICATE-----", let encoded = body,
                      let der = Data(base64Encoded: encoded), SecCertificateCreateWithData(nil, der as CFData) != nil {
                certificates += 1
                body = nil
            } else if body != nil && !part.hasPrefix("-----") {
                body?.append(part)
            } else {
                throw SelectionError.invalid
            }
        }
        guard certificates > 0, body == nil else { throw SelectionError.invalid }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
