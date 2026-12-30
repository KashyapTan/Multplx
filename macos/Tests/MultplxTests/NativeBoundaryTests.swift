import Foundation
import Testing
import HostBridge
@testable import Multplx

struct NativeBoundaryTests {
    // Foreground and background modes use the private host. Read-only inspection
    // must also work when opening the active workspace failed.
    private static let launches = [
        // The optional companion reader can call only the typed gh login and GET commands.
        "Multplx/CompanionGitHubCLI.swift": ("executable", "command.arguments"),
        "Multplx/NativeHostPipe.swift": ("executable", #"["--home",home.path,"--stdio"]"#),
        "HostBridge/HostRelay.swift": ("config.executable", #"["--home",config.home.path,"--stdio"]"#),
        "Multplx/LegacySettings.swift": (
            #"Bundle.main.bundleURL.appending(path:"Contents/MacOS/multplx-host")"#,
            #"["--inspect-legacy",path]"#
        ),
    ]

    @Test func scopedEnvironmentKeepsProviderConfigurationOutOfHostRuntime() throws {
        let source = [
            "HOME": "/untrusted", "USER": "wrong", "LOGNAME": "wrong",
            "PATH": "/custom/bin:/usr/bin", "NODE_EXTRA_CA_CERTS": "/path with spaces/CA.pem",
            "XDG_CONFIG_HOME": "/profile", "HTTPS_PROXY": "https://proxy.invalid",
            "NODE_OPTIONS": "--require=anything", "NODE_TLS_REJECT_UNAUTHORIZED": "0",
            "MULTPLX_PROVIDER_SSL_CERT_FILE": "/forged", "GITHUB_TOKEN": "private",
            "ANTHROPIC_API_KEY": "private", "BASH_ENV": "/startup"
        ]
        let forwarded = DiscoveryProfiles.hostEnvironment(from: source)
        #expect(forwarded["HOME"] != source["HOME"])
        #expect(forwarded["MULTPLX_DISCOVERY_PATH"] == source["PATH"])
        for key in ["NODE_EXTRA_CA_CERTS", "HTTPS_PROXY", "XDG_CONFIG_HOME"] {
            #expect(forwarded["MULTPLX_PROVIDER_" + key] == source[key])
        }
        let data = try #require(forwarded["MULTPLX_DISCOVERY_PROFILES"])
        let hints = try JSONDecoder().decode([String: String].self, from: Data(data.utf8))
        #expect(hints == ["cursor": "/profile/cursor"])
        for key in source.keys where key != "HOME" {
            #expect(forwarded[key] == nil)
        }
        #expect(!forwarded.values.contains("private"))
        #expect(!forwarded.values.contains("0"))
    }

    // Cover all branches, including unavailable-provider and upgrade error paths.
    private static func forbidden(in source: String, path: String) -> [String] {
        var source = source
        if path == "Multplx/HomebrewUpdateInstaller.swift" || path == "Multplx/HomebrewInstallation.swift" {
            // Permit the name in status text, comments and the Intel receipt path only.
            source = source.components(separatedBy: "\n").map { line in
                let text = line.trimmingCharacters(in: .whitespaces)
                if text.hasPrefix("//") || text.hasPrefix("progress(\"") || text.hasPrefix("case ") && text.contains(" = \"") {
                    return line.replacingOccurrences(of: "Homebrew", with: "PackageManager")
                }
                return line.replacingOccurrences(of: #""Homebrew/bin/brew""#, with: #""PackageManager/bin/brew""#)
            }.joined(separator: "\n")
        }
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
        patterns.append(#"\b(?:PersonalShell\w*|CompanionBrowser\w*|CompanionTool\w*)\b"#)
        // Only the offline reader and installed widget renderer may use WebKit.
        if path != "Multplx/ArtifactHTML.swift" && path != "Multplx/WidgetExtensionSurface.swift" {
            patterns.append(#"\b(?:WebKit|WKWebView|WKWebViewConfiguration)\b"#)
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

    // Only the app updater may invoke the linked package manager. After
    // accounting for its fixed commands, scan the rest like any other file.
    private static func updaterRemainder(_ code: String) -> String? {
        var required: Set<String> = [
            "let process = Process()",
            "process.executableURL = installation.brew",
            "process.environment = environment",
            #"process.arguments = ["update", "--quiet"]"#,
            #"process.arguments = ["upgrade", "--formula", HomebrewInstallation.formula]"#,
            #""PATH": "/usr/bin:/bin:/usr/sbin:/sbin:" + installation.prefix.appending(path: "bin").path,"#,
            #""LANG": "en_US.UTF-8", "SHELL": "/bin/bash", "GIT_TERMINAL_PROMPT": "0","#,
        ]
        let remaining = code.components(separatedBy: "\n").filter {
            required.remove($0.trimmingCharacters(in: .whitespaces)) == nil
        }.joined(separator: "\n")
        guard required.isEmpty,
              remaining.range(of: #"\.\s*(?:executableURL|arguments|environment|launchPath)\b"#,
                              options: .regularExpression) == nil else { return nil }
        return remaining
    }

    // Only the dedicated native recipient may launch the exact, suspended
    // image with private stdin. Keep checking the rest of this file normally.
    private static func localRunnerRemainder(_ code: String) -> String? {
        var required: Set<String> = [
            "var attributes: posix_spawnattr_t?",
            "guard posix_spawnattr_init(&attributes) == 0 else { return nil }",
            "defer { posix_spawnattr_destroy(&attributes) }",
            "var actions: posix_spawn_file_actions_t?",
            "guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }",
            "defer { posix_spawn_file_actions_destroy(&actions) }",
            "let flags = Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)",
            "guard posix_spawnattr_setflags(&attributes, flags) == 0,",
            "posix_spawnattr_setpgroup(&attributes, 0) == 0,",
            "posix_spawn_file_actions_adddup2(&actions, ends[0], STDIN_FILENO) == 0,",
            "posix_spawn_file_actions_addclose(&actions, ends[0]) == 0,",
            #"posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,"#,
            "posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO) == 0",
            #"guard posix_spawn_file_actions_addchdir(&actions, "/") == 0 else { return nil }"#,
            #"guard posix_spawn_file_actions_addchdir_np(&actions, "/") == 0 else { return nil }"#,
            "guard let executable = strdup(path) else { return nil }",
            "defer { free(executable) }",
            "let arguments: [UnsafeMutablePointer<CChar>?] = [executable, nil]",
            "let environment: [UnsafeMutablePointer<CChar>?] = [nil]",
            "guard posix_spawn(&pid, executable, &actions, &attributes, arguments, environment) == 0 else { return nil }",
            "await authorization.deliver(to: input, for: self),",
        ]
        let remaining = code.components(separatedBy: "\n").filter {
            required.remove($0.trimmingCharacters(in: .whitespaces)) == nil
        }.joined(separator: "\n")
        let extra = #"\b(?:posix_spawn\w*|actions|attributes|flags|executable|path|arguments|environment|getenv|ProcessInfo)\b"#
        guard required.isEmpty, remaining.range(of: extra, options: .regularExpression) == nil else { return nil }
        return remaining
    }

    @Test func localRecipientHasOneFixedSuspendedLaunch() throws {
        let runner = "Multplx/SecretLocalRunner.swift"
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources")
        let source = try String(contentsOf: sources.appending(path: runner), encoding: .utf8)
        let rest = try #require(Self.localRunnerRemainder(source))
        #expect(Self.forbidden(in: rest, path: runner).isEmpty)
        for (before, after) in [
            ("[executable, nil]", "[executable, option, nil]"),
            ("= [nil]", "= inherited"),
            ("POSIX_SPAWN_START_SUSPENDED | ", ""),
            ("&actions, ends[0]", "&actions, another"),
            ("strdup(path)", "strdup(other)"),
            ("authorization.deliver", "other.deliver")
        ] {
            #expect(Self.localRunnerRemainder(source.replacingOccurrences(of: before, with: after)) == nil)
        }
        for extra in ["posix_spawnp(&pid, executable, nil, nil, args, nil)",
                      "posix_spawn_file_actions_addinherit_np(&actions, fd)", "let path = other",
                      "ProcessInfo.processInfo.environment", "Process()", "Darwin.system(command)"] {
            if let remainder = Self.localRunnerRemainder(source + "\n" + extra) {
                #expect(!Self.forbidden(in: remainder, path: runner).isEmpty)
            }
        }
    }

    @Test func onlyAppUpdatesCanUseTheLinkedPackageManager() throws {
        let installer = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Multplx/HomebrewUpdateInstaller.swift")
        let source = try String(contentsOf: installer, encoding: .utf8)
        #expect(Self.updaterRemainder(source) != nil)
        #expect(HomebrewInstallation.formula == "kashyaptan/multplx/multplx")
        for extra in ["process.arguments = other", "process.executableURL = another",
                      "process.environment = ProcessInfo.processInfo.environment", "let other = Process()"] {
            let changed = source + "\n" + extra
            if let rest = Self.updaterRemainder(changed) {
                #expect(!Self.forbidden(in: rest, path: "Multplx/HomebrewUpdateInstaller.swift").isEmpty)
            }
        }
        for path in ["Multplx/ProviderUpdates.swift", "Multplx/ProviderUpdateControls.swift"] {
            #expect(!Self.forbidden(in: "let process = Process()", path: path).isEmpty)
            #expect(!Self.forbidden(in: "Homebrew", path: path).isEmpty)
        }
    }

    @Test func providerSetupCannotStartProcessesOrInheritEnvironment() {
        for file in ["ProviderSetup", "ProviderPrompt", "ProviderConnections"] {
            #expect(!Self.forbidden(in: "let task = Process()", path: "Multplx/" + file + ".swift").isEmpty)
        }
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
                    let remaining = lines.filter { $0.trimmingCharacters(in: .whitespaces) != "process.environment = DiscoveryProfiles.hostEnvironment()" }
                    #expect(remaining.count == lines.count - 1)
                    code = remaining.joined(separator: "\n")
                }
                if path == "HostBridge/DiscoveryProfiles.swift" {
                    // Only the shared foreground and background relay reads these
                    // names. Provider settings must remain inert inside the host.
                    let fields: Set<String> = [
                        #"static let profileNames = ["codex": "CODEX_HOME", "claude": "CLAUDE_CONFIG_DIR", "cursor": "CURSOR_CONFIG_DIR"]"#,
                        #""codex": environment["CODEX_HOME"],"#,
                        #""claude": environment["CLAUDE_CONFIG_DIR"],"#,
                        #""cursor": environment["CURSOR_CONFIG_DIR"] ?? environment["XDG_CONFIG_HOME"].map { $0 + "/cursor" }"#,
                        #"result["MULTPLX_DISCOVERY_PATH"] = environment["PATH"]"#,
                        #""CODEX_HOME", "CLAUDE_CONFIG_DIR", "CURSOR_CONFIG_DIR","#
                    ]
                    let lines = code.components(separatedBy: "\n")
                    let remaining = lines.filter { !fields.contains($0.trimmingCharacters(in: .whitespaces)) }
                    #expect(remaining.count == lines.count - fields.count)
                    code = remaining.joined(separator: "\n")
                }
                // The installation UI may name the distribution channel.
                // All process and executable boundaries still apply.
                if path == "Multplx/ProviderSetup.swift" || path == "Multplx/ProviderPrompt.swift" {
                    code = code.replacingOccurrences(of: "with Homebrew (brew install --cask", with: "")
                        .replacingOccurrences(of: #""homebrew": "Homebrew""#, with: "")
                }
                if path == "Multplx/HomebrewUpdateInstaller.swift" {
                    code = try #require(Self.updaterRemainder(code))
                }
                if path == "Multplx/SecretLocalRunner.swift" {
                    code = try #require(Self.localRunnerRemainder(code))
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
        "CompanionBrowserTabs()", "import WebKit", "WKWebView(frame: .zero)",
        #"let launch = "/bin/bash""#, #"let recovery = "tmux capture-pane""#,
        #"let session = home.appending(path: ".codex/sessions")"#,
        #"let tool = environment["PATH"]"#, #"let error = "Open Terminal to reconnect.""#,
        "Darwin.system(command)", "posix_spawnp(&pid, executable, nil, nil, args, nil)",
    ])
    func guardRejectsFallbacks(_ fallback: String) {
        #expect(!Self.forbidden(in: fallback, path: "Multplx/ChatView.swift").isEmpty)
    }

    @Test func widgetRendererHasNoProcessException() {
        let renderer = "Multplx/WidgetExtensionSurface.swift"
        #expect(Self.forbidden(in: "import WebKit", path: renderer).isEmpty)
        #expect(!Self.forbidden(in: "Process()", path: renderer).isEmpty)
        #expect(!Self.forbidden(in: "import WebKit", path: "HostBridge/WidgetExtensionSurface.swift").isEmpty)
        #expect(!Self.forbidden(in: "WKWebView()", path: "Multplx/WidgetFramePolicy.swift").isEmpty)
    }

    @Test func scopedForegroundAndBackgroundDeadlines() {
        for ordinary: TimeInterval in [15, 20] {
            let install = Data(#"{"install_with_homebrew":true}"#.utf8)
            #expect(hostRequestTimeout("adopt_provider", ordinary: ordinary) == 120)
            #expect(hostRequestTimeout("adopt_provider", ordinary: ordinary, request: install) == 720)
            #expect(hostRequestTimeout("health", ordinary: ordinary) == 5)
            #expect(hostRequestTimeout("connect", ordinary: ordinary) == 180)
            #expect(hostRequestTimeout("connect", ordinary: ordinary, request: install) == 180)
            #expect(hostRequestTimeout("verify_account", ordinary: ordinary) == 120)
            #expect(hostRequestTimeout("sync_provider", ordinary: ordinary) == 120)
            #expect(hostRequestTimeout("update_provider_cli", ordinary: ordinary) == 720)
            #expect(hostRequestTimeout("refresh_usage", ordinary: ordinary) == 120)
            for kind in ["library_list", "library_scan", "mcp", "mcp_page", "native_page", "library_apply"] {
                let request = Data(#"{"op":"settings","action":{"kind":"\#(kind)"}}"#.utf8)
                #expect(hostRequestTimeout("settings", ordinary: ordinary, request: request) == 90)
            }
            for op in ["settings", "snapshot", "hello", "adopt_provider_again", "send", "answer"] {
                #expect(hostRequestTimeout(op, ordinary: ordinary) == ordinary)
                #expect(hostRequestTimeout(op, ordinary: ordinary, request: install) == ordinary)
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
