import Foundation
import Testing
@testable import Multplx

@Test func projectFilterUsesIdentityAndSearchesArtifacts() throws {
    let task = try #require(PortfolioSnapshot.preview.tasks.first)
    #expect(TaskFilter(project: task.project.id, search: task.title.uppercased()).matches(task))
    #expect(!TaskFilter(project: "another-checkout").matches(task))
    let withFile = try #require(PortfolioSnapshot.preview.tasks.first { !$0.artifacts.isEmpty })
    #expect(TaskFilter(search: withFile.artifacts[0].title).matches(withFile))
}

@Test func questionReplyPreservesContextAndRejectsChangedQuestions() throws {
    let snapshot = PortfolioSnapshot.preview
    let question = try #require(snapshot.attention.first { $0.kind == .question })
    let task = try #require(snapshot.tasks.first { $0.id == question.taskKey })
    let message = try snapshot.answerMessage(for: question, text: "Use the smaller change.")
    #expect(message.contains(task.taskID))
    #expect(message.contains("Use the smaller change."))
    if let decision = question.decision { #expect(message.contains(decision.id)) }
    let changed = PortfolioAttention(id: question.id, taskKey: question.taskKey, title: question.title,
                                     text: "Another decision", kind: .question, decision: question.decision, url: nil)
    #expect(WorkspaceNotice.attention(changed).key != WorkspaceNotice.attention(question).key)
    #expect(throws: WorkspaceFailure.self) { try snapshot.answerMessage(for: changed, text: "yes") }
    #expect(throws: WorkspaceFailure.self) { try snapshot.answerMessage(for: question, text: "   ") }
}

@Test func historyRestrictsDirectoriesAndChildThreads() {
    var row: ChatObject = ["id": UUID().uuidString, "cwd": "/runtime", "preview": "Plan a release"]
    #expect(SavedConversation(row, roots: ["/runtime"])?.title == "Plan a release")
    #expect(SavedConversation(row, roots: ["/elsewhere"]) == nil)
    row["parentThreadId"] = UUID().uuidString
    #expect(SavedConversation(row, roots: ["/runtime"]) == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MX_TEST_MAC_HISTORY"] == "1"))
@MainActor func installedCodexHistory() async throws {
    let launcher = try ChatRuntime.launcherURL()
    let paths = try await ChatRuntime.command(launcher, ["paths"], environment: PortfolioRuntime.environment)
    let line = try #require(String(decoding: paths, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("home=/") })
    let library = HistoryLibrary()
    defer { library.close() }
    await library.open(URL(fileURLWithPath: String(line.dropFirst(5))))
    #expect(library.error == nil)
    let first = try #require(library.threads.first)
    await library.read(first.id)
    #expect(library.error == nil)
    #expect(!library.messages.isEmpty)
}

@Test func startupUsesOnlyDoctorRepairsAndKeepsNonzeroFindings() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let launcher = folder.appendingPathComponent("multplx")
    let script = """
    #!/bin/sh
    test "$*" = 'doctor --fix --json' || exit 1
    test -n "$MX_HOME" || exit 1
    echo '{"findings":[{"severity":"FAIL","name":"session-lock","message":"Check ownership"}]}'
    exit 2
    """
    try script.write(to: launcher, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
    let report = try await StartupReport.inspect(launcher: launcher, home: folder)
    #expect(report.problems.map(\.name) == ["session-lock"])
}
