import Foundation

extension PortfolioSnapshot {
    static let previewArtifactText = [
        "/artifact/data/checkout/brief.md": """
        # Checkout task

        Keep the current purchase flow usable while introducing explicit invoice payment.
        Record the selected policy in the task brief before changing checkout validation.
        """,
        "/artifact/data/inventory/report.md": """
        # Inventory refresh report

        The worker verified incremental refreshes and error recovery with the local test suite.
        """
    ]

    static let preview: PortfolioSnapshot = {
        let data = Data("""
        {
          "snapshot": {
            "mx_home": "/sample/Multplx",
            "roots": {"state": "/sample/Multplx/state"},
            "primary": {
              "schema": "mx-primary-observation.v1",
              "home": "/sample/Multplx",
              "state": "/sample/Multplx/state",
              "status": "live",
              "identity_verified": true,
              "provider": "codex"
            },
            "descendants": {"records": [{
              "home": "/sample/Commerce",
              "validated_home": "/sample/Commerce",
              "parent_home": "/sample/Multplx",
              "parent_task_key": "/sample/Multplx#task:commerce",
              "ownership_verified": true,
              "valid": true
            }]},
            "domains": {"records": [{
              "domain_id": "commerce",
              "scope": "Commerce",
              "coordinator": {
                "id": "commerce",
                "qualified_id": "/sample/Multplx#task:commerce",
                "owner_home": "/sample/Multplx",
                "runtime_home": "/sample/Commerce",
                "validated_home": "/sample/Commerce"
              }
            }]},
            "portfolio": {
              "schema": "mx-portfolio.v1",
              "generated": "2026-12-03T15:21:00Z",
              "freshness": {"status": "fresh", "partial": false, "reasons": [], "age_seconds": 0},
              "projects": [
                {"id": "commerce", "display_name": "Commerce", "registered": true, "checkouts": [{"canonical_path": "/sample/Projects/Commerce"}]},
                {"id": "studio", "display_name": "Studio", "registered": true, "checkouts": [{"canonical_path": "/sample/Projects/Studio"}]},
                {"id": "ops", "display_name": "Operations", "registered": true, "checkouts": [{"canonical_path": "/sample/Projects/Operations"}]}
              ],
              "tasks": [
                {
                  "key": "/sample/Multplx#task:commerce", "id": "commerce",
                  "title": "Commerce rollout", "role": "sub-orchestrator", "state": "running", "priority": 6,
                  "description": "Coordinate the checkout, inventory, and release work for Commerce.",
                  "parent_id": "root-home:/sample/Multplx", "root_id": "root-home:/sample/Multplx",
                  "owner": {"home": "/sample/Multplx"},
                  "project": {"id": "commerce", "display_name": "Commerce", "path": "/sample/Projects/Commerce"},
                  "observation": {"state": "working", "quality": "current"},
                  "freshness": {"status": "fresh"}, "sessions": [{"provider": "codex", "current": true}]
                },
                {
                  "key": "/sample/Commerce#task:checkout", "id": "checkout",
                  "title": "Add invoice payment to checkout", "role": "implementer", "state": "waiting-human",
                  "description": "Add invoice as a payment method for approved customers.",
                  "priority": 9, "parent_id": "root-home:/sample/Commerce", "owner": {"home": "/sample/Commerce"},
                  "project": {"id": "commerce", "display_name": "Commerce", "path": "/sample/Projects/Commerce"},
                  "brief": {"revision": 3, "path": "/sample/Commerce/data/checkout/brief.md", "scope": "Add invoice payments for approved accounts."},
                  "decisions": [{
                    "id": "invoice-limit", "source": "coordination", "state": "open", "brief_revision": 3, "workflow_revision": "checkout-flow-2",
                    "question": "Should customers need approval for invoices over $5,000, or should all invoice payments use the same approval policy?",
                    "answer": null, "waiting_since": "2026-12-03T14:12:00Z"
                  }],
                  "freshness": {"status": "fresh"}, "sessions": [{"provider": "codex", "current": true}]
                },
                {
                  "key": "/sample/Commerce#task:inventory", "id": "inventory",
                  "title": "Make inventory refresh incremental", "role": "implementer", "state": "completed",
                  "priority": 5, "parent_id": "root-home:/sample/Commerce", "owner": {"home": "/sample/Commerce"},
                  "project": {"id": "commerce", "display_name": "Commerce", "path": "/sample/Projects/Commerce"},
                  "completion": {"kind": "implementation-complete"},
                  "evidence": {
                    "report": {"path": "/sample/Commerce/data/inventory/report.md", "present": true},
                    "delivery": {"commit": "sample-inventory-commit"},
                    "review_queue": {"state": "ready", "pr_ready": true, "pr_url": "https://github.com/example/commerce/pull/42"}
                  },
                  "freshness": {"status": "fresh"}
                },
                {
                  "key": "/sample/Multplx#task:library", "id": "library",
                  "title": "Audit shared design components", "role": "researcher", "state": "running", "priority": 5,
                  "description": "Catalogue inconsistencies across the component library before the next design release.",
                  "parent_id": "root-home:/sample/Multplx", "owner": {"home": "/sample/Multplx"},
                  "project": {"id": "studio", "display_name": "Studio", "path": "/sample/Projects/Studio"},
                  "observation": {"state": "working", "quality": "current"}, "freshness": {"status": "fresh"},
                  "sessions": [{"provider": "claude", "current": true}]
                },
                {
                  "key": "/sample/Multplx#task:deploy", "id": "deploy",
                  "title": "Review deployment rollback checks", "role": "reviewer", "state": "queued", "priority": 3,
                  "parent_id": "root-home:/sample/Multplx", "owner": {"home": "/sample/Multplx"},
                  "project": {"id": "ops", "display_name": "Operations", "path": "/sample/Projects/Operations"},
                  "freshness": {"status": "fresh"}
                },
                {
                  "key": "/sample/Multplx#task:docs", "id": "docs",
                  "title": "Document local setup", "role": "implementer", "state": "completed", "priority": 2,
                  "parent_id": "root-home:/sample/Multplx", "owner": {"home": "/sample/Multplx"},
                  "project": {"id": "studio", "display_name": "Studio"},
                  "completion": {"kind": "implementation-complete"}, "freshness": {"status": "fresh"}
                }
              ],
              "native_children": {"records": [{
                "key": "native-session:sample-design-review",
                "parent_task_key": "/sample/Multplx#task:library",
                "child_id": "sample-design-review",
                "provider": "claude",
                "state": "started",
                "current_attempt": true
              }]}
            }
          },
          "artifacts": [
            {"source_path": "/sample/Commerce/data/checkout/brief.md", "kind": "brief", "label": "Checkout brief", "url": "/artifact/data/checkout/brief.md"},
            {"source_path": "/sample/Commerce/data/inventory/report.md", "kind": "report", "label": "Inventory report", "url": "/artifact/data/inventory/report.md"}
          ],
          "forge_observations": [{
            "url": "https://github.com/example/commerce/pull/42",
            "state": "open", "freshness": "fresh", "head": "sample-inventory-commit",
            "title": "Make the inventory refresh incremental"
          }]
        }
        """.utf8)
        do {
            return try decode(data)
        } catch {
            preconditionFailure("Invalid bundled portfolio preview: \(error)")
        }
    }()
}
