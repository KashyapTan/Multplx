import ScrollChrome
import HostBridge
import SwiftUI

enum HostConnectionState: String, Sendable {
    case starting, connected, recovering, unavailable, interventionRequired, shuttingDown
}

extension NativeHostError {
    static func exited(_ status: Int32, signalled: Bool) -> Self {
        var failure: Self
        switch signalled ? -1 : status {
        case 75:
            failure = Self(code: "owner_unresolved",
                           message: "Another workspace session is still running. Close the other copy if it’s open.",
                           retryable: true)
        case 77:
            failure = Self(code: "unsafe_workspace",
                           message: "Workspace ownership or permissions could not be verified. Check access before reopening.")
        case 78:
            failure = Self(code: "incompatible_storage",
                           message: "This version cannot open the workspace. Reopen it with a compatible version.")
        case 65:
            failure = Self(code: "damaged_storage",
                           message: "The workspace data could not be verified. Check your backup before restoring it.")
        case 74:
            failure = Self(code: "workspace_io",
                           message: "The workspace could not read or save data. Check available storage and access.",
                           retryable: true)
        case 76: failure = .invalidFrame
        default: failure = .disconnected
        }
        failure.exitStatus = status
        failure.signalled = signalled
        return failure
    }

    var canRecover: Bool {
        retryable || ["not_sent", "timeout", "disconnected", "owner_unresolved", "launch_failed", "overloaded",
                      "stale_target", "unresponsive"].contains(code)
    }

    var operationOnly: Bool { code == "timeout" || code == "overloaded" }
}

/// Only locally known protocol identifiers are printable. Never include
/// arbitrary host messages, arguments, partial frames or untrusted IDs.
struct HostDiagnostic: Identifiable, Sendable {
    let id = UUID()
    let summary: String

    static func operationName(_ operation: HostOperation) -> String {
        let name = operation.name
        switch name {
        case "health", "hello", "snapshot", "send", "start_side_chat", "answer", "decide", "batch", "inspect_batch", "inspect_send",
             "stop", "handoff", "compact", "resume", "resume_chat", "hold", "edit", "cancel_edit", "delete", "choose_models", "archive", "open",
             "cleanup", "retire", "cancel", "add_attachment", "remove_attachment", "adopt_provider",
             "sync_provider", "update_provider_cli",
             "create_group", "rename_group", "delete_group", "set_group_member", "rename_project", "review_project",
             "locate_project", "add_project", "select_project", "connect", "approve_plan", "disconnect",
             "verify_account", "refresh_usage", "sign_out", "reconcile", "cancel_login", "set_preferences",
             "read_workspace_sessions", "search_workspace", "search_chat_references", "create_workspace_session", "select_workspace_session",
             "preview_worker_thread", "create_worker_thread",
             "read_session_pull_requests", "read_chat_image", "save_chat_image", "read_sent_attachment",
             "set_model", "read_dependencies", "read_decisions", "read_events", "mark_event", "quit_confirmed",
             "quit_for_update", "read_performance", "replace_session", "end_session", "transfer", "read_work", "prepare_prompt_suggestion", "read_prompt_suggestion",
             "read_changes", "set_commit_identity", "read_evidence", "complete", "hide_from_graph", "restore_to_graph",
             "settings.application", "settings.review_workspace", "settings.trust_workspace", "settings.provider_diagnostics",
             "settings.native_page", "settings.native_apply", "settings.personal_instructions",
             "settings.save_personal_instructions", "settings.detect_provider",
             "settings.inspect_legacy", "settings.import_legacy", "settings.rollback_legacy", "settings.legacy_status",
             "settings.permissions", "settings.save_permissions", "settings.concurrency", "settings.save_concurrency",
             "settings.models", "settings.save_models", "settings.library_environment", "settings.library_forget_environment",
             "settings.library_auth", "settings.library_list", "settings.library_scan", "settings.library_preview_local",
             "settings.library_add_local", "settings.library_apply", "settings.library_remove", "settings.skills",
             "settings.import_skill", "settings.view_skill", "settings.review_skill", "settings.edit_skill", "settings.remove_skill",
             "settings.set_skill", "settings.mcp", "settings.mcp_page", "settings.native_progress", "settings.add_mcp", "settings.review_mcp", "settings.set_mcp_enabled",
             "settings.read_mcp", "settings.library_read_local", "settings.library_preview_edit_local",
             "settings.mcp_refresh", "settings.edit_mcp", "settings.library_edit_local",
             "settings.remove_mcp", "settings.usage", "settings.usage_summary", "settings.device_usage", "update.status", "update.recheck", "update.defer",
             "update.recover", "update.rollback", "event_stream":
            return name
        default: return "workspace"
        }
    }

    static func timeout(_ operation: HostOperation) -> NativeHostError {
        let provider = operation.provider.map { $0.capitalized + " " } ?? ""
        let name = operationName(operation).replacingOccurrences(of: "settings.", with: "")
            .replacingOccurrences(of: "_", with: " ")
        let advice = operation.readOnly ? "Try refreshing this view." : "Check activity before trying again."
        return NativeHostError(code: "timeout",
            message: "\(provider)\(name.capitalized) timed out after \(Int(operation.deadline)) seconds. \(advice)")
    }

    init(operation: HostOperation, requestID: String, failure: NativeHostError, state: HostConnectionState,
         background: Bool, stage: String, elapsed: Duration) {
        let code: String
        switch failure.code {
        case "timeout", "invalid_payload", "not_sent", "overloaded", "invalid_frame", "disconnected", "invalid_bundle", "owner_unresolved",
             "background_unavailable", "unsafe_workspace", "incompatible_storage", "damaged_storage", "workspace_io",
             "stale_target", "workspace_changed", "account_changed", "frame_too_large", "launch_failed", "host_missing", "unresponsive",
             "invalid_state", "storage", "unsupported", "permission", "blocked", "uncertain", "unconfirmed":
            code = failure.code
        default: code = "request_failed"
        }
        let ms = elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        let exit = failure.exitStatus.map { (failure.signalled ? "signal " : "status ") + String($0) } ?? "unknown"
        let localID = id
        let correlation = UUID(uuidString: requestID) ?? localID
        let advice = failure.canRecover ? "Check activity before retrying" : "Review the workspace error"
        summary = """
        \(Self.operationName(operation)) · \(operation.provider ?? "workspace") · \(code)
        Component \(background ? "background service" : "foreground helper") · \(stage)
        Elapsed \(ms) ms · Deadline \(Int(operation.deadline)) s
        Connection \(state.rawValue) · Exit \(exit)
        Recovery \(failure.canRecover ? "eligible" : "review required") · \(advice)
        Correlation \(correlation.uuidString)
        """
    }
}

struct HostDiagnosticsButton: View {
    let host: NativeHostStore
    @State private var showing = false
    @State private var copied = false

    var body: some View {
        if !host.diagnostics.isEmpty {
            Button("Connection details") { copied = false; showing = true }
                .astraPopover(isPresented: $showing) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Recent workspace issues").font(.astra(.headline))
                        let report = host.diagnostics.reversed().map(\.summary).joined(separator: "\n\n")
                        ScrollView {
                            Text(verbatim: report).font(.astra(.caption))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 330)
                        HStack {
                            Button(copied ? "Copied" : "Copy diagnostics") {
                                NSPasteboard.general.clearContents()
                                copied = NSPasteboard.general.setString(report, forType: .string)
                            }
                            Spacer()
                            Button("Done") { showing = false }
                        }.buttonStyle(AstraButtonStyle())
                    }.padding(16).frame(width: 440)
                }
        }
    }
}
