//! Project only names and status from the live CLI.
//! Never export hook bodies, settings, server config, descriptions or credential references.
use super::*;
use crate::protocol::NativeCapability;

fn public(s: &str) -> bool {
    !s.trim().is_empty()
        && s.len() <= 128
        && s.chars()
            .all(|c| c.is_alphanumeric() || " ._@:-()".contains(c))
}
fn item(kind: &str, name: &str) -> NativeCapability {
    NativeCapability {
        id: format!("{kind}:{name}"),
        kind: kind.into(),
        name: name.into(),
        ..Default::default()
    }
}
fn normalized(name: &str) -> String {
    name.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect()
}
fn prefix(name: &str) -> String {
    format!("mcp__{}__", normalized(name))
}

#[derive(Default)]
pub(super) struct Native {
    entries: Vec<NativeCapability>,
    ids: HashSet<String>,
    assigned_servers: HashMap<String, HashSet<String>>,
    confirmed_tools: HashSet<String>,
    blocked_tools: HashSet<String>,
    writes: HashSet<String>,
    skills: HashSet<String>,
    pub(super) partial: bool,
}

impl Native {
    fn add(&mut self, item: NativeCapability) {
        if self.entries.len() >= NativeCapability::MAX_ITEMS || !public(&item.name) {
            self.partial = true;
        } else if self.ids.insert(item.id.clone()) {
            self.entries.push(item);
        }
    }
    pub(super) fn initialize(&mut self, r: &Value) {
        for (field, kind) in [
            ("skills", "skill"),
            ("commands", "command"),
            ("plugins", "plugin"),
        ] {
            for command in r[field].as_array().into_iter().flatten() {
                let Some(name) = command["name"]
                    .as_str()
                    .or_else(|| command.as_str())
                    .filter(|s| public(s))
                else {
                    continue;
                };
                // Claude reports user commands and skills together.
                let kind = if field == "commands" && command["builtin"] != true {
                    "skill"
                } else {
                    kind
                };
                let mut entry = item(kind, name);
                entry.installed = Some(true);
                entry.enabled = Some(true);
                entry.accessible = Some(true);
                if kind == "skill" {
                    entry.invocation = Some(format!("/{name}"));
                    entry.selectable = true;
                } else if kind == "command" {
                    // Built-ins include session reset and account/config commands.
                    // The catalog does not assert they are safe prompt expansions.
                    entry.description = "Built-in command available in Claude Code".into();
                }
                self.add(entry);
            }
        }
    }
    pub(super) fn settings(&mut self, r: &Value) {
        for (name, enabled) in r["effective"]["enabledPlugins"]
            .as_object()
            .into_iter()
            .flatten()
        {
            let mut entry = item("plugin", name);
            entry.enabled = enabled.as_bool();
            self.add(entry);
        }
    }
    pub(super) fn hooks(&mut self, r: &Value) {
        for hook in r["hooks"].as_array().into_iter().flatten() {
            if let Some(event) = hook["event"].as_str() {
                let mut entry = item("hook", event);
                entry.enabled = r["policy"]["allDisabled"]
                    .as_bool()
                    .map(|disabled| !disabled);
                entry.organization = hook["source"] == "policySettings";
                entry.description = if entry.organization {
                    "Managed hook"
                } else {
                    "Claude Code hook"
                }
                .into();
                self.add(entry);
            }
        }
    }

    pub(super) fn servers(&mut self, servers: &[Value], selections: &[String]) {
        // The CLI encodes multiple punctuation characters as an underscore.
        // Detect collisions before publishing or assigning either registration.
        let mut mapped = HashSet::new();
        let mut ambiguous = HashSet::new();
        for name in servers
            .iter()
            .filter_map(|s| s["name"].as_str())
            .filter(|s| public(s))
        {
            let key = prefix(name);
            if !mapped.insert(key.clone()) {
                ambiguous.insert(key);
            }
        }
        for server in servers {
            let Some(name) = server["name"].as_str().filter(|s| public(s)) else {
                self.partial = true;
                continue;
            };
            let prefix = prefix(name);
            if prefix == "mcp__multplx__" {
                continue;
            }
            let source = server["source"]
                .as_str()
                .or_else(|| server["scope"].as_str())
                .unwrap_or("unknown");
            let connector = matches!(source, "claudeai" | "claude.ai" | "claudeAi")
                || server["transport"] == "claudeai-proxy";
            let kind = if connector { "connector" } else { "mcp" };
            let mut entry = item(kind, name);
            entry.project_scoped = matches!(source, "local" | "project");
            entry.organization = matches!(source, "managed" | "policy");
            entry.description = match source {
                "user" => "User MCP server",
                "project" => "Project MCP server",
                "local" => "Local MCP server",
                "managed" | "policy" => "Organization-managed MCP server",
                "plugin" => "Plugin MCP server",
                _ if connector => "Claude connector",
                _ => "Claude Code MCP server",
            }
            .into();
            // An assignment to a user server cannot authorize a project replacement.
            entry.id = format!(
                "{kind}:{:x}",
                Sha256::digest(json!([source, name]).to_string())
            );
            entry.selectable = true;
            entry.installed = Some(true);
            let status = server["status"].as_str();
            entry.enabled = status.map(|s| s != "disabled");
            entry.restricted = matches!(status, Some("blocked" | "restricted"));
            entry.authenticated = match status {
                Some("connected") => Some(true),
                Some("needs-auth" | "unauthenticated") => Some(false),
                _ => None,
            };
            entry.accessible = match status {
                Some("pending") | None => None,
                Some(s) => Some(s == "connected"),
            };
            entry.partial = matches!(status, Some("pending") | None)
                || (!server["tools"].is_null() && !server["tools"].is_array());
            if ambiguous.contains(&prefix) {
                entry.restricted = true;
                entry.accessible = Some(false);
                entry.partial = true;
                self.partial = true;
            } else if !entry.restricted && entry.accessible != Some(false) {
                let parent = format!("{}:", entry.id);
                // The initial server snapshot can precede its tools/list.
                // Carry accepted tool names forward for the same source only.
                let tools: HashSet<_> = selections
                    .iter()
                    .filter_map(|id| id.strip_prefix(&parent))
                    .map(str::to_owned)
                    .collect();
                let server_wide = selections.contains(&entry.id);
                if server_wide || !tools.is_empty() {
                    // Only an exact assignment on a connected registration
                    // of known origin can settle the local check. Selecting
                    // its parent as well does not erase that assignment.
                    let known = status == Some("connected")
                        && !entry.partial
                        && matches!(
                            source,
                            "user" | "plugin" | "claudeai" | "claude.ai" | "claudeAi"
                        );
                    let mut seen = HashSet::new();
                    for item in server["tools"].as_array().into_iter().flatten() {
                        let Some(tool) = item["name"].as_str().filter(|name| public(name)) else {
                            continue;
                        };
                        let key = format!("{prefix}{tool}");
                        if crate::providers::policy::McpPolicy::reports_write(item) {
                            self.writes.insert(key.clone());
                        }
                        if !seen.insert(tool)
                            || item.get("enabled").is_some_and(|v| v != true)
                            || item.get("restricted").is_some_and(|v| v != false)
                        {
                            self.blocked_tools.insert(key);
                        } else if known && tools.contains(tool) {
                            self.confirmed_tools.insert(key);
                        }
                    }
                    self.assigned_servers
                        .insert(prefix, if server_wide { HashSet::new() } else { tools });
                }
            }
            self.add(entry.clone());
            let items = server["tools"]
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or_default();
            let mut seen = HashSet::new();
            let duplicates: HashSet<_> = items
                .iter()
                .filter_map(|item| item["name"].as_str())
                .filter(|name| !seen.insert(*name))
                .collect();
            for metadata in items {
                if let Some(tool) = metadata["name"].as_str().filter(|s| public(s)) {
                    let title = format!("{name}: {tool}");
                    let mut child = item("tool", if public(&title) { &title } else { tool });
                    child.id = format!("{}:{tool}", entry.id);
                    child.selectable = true;
                    child.parents.push(entry.id.clone());
                    child.installed = Some(true);
                    child.enabled = if metadata.get("enabled").is_some_and(|v| v != true) {
                        Some(false)
                    } else {
                        entry.enabled
                    };
                    child.organization = entry.organization;
                    child.project_scoped = entry.project_scoped;
                    child.partial = entry.partial
                        || duplicates.contains(tool)
                        || ["enabled", "restricted"]
                            .iter()
                            .any(|&key| metadata.get(key).is_some_and(|v| !v.is_boolean()));
                    child.authenticated = entry.authenticated;
                    child.restricted = entry.restricted
                        || duplicates.contains(tool)
                        || metadata.get("restricted").is_some_and(|v| v != false);
                    child.accessible = if child.restricted || child.enabled == Some(false) {
                        Some(false)
                    } else {
                        entry.accessible
                    };
                    child.description = "Claude Code server tool".into();
                    self.add(child);
                } else {
                    self.partial = true;
                }
            }
        }
    }

    pub(super) fn preview(&self, out: &mut Vec<Output>) {
        if !self.entries.is_empty() {
            out.push(event(Event::NativePreview(self.entries.clone())));
        }
    }

    pub(super) fn finish(mut self) -> Vec<NativeCapability> {
        if self.partial && self.entries.len() == NativeCapability::MAX_ITEMS {
            self.entries[NativeCapability::MAX_ITEMS - 1].partial = true;
        } else if self.partial {
            self.entries.push(NativeCapability {
                partial: true,
                ..Default::default()
            });
        }
        self.entries
    }

    pub(super) fn select_skills(&mut self, selections: &[String]) {
        self.skills.extend(
            self.entries
                .iter()
                .filter(|e| e.kind == "skill" && selections.contains(&e.id))
                .map(|e| e.name.clone()),
        );
    }

    // Only the host can attest that a turn came directly from the composer.
    // Preserve literal text for routed prompts, quoted examples and attachments.
    pub(super) fn invocation(&self, content: &Value) -> bool {
        content
            .as_str()
            .and_then(|s| s.strip_prefix('/'))
            .and_then(|s| s.split(char::is_whitespace).next())
            .is_some_and(|name| self.skills.contains(name))
    }

    pub(super) fn integration(&self, name: &str) -> Option<Integration> {
        let (server, tool) = name.rsplit_once("__")?;
        let key = format!("{server}__");
        if !self.assigned_servers.contains_key(&key) {
            return None;
        }
        let mut entries = self.entries.iter().filter(|entry| {
            matches!(entry.kind.as_str(), "mcp" | "connector") && prefix(&entry.name) == key
        });
        let entry = entries.next()?;
        if entries.next().is_some() {
            return None;
        }
        let mut result = Integration::new(&entry.name, tool, crate::tools::digest(&entry.id))?;
        result.native = Some(entry.id.clone());
        result.native_tool = Some(format!("{}:{tool}", entry.id));
        result.connector = (entry.kind == "connector").then(|| entry.name.clone());
        result.organization = entry.organization;
        Some(result)
    }

    pub(super) fn reports_write(&self, name: &str) -> bool {
        self.writes.contains(name)
    }

    pub(super) fn confirmed_tool(&self, name: &str) -> bool {
        self.confirmed_tools.contains(name) && !self.blocked_tools.contains(name)
    }

    pub(super) fn authorized(&self, name: &str, input: &Value) -> bool {
        if name == "Skill" {
            return input["skill"]
                .as_str()
                .is_some_and(|s| self.skills.contains(s));
        }
        if self.blocked_tools.contains(name) {
            return false;
        }
        // Check the full server segment, including the trailing delimiter.
        name.rsplit_once("__").is_some_and(|(server, tool)| {
            !tool.is_empty()
                && self
                    .assigned_servers
                    .get(&format!("{server}__"))
                    .is_some_and(|allowed| allowed.is_empty() || allowed.contains(tool))
        })
    }
}

#[test]
fn observations_require_unique_assigned_claude_registration() {
    let server = json!({"name":"A.B","source":"managed","status":"connected"});
    let id = format!(
        "mcp:{:x}",
        Sha256::digest(json!(["managed", "A.B"]).to_string())
    );
    let mut runtime = Native::default();
    runtime.servers(std::slice::from_ref(&server), std::slice::from_ref(&id));
    let source = runtime.integration("mcp__A_B__find").unwrap();
    assert_eq!(source.native.as_ref(), Some(&id));
    assert_eq!(source.server, "A.B");
    assert!(source.organization);
    assert!(runtime.integration("mcp__multplx__find").is_none());
    assert!(runtime.integration("mcp__A__find").is_none());
    let mut ambiguous = Native::default();
    ambiguous.servers(
        &[
            server,
            json!({"name":"A_B","source":"user","status":"connected"}),
        ],
        &[id],
    );
    assert!(ambiguous.integration("mcp__A_B__find").is_none());
}

#[test]
fn ambiguous_prefix_denies_both_server_and_tool_projections() {
    let mut native = Native::default();
    let id = format!(
        "mcp:{:x}:find",
        Sha256::digest(json!(["user", "A.B"]).to_string())
    );
    native.servers(&["A.B","A_B"].map(|name|json!({"name":name,"source":"user","status":"connected","tools":[{"name":"find"}]})),&[id]);
    assert!(!native.confirmed_tool("mcp__A_B__find"));
    assert!(!native.authorized("mcp__A_B__find", &Value::Null));
    assert_eq!(native.entries.len(), 4);
    assert!(
        native
            .entries
            .iter()
            .all(|i| i.restricted && i.accessible == Some(false))
    );
}

#[test]
fn exact_assignment_survives_parent_selection_but_never_overrides_restrictions() {
    let server = json!({"name":"Remote","source":"user","status":"connected","tools":[
        {"name":"lookup"},{"name":"other"},{"name":"blocked","restricted":true},
        {"name":"disabled","enabled":false},{"name":"malformed","enabled":"yes"},
        {"name":"duplicate"},{"name":"duplicate"}]});
    let id = format!(
        "mcp:{:x}",
        Sha256::digest(json!(["user", "Remote"]).to_string())
    );
    let mut runtime = Native::default();
    runtime.servers(
        &[server],
        &[
            id.clone(),
            format!("{id}:lookup"),
            format!("{id}:disabled"),
            format!("{id}:blocked"),
            format!("{id}:malformed"),
            format!("{id}:duplicate"),
        ],
    );
    assert!(runtime.confirmed_tool("mcp__Remote__lookup"));
    assert!(runtime.authorized("mcp__Remote__other", &Value::Null));
    assert!(!runtime.confirmed_tool("mcp__Remote__other"));
    for tool in ["disabled", "blocked", "malformed", "duplicate"] {
        let name = format!("mcp__Remote__{tool}");
        assert!(!runtime.confirmed_tool(&name));
        assert!(!runtime.authorized(&name, &Value::Null));
    }
}
