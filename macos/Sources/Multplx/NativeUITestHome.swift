#if MULTPLX_UI_TESTS
import Darwin
import Foundation

enum NativeUITestHome {
    // Launch guards may run without XCTest. Keep those settings inside
    // the same disposable parent as the unbound host, never the app domain.
    private static let unboundDirectory = "mx-ui-" + UUID().uuidString

    static func unboundHome(in temporary: URL) -> URL {
        temporary.appending(path: unboundDirectory).appending(path: "Workspace")
    }

    // XCTest can reuse the testing bundle's preferences despite a different
    // HOME. An absolute suite keeps the plist beside the case's Workspace
    // and reopens it only when that same fixture is relaunched.
    @MainActor static let preferences: UserDefaults = {
        let path = ProcessInfo.processInfo.environment["MX_UI_TEST_HOME"]
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard let defaults = preferences(for: path, temporary: temporary) else {
            preconditionFailure("Expected a private XCTest preference domain")
        }
        return defaults
    }()

    static func preferences(for path: String?, temporary: URL) -> UserDefaults? {
        let home: URL
        if let path {
            guard let validated = validate(path, temporary: temporary) else { return nil }
            home = validated
        } else {
            home = unboundHome(in: temporary)
        }
        let domain = home.deletingLastPathComponent().appending(path: "ui-preferences").path
        var metadata = stat()
        if lstat(domain + ".plist", &metadata) == 0 {
            guard metadata.st_uid == geteuid(), metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_nlink == 1, metadata.st_mode & 0o022 == 0 else { return nil }
        } else if errno != ENOENT { return nil }
        return UserDefaults(suiteName: domain)
    }

    // Only the fixture owner's private sibling profile may participate in
    // discovery. Do not inherit a caller-supplied profile override.
    static func libraryProfile(_ path: String? = ProcessInfo.processInfo.environment["MX_UI_TEST_HOME"],
                               for workspace: URL,
                               temporary: URL = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()) -> String? {
        guard let path, let home = validate(path, temporary: temporary),
              home.resolvingSymlinksInPath().path == workspace.path else { return nil }
        let profile = home.deletingLastPathComponent().appending(path: "user").path
        var info = stat()
        guard lstat(profile, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o7777 == 0o700 else { return nil }
        return profile
    }

    static func validate(_ path: String, temporary: URL) -> URL? {
        // macOS moves XCTest-launched children into a per-service temporary
        // directory. The fixture owner is a sibling launched outside XCTest.
        let service = temporary.lastPathComponent == "com.apple.testmanagerd"
        let base = service ? temporary.deletingLastPathComponent() : temporary
        guard base.lastPathComponent == "T", let physical = realpath(base.path, nil) else { return nil }
        defer { free(physical) }
        let prefix = String(cString: physical) + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "Workspace",
              parts[0].hasPrefix("multplx-ui."), parts[0].count == 19,
              parts[0].suffix(8).allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter) }),
              parts[1].hasPrefix("mx-ui-"),
              let id = UUID(uuidString: String(parts[1].dropFirst(6))),
              parts[1] == "mx-ui-" + id.uuidString else { return nil }

        var current = String(cString: physical)
        for (index, component) in parts.enumerated() {
            current += "/" + component
            var metadata = stat()
            guard lstat(current, &metadata) == 0, metadata.st_uid == geteuid() else { return nil }
            // The unavailable-workspace test places an unrelated private file
            // at the leaf and expects the host to refuse it without mutation.
            let kind = metadata.st_mode & S_IFMT
            let permissions = metadata.st_mode & 0o7777
            if index == 2, kind == S_IFREG, permissions == 0o600, metadata.st_nlink == 1 { continue }
            guard kind == S_IFDIR, permissions == 0o700 else { return nil }
        }
        return URL(filePath: current)
    }
}
#endif
