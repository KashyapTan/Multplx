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

struct Assignment {
    name: String,
    source: String,
    tools: HashSet<String>,
}

#[derive(Default)]
pub(super) struct Native {
    entries: Vec<NativeCapability>,
    ids: HashSet<String>,
    assigned_servers: HashMap<String, Assignment>,
    prefixes: HashSet<String>,
    boundaries: HashMap<String, usize>,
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
        let mut unavailable = HashSet::new();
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
                    if command.get("enabled").is_some_and(|v| v != true)
                        || command.get("restricted").is_some_and(|v| v != false)
                        || command.get("accessible").is_some_and(|v| v != true)
                    {
                        unavailable.insert(name);
                    }
                    entry.invocation = Some(format!("/{name}"));
                    entry.selectable = true;
                } else if kind == "command" {
                    unavailable.insert(name);
                    // Built-ins include session reset and account/config commands.
                    // The catalog does not assert they are safe prompt expansions.
                    entry.description = "Built-in command available in Claude Code".into();
                }
                self.add(entry);
            }
        }
        // Skills and commands can report the same name. A restriction or
        // built-in command must take precedence over an earlier entry.
        for entry in &mut self.entries {
            if entry.kind == "skill" && unavailable.contains(entry.name.as_str()) {
                entry.restricted = true;
                entry.accessible = Some(false);
                entry.selectable = false;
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
        let Some(hooks) = r["hooks"].as_array() else {
            return;
        };
        let enabled = callback::hooks_enabled(r);
        for hook in callback::hook_rows(hooks) {
            if let Some(event) = hook["event"].as_str() {
                let mut entry = item("hook", event);
                entry.enabled = enabled;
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
        let mut duplicate_names = HashSet::new();
        for server in servers {
            let Some(name) = server["name"]
                .as_str()
                .filter(|name| name.chars().count() <= 256)
            else {
                continue;
            };
            let key = prefix(name);
            if !mapped.insert(key.clone()) {
                ambiguous.insert(key.clone());
            }
            // A delimiter in a tool can also make two different registrations
            // produce the same wire identity. Include unselected sources here.
            for item in server["tools"].as_array().into_iter().flatten() {
                if let Some(tool) = item["name"].as_str().filter(|tool| tool.len() <= 256) {
                    let wire = format!("{key}{tool}");
                    if self.boundaries.insert(wire.clone(), key.len()).is_some() {
                        duplicate_names.insert(wire);
                    }
                }
            }
        }
        self.prefixes = mapped;
        self.blocked_tools.extend(duplicate_names.iter().cloned());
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
            entry.restricted = matches!(status, Some("blocked" | "restricted"))
                || server.get("enabled").is_some_and(|v| v != true)
                || server.get("restricted").is_some_and(|v| v != false);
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
            if entry.restricted {
                entry.accessible = Some(false);
            }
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
                    // The current connection must attest to the individual
                    // tool even for a grant covering the whole server.
                    let known = status == Some("connected")
                        && !entry.partial
                        && matches!(
                            source,
                            "user"
                                | "plugin"
                                | "local"
                                | "project"
                                | "managed"
                                | "policy"
                                | "claudeai"
                                | "claude.ai"
                                | "claudeAi"
                        );
                    for item in server["tools"].as_array().into_iter().flatten() {
                        let Some(tool) = item["name"].as_str().filter(|name| public(name)) else {
                            continue;
                        };
                        let key = format!("{prefix}{tool}");
                        if crate::providers::policy::McpPolicy::reports_write(item) {
                            self.writes.insert(key.clone());
                        }
                        if item.get("enabled").is_some_and(|v| v != true)
                            || item.get("restricted").is_some_and(|v| v != false)
                        {
                            self.blocked_tools.insert(key);
                        } else if known && (server_wide || tools.contains(tool)) {
                            self.confirmed_tools.insert(key);
                        }
                    }
                    self.assigned_servers.insert(
                        prefix.clone(),
                        Assignment {
                            name: name.into(),
                            source: source.into(),
                            tools: if server_wide { HashSet::new() } else { tools },
                        },
                    );
                }
            }
            self.add(entry.clone());
            let items = server["tools"]
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or_default();
            for metadata in items {
                if let Some(tool) = metadata["name"].as_str().filter(|s| public(s)) {
                    let collision = duplicate_names.contains(&format!("{prefix}{tool}"));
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
                        || collision
                        || ["enabled", "restricted"]
                            .iter()
                            .any(|&key| metadata.get(key).is_some_and(|v| !v.is_boolean()));
                    child.authenticated = entry.authenticated;
                    child.restricted = entry.restricted
                        || collision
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
                .filter(|e| e.kind == "skill" && e.selectable && selections.contains(&e.id))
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

    // The turn's later system/init can revoke an earlier discovery. Absent
    // fields add no authority. Never promote a new server or tool here.
    pub(super) fn recheck(&mut self, servers: &[Value]) -> Result<(), Error> {
        let mut seen = HashSet::new();
        let mut wires = HashSet::new();
        for server in servers {
            let name = server["name"].as_str().ok_or(Error::Policy)?;
            if name.chars().count() > 256 {
                continue;
            }
            let key = prefix(name);
            self.prefixes.insert(key.clone());
            let unavailable = |item: &Value| {
                item.get("enabled").is_some_and(|v| v != true)
                    || item.get("restricted").is_some_and(|v| v != false)
            };
            let changed = self.assigned_servers.get(&key).is_some_and(|assigned| {
                assigned.name != name
                    || server
                        .get("source")
                        .or_else(|| server.get("scope"))
                        .is_some_and(|value| value != assigned.source.as_str())
            });
            if unavailable(server)
                || changed
                || !seen.insert(key.clone())
                || server
                    .get("status")
                    .is_some_and(|status| status != "connected")
            {
                if name == "multplx" {
                    return Err(Error::Policy);
                }
                self.assigned_servers.remove(&key);
            }
            for item in server["tools"].as_array().into_iter().flatten() {
                let Some(tool) = item["name"].as_str().filter(|s| s.len() <= 256) else {
                    continue;
                };
                let wire = format!("{key}{tool}");
                if crate::providers::policy::McpPolicy::reports_write(item) {
                    self.writes.insert(wire.clone());
                }
                if unavailable(item)
                    || !wires.insert(wire.clone())
                    || self
                        .boundaries
                        .get(&wire)
                        .is_some_and(|len| *len != key.len())
                {
                    if name == "multplx" {
                        return Err(Error::Policy);
                    }
                    self.blocked_tools.insert(wire);
                }
            }
        }
        Ok(())
    }

    // The delimiter is legal inside server and tool names. Retain the
    // boundary from the authenticated inventory rather than guessing it.
    pub(super) fn registration<'a>(&self, name: &'a str) -> Option<(&'a str, &'a str)> {
        if self.blocked_tools.contains(name) {
            return None;
        }
        let boundary = if let Some(index) = self.boundaries.get(name) {
            *index
        } else {
            // A listing can still be pending. An unreported name must map
            // to one registration and can only proceed with manual review.
            let mut candidates = self
                .prefixes
                .iter()
                .filter(|key| name.starts_with(key.as_str()));
            let key = candidates.next()?;
            if candidates.next().is_some() {
                return None;
            }
            key.len()
        };
        let (key, tool) = name.split_at(boundary);
        let allowed = &self.assigned_servers.get(key)?.tools;
        (!tool.is_empty() && (allowed.is_empty() || allowed.contains(tool))).then_some((key, tool))
    }

    pub(super) fn integration(&self, name: &str) -> Option<Integration> {
        let (key, tool) = self.registration(name)?;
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

    pub(super) fn provenance(&self, name: &str) -> Option<(&str, &str)> {
        let (key, _) = self.registration(name)?;
        let assigned = self.assigned_servers.get(key)?;
        Some((&assigned.name, &assigned.source))
    }

    pub(super) fn confirmed_tool(&self, name: &str) -> bool {
        self.confirmed_tools.contains(name) && self.registration(name).is_some()
    }

    pub(super) fn authorized(&self, name: &str, input: &Value) -> bool {
        if name == "Skill" {
            return input["skill"]
                .as_str()
                .is_some_and(|s| self.skills.contains(s));
        }
        self.registration(name).is_some()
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
    runtime
        .recheck(&[json!({"name":"A_B","source":"managed","status":"connected"})])
        .unwrap();
    assert!(!runtime.authorized("mcp__A_B__find", &Value::Null));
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
    assert!(runtime.confirmed_tool("mcp__Remote__other"));
    assert!(!runtime.confirmed_tool("mcp__Remote__unlisted"));
    for tool in ["disabled", "blocked", "malformed", "duplicate"] {
        let name = format!("mcp__Remote__{tool}");
        assert!(!runtime.confirmed_tool(&name));
        assert!(!runtime.authorized(&name, &Value::Null));
    }
}

#[test]
fn native_tool_identity_must_be_unique_across_server_boundaries() {
    let mut native = Native::default();
    let id = format!(
        "mcp:{:x}",
        Sha256::digest(json!(["user", "A__B"]).to_string())
    );
    native.servers(&[
        json!({"name":"A","source":"project","status":"connected","tools":[{"name":"B__find"}]}),
        json!({"name":"A__B","source":"user","status":"connected","tools":[{"name":"find"},{"name":"other"}]}),
    ], &[id]);
    assert!(!native.confirmed_tool("mcp__A__B__find"));
    assert!(!native.authorized("mcp__A__B__find", &Value::Null));
    assert!(native.confirmed_tool("mcp__A__B__other"));
}

#[test]
fn skill_assignment_never_overrides_disabled_or_builtin_entries() {
    let mut native = Native::default();
    native.initialize(&json!({
        "skills":["read-docs","reset","restricted",{"name":"disabled","enabled":false}],
        "commands":[{"name":"reset","builtin":true},{"name":"restricted","restricted":true}]
    }));
    let names = ["read-docs", "reset", "restricted", "disabled"];
    native.select_skills(&names.map(|name| format!("skill:{name}")));
    for name in names {
        let allowed = name == "read-docs";
        assert_eq!(native.authorized("Skill", &json!({"skill":name})), allowed);
        assert_eq!(native.invocation(&json!(format!("/{name}"))), allowed);
    }
}

#[test]
fn embedded_delimiters_use_inventory_identity_for_both_grants_and_observations() {
    let mut native = Native::default();
    let id = format!("mcp:{:x}", Sha256::digest(json!(["user", "A"]).to_string()));
    let wire = "mcp__A__B__find";
    native.servers(&[
        json!({"name":"A","source":"user","status":"connected","tools":[{"name":"B__find"}]}),
        json!({"name":"A__B","source":"project","status":"connected","tools":[{"name":"other"}]}),
    ], &[format!("{id}:B__find")]);
    for _ in 0..2 {
        native.recheck(&[json!({"name":"A"})]).unwrap();
        assert!(native.authorized(wire, &Value::Null));
        assert!(native.confirmed_tool(wire));
        let observation = native.integration(wire).unwrap();
        assert_eq!(observation.server, "A");
        assert_eq!(observation.tool, "B__find");
        assert_eq!(observation.native_tool, Some(format!("{id}:B__find")));
        assert!(!native.authorized("mcp__A__B__other", &Value::Null));
    }
    native
        .recheck(&[json!({"name":"A__B","tools":[{"name":"find"}]})])
        .unwrap();
    assert!(!native.authorized(wire, &Value::Null));
    assert!(native.integration(wire).is_none());
}

#[test]
fn hook_inventory_preserves_managed_provenance_and_only_proven_disabled_state() {
    let mut listing = json!({"policy":{"allDisabled":true,"policyHookCount":0},
        "safeMode":{"managedHooksStillApply":false},
        "hooks":[{"event":"PermissionRequest","source":"userSettings"}]});
    let mut personal = Native::default();
    personal.hooks(&listing);
    assert_eq!(personal.entries[0].enabled, Some(false));
    listing["hooks"]
        .as_array_mut()
        .unwrap()
        .push(json!({"event":"PermissionRequest","source":"policySettings"}));
    listing["policy"]["policyHookCount"] = json!(1);
    listing["safeMode"]["managedHooksStillApply"] = json!(true);
    let mut mixed = Native::default();
    mixed.hooks(&listing);
    assert_eq!(mixed.entries.len(), 1);
    assert!(mixed.entries[0].organization);
    assert_ne!(mixed.entries[0].enabled, Some(false));
}
