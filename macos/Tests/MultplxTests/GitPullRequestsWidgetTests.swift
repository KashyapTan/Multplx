import SwiftUI
import Testing
@testable import Multplx

actor ChangesPeer: NativeHostTransport {
    private var generation: UInt64 = 1
    private var change: (@Sendable () async -> Void)?
    private(set) var reads = 0

    func replaceDuringRead(_ body: @escaping @Sendable () async -> Void) { change = body }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let frame = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        switch frame["op"] as? String {
        case "hello", "snapshot":
            var native = AgentFixture.snapshot(generation: generation)
            native.agents[0].projectID = "shop"
            let state = String(decoding: try JSONEncoder().encode(native), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(state)}"#.utf8)
        case "read_changes":
            reads += 1
            let target = try JSONDecoder().decode(NativeTargetPayload.self, from: request).target
            let comparison = try #require(frame["comparison"] as? String)
            #expect(frame["project_id"] as? String == "shop")
            #expect(frame["path"] == nil)
            if let change {
                self.change = nil
                generation += 1
                await change()
            }
            var changes: [String: Any] = [
                "project_id": "shop", "head": String(repeating: "a", count: 40), "branch": "feature-branch",
                "comparison": comparison, "staged": 0, "unstaged": 0, "conflicts": 0, "untracked": 0,
                "names": [], "tracked": 2, "binary": 1, "additions": 9911, "deletions": 4,
                "files": [["id":"row", "path":"src/test", "previous":"lib/old", "additions":9911, "deletions":4],
                          ["id":"image","path":"assets/icon"]],
                "truncated": frame["file"] != nil
            ]
            if target.taskID != "main" { changes["base"] = String(repeating: "b", count: 40) }
            if frame["file"] != nil { changes["patch"] = "+partial" }
            return try JSONSerialization.data(withJSONObject: ["v": 1, "id": id, "type": "changes", "changes": changes])
        default:
            throw NativeHostError.invalidFrame
        }
    }
}

@MainActor @Suite(.serialized) struct GitPullRequestsWidgetTests {
    @Test func exactTotalsAndTargetFenceSurvivePatchTruncation() async throws {
        let peer = ChangesPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let scope = GitWidgetScope(target: AgentFixture.target("leaf"), projectID: "shop")
        let summary = try await scope.read(host, comparison: scope.initial)
        #expect(summary.data.comparison == .combined)
        #expect(summary.data.status == "Clean")
        #expect(summary.data.tracked == 2)
        #expect(summary.data.isClean)
        #expect(summary.data.actionTitle == "2 files since base")
        let file = try await scope.read(host, comparison: .commits, file: "row")
        #expect(file.data.truncated && file.data.patch == "+partial")
        #expect(file.data.additions == 9911)
        #expect(file.data.files.last?.additions == nil)
        #expect(!GitWidgetScope(target: scope.target, projectID: "other").current(host))
        await #expect(throws: NativeHostError.invalidFrame) {
            try await scope.read(host, comparison: .commits, file: "wrong")
        }
        await peer.replaceDuringRead { await host.refresh() }
        await #expect(throws: NativeHostError.stale) {
            try await scope.read(host, comparison: .commits, file: "row")
        }
        #expect(!scope.current(host))
        #expect(await peer.reads == 4)
    }

    @Test func linksUseConversationAndCurrentVerifiedEvidenceOnly() throws {
        var agent = AgentFixture.snapshot().agents[2]
        agent.messages = [.init(id: "1", role: "assistant", text: "PR #9 team/docs#4", status: "completed")]
        let evidence: [NativeEvidence] = [
            .init(id: "a", summary: "team/docs#5", path: nil, verified: false, target: agent.target),
            .init(id: "b", summary: "team/docs#6", path: nil, verified: true, target: AgentFixture.target("leaf", revision: 1)),
            .init(id: "c", summary: "team/docs#7 team/docs#4", path: nil, verified: true, target: agent.target)
        ]
        let links = GitWidgetMentions.links(agent: agent, evidence: evidence, site: try GitHubSite("github.com"))
        #expect(links.map(\.number) == [4,7])
        let repo = try #require(GitHubRepository("github.com/team/docs"))
        let account = GitHubAccount(registration: try GitHubRegistration(site: repo.site, client: "reader.demo"), id: 1)
        let list = GitHubOpenPulls(account: account, repository: repo, items: [.init(id: links[0], title: "Title")],
                                  more: false, observed: Date())
        let otherHost = try #require(GitHubPull("https://other.ghe.com/team/docs/pull/4"))
        #expect(GitWidgetMentions.outsideList(links + [otherHost], list: list) == [links[1], otherHost])
        #expect(GitWidgetMentions.outsideList(links, list: nil) == links)
    }

    @Test func patchLayoutBoundsGeneratedLinesAndLongRows() {
        let rows = GitPatchPreview.rows(String(repeating: "+a\n", count: 40_000))
        #expect(rows.clipped && rows.lines.count == 1200)
        let wide = GitPatchPreview.rows(String(repeating: "b", count: 64_000))
        #expect(wide.clipped && wide.lines.first?.count == 2049)
    }

    @Test func onlyVisibleLiveAssignmentsRequestAnInspection() async throws {
        let peer = ChangesPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let agent = try #require(host.snapshot?.agents[2])
        for (collapsed, stale, demo) in [(true, false, false), (false, true, false), (false, false, true)] {
            let scope = GitWidgetScope.requested(host: host, agent: agent, collapsed: collapsed, stale: stale, demo: demo)
            #expect(scope == nil)
        }
        let missing = GitWidgetScope.requested(host: host, agent: host.snapshot?.agents[1], collapsed: false,
                                               stale: false, demo: false)
        #expect(missing == nil)
        #expect(await peer.reads == 0)
        let main = try #require(GitWidgetScope.requested(host: host, agent: host.snapshot?.main,
                                                         collapsed: false, stale: false, demo: false))
        #expect(main.initial == .working)
        let checkout = try await main.read(host, comparison: main.initial)
        #expect(checkout.data.base == nil)
        #expect(await peer.reads == 1)
    }

    @Test func collapsedContentIsInertAndExpandedContentReadsOnce() async throws {
        let peer = ChangesPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        await host.refresh()
        let workspace = Workspace(demo: false, host: host)
        let portfolio = try AgentFixture.portfolio()
        for (width, height, collapsed) in [(130.0, 32.0, true), (148.0, 86.0, false), (340.0, 360.0, false)] {
            let size = CGSize(width: width, height: height)
            let context = WidgetContext(workspace: workspace, snapshot: portfolio, size: size, collapsed: collapsed, stale: false)
            let view = HostedView(GitPullRequestsWidget(context: context).textSelection(.enabled), width: width, height: height)
            defer { view.close() }
            if collapsed {
                try await view.wait(for: "collapsed project") { view.displayedText("Shop") != nil }
                #expect(await peer.reads == 0)
            } else {
                try await view.wait(for: "checkout") { view.displayedText("feature-branch") != nil }
            }
        }
        #expect(await peer.reads == 2)
    }
}
