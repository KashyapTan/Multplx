import Foundation
import Testing
import HostBridge
@testable import Multplx

struct NativeBoundaryTests {
    // Foreground and background modes use the private host. Read-only inspection
    // must also work when opening the active workspace failed.
    private static let launches = [
        "Multplx/NativeHostPipe.swift": ("executable", #"["--home",home.path,"--stdio"]"#),
        "HostBridge/HostRelay.swift": ("config.executable", #"["--home",config.home.path,"--stdio"]"#),
        // Only the fixed system extractor may unpack a checksum-verified
        // Cursor Agent archive. No provider executable or shell is started.
        "Multplx/ProviderDownload.swift": (
            #"URL(fileURLWithPath:"/usr/bin/tar")"#,
            #"["-xzf",path.path,"--strip-components=1","--no-same-owner","-C",release.path]"#
        ),
        "Multplx/LegacySettings.swift": (
            #"Bundle.main.bundleURL.appending(path:"Contents/MacOS/multplx-host")"#,
            #"["--inspect-legacy",path]"#
        ),
    ]

    // The private host may use the caller's directory list only as a
    // discovery hint, never as an executable search path.
    private static let discovery = #"process.environment?["MULTPLX_DISCOVERY_PATH"] = ProcessInfo.processInfo.environment["PATH"]"#

    // Cover all branches, including unavailable-provider and upgrade error paths.
    // The optional user terminal is its own target, reached only from the companion UI.
    private static func forbidden(in source: String, path: String) -> [String] {
        var patterns = [
            #"\b(?:SwiftTerm|TerminalView|LocalProcessTerminalView|openpty|forkpty|posix_openpt|posix_spawnp?|NSTask|NSAppleScript)\b"#,
            #"\b(?:exec[lv][ep]?|popen|(?<!\.)system|Darwin\.system)\s*\("#,
            #"\b(?:tmux|cmux|herdr|osascript|Homebrew|Terminal\.app|send-keys|capture-pane|paste-buffer)\b"#,
            #"(?i)\b(?:open|use|check|in|via) (?:the |a )?(?:provider )?(?:terminal|console|multplx CLI)\b"#,
            #"/(?:usr/)?bin/(?:env|sh|zsh|bash|fish|mx|multplx)\b"#,
            #"\b(?:MX_MACOS_EXECUTABLE|MX_HOME|CODEX_HOME|CLAUDE_CONFIG_DIR|CURSOR_CONFIG_DIR)\b|\"PATH\""#,
            #"\.(?:codex|claude|cursor)/(?:sessions|projects|chats|history|auth|credentials)"#,
            #"\b(?:ChatRuntime|ChatRPC|WorkspaceCommand|EmbeddedConsole|ProviderConsole|ConsolePane|ProviderNativeSession|CodexTUIInventory|ManagedSlashPane|PrimarySlashPane)\b"#,
        ]
        if !path.hasPrefix("Multplx/Companion") {
            patterns.append(#"\bPersonalShell(?:Tabs|View)?\b"#)
        }
        if launches[path] == nil {
            patterns.append(#"\bProcess\b"#)
        }
        return patterns.filter { source.range(of: $0, options: .regularExpression) != nil }
    }

    private static func permittedLaunch(_ code: String, executable: String, arguments: String) -> Bool {
        let compact = code.filter { !$0.isWhitespace }
        return compact.components(separatedBy: "Process()").count == 2
            && compact.components(separatedBy: ".executableURL=").count == 2
            && compact.contains(".executableURL=\(executable)")
            && compact.components(separatedBy: ".arguments=").count == 2
            && compact.contains(".arguments=\(arguments)")
            && !code.contains("ProcessInfo.processInfo.environment")
    }

    @Test func archiveBoundaryRejectsAlternateExtractorsAndInheritedEnvironment() throws {
        let path = "Multplx/ProviderDownload.swift"
        let (executable, arguments) = try #require(Self.launches[path])
        func allowed(_ command: String) -> Bool {
            Self.permittedLaunch(command, executable: executable, arguments: arguments)
        }
        let fixture = "let tar = Process()\ntar.executableURL = \(executable)\ntar.arguments = \(arguments)"
        #expect(allowed(fixture))
        #expect(!allowed(fixture.replacingOccurrences(of: "/usr/bin/tar", with: "/tmp/tar")))
        #expect(!allowed(fixture.replacingOccurrences(of: "--no-same-owner", with: "--unsafe-paths")))
        #expect(!allowed(fixture + "\ntar.environment = ProcessInfo.processInfo.environment"))
        #expect(!Self.forbidden(in: #"process.environment?["PATH"] = directories"#, path: "HostBridge/HostRelay.swift").isEmpty)
    }

    @Test func agentCodeHasNoTerminalOrLegacyProviderRoute() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        for target in ["Multplx", "HostBridge", "MultplxService"] {
            let directory = sources.appending(path: target)
            let files = try #require(FileManager.default.enumerator(atPath: directory.path))
            var checked = 0
            for case let name as String in files where name.hasSuffix(".swift") {
                let path = target + "/" + name
                var code = try String(contentsOf: directory.appending(path: name), encoding: .utf8)
                if ["Multplx/NativeHostPipe.swift", "HostBridge/HostRelay.swift"].contains(path) {
                    let lines = code.components(separatedBy: "\n")
                    let remaining = lines.filter { $0.trimmingCharacters(in: .whitespaces) != Self.discovery }
                    #expect(remaining.count == lines.count - 1)
                    code = remaining.joined(separator: "\n")
                }
                if path == "HostBridge/DiscoveryProfiles.swift" {
                    // Only literal reads in the three-entry discovery map are
                    // permitted. Provider environment writes stay forbidden.
                    let fields: Set<String> = [
                        #""codex": environment["CODEX_HOME"],"#,
                        #""claude": environment["CLAUDE_CONFIG_DIR"],"#,
                        #""cursor": environment["CURSOR_CONFIG_DIR"]"#
                    ]
                    let lines = code.components(separatedBy: "\n")
                    let remaining = lines.filter { !fields.contains($0.trimmingCharacters(in: .whitespaces)) }
                    #expect(remaining.count == lines.count - fields.count)
                    code = remaining.joined(separator: "\n")
                }
                let hits = Self.forbidden(in: code, path: path)
                #expect(hits.isEmpty, "Disallowed process, provider or terminal access in \(path): \(hits)")
                if let (executable, arguments) = Self.launches[path] {
                    #expect(Self.permittedLaunch(code, executable: executable, arguments: arguments), "\(path)")
                }
                checked += 1
            }
            #expect(checked > 0, "No sources checked in \(target)")
        }
    }

    @Test(arguments: [
        "catch { let fallback = Process() }", "import SwiftTerm", "forkpty(&fd, nil, nil, nil)",
        "PersonalShellView(directory: home)", "ChatRuntime.command(executable, [])",
        #"let launch = "/bin/bash""#, #"let recovery = "tmux capture-pane""#,
        #"let session = home.appending(path: ".codex/sessions")"#,
        #"let tool = environment["PATH"]"#, #"let error = "Open Terminal to reconnect.""#,
        "Darwin.system(command)", "posix_spawnp(&pid, executable, nil, nil, args, nil)",
    ])
    func guardRejectsFallbacks(_ fallback: String) {
        #expect(!Self.forbidden(in: fallback, path: "Multplx/ChatView.swift").isEmpty)
    }

    @Test func onlyProviderAdoptionGetsExtendedForegroundAndBackgroundDeadlines() {
        for ordinary: TimeInterval in [15, 20] {
            #expect(hostRequestTimeout("adopt_provider", ordinary: ordinary) == 120)
            for op in ["settings", "connect", "snapshot", "hello", "adopt_provider_again"] {
                #expect(hostRequestTimeout(op, ordinary: ordinary) == ordinary)
            }
        }
    }

    @Test func slowProviderAdoptionSurvivesOrdinaryDeadlineWithoutReplay() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let peer = folder.appending(path: "peer")
        let script = #"""
        #!/bin/sh
        read -r hello
        echo '{"v":1,"id":"one","type":"receipt","status":"saved","cursor":1}'
        read -r adoption
        echo "$adoption" >> requests
        /bin/sleep 1.25
        echo '{"v":1,"id":"two","type":"receipt","status":"saved","cursor":2}'
        """#
        try script.write(to: peer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: peer.path)
        let pipe = NativeHostPipe(home: folder, executable: peer, timeout: 1)
        _ = try await pipe.exchange(Data(#"{"op":"hello"}"#.utf8), id: "one", observe: { _ in })
        let request = #"{"op":"adopt_provider"}"#
        let result = try await pipe.exchange(Data(request.utf8), id: "two", observe: { _ in })
        #expect(try NativeFrame.decode(result).cursor == 2)
        #expect(try String(contentsOf: folder.appending(path: "requests"), encoding: .utf8) == request + "\n")
    }

    @Test @MainActor func missingPrivateHostKeepsChatUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let pipe = NativeHostPipe(home: root, executable: root.appending(path: "multplx-host"))
        let host = NativeHostStore(home: root, transport: pipe)
        for _ in 0..<2 {
            await host.refresh()
            #expect(host.problem?.code == "host_missing")
            #expect(!host.isReady)
            #expect(host.snapshot == nil)
            #expect(!FileManager.default.fileExists(atPath: root.path))
        }
    }
}
