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
    "browser",
    "terminal",
    "models",
    "library",
    "skills",
    "mcp",
    "usage",
    "preferences",
    "appearance",
    "notifications",
    "menuBar",
    "tools",
];
const TOOLS: &[&str] = &["github", "terminal", "browser"];

const OPERATIONS: &[Operation] = &[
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
    op("open_tool", "tool", "Open this tool in the app.", Mac),
    op(
        "set_background",
        "enabled",
        "Review background mode for the installed idle app. Enabling allows launch at login and may need macOS approval.",
        Mac,
    ),
    op(
        "github_sign_in",
        "",
        "Open GitHub sign-in. Check account and permissions in the app.",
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
        "conversation_id provider model effort? options? permission revision",
        "Change a conversation's file access or model. Check the scope and possible usage charges.",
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
        "Retire this agent.",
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
        "Change the active turn limit. Concurrent work may increase usage.",
        Settings,
    ),
    op(
        "add_mcp",
        "server",
        "Add a workspace MCP server. Check the endpoint and any executable and arguments.",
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

pub(super) fn summary(name: &str) -> Result<String, String> {
    Ok(operation(name)?.summary.into())
}

pub(super) fn discover(config: &Configuration, caller: &Caller) -> Value {
    let mut view = json!({"revision":config.revision,"schema":config.schema,
    "permissions":{"scope":if caller.worker(){"preferences"}else{"workspace"},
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
    if !caller.worker() {
        view["actions"]["inspect"] =
            json!("Pass operation from inspections and optional arguments.");
        view["actions"]["invoke"] = json!(
            "Propose operation from operations with arguments object. Fields ending in ? are optional. Check read for approval status."
        );
        view["inspections"] = json!({"models":"","permissions":"","concurrency":"","providers":"","usage":"",
            "diagnostics":"","projects":"","agents":"","updates":"","library_list":"project_id? offset?",
            "library_scan":"project_id? offset?", "native_page":"project_id? cursor offset?", "mcp":"offset?","skills":"offset?"});
        view["operations"] = json!(
            OPERATIONS
                .iter()
                .map(|op| json!({"operation":op.name,
            "fields":op.fields.split_whitespace().collect::<Vec<_>>(),"summary":op.summary}))
                .collect::<Vec<_>>()
        );
        view["parameters"] = json!({
            "section":SECTIONS,"tool":TOOLS,"enabled":"boolean",
            "conversation_id":"Inspect agents for the ID and current preference revision.",
            "choices":"Array of {id,revision,providers:[...],roles:[...],enabled:bool,conversation_id?:string} from library_scan. Use native_apply for native entries.",
            "server":"{name,targets:[providers],transport:http|stdio,url? or command?,args?:[string]}. No secrets or automatic activation.",
            "defaults":"Use the complete object from models for expected. Update primary, worker or researcher with {harness,model,effort,options?:{control:value}}. Inspect providers first.",
            "permission":["read_only","workspace_edit","full_access"], "member":"boolean","limit":"integer",
            "ids":"Use the exact registered project/group IDs, revisions and update bindings from inspect."
        });
    }
    view
}

pub(super) fn handoff(name: &str, args: &Values) -> Result<bool, String> {
    let op = operation(name)?;
    if !matches!(op.route, Mac) {
        return Ok(false);
    }
    check_fields(op.fields, args)?;
    let valid = match name {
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
    pub(super) fn effect(
        &self,
        id: &str,
        name: &str,
        args: &Values,
    ) -> Result<(Request, String), String> {
        let op = operation(name)?;
        check_fields(op.fields, args)?;
        let state = self.store.state();
        let target = state.chats[MAIN].agent.target.clone();
        let mut input = json!(args);
        if input.to_string().len() > 32 * 1024 || settings::sensitive(&input.to_string()) {
            return Err("Use a smaller request without credentials.".into());
        }
        let mut binding =
            json!({"request":[name,args,target.home_id,target.generation,target.revision]});
        let invalid = "Check the argument types and required fields in discover.";
        let command = match op.route {
            Settings => {
                input["kind"] = json!(name);
                let action: SettingsAction = serde_json::from_value(input).map_err(|_| invalid)?;
                match &action {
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
                        if usize::from(*expected) != state.tree.concurrency() =>
                    {
                        return Err(CHANGED.into());
                    }
                    SettingsAction::EditSkill { instructions, .. }
                        if crate::library::skills::sensitive(&instructions.0) =>
                    {
                        return Err("Remove credentials before submitting skill text.".into());
                    }
                    SettingsAction::AddMcp { server } => {
                        settings::validate_mcp_add(server)?;
                        multplx_core::mcp::validate_add(server)?;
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
        let request = Request {
            v: VERSION,
            id: id.into(),
            command,
        };
        request.validate()?;
        Ok((request, digest(&binding)))
    }

    pub(super) fn inspect_application(
        &self,
        caller: &Caller,
        name: &str,
        args: &Values,
    ) -> Result<Value, String> {
        if caller.worker() {
            return Err(FORBIDDEN.into());
        }
        let state = self.store.state();
        let fields = match name {
            "library_list" | "library_scan" => "project_id? offset?",
            "native_page" => "project_id? cursor offset?",
            "skills" | "mcp" => "offset?",
            _ => "",
        };
        check_fields(fields, args)?;
        match name {
            "models" => Ok(json!(settings::defaults(&self.home)?)),
            "permissions" => Ok(json!({"permission":state.default_permission})),
            "concurrency" => Ok(
                json!({"limit":state.tree.concurrency(),"active":state.tree.active(),
                "min":MIN_ACTIVE_TURNS,"max":MAX_ACTIVE_TURNS}),
            ),
            "providers" | "usage" | "diagnostics" => {
                let rows=self.provider_info().into_iter().map(|p|match name{
                    "usage"=>json!({"provider":p.id,"usage":p.usage}),
                    "diagnostics"=>json!({"provider":p.id,"state":p.state,"version":p.version,"last_failure":self.last_failure.get(&p.id)}),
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
                json!({"agents":self.snapshot().agents.into_iter().map(|agent|json!({"id":agent.target.conversation_id,
                "provider":agent.provider,"model":agent.requested_model,"role":agent.role,"state":agent.state,
                "preferences":agent.preferences.map(|p|json!({"revision":p.revision,"permission":p.permission,"permissions":p.permissions,
                  "providers":p.providers,"model":p.model,"effort":p.effort,"options":p.options,"editable":p.editable}))
                })).collect::<Vec<_>>()}),
            ),
            "updates" => Ok(state.upgrades.status()),
            "library_list" | "library_scan" | "native_page" | "skills" | "mcp" => {
                let mut args = args.clone();
                let offset = args
                    .remove("offset")
                    .map(|n| n.as_u64().ok_or("Use a nonnegative offset."))
                    .transpose()?
                    .unwrap_or_default();
                args.insert("kind".into(), json!(name));
                let action: SettingsAction = serde_json::from_value(json!(args))
                    .map_err(|_| "Invalid inventory parameters.")?;
                let req = Request {
                    v: VERSION,
                    id: "inventory".into(),
                    command: Command::Settings {
                        target: state.chats[MAIN].agent.target.clone(),
                        action: action.clone(),
                    },
                };
                req.validate()?;
                let result=inspection::Settings::capture(self).execute(&action,"inventory")
                    .map_err(|_|"Inventory unavailable. Check the source and account scope in Settings.")?;
                project_inventory(result, offset as usize)
            }
            _ => Err("Unknown inspection. Use discover.".into()),
        }
    }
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
    let mut remaining = MAX_INSPECT_BYTES - 4096;
    for (i, row) in rows.iter().enumerate().skip(offset) {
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
        ] {
            if let Some(v) = row.get(field)
                && !settings::sensitive(&v.to_string())
            {
                item[field] = v.clone();
            }
        }
        if let Some(native) = row.get("native").filter(|n| n.is_object()) {
            item["native"] =
                json!({"provider":native["provider"],"accessible":native["accessible"]});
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
    result["native_cursor"] = source["native_cursor"].clone();
    Ok(result)
}
