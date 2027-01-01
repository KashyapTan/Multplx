import Foundation

/// Inspect only the envelope, never arguments, paths or credentials. The app
/// and background viewer must agree on the budget and cancellation semantics.
public struct HostOperation: Sendable {
    private struct Envelope: Decodable {
        struct Action: Decodable {
            struct Application: Decodable {
                struct External: Decodable { var action, operation: String? }
                var action, method: String?
                var request: External?
            }
            var kind, provider: String?
            var request: Application?
        }
        var op, provider: String?
        var action: Action?
        var install_with_homebrew: Bool?
    }

    public let name: String
    public let provider: String?
    public let deadline: TimeInterval
    public let readOnly: Bool

    // Match the host's inspection_command projections only. Never interpret
    // an arbitrary external operation as a direct host command.
    public static func isApplicationInspection(action: String?, operation: String) -> Bool {
        action == "inspect" && [
            "mcp", "mcp_page", "library_scan", "library_list", "native_page", "library_preview_local",
            "library_preview_edit_local", "detect_provider", "models", "skills"
        ].contains(operation)
    }

    // Leave room for ordinary writes and liveness probes during discovery.
    public var capacity: Int {
        if ["health", "hello", "snapshot", "quit_confirmed", "quit_for_update"].contains(name) { return 32 }
        return readOnly ? 24 : 30
    }

    public init(_ operation: String?, ordinary: TimeInterval, request: Data? = nil) {
        let envelope = request.flatMap { try? JSONDecoder().decode(Envelope.self, from: $0) }
        let op = operation ?? envelope?.op ?? ""
        var action = envelope?.action?.kind ?? ""
        if op == "settings", action == "application", let outer = envelope?.action?.request,
           outer.action == "external", let input = outer.request, let inspection = input.operation,
           Self.isApplicationInspection(action: input.action, operation: inspection) {
            action = inspection
        }
        let widget = envelope?.action?.request
        let widgetRead = op == "settings" && action == "widgets" &&
            (widget?.action == "catalog" || widget?.action == "private_read" ||
             widget?.action == "private_poll" || (widget?.action == "call" &&
                (widget?.method == "storage.read" || widget?.method == "data.read")))
        let source = envelope?.provider ?? envelope?.action?.provider
        provider = source.flatMap { ["codex", "claude", "cursor"].contains($0) ? $0 : nil }
        name = (op == "settings" || op == "update") && !action.isEmpty ? op + "." + action : op
        switch name {
        case "health": deadline = 5
        case "read_prompt_suggestion": deadline = 130 // Allow the host’s 125s inspection to finish.
        case "update_provider_cli": deadline = 720
        case "adopt_provider": deadline = envelope?.install_with_homebrew == true ? 720 : 120
        case "connect", "settings.library_auth", "settings.library_environment": deadline = 180
        case "sync_provider", "verify_account", "refresh_usage", "settings.detect_provider", "settings.provider_diagnostics",
             "update.recheck", "update.recover", "update.rollback": deadline = 120
        case "settings.read_mcp", "settings.library_read_local", "settings.library_preview_edit_local",
             "settings.mcp_refresh", "settings.edit_mcp", "settings.library_edit_local",
             "settings.mcp", "settings.mcp_page", "settings.review_mcp", "settings.library_scan", "settings.native_page",
             "settings.library_list", "settings.library_preview_local", "settings.native_apply",
             "settings.library_apply",
             "settings.inspect_legacy", "settings.import_legacy", "settings.rollback_legacy", "settings.usage", "settings.device_usage",
             "quit_confirmed", "quit_for_update": deadline = 90
        default: deadline = ordinary
        }
        switch name {
        case "health", "hello", "snapshot", "preview_worker_thread", "read_events", "read_evidence", "read_work", "prepare_prompt_suggestion", "read_prompt_suggestion", "read_changes",
             "read_session_pull_requests", "read_chat_image", "read_sent_attachment",
             "read_performance", "read_dependencies", "read_decisions", "read_workspace_sessions", "search_workspace", "search_chat_references", "inspect_batch", "update.status",
             "settings.mcp", "settings.mcp_page", "settings.native_progress", "settings.review_mcp",
             "settings.read_mcp", "settings.library_read_local", "settings.library_preview_edit_local",
             "settings.mcp_refresh", "settings.library_scan", "settings.library_list",
             "settings.native_page", "settings.library_preview_local", "settings.provider_diagnostics",
             "settings.detect_provider",
             "settings.inspect_legacy", "settings.legacy_status", "settings.usage", "settings.usage_summary", "settings.device_usage", "settings.models",
             "settings.permissions", "settings.concurrency", "settings.skills", "settings.view_skill", "settings.review_skill",
             "settings.personal_instructions", "settings.review_workspace":
            readOnly = true
        default: readOnly = widgetRead
        }
    }
}

public func hostRequestTimeout(_ operation: String?, ordinary: TimeInterval, request: Data? = nil) -> TimeInterval {
    HostOperation(operation, ordinary: ordinary, request: request).deadline
}
