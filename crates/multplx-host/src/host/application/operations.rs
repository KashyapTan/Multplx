//! The operation catalog is shared by discovery, validation and execution.
//! Only these projections may cross the tool boundary. In particular, never
//! deserialize an arbitrary provider-selected host command or identity.
use super::*;

#[derive(Clone, Copy)]
enum Route {
    Settings,
    Workspace,
    Account,
    Update,
    Mac,
    Conversation,
}

struct Operation {
    name: &'static str,
    fields: &'static str,
    summary: &'static str,
    route: Route,
}

const fn op(
    name: &'static str,
    fields: &'static str,
    summary: &'static str,
    route: Route,
) -> Operation {
    Operation {
        name,
        fields,
        summary,
        route,
    }
}

use Route::*;
const SECTIONS: &[&str] = &[
    "chat",
    "workspace",
    "graph",
    "widgets",
    "tasks",
    "projects",
    "github",
    "models",
    "library",
    "skills",
    "mcp",
    "usage",
    "preferences",
    "appearance",
    "instructions",
    "notifications",
    "menuBar",
    "tools",
];
const TOOLS: &[&str] = &["github"];

const OPERATIONS: &[Operation] = &[
    op(
        "review_connection",
        "provider",
        "Review this provider's installation and account in the app.",
        Mac,
    ),
    op(
        "review_session",
        "conversation_id",
        "Open the conversation for session review. The user chooses any changes.",
        Mac,
    ),
    op(
        "library_add_local",
        "server choices",
        "Add one on-demand workspace server. Listing tools can start this program. Session permissions and source approval rules apply.",
        Settings,
    ),
    op(
        "library_edit_local",
        "id revision server choices",
        "Replace a workspace command and disable it. Startup and service access reset. Review again before enabling.",
        Settings,
    ),
    op(
        "github_refresh_access",
        "",
        "Refresh repository and organization permissions for the connected GitHub account.",
        Mac,
    ),
    op(
        "edit_personal_instructions",
        "",
        "Open the private editor. The agent will not see its contents.",
        Mac,
    ),
    op(
        "export_diagnostics",
        "",
        "Choose where to save the sanitized diagnostic report.",
        Mac,
    ),
    op(
        "choose_app_update",
        "",
        "Review an app bundle in the update picker.",
        Mac,
    ),
    op(
        "inspect_legacy",
        "",
        "Select a legacy archive for read-only review.",
        Mac,
    ),
    op(
        "open_settings",
        "section",
        "Open this settings section. Use tools for Updates and recovery.",
        Mac,
    ),
    op("recenter_graph", "", "Recenter the graph.", Mac),
    op("restore_menu_bar", "", "Restore the menu bar item.", Mac),
    op("open_tool", "tool", "Open GitHub in the app.", Mac),
    op(
        "set_background",
        "enabled",
        "Review background mode for the installed idle app. Enabling allows launch at login and may need macOS approval.",
        Mac,
    ),
    op(
        "github_sign_in",
        "",
        "Open GitHub settings to choose a host and account. Review permissions before signing in.",
        Mac,
    ),
    op(
        "github_disconnect",
        "",
        "Review local GitHub disconnection, including Keychain access. The CLI is unaffected.",
        Mac,
    ),
    op(
        "set_preferences",
        "conversation_id provider model effort? options? permission revision pin_read_only?",
        "Change a conversation's file access or model. Check the scope and possible usage charges.",
        Conversation,
    ),
    op(
        "hide_from_graph",
        "conversation_id",
        "Hide this node from the graph. Work, Tasks, Inbox and history stay available.",
        Conversation,
    ),
    op(
        "restore_to_graph",
        "conversation_id",
        "Restore this node under the current graph filters.",
        Conversation,
    ),
    op(
        "complete",
        "conversation_id",
        "Accept a reviewed result in assignment history. A closed coordinator requires an existing verified report.",
        Conversation,
    ),
    op(
        "archive",
        "conversation_id",
        "Archive this conversation.",
        Conversation,
    ),
    op(
        "open",
        "conversation_id",
        "Reopen this conversation.",
        Conversation,
    ),
    op(
        "resume",
        "conversation_id",
        "Resume this conversation. Queued work may incur charges.",
        Conversation,
    ),
    op(
        "cancel",
        "conversation_id",
        "Cancel this agent's work.",
        Conversation,
    ),
    op(
        "retire",
        "conversation_id",
        "Permanently end this assignment and preserve history. To remove only the graph node, use hide_from_graph.",
        Conversation,
    ),
    op(
        "cleanup",
        "conversation_id",
        "Review this agent's worktree retention.",
        Conversation,
    ),
    op(
        "edit_skill",
        "skill_id revision instructions",
        "Replace the skill's instructions. Review the full text first.",
        Settings,
    ),
    op(
        "set_commit_identity",
        "project_id name email",
        "Set the author identity for project commits.",
        Workspace,
    ),
    op(
        "connect",
        "provider",
        "Preview the installed CLI account. Confirm the account in the app to connect.",
        Workspace,
    ),
    op(
        "save_models",
        "expected defaults",
        "Change role models, effort or provider options. Review potential usage charges.",
        Settings,
    ),
    op(
        "save_permissions",
        "expected permission",
        "Change file access for new assignments.",
        Settings,
    ),
    op(
        "save_concurrency",
        "expected limit",
        "Change how many background agents can work at once. More agents may increase usage.",
        Settings,
    ),
    op(
        "add_mcp",
        "server",
        "Add a workspace MCP server. Check the endpoint and any executable and arguments.",
        Settings,
    ),
    op(
        "edit_mcp",
        "name revision server",
        "Replace a managed MCP configuration. This clears Codex approval and does not start the server.",
        Settings,
    ),
    op(
        "set_mcp_enabled",
        "name revision enabled",
        "Change access to an MCP server.",
        Settings,
    ),
    op(
        "remove_mcp",
        "name revision",
        "Remove a managed MCP server.",
        Settings,
    ),
    op(
        "import_skill",
        "path",
        "Import a skill from this path.",
        Settings,
    ),
    op(
        "set_skill",
        "skill_id enabled",
        "Change skill availability.",
        Settings,
    ),
    op(
        "remove_skill",
        "skill_id revision",
        "Remove a managed skill.",
        Settings,
    ),
    op(
        "library_apply",
        "project_id? choices",
        "Change Tool Library access. Check providers, roles and project scope.",
        Settings,
    ),
    op(
        "native_apply",
        "project_id? choices",
        "Change provider-native tool access. Check providers, roles and project scope.",
        Settings,
    ),
    op(
        "library_remove",
        "project_id? id revision",
        "Remove this workspace tool selection.",
        Settings,
    ),
    op(
        "add_project",
        "path",
        "Register a project folder.",
        Workspace,
    ),
    op(
        "locate_project",
        "project_id path",
        "Change a project location.",
        Workspace,
    ),
    op(
        "rename_project",
        "project_id name",
        "Rename a project.",
        Workspace,
    ),
    op(
        "review_project",
        "project_id",
        "Review a registered project.",
        Workspace,
    ),
    op(
        "select_project",
        "project_id",
        "Change the selected project.",
        Workspace,
    ),
    op("create_group", "name", "Create a project group.", Workspace),
    op(
        "rename_group",
        "group_id name",
        "Rename a project group.",
        Workspace,
    ),
    op(
        "delete_group",
        "group_id",
        "Remove a project group.",
        Workspace,
    ),
    op(
        "set_group_member",
        "group_id project_id member",
        "Update project group membership.",
        Workspace,
    ),
    op(
        "verify_account",
        "provider",
        "Verify the current provider connection.",
        Account,
    ),
    op(
        "refresh_integrations",
        "provider",
        "Refresh provider-native discovery and usage on the verified account.",
        Account,
    ),
    op(
        "refresh_usage",
        "provider",
        "Refresh usage for the current provider account.",
        Account,
    ),
    op(
        "disconnect",
        "provider",
        "Disconnect this provider from the workspace.",
        Account,
    ),
    op("reconcile", "", "Reconcile interrupted work.", Workspace),
    op(
        "recheck",
        "",
        "Check for provider installation changes.",
        Update,
    ),
    op(
        "defer",
        "component expected",
        "Defer a pending update.",
        Update,
    ),
    op(
        "recover",
        "component expected",
        "Recover a provider installation.",
        Update,
    ),
    op(
        "rollback",
        "component expected",
        "Roll back a pending update.",
        Update,
    ),
];

fn operation(name: &str) -> Result<&'static Operation, String> {
    OPERATIONS
        .iter()
        .find(|op| op.name == name)
        .ok_or_else(|| "Unavailable application operation. Use discover.".into())
}

pub(super) fn lifecycle(name: &str) -> bool {
    matches!(
        name,
        "archive"
            | "open"
            | "complete"
            | "cancel"
            | "retire"
            | "hide_from_graph"
            | "restore_to_graph"
    )
}

pub(super) fn unavailable(state: &State, operation: &str, args: &Values, reason: String) -> Value {
    let mut response = json!({"status":"unavailable","operation":operation,"reason":reason});
    if let Some(chat) = args
        .get("conversation_id")
        .and_then(Value::as_str)
        .and_then(|id| state.chats.get(id))
        && chat.agent.parent_id.is_some()
    {
        response["pending_queue_count"] = json!(chat.queue.pending_count());
        let alternatives = ["hide_from_graph", "complete", "cancel", "open"]
            .into_iter()
            .filter(|&candidate| {
                candidate != operation
                    && (candidate != "open" || chat.agent.archived)
                    && (candidate != "hide_from_graph" || !chat.agent.graph_hidden)
                    && state.validate_assignment_operation(candidate, args).is_ok()
            })
            .collect::<Vec<_>>();
        response["alternatives"] = json!(alternatives);
    }
    response
}

pub(super) fn current_conversation_binding(
    state: &State,
    operation: &str,
    args: &Values,
) -> Option<String> {
    if !lifecycle(operation) {
        return None;
    }
    let chat = state.chats.get(args.get("conversation_id")?.as_str()?)?;
    let target = &state
        .chats
        .get(state.session_of(&chat.agent.target.conversation_id)?)?
        .agent
        .target;
    let mut binding = json!({"request":[operation,args,target.lease_id(),target.generation,target.revision],
        "conversation": digest(&chat.agent.target)});
    if operation == "cancel" {
        binding["queue"] = json!(digest(&chat.queue));
    }
    if matches!(operation, "cancel" | "complete") {
        binding["evidence"] = json!(state.tree.completion(&chat.agent.target).ok()?);
        binding["reporting"] = json!(state.check_reporting_route(&chat.agent.target).is_ok());
    }
    Some(digest(&binding))
}

impl State {
    pub(in crate::host) fn validate_assignment_operation(
        &self,
        operation: &str,
        arguments: &Values,
    ) -> Result<(), String> {
        if !lifecycle(operation) {
            return Ok(());
        }
        let target = &self
            .chats
            .get(
                arguments
                    .get("conversation_id")
                    .and_then(Value::as_str)
                    .ok_or(CHANGED)?,
            )
            .ok_or(CHANGED)?
            .agent
            .target;
        let command = serde_json::from_value(json!({"op": operation, "target": target}))
            .map_err(|_| CHANGED)?;
        self.check_assignment_action(&command)
    }
}

pub(super) fn summary(name: &str) -> Result<String, String> {
    Ok(operation(name)?.summary.into())
}

pub(super) fn registration(name: &str) -> bool {
    matches!(name, "add_mcp" | "library_add_local")
}

pub(super) fn discover(config: &Configuration, caller: &Caller, session: &str) -> Value {
    let mut view = json!({"revision":config.revision,"schema":active_preferences(&config.schema),
    "permissions":{"scope":if caller.worker(session){"preferences"}else{"workspace"},
        "native_only":["application.*","credentials","billing consent","approvals"],
        "approval":if *caller==Caller::Cli{"all edits"}else{"sensitive preferences and all host operations"}},
    "actions":{
        "read":"Current values, schema, pending reviews and audit history",
        "set":{"revision":"from read","values":"object of preference keys and values"},
        "reset":{"revision":"from read","keys":"array of preference keys"},
        "undo":{"revision":"from read","id":"undoable change id from read"},
        "preview":"Pass operation and arguments. Use set/reset/undo or one of the write operations.",
        "validate":"Same parameters as preview. No write or approval.",
    }});
    if !caller.worker(session) || config.worker_mcp() {
        view["actions"]["inspect"] =
            json!("Pass operation from inspections and optional arguments.");
        view["actions"]["invoke"] = json!(
            "Propose operation from operations with arguments object. Fields ending in ? are optional. Check read for approval status."
        );
        view["inspections"] = json!({"models":"","permissions":"","concurrency":"","providers":"","usage":"",
            "diagnostics":"provider?","detect_provider":"provider","library_preview_local":"server","library_preview_edit_local":"id revision server","projects":"","agents":"","updates":"","library_list":"project_id? offset? page_revision?",
            "library_scan":"project_id? offset? page_revision?", "native_page":"project_id? cursor offset? page_revision?", "mcp":"offset? page_revision?","mcp_page":"cursor offset? page_revision?","skills":"offset? page_revision?"});
        view["operations"] = json!(
            OPERATIONS
                .iter()
                .filter(|op| caller.can_propose(config, session, op.name))
                .map(|op| json!({"operation":op.name,
            "fields":op.fields.split_whitespace().collect::<Vec<_>>(),"summary":op.summary}))
                .collect::<Vec<_>>()
        );
        view["parameters"] = json!({
            "section":SECTIONS,"tool":TOOLS,"enabled":"boolean",
            "pagination":"For inventories, send next_request unchanged as the next mx_application request until it is absent. A page can include native or file entries. A native cursor continues discovery within the same project. Restart at library_list or library_scan when stale.",
            "conversation_id":"Inspect agents for the ID and current preference revision.",
            "choices":"Array of {id,revision,providers:[...],roles:[...],enabled:bool,conversation_id?:string} from library_scan. Use native_apply for native entries. Preserve saved roles, providers and conversation when revoking a selection. Use enabled:false with remove:true to remove an assignment and restore inherited availability. Disable without remove to apply a supported exclusion. Refresh native inventory with refresh_integrations, then inspect library_list.",
            "library_add_local":"Inspect library_preview_local with server {name,command,args?:[string],cwd?:string}. Then propose the same server with exactly one enabled entry in choices using the returned id and revision. Configure credentials, environment and startup separately in the app.",
            "library_edit_local":"Use library_list for the saved workspace command id and revision. Inspect library_preview_edit_local with those fields and the complete replacement server as for library_add_local, keeping its name. Propose the same arguments plus one choice with the preview id and revision, saved providers, roles and conversation, and enabled:false. Edit protected inputs in Settings.",
            "server":"For add_mcp and edit_mcp use {name,targets:[providers],transport:http|stdio,url? or command?,args?:[string]}. No secrets or automatic activation. For edit_mcp use the managed name and revision from mcp, keep the same name and supply the complete replacement.",
            "defaults":"Use the complete object from models for expected. Update primary, worker or researcher with {harness,model,effort,options?:{control:value}}. Inspect providers first.",
            "pin_read_only":"Pass true with read_only to explicitly cap future delegations, even on an already read-only agent.",
            "permission":["read_only","workspace_edit","full_access"], "member":"boolean","limit":"integer",
            "ids":"Use the exact registered project/group IDs, revisions and update bindings from inspect."
        });
        if caller.worker(session) {
            view["permissions"]["scope"] = json!("preferences and reviewed MCP additions");
            view["inspections"] = json!({"library_preview_local":"server"});
            view["parameters"] = json!({
                "library_add_local":view["parameters"]["library_add_local"],
                "choices":"One choice with preview id and revision, providers, roles, optional conversation_id and enabled:true. Only propose an audience the user requested.",
                "server":"For add_mcp use {name,targets:[providers],transport:http|stdio,url? or command?,args?:[string]}. No secrets or automatic activation."
            });
        }
    }
    view
}

// Reject unknown and foreign conversation IDs before inspecting assignment
// state. Even an unavailable lifecycle action can reveal another task's queue.
pub(super) fn visible(state: &State, caller: &Caller, session: &str, cid: &str) -> bool {
    // The user can manage the session. Provider settings tools cannot turn a
    // shared peer roster or chat reference into authority over another branch.
    let Some(chat) = state.chats.get(cid) else {
        return false;
    };
    state.session_of(cid) == Some(session)
        && !chat.agent.target.is_side_chat()
        && caller.requester().is_none_or(|actor| {
            state.chats.get(actor).is_some_and(|source| {
                state
                    .tree
                    .same_authority(&source.agent.target, &chat.agent.target)
            })
        })
}

pub(super) fn check_scope(
    state: &State,
    caller: &Caller,
    session: &str,
    args: &Values,
) -> Result<(), String> {
    let foreign = |cid: &str| !visible(state, caller, session, cid);
    let choices = args
        .get("choices")
        .and_then(Value::as_array)
        .into_iter()
        .flatten();
    if args
        .get("conversation_id")
        .and_then(Value::as_str)
        .is_some_and(foreign)
        || choices
            .filter_map(|choice| choice["conversation_id"].as_str())
            .any(foreign)
    {
        return Err(CHANGED.into());
    }
    Ok(())
}

pub(super) fn handoff(
    state: &State,
    caller: &Caller,
    session: &str,
    name: &str,
    args: &Values,
) -> Result<bool, String> {
    check_scope(state, caller, session, args)?;
    let op = operation(name)?;
    if !matches!(op.route, Mac) {
        return Ok(false);
    }
    check_fields(op.fields, args)?;
    let valid = match name {
        "review_connection" => matches!(
            args["provider"].as_str(),
            Some("codex" | "claude" | "cursor")
        ),
        "review_session" => args["conversation_id"]
            .as_str()
            .is_some_and(|cid| state.chats.contains_key(cid)),
        "open_settings" => args["section"]
            .as_str()
            .is_some_and(|s| SECTIONS.contains(&s)),
        "open_tool" => args["tool"].as_str().is_some_and(|s| TOOLS.contains(&s)),
        "set_background" => args["enabled"].is_boolean(),
        _ => args.is_empty(),
    };
    if !valid {
        return Err("Choose a supported Mac app option from discover.".into());
    }
    Ok(true)
}

fn check_fields(fields: &str, args: &Values) -> Result<(), String> {
    if args.keys().any(|key| {
        !fields
            .split_whitespace()
            .any(|f| f.trim_end_matches('?') == key)
    }) || fields
        .split_whitespace()
        .any(|f| !f.ends_with('?') && !args.contains_key(f))
    {
        return Err(format!("Check the supported fields ({fields})."));
    }
    Ok(())
}

impl Host {
    #[cfg(test)]
    pub(in crate::host) fn effect(
        &self,
        id: &str,
        name: &str,
        args: &Values,
    ) -> Result<(Request, String, Vec<Value>), String> {
        self.effect_for(
            &Caller::App,
            self.store.state().selected_session(),
            id,
            name,
            args,
        )
    }

    pub(super) fn effect_for(
        &self,
        caller: &Caller,
        session: &str,
        id: &str,
        name: &str,
        args: &Values,
    ) -> Result<(Request, String, Vec<Value>), String> {
        let op = operation(name)?;
        check_fields(op.fields, args)?;
        let state = self.store.state();
        check_scope(state, caller, session, args)?;
        let target = state
            .chats
            .get(session)
            .ok_or(CHANGED)?
            .agent
            .target
            .clone();
        let mut input = json!(args);
        let encoded = input.to_string();
        let invalid_input = "Use a smaller request without credentials.";
        if encoded.len() > 32 * 1024
            || (!matches!(op.route, Settings) && settings::sensitive(&encoded))
        {
            return Err(invalid_input.into());
        }
        let mut binding =
            json!({"request":[name,args,target.lease_id(),target.generation,target.revision]});
        let invalid = "Check the argument types and required fields in discover.";
        let command = match op.route {
            Settings => {
                if matches!(name, "library_add_local" | "library_edit_local") {
                    let choices = input
                        .as_object_mut()
                        .and_then(|obj| obj.remove("choices"))
                        .ok_or(invalid)?;
                    let [choice] = choices.as_array().ok_or(invalid)?.as_slice() else {
                        return Err("Choose exactly one local server.".into());
                    };
                    input["choice"] = choice.clone();
                }
                input["kind"] = json!(name);
                let action: SettingsAction = serde_json::from_value(input).map_err(|_| {
                    if name == "save_concurrency" {
                        INVALID_CONCURRENCY
                    } else {
                        invalid
                    }
                })?;
                match &action {
                    // Only decoded skill instructions can contain documentation
                    // references. Use the editor's scanner on the original text,
                    // before preview, persistence or approval.
                    SettingsAction::EditSkill {
                        skill_id,
                        revision,
                        instructions,
                    } => {
                        if settings::sensitive(skill_id)
                            || settings::sensitive(revision)
                            || crate::library::skills::sensitive(&instructions.0)
                        {
                            return Err("Remove credentials before submitting skill text.".into());
                        }
                    }
                    _ if settings::sensitive(&encoded) => return Err(invalid_input.into()),
                    SettingsAction::SaveModels { defaults, expected } => {
                        state.validate_defaults(defaults, expected)?;
                        if settings::defaults(&self.home)? != settings::parse_defaults(expected)? {
                            return Err(CHANGED.into());
                        }
                        binding["accounts"] = json!(account_bindings(state));
                    }
                    SettingsAction::SavePermissions { expected, .. }
                        if Some(*expected) != state.default_permission =>
                    {
                        return Err(CHANGED.into());
                    }
                    SettingsAction::SaveConcurrency { expected, .. }
                        if *expected != state.tree.concurrency() =>
                    {
                        return Err(CHANGED.into());
                    }
                    SettingsAction::AddMcp { server } => {
                        settings::validate_mcp_add(server)?;
                        multplx_core::mcp::validate_add(server)?;
                    }
                    SettingsAction::EditMcp { server, .. } => {
                        settings::validate_mcp_edit(server)?;
                        multplx_core::mcp::validate_add(server)?;
                        binding["accounts"] = json!(account_bindings(state));
                    }
                    SettingsAction::LibraryAddLocal { server, choice }
                    | SettingsAction::LibraryEditLocal { server, choice, .. } => {
                        local_definition(server)?;
                        if choice.enabled
                            != matches!(&action, SettingsAction::LibraryAddLocal { .. })
                            || choice.approve_environment
                            || choice.approve_env_file.is_some()
                            || choice.autostart
                        {
                            return Err(FORBIDDEN.into());
                        }
                        binding["accounts"] = json!(account_bindings(state));
                    }
                    SettingsAction::LibraryApply { choices, .. }
                        if choices.iter().any(|choice| {
                            choice.approve_environment
                                || choice.approve_env_file.is_some()
                                || choice.autostart
                        }) =>
                    {
                        return Err(FORBIDDEN.into());
                    }
                    SettingsAction::LibraryApply { .. } | SettingsAction::NativeApply { .. } => {
                        binding["accounts"] = json!(account_bindings(state))
                    }
                    _ => {}
                }
                Command::Settings { target, action }
            }
            Mac => return Err(FORBIDDEN.into()),
            Conversation => {
                let mut values = args.clone();
                let cid = values.remove("conversation_id").ok_or(invalid)?;
                let chat = state
                    .chats
                    .get(cid.as_str().ok_or(invalid)?)
                    .ok_or(CHANGED)?;
                binding["conversation"] = json!(digest(&chat.agent.target));
                let mut input = json!(values);
                input["target"] = json!(chat.agent.target);
                input["op"] = json!(name);
                if name == "resume" {
                    if chat.account.is_none() && !chat.queue.items().is_empty() {
                        return Err("Open this conversation in the app and review its queued messages and account before resuming.".into());
                    }
                    binding["queue"] = json!(digest(&(
                        &chat.queue,
                        &chat.account,
                        account_bindings(state)
                    )));
                }
                if name == "set_preferences" {
                    let provider = input["provider"].as_str().ok_or(invalid)?;
                    let account = state
                        .verified_account(provider)
                        .ok_or("Select a verified provider.")?;
                    binding["account"] = json!(digest(&account.identity));
                    input["account"] = json!(account.identity);
                }
                serde_json::from_value(input).map_err(|_| invalid)?
            }
            Workspace | Account => {
                if name == "connect" {
                    input["auth_source"] = json!("cli");
                    input["preview"] = json!(true);
                    binding["accounts"] = json!(account_bindings(state));
                }
                input["op"] = json!(name);
                if name == "refresh_integrations" {
                    input["op"] = json!("refresh_usage");
                    input["discovery"] = json!(true);
                }
                input["target"] = json!(target);
                if matches!(op.route, Account) {
                    let provider = input["provider"].as_str().ok_or(invalid)?;
                    let current = state
                        .providers
                        .get(provider)
                        .ok_or("Choose a connected provider.")?;
                    binding["account"] = json!(digest(&current.identity));
                    input["account"] = json!(current.identity);
                } else {
                    binding["projects"] =
                        json!(digest(&(state.projects.list(), state.projects.groups())));
                }
                serde_json::from_value(input).map_err(|_| invalid)?
            }
            Update => {
                input["kind"] = json!(name);
                let action = serde_json::from_value(input).map_err(|_| invalid)?;
                Command::Update { target, action }
            }
        };
        self.validate_assignment_action(state, &command)
            .map_err(|e| e.1)?;
        match &command {
            Command::Retire { target } => state.projects.check_retirement(target)
                .map_err(|_| "Review worktree ownership, open files and local changes in Tasks before retiring. You can hide this agent from the graph instead.")?,
            Command::Complete { target } if state.tree.completion(target)?.is_some() =>
                state.ledger.verify_completion(&state.tree, &state.projects, target)
                    .map_err(|_| "The result changed. Ask for current evidence before completing.")?,
            _ => {}
        }
        let mut request = Request {
            v: VERSION,
            id: id.into(),
            command,
        };
        request.validate()?;
        let review = self.review_tools(caller, &mut request)?;
        if !review.is_empty() {
            binding["tools"] = json!(digest(&review));
            binding["projects"] = json!(digest(&state.projects.list()));
            request.validate()?;
        }
        let fingerprint =
            current_conversation_binding(state, name, args).unwrap_or_else(|| digest(&binding));
        Ok((request, fingerprint, review))
    }

    pub(super) fn inspect_application(
        &self,
        caller: &Caller,
        session: &str,
        name: &str,
        args: &Values,
    ) -> Result<Value, String> {
        if caller.worker(session) {
            return Err(FORBIDDEN.into());
        }
        let state = self.store.state();
        let fields = match name {
            "diagnostics" => "provider?",
            _ => "",
        };
        check_fields(fields, args)?;
        match name {
            "permissions" => Ok(json!({"permission":state.default_permission})),
            "concurrency" => Ok(state.concurrency_settings()),
            "diagnostics" => {
                let selection = args.get("provider").map(provider_key).transpose()?;
                let mut rows = vec![];
                for p in self
                    .provider_info()
                    .into_iter()
                    .filter(|p| selection.is_none_or(|id| p.id == id))
                {
                    let view = self
                        .current_diagnostics(&p.id)
                        .map_err(|_| "Check the connection in Models and accounts.")?;
                    let mut row = json!({"provider":p.id,"state":p.state,"version":p.version});
                    for field in [
                        "checked_at_ms",
                        "custom_certificate",
                        "upgrade_blocked",
                        "last_usage_at_ms",
                        "proxy",
                        "last_failure",
                        "recovery_ready",
                    ] {
                        row[field] = view[field].clone();
                    }
                    if let Some(message) = view["recovery"]
                        .as_str()
                        .filter(|text| !text.contains(['/', '\\']) && !settings::sensitive(text))
                    {
                        row["recovery"] = json!(message);
                    }
                    rows.push(row);
                }
                Ok(json!({"providers":rows}))
            }
            "providers" | "usage" => {
                let rows=self.provider_info().into_iter().map(|p|match name{
                    "usage"=> {
                        // Device/account history belongs to the desktop only.
                        let usage = p.usage.map(|mut sample| {
                            sample.details.daily_tokens.clear();
                            sample.details.daily_tokens_observed_at_ms = None;
                            sample
                        });
                        json!({"provider":p.id,"usage":usage})
                    },
                    _=>json!({"provider":p.id,"state":p.state,"version":p.version,"models":p.models,"efforts":p.efforts,
                        "controls":p.controls,"roles":p.roles,"auth_source":p.auth_source,
                        "requires_plan_consent":p.requires_plan_consent,"plan_approved":p.plan_approved}),
                }).collect::<Vec<_>>();
                Ok(json!({"providers":rows}))
            }
            "projects" => Ok(
                json!({"projects":state.projects.list().iter().map(|p|json!({"id":p.id,"name":p.name})).collect::<Vec<_>>(),
                "groups":state.projects.groups()}),
            ),
            "agents" => Ok(
                json!({"agents":self.snapshot_for(session).agents.into_iter()
                .filter(|a| visible(state, caller, session, &a.target.conversation_id))
                .map(|agent|json!({"id":agent.target.conversation_id,
                "provider":agent.provider,"model":agent.requested_model,"role":agent.role,"state":agent.state,
                "name":agent.name,"graph_hidden":agent.graph_hidden,"archived":agent.archived,"parent_delivered":agent.parent_delivered,
                "retirement_blocker":agent.retirement_blocker,"completion_blocker":agent.completion_blocker,"cancellation_blocker":agent.cancellation_blocker,
                "preferences":agent.preferences.map(|p|json!({"revision":p.revision,"permission":p.permission,"permissions":p.permissions,
                 "worker_permission":p.worker_permission,"worker_permission_limit":p.worker_permission_limit,
                  "providers":p.providers,"model":p.model,"effort":p.effort,"options":p.options,"editable":p.editable}))
                })).collect::<Vec<_>>()}),
            ),
            "updates" => Ok(state.upgrades.status()),
            _ => Err("Unknown inspection. Use discover.".into()),
        }
    }
}

// Only these explicitly projected reads may cross the application boundary.
// Never accept an arbitrary SettingsAction from an agent or the local CLI.
pub(super) fn inspection_command(
    target: &Target,
    name: &str,
    args: &Values,
) -> Result<Option<Command>, String> {
    let fields = match name {
        "detect_provider" => "provider",
        "library_preview_local" => "server",
        "library_preview_edit_local" => "id revision server",
        "library_list" | "library_scan" => "project_id? offset? page_revision?",
        "native_page" => "project_id? cursor offset? page_revision?",
        "skills" | "mcp" => "offset? page_revision?",
        "mcp_page" => "cursor offset? page_revision?",
        "models" => "",
        _ => return Ok(None),
    };
    check_fields(fields, args)?;
    let mut input = args.clone();
    input.remove("offset");
    input.remove("page_revision");
    input.insert("kind".into(), json!(name));
    let action: SettingsAction =
        serde_json::from_value(json!(input)).map_err(|_| "Invalid inventory parameters.")?;
    match &action {
        SettingsAction::LibraryPreviewLocal { server }
        | SettingsAction::LibraryPreviewEditLocal { server, .. } => local_definition(server)?,
        SettingsAction::DetectProvider { provider } => {
            provider_key(&json!(provider))?;
        }
        _ => {}
    }
    if !target.is_main() {
        if !matches!(&action, SettingsAction::LibraryPreviewLocal { .. }) {
            return Err(FORBIDDEN.into());
        }
        // start_application_read already verified the worker and both grants.
        // This typed, screened preview is only classified for read admission.
        // A public Settings request must still come from the main conversation.
        target.validate()?;
        return Ok(Some(Command::Settings {
            target: target.clone(),
            action,
        }));
    }
    let req = Request {
        v: VERSION,
        id: "inventory".into(),
        command: Command::Settings {
            target: target.clone(),
            action,
        },
    };
    req.validate()?;
    Ok(Some(req.command))
}

pub(super) fn inspect_settings(
    settings: inspection::Settings,
    action: &SettingsAction,
    name: &str,
    mut args: Values,
) -> Result<Value, String> {
    let result = settings.execute(action, "inventory");
    match action {
        SettingsAction::LibraryPreviewLocal { .. }
        | SettingsAction::LibraryPreviewEditLocal { .. } => {
            let preview =
                result.map_err(|_| "Review the server name and definition in Tool Library.")?;
            return project_inventory(preview, 0);
        }
        SettingsAction::DetectProvider { provider } => {
            return Ok(public_detection(provider, &result?));
        }
        SettingsAction::Models => return result,
        _ => {}
    }
    let offset = args
        .remove("offset")
        .map(|n| n.as_u64().ok_or("Use a nonnegative offset."))
        .transpose()?
        .unwrap_or_default();
    let expected = args.remove("page_revision");
    let mut continuation = args;
    let mut result = result
        .map_err(|_| "Inventory unavailable. Check the source and account scope in Settings.")?;
    // Keep the provider order within each tier. A large file scan
    // must not hide usable native integrations behind inactive files.
    if let Some(rows) = result["items"].as_array_mut() {
        rows.sort_by_key(|row| {
            if row["enabled"] == true || row["imported"] == true {
                0
            } else if row["native"]["accessible"] == true && row["blocked"].is_null() {
                1
            } else {
                2
            }
        });
    }
    // A new discovery or changed assignment can reorder rows
    // inside the same host frame. Do not silently skip entries.
    let handles = ["items", "servers", "skills"]
        .iter()
        .find_map(|field| result[*field].as_array())
        .into_iter()
        .flatten()
        .map(|row| (&row["id"], &row["revision"], &row["name"]))
        .collect::<Vec<_>>();
    let revision = digest(&(&result["native_stamp"], handles));
    if expected.is_some_and(|value| value.as_str() != Some(revision.as_str())) {
        return Err("Inventory changed. Restart this inspection.".into());
    }
    let mut page = project_inventory(
        result,
        usize::try_from(offset).map_err(|_| "Invalid page offset.")?,
    )?;
    let next = if let Some(offset) = page.get("next_offset") {
        continuation.insert("offset".into(), offset.clone());
        continuation.insert("page_revision".into(), json!(revision));
        Some(name)
    } else if let Some(cursor) = page.get("native_cursor") {
        continuation.insert("cursor".into(), cursor.clone());
        Some("native_page")
    } else if let Some(cursor) = page.get("mcp_cursor") {
        continuation.insert("cursor".into(), cursor.clone());
        Some("mcp_page")
    } else {
        None
    };
    if let Some(operation) = next {
        page["next_request"] =
            json!({"action":"inspect","operation":operation,"arguments":continuation});
    }
    Ok(page)
}

fn account_bindings(state: &State) -> String {
    digest(
        &state
            .providers
            .iter()
            .map(|(name, account)| (name, &account.identity, &account.digest))
            .collect::<Vec<_>>(),
    )
}

fn project_inventory(source: Value, offset: usize) -> Result<Value, String> {
    let rows = ["items", "servers", "skills"]
        .into_iter()
        .find_map(|k| source[k].as_array())
        .ok_or("Inventory unavailable.")?;
    let mut items = vec![];
    let mut result = json!({});
    // A host frame can span multiple tool results. Never advertise the
    // following native frame until every row of this one has been returned.
    if offset > 0 && offset >= rows.len() {
        return Err("This page changed. Start a fresh inventory inspection.".into());
    }
    const PAGE_ITEMS: usize = 64;
    const PAGE_BYTES: usize = 48 * 1024;
    let mut remaining = PAGE_BYTES;
    for (i, row) in rows.iter().enumerate().skip(offset) {
        if items.len() == PAGE_ITEMS {
            result["next_offset"] = json!(i);
            break;
        }
        let mut item = json!({});
        for field in [
            "id",
            "revision",
            "name",
            "kind",
            "source",
            "project_id",
            "providers",
            "roles",
            "disabled",
            "enabled",
            "manual",
            "imported",
            "changed",
            "conversation_id",
            "targets",
            "skill_id",
            "managed",
            "codexEnabled",
            "origin",
            "library_id",
            "tool_count",
            "local_stdio",
            "autostart",
            "saved_enabled",
        ] {
            if let Some(v) = row.get(field)
                && !settings::sensitive(&v.to_string())
            {
                item[field] = v.clone();
            }
        }
        if let Some(native) = row.get("native").filter(|n| n.is_object()) {
            item["native"] = review::native_fields(native);
        }
        if let Some(rows) = row["harnesses"].as_array() {
            item["harnesses"] = json!(
                rows.iter()
                    .map(|h| json!({"harness":h["harness"],"status":h["status"]}))
                    .collect::<Vec<_>>()
            );
        }
        if let Some(reason) = review::reason(row) {
            item["reason"] = json!(reason);
        }
        if row["blocked"].is_string() {
            item["blocked"] = json!(true)
        }
        let Some(space) = remaining.checked_sub(item.to_string().len() + 1) else {
            if items.is_empty() {
                return Err(LIMIT.into());
            }
            result["next_offset"] = json!(i);
            break;
        };
        remaining = space;
        items.push(item);
    }
    result["items"] = json!(items);
    if result.get("next_offset").is_none()
        && let Some(cursor) = source["native_cursor"].as_str()
    {
        result["native_cursor"] = json!(cursor);
    }
    if result.get("next_offset").is_none()
        && let Some(cursor) = source["cursor"].as_str()
    {
        result["mcp_cursor"] = json!(cursor);
    }
    if source["warnings"]
        .as_array()
        .is_some_and(|warnings| !warnings.is_empty())
    {
        result["notice"] = json!(
            "Some sources reported warnings. Inventory may be incomplete. Check Tool Library for details."
        );
    }
    Ok(result)
}

fn local_definition(server: &LocalServer) -> Result<(), String> {
    let data = json!(server).to_string();
    if !server.env_vars.is_empty()
        || settings::sensitive(&data)
        || crate::library::skills::sensitive(&data)
        || server.args.iter().any(|arg| {
            [
                "--token",
                "--password",
                "--secret",
                "--authorization",
                "--auth-token",
            ]
            .iter()
            .any(|prefix| arg.to_ascii_lowercase().starts_with(prefix))
        })
    {
        return Err(
            "Use the app to configure protected server inputs. Do not include secrets.".into(),
        );
    }
    Ok(())
}

fn provider_key(value: &Value) -> Result<&str, String> {
    value
        .as_str()
        .filter(|id| matches!(*id, "codex" | "claude" | "cursor"))
        .ok_or("Choose a supported provider.".into())
}

fn public_detection(provider: &str, result: &Value) -> Value {
    let rows = result["candidate"]
        .as_object()
        .into_iter()
        .chain(
            result["alternatives"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_object),
        )
        .map(|row| {
            json!({"version":row.get("version"),"origin":row.get("origin"),
            "requires_download":row.get("requires_download")==Some(&Value::Bool(true))})
        })
        .collect::<Vec<_>>();
    json!({"provider":provider,"candidates":rows,"homebrew":result["homebrew"].as_bool(),
        "cli_profile":result["cli_profile"].as_bool(),"rejected_count":result["rejected"].as_array().map_or(0,Vec::len),
        "next":"Use review_connection in the app to verify an installation and account."})
}
