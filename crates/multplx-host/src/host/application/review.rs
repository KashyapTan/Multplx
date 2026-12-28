//! Resolve opaque tool handles before review, then repeat the comparison at
//! approval time. Never read review labels or executable pins from an agent.
use super::*;

const STALE: &str = "This selection changed. Refresh discovery and submit a new review.";
const PRIVATE: &str = "Review this tool directly in the Tool Library.";
const MANAGED: &str = "Provider controls access. Assignment recommends the item, but does not grant or revoke access.";

pub(super) fn native_fields(native: &Value) -> Value {
    let mut data = json!({"provider":native["provider"]});
    for k in [
        "enabled",
        "selectable",
        "excludable",
        "accessible",
        "restricted",
        "authenticated",
        "partial",
        "installed",
        "requires_installation",
    ] {
        data[k] = json!(native[k].as_bool());
    }
    data["exclusions"] = native["exclusions"].clone();
    data["assignment"] = json!(if native["selectable"] == true {
        "Assignment permits requests on future turns. Provider policy and approvals still apply."
    } else if native["excludable"] == true {
        "Disable to exclude. Removing the assignment restores inherited provider access."
    } else {
        MANAGED
    });
    data
}

pub(super) fn reason(row: &Value) -> Option<&'static str> {
    let native = &row["native"];
    if native["restricted"] == true {
        Some("Restricted by provider policy.")
    } else if native["installed"] == false && native["requires_installation"] != false {
        Some("Install through the provider first.")
    } else if native["enabled"] == false || row["disabled"] == true {
        Some("Disabled at the source.")
    } else if native["authenticated"] == false {
        Some("Sign in through the provider and refresh.")
    } else if native["accessible"] == false {
        Some("Unavailable to this provider account.")
    } else if row["blocked"].is_string() {
        Some("Item unavailable or changed. Review in Tool Library.")
    } else if native["partial"] == true {
        Some("Discovery is incomplete. Refresh integrations.")
    } else if row["source_values"] == true
        || row["env_file"].is_string()
        || row["environment"].as_array().is_some_and(|a| !a.is_empty())
    {
        Some("Review environment access in Tool Library.")
    } else {
        None
    }
}

// A tool is shared, but a saved chat assignment (including any native
// exclusions) belongs to the session of that chat. Do not expose another
// graph's IDs or silently replace its selection through a global choice.
pub(super) fn visible_selection(row: &Value, contains: impl Fn(&str) -> bool) -> bool {
    let visible = |value: &Value| value.as_str().is_none_or(&contains);
    visible(&row["conversation_id"])
        && row["native"]["exclusions"].as_array().is_none_or(|rules| {
            rules.iter().all(|rule| {
                visible(&rule["conversation_id"]) && visible(&rule["except_conversation_id"])
            })
        })
}

fn selection(row: &Value, choice: &Value, project: Option<&str>) -> Result<Value, String> {
    let mut item = json!({"id":row["id"],"revision":row["revision"],"name":row["name"],
        "kind":row["kind"],"source":row["source"],"project_id":project,"conversation_id":choice["conversation_id"],
        "remove":choice["remove"]==true,"enabled":choice["enabled"]==true,
        "roles":choice["roles"],"providers":choice["providers"]});
    if item["id"] != choice["id"]
        || item["revision"] != choice["revision"]
        || item["name"].as_str().is_none_or(str::is_empty)
        || item["source"].as_str().is_none_or(str::is_empty)
    {
        return Err(STALE.into());
    }
    if item["enabled"] == true && (row["blocked"].is_string() || row["disabled"] == true) {
        return Err(STALE.into());
    }
    if let Some(native) = row.get("native").filter(|v| v.is_object()) {
        item["native"] = native_fields(native);
        let effect = if item["remove"] == true {
            "Remove the assignment and any exclusion in this scope. Inherited or provider access may return."
        } else if native["selectable"] == true && item["enabled"] == false {
            "Disable this assignment on future turns. Provider settings are unchanged."
        } else if native["excludable"] == true && item["enabled"] == false {
            "Exclude this item from future turns in the selected scope."
        } else if native["excludable"] == true && native["selectable"] != true {
            "Restore provider-managed availability. The provider still controls access."
        } else {
            item["native"]["assignment"].as_str().ok_or(STALE)?
        };
        item["effect"] = json!(effect);
    } else {
        item["local_stdio"] = json!(row["local_stdio"] == true);
        item["file_source"] = row["source_path"].clone();
        item["file_plugin"] = row["plugin"].clone();
        item["file_warnings"] = row["warnings"].clone();
        if item["enabled"] == true && reason(row).is_some() {
            return Err(PRIVATE.into());
        }
        if row["kind"] == "mcp" {
            item["file_detail"] = row["detail"].clone();
            if item["enabled"] == true && item["file_detail"].as_str().is_none_or(str::is_empty) {
                return Err(PRIVATE.into());
            }
        } else {
            item["script_count"] = json!(
                row["skill_executable_indices"]
                    .as_array()
                    .map_or(0, Vec::len)
            );
        }
        item["effect"] = json!(if item["remove"] == true {
            "Remove the workspace copy and its service access. The source remains unchanged."
        } else if item["enabled"] == false {
            "Disable access through the workspace copy. The source remains unchanged."
        } else if row["kind"] == "skill" {
            "Allow the selected agents to use the reviewed skill and its bundled files."
        } else if item["local_stdio"] == true {
            "Allow the local server to start on demand. Listing tools can run this program. Session permissions and source approval rules apply. Existing service access resets."
        } else {
            "Allow on-demand connections to this server. Listing tools can contact the service. Session permissions and source approval rules apply. Existing service access resets."
        });
    }
    if row["imported"] == true {
        let revoke =
            item["remove"] == true || (!row["native"].is_object() && item["enabled"] == false);
        if revoke
            && (item["roles"] != row["roles"]
                || item["providers"] != row["providers"]
                || item["conversation_id"] != row["conversation_id"])
        {
            return Err("Keep the saved roles, providers and chat for revocation. This removes access for the entire selection.".into());
        }
        let verb = if revoke {
            "Affects the entire saved selection."
        } else {
            "Replaces the entire saved selection."
        };
        let previous = json!({"roles":row["roles"],"providers":row["providers"],"conversation_id":row["conversation_id"],"enabled":row["saved_enabled"]});
        item["effect"] = json!(format!(
            "{} {verb} Previous scope {previous}",
            item["effect"].as_str().unwrap_or_default()
        ));
    }
    Ok(item)
}

fn find<'a>(source: &'a Value, collection: &str, id: &str) -> Result<&'a Value, String> {
    source[collection]
        .as_array()
        .and_then(|rows| rows.iter().find(|r| r["id"] == id))
        .ok_or(STALE.into())
}

impl Host {
    pub(super) fn review_tools(
        &self,
        caller: &Caller,
        request: &mut Request,
    ) -> Result<Vec<Value>, String> {
        let Command::Settings { action, target } = &mut request.command else {
            return Ok(vec![]);
        };
        let selection = |row: &Value, choice: &Value, project: Option<&str>| {
            if !visible_selection(row, |cid| {
                operations::visible(self.store.state(), caller, &target.conversation_id, cid)
            }) {
                return Err(STALE.into());
            }
            selection(row, choice, project)
        };
        let inspect = |read: SettingsAction| {
            inspection::Settings::for_read(self, &read)
                .execute(&read, "review")
                .map_err(|_| STALE.to_owned())
        };
        use SettingsAction::*;
        let rows: Vec<Value> = match action {
            NativeApply {
                choices,
                project_id,
            } => {
                let scope = project_id.as_deref();
                let inventory = native::Inventory::capture(self.store.state());
                let rows = inventory.review(scope, choices)?;
                if rows.len() != choices.len() {
                    return Err(STALE.into());
                }
                rows.iter()
                    .zip(choices.iter())
                    .map(|(row, choice)| selection(row, &json!(choice), scope))
                    .collect::<Result<_, _>>()?
            }
            LibraryEditLocal {
                id,
                revision,
                server,
                choice,
            } => {
                let prior = inspect(LibraryReadLocal {
                    id: id.clone(),
                    revision: revision.clone(),
                })?;
                // A command edit must not discard protected input mappings,
                // expand the saved audience or reauthorize service access.
                if prior["env_vars"] != json!([]) {
                    return Err(PRIVATE.into());
                }
                if prior["providers"] != json!(choice.providers)
                    || prior["roles"] != json!(choice.roles)
                    || prior["conversation_id"] != json!(choice.conversation_id)
                    || prior["name"] != server.name
                    || choice.id != *id
                {
                    return Err(
                        "Keep the saved name and assignment. Review scope changes separately."
                            .into(),
                    );
                }
                let source = inspect(LibraryPreviewEditLocal {
                    id: id.clone(),
                    revision: revision.clone(),
                    server: server.clone(),
                })?;
                let row = find(&source, "items", id)?;
                if row["local_stdio"] != true
                    || row["imported"] != false
                    || row["blocked"].is_string()
                    || row["disabled"] == true
                    || row["source"] != "multplx"
                    || row["name"] != server.name
                    || row["detail"].as_str().is_none_or(str::is_empty)
                {
                    return Err(STALE.into());
                }
                let mut item = selection(row, &json!(choice), None)?;
                item["prior_revision"] = json!(revision);
                item["effect"] = json!(
                    "Replace this command for the saved assignment. Disable access and automatic startup, clear service access and require a separate review to enable it."
                );
                vec![item]
            }
            LibraryAddLocal { server, choice } => {
                let source = inspect(LibraryPreviewLocal {
                    server: server.clone(),
                })?;
                let row = find(&source, "items", &choice.id)?;
                if row["local_stdio"] != true || row["imported"] == true {
                    return Err(STALE.into());
                }
                vec![selection(row, &json!(choice), None)?]
            }
            LibraryApply {
                project_id,
                choices,
            } => {
                let source = inspect(LibraryScan {
                    project_id: project_id.clone(),
                })?;
                choices
                    .iter()
                    .map(|choice| {
                        let row = find(&source, "items", &choice.id)?;
                        if row["native"].is_object() {
                            return Err(STALE.into());
                        }
                        selection(row, &json!(choice), row["project_id"].as_str())
                    })
                    .collect::<Result<_, _>>()?
            }
            LibraryRemove {
                project_id,
                id,
                revision,
            } => {
                let source = inspect(LibraryList {
                    project_id: project_id.clone(),
                })?;
                let row = find(&source, "items", id)?;
                if row["native"].is_object() || row["imported"] != true {
                    return Err(STALE.into());
                }
                vec![selection(
                    row,
                    &json!({"id":id,"revision":revision,"remove":true,"roles":row["roles"],
                    "providers":row["providers"],"conversation_id":row["conversation_id"]}),
                    row["project_id"].as_str(),
                )?]
            }
            SetSkill { skill_id, .. }
            | EditSkill { skill_id, .. }
            | RemoveSkill { skill_id, .. } => {
                let source = inspect(Skills)?;
                let row = find(&source, "skills", skill_id)?;
                let id = skill_id.clone();
                let revision = row["revision"].as_str().unwrap_or(&id);
                let (enabled, remove, effect) = match action {
                    SetSkill { enabled: true, .. } => (true, false, "Enable this workspace skill."),
                    SetSkill { enabled: false, .. } => {
                        (false, false, "Disable this workspace skill.")
                    }
                    RemoveSkill {
                        revision: expected, ..
                    } if expected == revision => (false, true, "Remove a managed skill copy."),
                    EditSkill {
                        revision: expected, ..
                    } if expected == revision => (
                        row["enabled"] == true,
                        false,
                        "Replace the managed skill instructions.",
                    ),
                    _ => return Err(STALE.into()),
                };
                vec![
                    json!({"name":row["name"],"source":row["source"],"kind":"skill","id":id,"revision":revision,
                    "providers":row["providers"],"roles":[],"enabled":enabled,"remove":remove,"effect":effect}),
                ]
            }
            EditMcp {
                name,
                revision,
                server,
            } => {
                let prior = inspect(ReadMcp {
                    name: name.clone(),
                    revision: revision.clone(),
                })?;
                if server["name"] != name.as_str() || prior["name"] != server["name"] {
                    return Err(STALE.into());
                }
                let was = prior["targets"]
                    .as_array()
                    .ok_or(STALE)?
                    .iter()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
                    .join(", ");
                let (transport, detail) = if let Some(command) = server["command"].as_str() {
                    let args = server.get("args").cloned().unwrap_or_else(|| json!([]));
                    ("local command", format!("{command} {args}"))
                } else {
                    (
                        "HTTP endpoint",
                        server["url"].as_str().ok_or(STALE)?.to_owned(),
                    )
                };
                let effect = format!(
                    "Replace the saved configuration for {was} with this {transport} for the providers below. Removed destinations lose their workspace copy. Codex requires separate activation."
                );
                vec![
                    json!({"id":name,"name":name,"revision":revision,"kind":"mcp",
                    "source":"Multplx","roles":[],"enabled":false,"remove":false,
                    "providers":server["targets"],"local_stdio":server["command"].is_string(),
                    "file_detail":detail,"effect":effect}),
                ]
            }
            SetMcpEnabled { .. } | RemoveMcp { .. } => {
                let (name, revision, enabled, remove) = match action {
                    SetMcpEnabled {
                        name,
                        revision,
                        enabled,
                        ..
                    } => (name, revision, *enabled, false),
                    RemoveMcp { name, revision } => (name, revision, false, true),
                    _ => unreachable!(),
                };
                // The unified inventory may place this entry on a later page.
                // Resolve only owned profiles, independent of display order.
                let source = settings::mcp_inventory(&self.home).map_err(|_| STALE)?;
                let row = source["servers"]
                    .as_array()
                    .and_then(|rows| {
                        rows.iter().find(|row| {
                            row["name"] == name.as_str()
                                && row["revision"] == revision.as_str()
                                && row["managed"] == true
                        })
                    })
                    .ok_or(STALE)?;
                let mut view = json!({"id":name,"name":name,"revision":revision,"kind":"mcp","source":"Multplx",
                    "roles":[],"enabled":enabled,"remove":remove,"providers":["codex"]});
                if enabled {
                    let entry = inspect(ReviewMcp {
                        name: name.clone(),
                        revision: revision.clone(),
                    })?;
                    *revision = entry["revision"].as_str().ok_or(STALE)?.to_owned();
                    view["local_stdio"] = json!(entry["command"].is_string());
                    view["file_detail"] = json!(entry.to_string());
                    view["effect"] = json!(
                        "Enable this server for Codex sessions. A local program can run or a remote endpoint can receive requests."
                    );
                } else if remove {
                    view["effect"] =
                        json!("Remove the managed server from its configured workspace profiles.");
                    view["providers"] = json!(
                        row["harnesses"]
                            .as_array()
                            .ok_or(STALE)?
                            .iter()
                            .filter_map(|h| h["harness"].as_str())
                            .collect::<Vec<_>>()
                    );
                } else {
                    view["effect"] = json!("Disable this server for Codex sessions.");
                }
                vec![view]
            }
            _ => vec![],
        };
        if rows.iter().any(|r| {
            settings::sensitive(&r.to_string()) || crate::library::skills::sensitive(&r.to_string())
        }) {
            return Err(PRIVATE.into());
        }
        Ok(rows)
    }
}
