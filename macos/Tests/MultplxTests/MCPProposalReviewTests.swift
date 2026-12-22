import Foundation
import Testing
@testable import Multplx

@MainActor
struct MCPProposalReviewTests {
    @Test(arguments: ["edit_mcp", "library_edit_local"])
    func reviewRequiresMatchingReplacementAndVisibleArguments(operation: String) throws {
        let local = operation == "library_edit_local"
        let id = local ? "workspace-handle" : "notes"
        let providers = ApplicationValue.list([.string("codex")])
        var server: ApplicationValues = [
            "name": .string("notes"), "command": .string(local ? "cat" : "/bin/cat"),
            "args": .list([.string("-n")])
        ]
        let choice: ApplicationValues = [
            "id": .string(id), "revision": .string(local ? "preview" : "saved"),
            "providers": providers, "roles": .list(local ? [.string("reviewer")] : []),
            "enabled": .boolean(false)
        ]
        var row = choice
        row["name"] = .string("notes")
        row["source"] = .string(local ? "multplx" : "Multplx")
        row["kind"] = .string("mcp")
        row["effect"] = .string("Replace and disable.")
        row["remove"] = .boolean(false)
        row["local_stdio"] = .boolean(true)
        row["file_detail"] = .string(#"/bin/cat ["-n"]"#)
        var fields: ApplicationValues = ["revision": .string("saved")]
        if local {
            fields["id"] = .string(id)
            fields["choices"] = .list([.object(choice)])
            row["prior_revision"] = .string("saved")
        } else {
            fields["name"] = .string(id)
            server["targets"] = providers
            server["transport"] = .string("stdio")
        }
        func proposal() -> ApplicationState.Proposal {
            fields["server"] = .object(server)
            fields["reviewed_tools"] = .list([.object(row)])
            return .init(id: "request", actor: "main", operation: operation, summary: nil, arguments: fields)
        }
        #expect(proposal().needsToolReview)
        #expect(!proposal().hasHiddenServerArguments)
        let valid = try #require(ReviewedTool.validated(proposal())?.first)
        #expect(valid.id == id && !valid.enabled)
        let original = row
        for key in ["file_detail", "revision", "name", "providers"] {
            row[key] = nil
            #expect(ReviewedTool.validated(proposal()) == nil)
            row = original
        }
        row["enabled"] = .boolean(true)
        #expect(ReviewedTool.validated(proposal()) == nil)
        row = original
        row["file_detail"] = .string(#"/bin/cat ["-v"]"#)
        #expect(ReviewedTool.validated(proposal()) == nil)
        row = original
        fields["revision"] = .string("another")
        #expect(ReviewedTool.validated(proposal()) == nil)
        fields["revision"] = .string("saved")
        server["args"] = .list([.string("--cookie"), .string("private-input")])
        row["file_detail"] = .string(#"/bin/cat ["--cookie","private-input"]"#)
        #expect(proposal().hasHiddenServerArguments)
        #expect(ReviewedTool.validated(proposal()) == nil)
    }

    @Test func managedEndpointMustMatchTheResolvedTargetAndDestination() {
        let targets = ApplicationValue.list([.string("codex")])
        var server: ApplicationValues = [
            "name": .string("notes"), "transport": .string("http"),
            "targets": targets, "url": .string("https://example.org/service")
        ]
        let row: ApplicationValues = [
            "name": .string("notes"), "id": .string("notes"), "source": .string("Multplx"),
            "kind": .string("mcp"), "effect": .string("Replace and disable."), "revision": .string("old"),
            "providers": targets, "roles": .list([]), "enabled": .boolean(false), "remove": .boolean(false),
            "file_detail": .string("https://example.org/service"), "local_stdio": .boolean(false)
        ]
        func proposal() -> ApplicationState.Proposal {
            .init(id: "request", actor: "main", operation: "edit_mcp", summary: nil, arguments: [
                "name": .string("notes"), "revision": .string("old"), "server": .object(server),
                "reviewed_tools": .list([.object(row)])
            ])
        }
        #expect(ReviewedTool.validated(proposal()) != nil)
        server["targets"] = .list([.string("claude")])
        #expect(ReviewedTool.validated(proposal()) == nil)
        server["targets"] = targets
        server["url"] = .string("https://example.org/other")
        #expect(ReviewedTool.validated(proposal()) == nil)
    }
}
