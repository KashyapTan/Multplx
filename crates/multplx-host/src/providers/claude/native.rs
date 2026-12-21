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
    assigned_servers: HashMap<String, HashSet<String>>,
    skills: HashSet<String>,
    pub(super) partial: bool,
}

impl Native {
    fn add(&mut self, item: NativeCapability) {
        if self.entries.len() >= 1024 || !public(&item.name) {
            self.partial = true;
        } else if !self.entries.iter().any(|n| n.id == item.id) {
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
                entry.description = if hook["source"] == "policySettings" {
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
        let mut mapped = HashSet::new();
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
            entry.partial = status == Some("pending");
            if !mapped.insert(prefix.clone()) {
                self.assigned_servers.remove(&prefix);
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
                if selections.contains(&entry.id) {
                    self.assigned_servers.insert(prefix, HashSet::new());
                } else if !tools.is_empty() {
                    self.assigned_servers.insert(prefix, tools);
                }
            }
            for tool in server["tools"].as_array().into_iter().flatten() {
                if let Some(tool) = tool["name"].as_str().filter(|s| public(s)) {
                    let mut child = item("tool", &format!("{name}: {tool}"));
                    child.id = format!("{}:{tool}", entry.id);
                    child.selectable = true;
                    child.enabled = entry.enabled;
                    child.authenticated = entry.authenticated;
                    child.restricted = entry.restricted;
                    child.accessible = entry.accessible;
                    child.description = "Available through the Claude Code server".into();
                    self.add(child);
                }
            }
            self.add(entry);
        }
    }

    pub(super) fn finish(mut self) -> Vec<NativeCapability> {
        if self.partial {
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

    pub(super) fn authorized(&self, name: &str, input: &Value) -> bool {
        if name == "Skill" {
            return input["skill"]
                .as_str()
                .is_some_and(|s| self.skills.contains(s));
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
