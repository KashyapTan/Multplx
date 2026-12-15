import Foundation
import Testing
@testable import Multplx

struct NativeBoundaryTests {
    // Foreground and background modes use the private host. Read-only inspection
    // must also work when opening the active workspace failed.
    private static let launches = [
        "Multplx/NativeHostPipe.swift": ("executable", #"["--home",home.path,"--stdio"]"#),
        "HostBridge/HostRelay.swift": ("config.executable", #"["--home",config.home.path,"--stdio"]"#),
        "Multplx/LegacySettings.swift": (
            #"Bundle.main.bundleURL.appending(path:"Contents/MacOS/multplx-host")"#,
            #"["--inspect-legacy",path]"#
        ),
    ]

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

    @Test func agentCodeHasNoTerminalOrLegacyProviderRoute() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        for target in ["Multplx", "HostBridge", "MultplxService"] {
            let directory = sources.appending(path: target)
            let files = try #require(FileManager.default.enumerator(atPath: directory.path))
            var checked = 0
            for case let name as String in files where name.hasSuffix(".swift") {
                let path = target + "/" + name
                let code = try String(contentsOf: directory.appending(path: name), encoding: .utf8)
                let hits = Self.forbidden(in: code, path: path)
                #expect(hits.isEmpty, "Disallowed process, provider or terminal access in \(path): \(hits)")
                if let (executable, arguments) = Self.launches[path] {
                    let compact = code.filter { !$0.isWhitespace }
                    #expect(compact.components(separatedBy: "Process()").count == 2)
                    #expect(compact.components(separatedBy: ".executableURL=").count == 2)
                    #expect(compact.contains(".executableURL=\(executable)"))
                    #expect(compact.components(separatedBy: ".arguments=").count == 2)
                    #expect(compact.contains(".arguments=\(arguments)"))
                    #expect(!code.contains("ProcessInfo.processInfo.environment"))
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
