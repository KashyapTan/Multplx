import CryptoKit
import Darwin
import Foundation
import MachO
import Security

/// Native selection only. The user trusts this program, including any code
/// and configuration it loads. An ad hoc signature identifies the reviewed
/// build, but says nothing about the trustworthiness of its author.
struct SecretLocalProgram: Hashable, Codable, Sendable, WidgetSecretRedacted {
    let path: String
    let sha256: String
    private let codeHash: String
    private let file: FileIdentity

    private struct FileIdentity: Hashable, Codable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changed, nanos: Int

        init?(_ fd: Int32) {
            var info = stat()
            var volume = statfs()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  geteuid() != 0, geteuid() == getuid(), info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & 0o500 == 0o500, info.st_mode & 0o6022 == 0,
                  fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
            else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changed = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
            guard valid else { return nil }
        }

        var valid: Bool {
            inode != 0 && (32...268_435_456).contains(size) && changed > 0 && (0..<1_000_000_000).contains(nanos)
        }
    }

    var isValid: Bool {
        Self.allowedPath(path) && file.valid && Self.hex(sha256, count: 64) && Self.hex(codeHash, count: 40)
    }

    // Do this off the main actor. Reopen the entire path on each use.
    var isCurrent: Bool { isValid && Self(path: path) == self }

    init?(selected url: URL) {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil else { return nil }
        let name = url.path
        self.init(path: name.hasPrefix("/var/") || name.hasPrefix("/tmp/") ? "/private" + name : name)
    }

    private init?(path: String) {
        guard Self.allowedPath(path), Self.protectedDirectory(path) else { return nil }
        let fd = Self.openFile(path)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var actual = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard let identity = FileIdentity(fd), fcntl(fd, F_GETPATH, &actual) == 0,
              actual.prefix(while: { $0 != 0 }).elementsEqual(path.utf8),
              let digest = Self.executableDigest(fd, size: identity.size),
              let signature = Self.signature(path), FileIdentity(fd) == identity
        else { return nil }
        self.path = path
        file = identity
        sha256 = digest
        codeHash = signature
        guard stillSelected else { return nil }
    }

    private static func openFile(_ path: String) -> Int32 {
        open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
    }

    private static func protectedDirectory(_ path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        let fd = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == geteuid() && info.st_mode & 0o022 == 0
    }

    private var stillSelected: Bool {
        guard Self.protectedDirectory(path) else { return false }
        let fd = Self.openFile(path)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return FileIdentity(fd) == file
    }

    private static func hex(_ string: String, count: Int) -> Bool {
        string.utf8.count == count && string.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    // The same constrained text appears in the native confirmation. Never
    // interpret URL syntax, relative components, escapes or display controls.
    private static func allowedPath(_ path: String) -> Bool {
        guard path.first == "/", path.utf8.count <= 512, !path.contains("  "),
              path.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/_.- ".contains($0)) })
        else { return false }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1, parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.first != " " && $0.last != " "
        }), let name = parts.last, name.first?.isLetter == true, !name.contains(" ") else { return false }
        // Exclude common general-purpose evaluators and launchers, including
        // versioned names. Also require the sealed build name below. Arbitrary
        // native code can still evaluate input, so explicit trust is essential.
        let tools: Set<Substring> = [
            "sh", "bash", "dash", "ksh", "csh", "tcsh", "zsh", "fish", "nu", "pwsh", "powershell",
            "busybox", "toybox", "env", "xargs", "exec", "sudo", "su", "open", "launchctl",
            "python", "pypy", "perl", "ruby", "irb", "php", "lua", "luajit", "node", "nodejs", "bun",
            "deno", "js", "jsc", "java", "jshell", "swift", "swiftc", "xcrun", "lldb", "gdb", "tclsh",
            "awk", "gawk", "mawk", "sed", "bc", "dc", "sqlite", "make", "ninja", "r", "julia"
        ]
        let components = name.lowercased().split { !$0.isLetter }
        return tools.isDisjoint(with: components) && !components.contains(where: { $0.hasSuffix("script") })
    }

    private static func executableDigest(_ fd: Int32, size: off_t) -> String? {
        var magic: UInt32 = 0
        guard pread(fd, &magic, 4, 0) == 4, [MH_MAGIC_64, FAT_CIGAM, FAT_CIGAM_64].contains(magic) else { return nil }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var remaining = Int(size)
        while remaining > 0 {
            let count = read(fd, &buffer, min(remaining, 64 * 1024))
            guard !Task.isCancelled, count > 0 else { return nil }
            buffer.withUnsafeBytes { bytes in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes.prefix(count)))
            }
            remaining -= count
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func signature(_ path: String) -> String? {
        let url = URL(filePath: path)
        var code: SecStaticCode?
        var dictionary: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures).union(.noNetworkAccess)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &dictionary) == errSecSuccess,
              let info = dictionary as? [String: Any],
              (info[kSecCodeInfoPlatformIdentifier as String] as? Int ?? 0) == 0,
              let algorithm = info[kSecCodeInfoDigestAlgorithm as String] as? Int, [2, 4, 5].contains(algorithm),
              let identifier = info[kSecCodeInfoIdentifier as String] as? String,
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20
        else { return nil }
        let name = url.lastPathComponent
        // A linker-generated identifier may append a build hash.
        let suffix = identifier.dropFirst(name.count + 1)
        guard identifier == name || (identifier.hasPrefix(name + "-") && !suffix.isEmpty &&
            suffix.allSatisfy({ $0.isASCII && $0.isHexDigit })) else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Caller owns this unreaped, suspended child. Verify the actual image
    /// against the reviewed code directory, even if the path changed at spawn.
    func matchesSuspendedChild(_ pid: pid_t) -> Bool {
        guard isValid, pid > 0 else { return false }
        var code: SecCode?
        var requirement: SecRequirement?
        let guest = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        let rule = "cdhash H\"\(codeHash)\"" as CFString
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return SecRequirementCreateWithString(rule, [], &requirement) == errSecSuccess && requirement != nil
            && SecCodeCopyGuestWithAttributes(nil, guest, [], &code) == errSecSuccess
            && code.map { SecCodeCheckValidity($0, .noNetworkAccess, requirement) } == errSecSuccess
            && proc_pidpath(pid, &buffer, UInt32(4 * MAXPATHLEN)) > 0 && buffer.prefix(while: { $0 != 0 }).elementsEqual(path.utf8)
            && stillSelected
    }
}
