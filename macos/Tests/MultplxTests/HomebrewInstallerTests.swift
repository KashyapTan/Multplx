import Foundation
import Testing
@testable import Multplx

private struct BrewFixture {
    let prefix: URL
    let repository: URL
    let revision = String(repeating: "a", count: 40)
    let checksum = String(repeating: "d", count: 64)
    var release: HomebrewUpdateCheck.Release { .init(version: 169, revision: revision, archiveSHA: checksum) }
    var formula: Data {
        Data("class Multplx < Formula\n  url \"https://github.com/KashyapTan/Multplx/archive/\(revision).tar.gz\"\n  version \"169\"\n  sha256 \"\(checksum)\"\nend\n".utf8)
    }
    var opt: URL { prefix.appending(path: "opt/multplx") }
    var log: URL { prefix.appending(path: "commands") }
    func app(_ build: Int) -> URL { prefix.appending(path: "Cellar/multplx/\(build)/libexec/Multplx.app") }

    init(intel: Bool = false) throws {
        let files = FileManager.default
        prefix = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: "Keg \(UUID().uuidString)")
        repository = intel ? prefix.appending(path: "Homebrew") : prefix
        for name in ["bin", "opt", "Homebrew/bin"] {
            try files.createDirectory(at: prefix.appending(path: name), withIntermediateDirectories: true)
        }
        for number in [168, 169] {
            let keg = prefix.appending(path: "Cellar/multplx/\(number)")
            try files.createDirectory(at: app(number), withIntermediateDirectories: true)
            try files.createDirectory(at: keg.appending(path: ".brew"), withIntermediateDirectories: true)
            try formula.write(to: keg.appending(path: ".brew/multplx.rb"))
            let receipt = #"{"source":{"tap":"kashyaptan/multplx","spec":"stable","versions":{"stable":"\#(number)"}}}"#
            try Data(receipt.utf8).write(to: keg.appending(path: "INSTALL_RECEIPT.json"))
        }
        try files.createSymbolicLink(atPath: opt.path, withDestinationPath: "../Cellar/multplx/168")
        if intel {
            try files.createSymbolicLink(atPath: prefix.appending(path: "bin/brew").path,
                                         withDestinationPath: "../Homebrew/bin/brew")
        }
        let script = """
        #!/bin/sh
        set -eu
        printf '%s\\n' "$*" >> commands
        test "$HOMEBREW_NO_INSTALL_CLEANUP" = 1
        test "$HOMEBREW_NO_AUTO_UPDATE" = 1
        test "$HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" = 1
        if test "$*" = 'update --quiet'; then
          /bin/cp fetched '\(intel ? "Homebrew/" : "")Library/Taps/kashyaptan/homebrew-multplx/Formula/multplx.rb'
        elif test "$*" = 'upgrade --formula kashyaptan/multplx/multplx'; then
          test ! -e fail
          if test -e slow; then /bin/sleep 0.15; fi
          /bin/ln -sfn ../Cellar/multplx/169 opt/multplx
        else
          exit 2
        fi
        """
        let executable = repository.appending(path: "bin/brew")
        try Data(script.utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try files.createDirectory(at: repository.appending(path: "Library/Taps/kashyaptan/homebrew-multplx/Formula"),
                                  withIntermediateDirectories: true)
        try formula.write(to: prefix.appending(path: "fetched"))
    }

    func remove() { try? FileManager.default.removeItem(at: prefix) }
}

struct HomebrewInstallerTests {
    @Test(arguments: [false, true])
    func realFileLayoutAndScopedCommand(intel: Bool) throws {
        let lab = try BrewFixture(intel: intel)
        defer { lab.remove() }
        let current = try HomebrewInstallation(app: lab.opt.appending(path: "libexec/Multplx.app"), version: 168)
        #expect(current.app.path == lab.app(168).path)
        let manager = HomebrewUpdateCommand(installation: current, formula: lab.formula)
        let expected = [
            "HOME": NSHomeDirectory(), "USER": NSUserName(), "LOGNAME": NSUserName(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:" + lab.prefix.appending(path: "bin").path,
            "LANG": "en_US.UTF-8", "SHELL": "/bin/bash", "GIT_TERMINAL_PROMPT": "0",
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1",
            "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1", "HOMEBREW_NO_AUTOREMOVE": "1",
            "HOMEBREW_NO_ANALYTICS": "1"
        ]
        #expect(manager.environment == expected)
        try manager.run(.refresh)
        try manager.run(.refresh) // Already current, do not refresh twice.
        try manager.run(.upgrade)
        let next = try current.successor(lab.release)
        #expect(next.app.path == lab.app(169).path)
        #expect(throws: (any Error).self) { try current.current() }
        let wrong = HomebrewUpdateCheck.Release(version: 169, revision: String(repeating: "f", count: 40), archiveSHA: lab.checksum)
        #expect(throws: HomebrewUpdateIssue.changed) { _ = try current.successor(wrong) }
        #expect(try String(contentsOf: lab.log, encoding: .utf8) == "update --quiet\nupgrade --formula kashyaptan/multplx/multplx\n")
    }

    @Test func refuseForeignReceiptsStaleOffersAndFailedUpgrade() throws {
        let lab = try BrewFixture()
        defer { lab.remove() }
        let current = try HomebrewInstallation(app: lab.app(168), version: 168)
        let manager = HomebrewUpdateCommand(installation: current, formula: lab.formula)
        #expect(throws: HomebrewUpdateIssue.unsupported) { _ = try HomebrewInstallation(app: lab.app(169), version: 169) }
        #expect(throws: HomebrewUpdateIssue.stale) { try manager.run(.upgrade) }
        #expect(!FileManager.default.fileExists(atPath: lab.log.path))
        try manager.run(.refresh)
        try Data().write(to: lab.prefix.appending(path: "fail"))
        #expect(throws: HomebrewUpdateIssue.upgrade) { try manager.run(.upgrade) }
        try current.current()
        try Data("new release".utf8).write(to: current.tapFormula)
        #expect(throws: HomebrewUpdateIssue.stale) { try manager.run(.upgrade) }
        let receipt = current.keg.appending(path: "INSTALL_RECEIPT.json")
        let foreign = try String(contentsOf: receipt, encoding: .utf8)
            .replacingOccurrences(of: "kashyaptan", with: "other")
        try Data(foreign.utf8).write(to: receipt)
        #expect(throws: HomebrewUpdateIssue.unsupported) { try manager.run(.refresh) }
        #expect(try String(contentsOf: lab.log, encoding: .utf8) == "update --quiet\nupgrade --formula kashyaptan/multplx/multplx\n")
    }

    @Test func packageDeadlineDoesNotCancelOrReplayTransaction() async throws {
        let lab = try BrewFixture()
        defer { lab.remove() }
        let current = try HomebrewInstallation(app: lab.app(168), version: 168)
        let command = HomebrewUpdateCommand(installation: current, formula: lab.formula)
        try lab.formula.write(to: current.tapFormula)
        try Data().write(to: lab.prefix.appending(path: "slow"))
        #expect(throws: HomebrewUpdateIssue.upgrading) { try command.run(.upgrade, timeout: .milliseconds(1)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while lab.opt.resolvingSymlinksInPath().path == current.keg.path, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(try current.successor(lab.release).version == 169)
        #expect(try String(contentsOf: lab.log, encoding: .utf8) == "upgrade --formula kashyaptan/multplx/multplx\n")
    }

    @Test func rejectExternalManagerAndReceiptAliases() throws {
        let lab = try BrewFixture()
        defer { lab.remove() }
        let current = try HomebrewInstallation(app: lab.app(168), version: 168)
        let files = FileManager.default
        let receipt = current.keg.appending(path: "INSTALL_RECEIPT.json")
        let copy = lab.prefix.appending(path: "alternate")
        try files.moveItem(at: receipt, to: copy)
        try files.createSymbolicLink(at: receipt, withDestinationURL: copy)
        #expect(throws: HomebrewUpdateIssue.unsupported) { try current.current() }
        try files.removeItem(at: receipt)
        try files.moveItem(at: copy, to: receipt)
        try current.current()
        try files.moveItem(at: current.brew, to: copy)
        try files.createSymbolicLink(at: current.brew, withDestinationURL: copy)
        #expect(throws: HomebrewUpdateIssue.unsupported) { try current.current() }
        #expect(!files.fileExists(atPath: lab.log.path))
    }

    @Test func restartBindsNonceVersionBothComponentsAndRuntimeDigests() throws {
        let app = URL(fileURLWithPath: "/sandbox/Cellar/multplx/169/libexec/Multplx.app")
        let keg = HomebrewUpdateCheck(channel: "homebrew", identifier: HomebrewInstallation.identifier, app: app)
        let dev = HomebrewUpdateCheck(channel: "development", identifier: MacAppRelease.product + ".dev",
                                      app: app, sourceVersion: "169")
        let image = HomebrewImage(label: "1.0 (2)", build: 2, appSHA: String(repeating: "a", count: 64),
                                  runtimeSHA: String(repeating: "b", count: 64))
        func hint(_ number: UInt64, nonce: String? = nil) -> HomebrewUpdateHandoff {
            .init(id: nonce ?? HomebrewUpdateHandoff.makeID(version: number), parent: getpid() + 1, version: number,
                  appSHA: image.appSHA, runtimeSHA: image.runtimeSHA)
        }
        let record = hint(169)
        #expect(try HomebrewUpdateHandoff.decode(record.environment, tap: keg) == record)
        #expect(try HomebrewUpdateHandoff.decode(record.environment, tap: dev) == nil)
        #expect(try HomebrewUpdateHandoff.decode(hint(170).environment, tap: keg) == nil)
        #expect(try HomebrewUpdateHandoff.decode(hint(169, nonce: "brew-169-bad").environment, tap: keg) == nil)
        let rows = ["app", "runtime"].map {
            UpdateComponent(component: $0, expected: String(repeating: "c", count: 64), state: "blocked",
                            version: "1.0 (3)", candidate: image.label, reason: nil,
                            canRecover: false, canRollback: false, canDefer: false)
        }
        let action = try record.confirmation(rows: rows, image: image)
        let wire = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(action))
        #expect(wire["kind"] == "confirm_homebrew" && wire["handoff_id"] == record.id)
        #expect(wire["app_sha256"] == image.appSHA && wire["runtime_sha256"] == image.runtimeSHA)
        let payload = HomebrewUpdateHandoff.Confirmation(target: AgentFixture.target("main", owner: "owner"), action: action)
        let encoded = try NativeRequest(id: "fresh", operation: "update", payload: payload).bytes()
        let frame = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(frame["op"] as? String == "update" && frame["action"] as? [String: String] == wire)
        let mixed = HomebrewImage(label: image.label, build: image.build, appSHA: image.appSHA, runtimeSHA: image.appSHA)
        #expect(throws: HomebrewUpdateIssue.review) { _ = try record.confirmation(rows: rows, image: mixed) }
        #expect(throws: HomebrewUpdateIssue.review) { _ = try record.confirmation(rows: [rows[0]], image: image) }
    }

    @Test @MainActor func lateLaunchCannotBypassParentExitOnRetry() async throws {
        let record = HomebrewUpdateHandoff(id: HomebrewUpdateHandoff.makeID(version: 169),
                                           parent: getpid() + 1, version: 169,
                                           appSHA: String(repeating: "a", count: 64),
                                           runtimeSHA: String(repeating: "b", count: 64))
        let gate = HomebrewUpdateHandoff.StartupGate(record)
        for _ in 0..<2 {
            await #expect(throws: HomebrewUpdateIssue.reopen) {
                _ = try await gate.take(timeout: .zero, exited: { _ in false })
            }
            #expect(gate.pending == record)
        }
        let released = try await gate.take(timeout: .zero, exited: { $0 == record })
        #expect(released == record)
        let normal = try await gate.take(timeout: .zero, exited: { _ in false })
        #expect(normal == nil && gate.pending == nil)
    }

    @Test @MainActor func recheckLocalEditorsAndAnswersAtEveryHandoff() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shelf = ChatDraftShelf(directory: root)
        let main = ChatFixture.agent()
        let question = NativeQuestion(id: "ask", target: ChatFixture.agent("worker").target,
                                      kind: "question", text: "Which notes?", status: "pending")
        var snapshot = ChatFixture.projection([main])
        snapshot.workspaceSessionID = main.id
        snapshot.questions = [question]
        shelf.reconcile(snapshot)
        let chat = shelf.drafts(for: main.target)
        chat.draft.text = "local edit"
        let answer = try #require(shelf.answerDraft(for: question))
        answer.text = "local answer"
        #expect(shelf.canCloseForUpdate())
        chat.beginOperation("sending", for: main.target)
        #expect(!shelf.canCloseForUpdate())
        chat.endOperation(for: main.target)
        #expect(shelf.canCloseForUpdate())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        answer.text = "edited while launch was unavailable"
        #expect(!shelf.canCloseForUpdate())
        #expect(answer.text == "edited while launch was unavailable")
        #expect(chat.draft.text == "local edit")
    }
}
