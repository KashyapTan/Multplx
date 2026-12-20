import Foundation
import Testing
@testable import Multplx

struct PortfolioTests {
    @Test func preservesNestedIdentityAndCurrentAttention() throws {
        let snapshot = PortfolioSnapshot.preview
        let question = try #require(snapshot.attention.first { $0.kind == .question })
        let task = try #require(snapshot.tasks.first { $0.key == question.taskKey })
        let decision = try #require(question.decision)
        #expect(task.ownerHome == "/sample/Commerce")
        #expect(task.taskID == "checkout")
        #expect(decision.id == "invoice-limit")
        #expect(decision.briefRevision == task.briefRevision)
        #expect(decision.workflowRevision == "checkout-flow-2")
        #expect(decision.isOpen)
        #expect(task.statusLabel == "Answer needed")
        #expect(snapshot.descendants.first?.parentTaskKey == "/sample/Multplx#task:commerce")
        #expect(snapshot.domains.first?.validatedHome == snapshot.descendants.first?.home)
        #expect(snapshot.nativeChildren.first?.parentTaskKey == "/sample/Multplx#task:library")
        #expect(snapshot.projects.count == 3)
    }

    @Test func excludesOldQuestionsAndUnverifiedPullRequests() throws {
        let data = Data("""
        {
          "snapshot": {"mx_home": "/example", "portfolio": {
            "schema": "mx-portfolio.v1",
            "tasks": [{
              "key": "/example#task:a", "id": "a", "state": "completed",
              "brief": {"revision": 3},
              "decisions": [
                {"id":"old","question":"Old question?","source":"coordination","state":"open","brief_revision":2,"answer":null},
                {"id":"hint","question":"Status hint?","source":"status-event","state":"open","brief_revision":3,"answer":null}
              ],
              "evidence": {"review_queue":{"state":"ready","pr_ready":true,"pr_url":"https://example.com/pull/1","commit":"old-head"}}
            }]
          }},
          "forge_observations": [
            {"url":"https://example.com/pull/1","state":"open","freshness":"fresh","head":"new-head"}
          ]
        }
        """.utf8)
        let snapshot = try PortfolioSnapshot.decode(data)
        let task = try #require(snapshot.tasks.first)
        #expect(task.decisions.count == 2)
        #expect(task.reviewURL == nil)
        #expect(task.isReconciliation)
        #expect(snapshot.attention.isEmpty)
    }

    @Test func doesNotInferRootLivenessFromUnverifiedOrMismatchedData() throws {
        let data = Data("""
        {
          "snapshot": {"mx_home": "/example", "roots": {"state":"/example/state"},
            "primary": {"schema":"mx-primary-observation.v1","home":"/other",
              "state":"/example/state","status":"live","identity_verified":true},
            "portfolio": {"schema":"mx-portfolio.v1","tasks":[]}
          }
        }
        """.utf8)
        #expect(try PortfolioSnapshot.decode(data).primary == nil)
    }

    @Test func marksMalformedTaskRowsAsPartialAndRejectsUnknownSchemas() throws {
        let envelope = """
        {"snapshot":{"mx_home":"/example","portfolio":{"schema":"SCHEMA",
          "freshness":{"status":"fresh","partial":false,"age_seconds":2},
          "tasks":[{"key":"valid","id":"valid","state":"completed"},{"title":"Missing identity"}]}}}
        """
        let data = Data(envelope.replacingOccurrences(of: "SCHEMA", with: "mx-portfolio.v1").utf8)
        let snapshot = try PortfolioSnapshot.decode(data)
        #expect(snapshot.tasks.map(\.id) == ["valid"])
        #expect(snapshot.freshness.status == "partial")
        #expect(snapshot.freshness.partial)
        #expect(snapshot.freshness.ageSeconds == 2)
        #expect(snapshot.freshness.reasons.count == 1)

        let unsupported = Data(envelope.replacingOccurrences(of: "SCHEMA", with: "mx-portfolio.v2").utf8)
        #expect(throws: PortfolioError.self) { try PortfolioSnapshot.decode(unsupported) }
    }

    @Test func keepsWorkerClaimsAndStaleObservationsOutOfCompletedHistory() throws {
        let data = Data("""
        {"snapshot":{"mx_home":"/example","portfolio":{"schema":"mx-portfolio.v1","tasks":[
          {"key":"reported","id":"reported","state":"working","completion":{"kind":"worker-reported-done"}},
          {"key":"observed","id":"observed","state":"running","freshness":{"status":"stale"},
            "observation":{"quality":"historical","state":"working"}},
          {"key":"delivered","id":"delivered","state":"completed","completion":{"kind":"implementation-complete"}}
        ]}}}
        """.utf8)
        let snapshot = try PortfolioSnapshot.decode(data)
        let tasks = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0) })
        #expect(tasks["reported"]?.statusLabel == "Awaiting parent verification")
        #expect(tasks["reported"]?.isHistory == false)
        #expect(tasks["observed"]?.isReconciliation == true)
        #expect(tasks["observed"]?.isHistory == false)
        #expect(tasks["delivered"]?.statusLabel == "Implementation complete")
        #expect(tasks["delivered"]?.isHistory == true)
    }

    @Test func previewsOnlyCataloguedEvidenceAndOmitsAbsentReports() throws {
        let data = Data("""
        {
          "snapshot": {"mx_home": "/example", "portfolio": {"schema": "mx-portfolio.v1", "tasks": [{
            "key": "/example#task:a", "id": "a",
            "brief": {"path":"/example/data/a/brief.md", "research":["/external/research.md"]},
            "evidence": {"report":{"path":"/example/data/a/report.md","present":false}}
          }]}},
          "artifacts": [
            {"kind":"brief","source_path":"/example/data/a/brief.md","url":"/artifact/data/a/brief.md"}
          ]
        }
        """.utf8)
        let task = try #require(PortfolioSnapshot.decode(data).tasks.first)
        #expect(task.artifacts.map(\.sourcePath) == ["/example/data/a/brief.md"])
        #expect(task.unavailableEvidence.map(\.sourcePath) == ["/external/research.md"])
    }

    @Test func artifactLabelsKeepRelativePathsAvailableForSearchAndCopy() throws {
        let data = Data("""
        {
          "snapshot": {"mx_home": "/example", "portfolio": {"schema": "mx-portfolio.v1", "tasks": []}},
          "artifacts": [
            {"path":"a/subfolder/brief.md","url":"/artifact/data/a/subfolder/brief.md"},
            {"label":"Named report","source_path":"/example/report.md","url":"/artifact/data/report.md"}
          ]
        }
        """.utf8)
        let artifacts = try PortfolioSnapshot.decode(data).artifacts
        #expect(artifacts.map(\.displayTitle) == ["brief.md", "Named report"])
        #expect(artifacts.first?.sourcePath == "a/subfolder/brief.md")
        #expect(artifacts.first?.matches("subfolder") == true)
        #expect(artifacts.last?.copyPath == "/example/report.md")
        let legacy = PortfolioArtifact(title: "task/brief.md", kind: "brief", sourcePath: "/task/brief.md",
                                       route: "/artifact/data/task/brief.md")
        #expect(legacy.displayTitle == "brief.md")
        #expect(legacy.copyPath == "/task/brief.md")
        #expect(PortfolioArtifact.filePath("https://example.invalid/report?key=private") == nil)
        #expect(PortfolioArtifact.filePath("file:///a/report.md") == "file:///a/report.md")
    }

    @Test func constrainsArchivedArtifactRoutes() {
        #expect(PortfolioEndpoint.isArtifactRoute("/artifact/data/brief%20with%20spaces.md"))
        #expect(PortfolioEndpoint.isArtifactRoute("/artifact/ref/" + String(repeating: "a", count: 64)))
        #expect(!PortfolioEndpoint.isArtifactRoute("/artifact/data/../state/private"))
        #expect(!PortfolioEndpoint.isArtifactRoute("/artifact/data/%2e%2e/private"))
        #expect(!PortfolioEndpoint.isArtifactRoute("/artifact/data/task%2Fprivate.md"))
        #expect(!PortfolioEndpoint.isArtifactRoute("/artifact/data/brief with spaces.md"))
        #expect(!PortfolioEndpoint.isArtifactRoute("/artifact/data/brief.md?redirect=true"))
        #expect(!PortfolioEndpoint.isArtifactRoute("//example.com/artifact/data/task.md"))
    }

    @Test @MainActor func previewArtifactsCanBeReadOffline() async throws {
        let store = PortfolioStore(preview: true)
        let artifact = try #require(store.snapshot?.artifacts.first)
        let text = try await store.readArtifact(artifact)
        #expect(text.contains("Checkout task"))
    }
}
