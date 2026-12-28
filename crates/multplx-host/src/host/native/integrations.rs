//! One evidence model for the desktop Library and MCP settings. It describes
//! the next turn, never supplies credentials or authorizes a tool operation.
use super::*;
use crate::providers::policy::McpPolicy;
use serde_json::{Value, json};
use std::sync::OnceLock;

mod servers;
#[cfg(test)]
mod tests;

#[derive(Clone, Default)]
pub(super) struct Agents {
    members: Vec<Member>,
    uses: Vec<observations::IntegrationUse>,
    projects: Option<Arc<Projects>>,
    home: PathBuf,
    started: Option<Instant>,
}

#[derive(Clone)]
struct Member {
    provider: String,
    role: String,
    project_id: Option<String>,
    conversation_id: String,
    verified: bool,
    stdio: bool,
    http: bool,
    target: Option<Target>,
    approved: OnceLock<Option<BTreeMap<String, String>>>,
}

type Effective<'a> = BTreeMap<&'static str, Vec<&'a str>>;

impl Agents {
    pub(super) fn capture(host: &Host) -> Self {
        let state = host.store.state();
        // Settings follows the assignment tree. The app also groups private
        // side chats under their source, but they never receive its tools.
        let in_scope = |cid: &str| state.tree.session_of(cid) == Some(state.selected_session());
        let members: Vec<_> = state
            .chats
            .values()
            .filter(|chat| !chat.agent.archived && in_scope(&chat.agent.target.conversation_id))
            .map(|chat| {
                let policy = McpPolicy::new(chat.permission());
                Member {
                    provider: chat.agent.provider.clone(),
                    role: chat.agent.role.clone(),
                    project_id: chat.agent.project_id.clone(),
                    conversation_id: chat.agent.target.conversation_id.clone(),
                    verified: state
                        .verified_account(&chat.agent.provider)
                        .is_some_and(|account| {
                            chat.account
                                .as_ref()
                                .is_none_or(|id| *id == account.identity)
                        }),
                    stdio: policy.shared_allowed(true),
                    http: policy.shared_allowed(false),
                    target: chat
                        .agent
                        .project_id
                        .as_ref()
                        .map(|_| chat.agent.target.clone()),
                    approved: OnceLock::new(),
                }
            })
            .collect();
        Self {
            projects: members
                .iter()
                .any(|m| m.project_id.is_some())
                .then(|| Arc::new(state.projects.clone())),
            members,
            uses: host
                .integration_uses()
                .into_iter()
                .filter(|u| in_scope(&u.conversation_id))
                .collect(),
            home: host.home.clone(),
            started: Some(Instant::now()),
        }
    }

    pub(super) fn revision(&self) -> String {
        let members = self
            .members
            .iter()
            .map(|m| {
                (
                    &m.conversation_id,
                    &m.role,
                    &m.provider,
                    &m.project_id,
                    m.verified,
                    m.stdio,
                    m.http,
                )
            })
            .collect::<Vec<_>>();
        let uses = self
            .uses
            .iter()
            .map(|e| (&e.id, e.last_used_ms, e.live))
            .collect::<Vec<_>>();
        digest(&(members, uses))
    }

    // Only an eligible imported item needs a checkout check. Reuse the
    // runtime owner once per recipient in this background read. A missing
    // lease or exhausted budget cannot imply that a personal grant applies.
    fn checkout_status(&self, member: &Member, row: &Value) -> &'static str {
        // The per-recipient cache covers skills and servers. A pending
        // checkout can support manual skill selection only, in either order.
        let pending = member
            .target
            .as_ref()
            .zip(self.projects.as_ref())
            .is_some_and(|(t, projects)| {
                projects.pending_worker_skills(t, member.project_id.as_deref()) == Ok(true)
            });
        if pending && row["kind"] != "skill" {
            return "unknown";
        }
        let approved = member.approved.get_or_init(|| {
            if self
                .started
                .is_some_and(|start| start.elapsed() > Duration::from_secs(3))
            {
                return None;
            }
            let target = member.target.as_ref()?;
            let projects = self.projects.as_ref()?;
            let project = member.project_id.as_ref()?;
            projects.select(project).ok()?;
            let registered = projects
                .bindings()
                .into_iter()
                .find(|p| p.checkout_id == *project)?;
            let checkout = if target.is_main() || pending {
                None
            } else {
                let checkout = projects.checkout(target).ok()??;
                if checkout.project_id != *project {
                    return None;
                }
                Some(checkout.path)
            };
            approved_in(
                &self.home,
                &member.provider,
                &member.role,
                &member.conversation_id,
                &registered.canonical_path,
                checkout.as_deref(),
            )
        });
        match approved {
            None => "unknown",
            Some(entries)
                if row["id"]
                    .as_str()
                    .and_then(|id| entries.get(id))
                    .is_some_and(|revision| row["revision"] == *revision) =>
            {
                "assigned"
            }
            _ => "restricted",
        }
    }

    fn assigned(&self, row: &Value, managed: bool) -> Effective<'_> {
        let mut effective = Effective::new();
        let status = file_status(row);
        let project = row["project_id"].as_str();
        let conversation = row["conversation_id"].as_str();
        let local = row["local_stdio"] == true || row["transport"] == "stdio";
        for agent in &self.members {
            if project.is_some() && project != agent.project_id.as_deref()
                || conversation.is_some_and(|id| id != agent.conversation_id)
            {
                continue;
            }
            let state = if managed {
                if agent.provider != "codex" || !row["codexEnabled"].is_boolean() {
                    continue;
                }
                if row["codexEnabled"] == false {
                    "disabled"
                } else if row["harnesses"].as_array().is_some_and(|rows| {
                    rows.iter()
                        .any(|h| h["harness"] == "codex" && h["status"] == "configured")
                }) {
                    "assigned"
                } else {
                    "failed"
                }
            } else {
                if row["imported"] != true
                    || !contains(&row["providers"], &agent.provider)
                    || !contains(&row["roles"], &agent.role)
                {
                    continue;
                }
                if row["incompatible"].get(&agent.provider).is_some() {
                    "failed"
                } else if status == "configured" {
                    "assigned"
                } else {
                    status
                }
            };
            let allowed = if local { agent.stdio } else { agent.http };
            let state = match state {
                "assigned" if !agent.verified => "unknown",
                "assigned" if row["kind"] == "mcp" && !allowed => "restricted",
                "assigned" if !managed && agent.project_id.is_some() => {
                    self.checkout_status(agent, row)
                }
                _ => state,
            };
            effective
                .entry(state)
                .or_default()
                .push(&agent.conversation_id);
        }
        effective
    }
}

fn approved_in(
    home: &Path,
    provider: &str,
    role: &str,
    conversation: &str,
    registered: &Path,
    checkout: Option<&Path>,
) -> Option<BTreeMap<String, String>> {
    Some(
        crate::library::approved_for_conversation(
            home,
            Some(registered),
            checkout,
            provider,
            role,
            Some(conversation),
            None,
        )
        .ok()?
        .into_iter()
        .map(|entry| (entry.id, entry.revision))
        .collect(),
    )
}

fn contains(values: &Value, value: &str) -> bool {
    values
        .as_array()
        .is_some_and(|list| list.iter().any(|v| v == value))
}

fn file_status(row: &Value) -> &'static str {
    if row["disabled"] == true || (row["imported"] == true && row["saved_enabled"] == false) {
        "disabled"
    } else if row["imported"] != true {
        "configured"
    } else if row["blocked"].is_string() || row["changed"] == true || row["enabled"] != true {
        "failed"
    } else if row["authentication"].is_string() || row["service_auth"] == "required" {
        "auth_required"
    } else {
        "configured"
    }
}

fn file_origin(row: &Value) -> &'static str {
    if row["source"] == "multplx" {
        "local"
    } else if row["imported"] == true {
        "library"
    } else if row["plugin"].is_string() {
        "plugin"
    } else if row["project_id"].is_string() {
        "project"
    } else {
        "provider"
    }
}

fn native_status(item: &NativeCapability) -> &'static str {
    if item.restricted {
        "restricted"
    } else if item.enabled == Some(false) {
        "disabled"
    } else if item.authenticated == Some(false) {
        "auth_required"
    } else if item.blocked().is_some() {
        "failed"
    } else if item.project_scoped {
        "configured"
    } else if item.accessible == Some(true) {
        "available"
    } else if item.installed == Some(true) || item.enabled == Some(true) {
        "configured"
    } else {
        "unknown"
    }
}

fn native_origin(item: &NativeCapability, scan: Option<&Scan>) -> &'static str {
    if item.organization {
        "organization"
    } else if item.project_scoped {
        "project"
    } else if matches!(item.kind.as_str(), "app" | "connector") {
        "application"
    } else if item.kind == "plugin"
        || item.description == "Plugin MCP server"
        || scan.is_some_and(|scan| {
            item.parents
                .iter()
                .any(|id| scan.items.get(id).is_some_and(|i| i.kind == "plugin"))
        })
    {
        "plugin"
    } else {
        "provider"
    }
}

impl Inventory {
    pub(in crate::host) fn invalidate_files(&self) {
        self.files.invalidate();
    }

    fn effective_native(
        &self,
        id: &str,
        provider: &str,
        scan: &Scan,
        item: &NativeCapability,
        project: Option<&str>,
    ) -> Effective<'_> {
        let mut effective = Effective::new();
        let state = native_status(item);
        for agent in &self.agents.members {
            let scope = agent.project_id.as_deref();
            if agent.provider != provider || project.is_some() && project != scope {
                continue;
            }
            let granted = |id: &str| {
                if self.assignments.is_empty() {
                    return false;
                }
                scope
                    .and_then(|_| self.assignments.get(&key(id, scope)))
                    .or_else(|| self.assignments.get(&key(id, None)))
                    .is_some_and(|saved| {
                        saved.enabled
                            && saved.binding == scan.binding
                            && !saved.suspended
                            && saved.item.blocked().is_none()
                            && (saved.roles.is_empty() || saved.roles.contains(&agent.role))
                            && saved
                                .conversation_id
                                .as_ref()
                                .is_none_or(|chat| *chat == agent.conversation_id)
                    })
            };
            let excluded = !self.assignments.is_empty()
                && std::iter::once(id)
                    .chain(item.parents.iter().map(String::as_str))
                    .any(|id| {
                        self.exclusions(id, scope, &scan.binding)
                            .iter()
                            .any(|rule| rule.matches(&agent.role, &agent.conversation_id))
                    });
            let status =
                if !agent.verified || item.project_scoped || self.failures.contains_key(provider) {
                    "unknown"
                } else if excluded {
                    "excluded"
                } else if item.blocked().is_some() {
                    state
                } else if item.selectable {
                    if granted(id)
                        || (provider == "claude"
                            && item.kind == "tool"
                            && item.parents.iter().any(|parent| {
                                scan.items
                                    .get(parent)
                                    .is_some_and(|i| matches!(i.kind.as_str(), "mcp" | "connector"))
                                    && granted(parent)
                            }))
                    {
                        "assigned"
                    } else if provider == "claude"
                        && matches!(item.kind.as_str(), "mcp" | "connector")
                        && self.assignments.values().any(|saved| {
                            saved.provider == provider
                                && saved.item.kind == "tool"
                                && saved.item.parents.iter().any(|parent| parent == id)
                                && scan.items.get(&saved.id).is_some_and(|child| {
                                    child.blocked().is_none()
                                        && child.parents.iter().any(|parent| parent == id)
                                })
                                && granted(&saved.id)
                        })
                    {
                        "limited"
                    } else {
                        "needs_assignment"
                    }
                } else {
                    state
                };
            effective
                .entry(status)
                .or_default()
                .push(&agent.conversation_id);
        }
        effective
    }

    // A name is only a navigation hint. It can never confer access, join a
    // runtime event, or replace a saved assignment.
    fn native_hint(&self, row: &Value) -> Option<&str> {
        let provider = row["source"].as_str()?;
        if self.failures.contains_key(provider) {
            return None;
        }
        let scan = self.scans.get(provider)?;
        let mut hints = scan.items.iter().filter(|(_, item)| {
            row["kind"] == item.kind
                && row["name"] == item.name
                && native_status(item) == "available"
        });
        let id = hints.next()?.0;
        hints.next().is_none().then_some(id)
    }

    pub(super) fn enrich(&self, view: &mut Value, project: Option<&str>) {
        let mut room = (MAX_FRAME_BYTES - 4096)
            .saturating_sub(serde_json::to_vec(view).map_or(MAX_FRAME_BYTES, |v| v.len()));
        let Some(rows) = view["items"].as_array_mut() else {
            return;
        };
        let mut live = BTreeMap::<String, Vec<&observations::IntegrationUse>>::new();
        for event in self.agents.uses.iter().filter(|e| e.live) {
            if let Some((id, _)) = &event.library {
                live.entry(id.clone()).or_default().push(event);
            } else if let Some(id) = self.native_server(event) {
                live.entry(id).or_default().push(event);
            }
            if let Some(tool) = &event.native_tool_id {
                live.entry(tool.clone()).or_default().push(event);
            }
        }
        for row in rows {
            let Some(id) = row["id"].as_str() else {
                continue;
            };
            let mut fields = if let Some(provider) = row["native"]["provider"].as_str() {
                if let Some(scan) = self.scans.get(provider)
                    && let Some(item) = scan.items.get(id)
                {
                    json!({"origin":native_origin(item,Some(scan)),
                        "effective":self.effective_native(id,provider,scan,item,project)})
                } else if let Some(rule) = self.saved_rule(project, id) {
                    json!({"origin":native_origin(&rule.item,None),"effective":{}})
                } else {
                    continue;
                }
            } else {
                let mut fields =
                    json!({"origin":file_origin(row),"effective":self.agents.assigned(row,false)});
                if let Some(id) = self.native_hint(row) {
                    fields["native_hint"] = json!(id);
                }
                fields
            };
            if let Some(events) = live.get(id) {
                for event in events {
                    if event
                        .library
                        .as_ref()
                        .is_some_and(|(_, revision)| row["revision"] != *revision)
                    {
                        continue;
                    }
                    if fields["effective"].as_object().is_some_and(|map| {
                        map.values().any(|v| contains(v, &event.conversation_id))
                    }) {
                        mark_live(&mut fields, &event.conversation_id);
                    }
                }
            }
            let bytes = fields.to_string().len();
            if bytes > room {
                if let Some(warnings) = view["warnings"].as_array_mut()
                    && room > 120
                {
                    warnings.push(json!(
                        "Some assignment details were omitted to fit this page."
                    ));
                }
                break;
            }
            room -= bytes;
            if let (Some(row), Value::Object(extra)) = (row.as_object_mut(), fields) {
                row.extend(extra);
            }
        }
    }
}

// Current or historical use never replaces the next-turn decision.
fn mark_live(row: &mut Value, id: &str) {
    if !row["live_chats"].is_array() {
        row["live_chats"] = json!([]);
    }
    if !contains(&row["live_chats"], id)
        && let Some(ids) = row["live_chats"].as_array_mut()
    {
        ids.push(json!(id));
    }
}
