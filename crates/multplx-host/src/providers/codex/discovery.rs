//! Optional, account-bound discovery. Never serialize a provider object or
//! promote an inventory observation to a Multplx permission.
use super::*;
use std::time::{Duration, Instant};

#[cfg(test)]
mod tests;
use crate::protocol::NativeCapability as Capability;

const LIMIT: usize = Capability::MAX_ITEMS;
// Leave room for installed apps, MCP tools and skills discovered after a
// saturated directory. Only the highest-priority LIMIT records are emitted.
const ACTIVE_RESERVE: usize = 8192;
const APP_PAGE: usize = 6000;
const SERVER_PAGE: usize = 20;
const MAX_PAGES: usize = 256;
const INSTALLED_IDLE: Duration = Duration::from_secs(12);
const FULL_IDLE: Duration = Duration::from_secs(65);
// Leave room within the guarded process deadline to validate and close.
const TOTAL: Duration = Duration::from_secs(80);

// Restrict overrides to a single provider key. Never permit wildcards,
// provider-wide defaults, secrets or arbitrary configuration fragments.
pub(super) fn exclusion(key: &str) -> Option<(&'static str, &str)> {
    let (kind, id) = key.split_once(':')?;
    if id.is_empty()
        || id.len() > 160
        || id == "_default"
        || crate::settings::sensitive(id)
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'@' | b'.' | b'-' | b'_'))
    {
        return None;
    }
    match kind {
        "app" => Some(("apps", id)),
        "mcp" => Some(("mcp_servers", id)),
        "plugin" if id.contains('@') => Some(("plugins", id)),
        _ => None,
    }
}

#[derive(Default)]
pub(super) struct Inventory {
    rows: BTreeMap<String, Capability>,
    configured: BTreeSet<String>,
    // Keep saved keys stable, but never combine permissions from two
    // different sources under a shared server name or legacy digest.
    sources: BTreeMap<String, [u8; 32]>,
    ambiguous: BTreeSet<String>,
    unpublished: Vec<String>,
    cursors: BTreeMap<&'static str, BTreeSet<String>>,
    pub(super) partial: bool,
    pub(super) opened: Option<Instant>,
    pub(super) deadlines: BTreeMap<u64, Instant>,
    pub(super) expired: BTreeMap<u64, Rpc>,
    missing: BTreeSet<&'static str>,
}

fn name(v: &Value) -> Option<&str> {
    public_name(v.as_str()?)
}

fn public_name(value: &str) -> Option<&str> {
    Some(value).filter(|s| {
        !s.trim().is_empty()
            && s.len() <= 160
            && !crate::settings::sensitive(s)
            && s.chars()
                .all(|c| c.is_alphanumeric() || " -_.@()+&".contains(c))
    })
}

// Names in the catalog are display metadata. Plain $mentions have a
// narrower grammar in Codex skills/src/mentions.rs, including plugin:skill.
// Never synthesize a command from just the prefix of a display name.
fn skill_name(v: &Value) -> Option<&str> {
    v.as_str().filter(|s| {
        !s.trim().is_empty()
            && s.len() <= 256
            && !s.contains(['/', '\\'])
            && !s.contains(char::is_control)
            && !crate::settings::sensitive(s)
    })
}

pub(super) fn skill_mention(v: &Value) -> Option<&str> {
    skill_name(v).filter(|s| {
        s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b':'))
            && !matches!(
                s.to_ascii_uppercase().as_str(),
                "PATH"
                    | "HOME"
                    | "USER"
                    | "SHELL"
                    | "PWD"
                    | "TMPDIR"
                    | "TEMP"
                    | "TMP"
                    | "LANG"
                    | "TERM"
                    | "XDG_CONFIG_HOME"
            )
    })
}

fn parent(kind: &str, id: &Value) -> Option<String> {
    let candidate = format!("{kind}:{}", id.as_str()?);
    exclusion(&candidate)?;
    Some(candidate)
}

fn rows(v: &Value) -> Result<&[Value]> {
    v.as_array().map(Vec::as_slice).ok_or(Error::Protocol)
}

impl Inventory {
    pub(super) fn configured(&mut self, v: &Value) {
        if let Some(servers) = v["mcp_servers"].as_object() {
            for (id, config) in servers {
                let Some(title) = public_name(id) else {
                    self.partial = true;
                    continue;
                };
                let Some(entry) = self.add("mcp", id, title, "Configured in Codex", true) else {
                    continue;
                };
                // A configuration is useful while the status request is in
                // flight, but cannot attest connectivity or authentication.
                entry.enabled = config["enabled"].as_bool();
                entry.installed = Some(true);
                entry.partial = true;
                self.configured.insert(title.to_owned());
            }
        }
    }

    fn add(
        &mut self,
        kind: &str,
        id: &str,
        title: &str,
        description: &str,
        active: bool,
    ) -> Option<&mut Capability> {
        if crate::settings::sensitive(id) || id.contains("://") {
            self.partial = true;
            return None;
        }
        let id = format!("{kind}:{id}");
        let ceiling = if active {
            LIMIT + ACTIVE_RESERVE
        } else {
            LIMIT
        };
        if self.rows.len() >= ceiling && !self.rows.contains_key(&id) {
            self.partial = true;
            return None;
        }
        Some(self.rows.entry(id.clone()).or_insert_with(|| {
            // The host only stages labels. Repeated app pushes and later
            // updates to the same ID must not exhaust its preview budget.
            self.unpublished.push(id.clone());
            Capability {
                id,
                kind: kind.into(),
                name: title.into(),
                description: description.into(),
                ..Default::default()
            }
        }))
    }

    pub(super) fn apps(&mut self, data: &Value, installed: bool) {
        let Ok(items) = rows(data) else {
            self.partial = true;
            return;
        };
        for app in items {
            let Ok(id) = key(&app["id"]) else {
                self.partial = true;
                continue;
            };
            let Some(title) = name(&app["name"])
                .or_else(|| name(&app["runtimeName"]))
                .or_else(|| name(&app["id"]))
            else {
                self.partial = true;
                continue;
            };
            let active = installed || app["isInstalled"] == true || app["isAccessible"] == true;
            let Some(row) = self.add("app", &id, title, "Codex app", active) else {
                continue;
            };
            row.excludable = exclusion(&row.id).is_some();
            if installed {
                row.installed = Some(true);
                row.enabled = app["enabled"].as_bool().or(row.enabled);
                row.accessible = app["callable"].as_bool().or(row.accessible);
            } else {
                row.name = title.into();
                // app/installed carries the account-bound callable state. A
                // late directory notification must not overwrite that answer.
                if row.installed == Some(true) {
                    row.enabled = row.enabled.or_else(|| app["isEnabled"].as_bool());
                    row.accessible = row.accessible.or_else(|| app["isAccessible"].as_bool());
                } else {
                    row.installed = app["isInstalled"].as_bool().or(row.installed);
                    row.enabled = app["isEnabled"].as_bool();
                    row.accessible = app["isAccessible"].as_bool();
                }
                row.authenticated = app["isAuthenticated"].as_bool();
            }
        }
    }

    pub(super) fn plugins(&mut self, v: &Value) -> Result<()> {
        self.partial |= v["marketplaceLoadErrors"]
            .as_array()
            .is_some_and(|a| !a.is_empty());
        for market in rows(&v["marketplaces"])? {
            let Ok(plugins) = rows(&market["plugins"]) else {
                self.partial = true;
                continue;
            };
            for p in plugins {
                let (Ok(id), Some(title)) = (
                    key(&p["id"]),
                    name(&p["interface"]["displayName"]).or_else(|| name(&p["name"])),
                ) else {
                    self.partial = true;
                    continue;
                };
                let active = p["installed"] == true || p["enabled"] == true;
                let Some(row) = self.add("plugin", &id, title, "Codex plugin", active) else {
                    continue;
                };
                row.excludable = exclusion(&row.id).is_some();
                row.installed = p["installed"].as_bool();
                row.enabled = p["enabled"].as_bool();
                row.restricted = p["availability"] == "DISABLED_BY_ADMIN"
                    || p["disabledReason"] == "disabled_by_admin";
                if row.restricted || !p["disabledReason"].is_null() {
                    row.accessible = Some(false);
                }
            }
        }
        Ok(())
    }

    pub(super) fn servers(&mut self, v: &Value) -> Result<()> {
        for server in rows(&v["data"])? {
            let Some(title) = name(&server["name"]) else {
                self.partial = true;
                continue;
            };
            let id = format!(
                "{:x}",
                Sha256::digest(
                    json!([server["environmentId"], server["pluginId"], title]).to_string()
                )
            );
            let configurable = self.configured.contains(title)
                && server["pluginId"].is_null()
                && server["environmentId"].is_null();
            let Some(row) = self.add(
                "mcp",
                if configurable { title } else { &id },
                title,
                "Codex MCP server",
                true,
            ) else {
                break;
            };
            row.project_scoped = matches!(server["source"].as_str(), Some("project" | "repo"));
            row.organization = matches!(
                server["source"].as_str(),
                Some("managed" | "policy" | "organization")
            );
            row.description = if row.organization {
                "Organization-managed MCP server"
            } else if !server["pluginId"].is_null() {
                "Codex plugin MCP server"
            } else {
                "Codex MCP server"
            }
            .into();
            row.excludable = configurable && exclusion(&row.id).is_some();
            row.parents = [
                parent("plugin", &server["pluginId"]),
                parent("app", &server["connectorId"]),
            ]
            .into_iter()
            .flatten()
            .collect();
            row.installed = Some(true);
            row.enabled = server["runtimeStatus"].as_str().map(|s| s != "disabled");
            row.authenticated = match server["authStatus"].as_str() {
                // The runtime may reject a cached OAuth grant or bearer token.
                _ if server["runtimeStatus"] == "authenticationRequired" => Some(false),
                Some("oAuth" | "bearerToken") => Some(true),
                Some("notLoggedIn") => Some(false),
                _ => None,
            };
            row.restricted = matches!(
                server["runtimeStatus"].as_str(),
                Some("blocked" | "restricted")
            );
            row.partial = !server["toolsError"].is_null()
                || (!server["tools"].is_null() && !server["tools"].is_object());
            row.accessible = match server["runtimeStatus"].as_str() {
                _ if row.partial || row.restricted || row.authenticated == Some(false) => {
                    Some(false)
                }
                Some("connected") => Some(true),
                Some("failed" | "disabled" | "cancelled") => Some(false),
                _ => None,
            };
            let server_row = row.clone();
            let source: [u8; 32] =
                Sha256::digest(json!([id, server["connectorId"], server["source"]]).to_string())
                    .into();
            let previous = self.sources.entry(server_row.id.clone()).or_insert(source);
            if *previous != source {
                self.ambiguous.insert(server_row.id.clone());
            }
            if let Some(tools) = server["tools"].as_object() {
                for (tool, info) in tools {
                    if name(&info["name"]) != Some(tool.as_str()) {
                        self.partial = true;
                        continue;
                    }
                    let Some(entry) = self.add(
                        "tool",
                        &format!("{id}:{tool}"),
                        tool,
                        &format!("Codex MCP - {title}"),
                        true,
                    ) else {
                        break;
                    };
                    entry.parents = server_row.parents.clone();
                    entry.parents.push(server_row.id.clone());
                    let meta = &info["_meta"];
                    if let Some(app) = [
                        &info["connectorId"],
                        &meta["connectorId"],
                        &meta["connector_id"],
                        &meta["openai/connectorId"],
                    ]
                    .into_iter()
                    .find_map(|id| parent("app", id))
                        && !entry.parents.contains(&app)
                    {
                        entry.parents.push(app);
                    }
                    entry.project_scoped = server_row.project_scoped;
                    entry.organization = server_row.organization;
                    entry.restricted = server_row.restricted;
                    entry.installed = server_row.installed;
                    entry.enabled = server_row.enabled;
                    entry.authenticated = server_row.authenticated;
                    entry.accessible = server_row.accessible;
                    entry.partial = server_row.partial;
                }
            }
        }
        Ok(())
    }

    pub(super) fn skills(&mut self, v: &Value, cwd: &std::path::Path) -> Result<()> {
        for entry in rows(&v["data"])? {
            if entry["cwd"] != json!(cwd) {
                self.partial = true;
                continue;
            }
            self.partial |= entry["errors"].as_array().is_some_and(|a| !a.is_empty());
            let Ok(skills) = rows(&entry["skills"]) else {
                self.partial = true;
                continue;
            };
            for skill in skills {
                let Some(title) = skill_name(&skill["name"]) else {
                    self.partial = true;
                    continue;
                };
                let scope = match skill["scope"].as_str() {
                    Some("repo") => "Project",
                    Some("admin") => "Managed",
                    Some("system") => "System",
                    Some("user") => "User",
                    _ => "Native",
                };
                let id = format!(
                    "{:x}",
                    Sha256::digest(
                        json!([title, scope, skill["path"], skill["pluginId"]]).to_string()
                    )
                );
                let Some(row) =
                    self.add("skill", &id, title, &format!("{scope} Codex skill"), true)
                else {
                    break;
                };
                row.parents = parent("plugin", &skill["pluginId"]).into_iter().collect();
                row.installed = Some(true);
                row.organization = scope == "Managed";
                row.project_scoped = scope == "Project";
                row.enabled = skill["enabled"].as_bool();
                row.accessible = row.enabled;
                if row.enabled == Some(true) && skill_mention(&skill["name"]).is_some() {
                    row.invocation = Some(format!("${title}"));
                }
            }
        }
        Ok(())
    }

    pub(super) fn preview(&mut self, out: &mut Vec<Output>) {
        let changed = std::mem::take(&mut self.unpublished);
        if !changed.is_empty() {
            let rows = changed
                .into_iter()
                .take(LIMIT)
                .filter_map(|key| self.rows.get(&key).cloned())
                .collect();
            out.push(event(Event::NativePreview(rows)));
        }
    }

    fn finish(&mut self) -> Output {
        let mut records: Vec<_> = std::mem::take(&mut self.rows).into_values().collect();
        // The conflicting page can arrive after all of an earlier source's
        // tools. Resolve the whole relationship once, including those tools.
        if !self.ambiguous.is_empty() {
            for row in &mut records {
                if self.ambiguous.contains(&row.id)
                    || row
                        .parents
                        .iter()
                        .any(|parent| self.ambiguous.contains(parent))
                {
                    row.partial = true;
                    row.restricted = true;
                    row.excludable = false;
                    row.accessible = Some(false);
                    row.enabled = None;
                    row.authenticated = None;
                    row.organization = false;
                    row.project_scoped = false;
                    row.parents.retain(|parent| self.ambiguous.contains(parent));
                    row.description =
                        "Multiple Codex sources returned the same server. Review them in Codex."
                            .into();
                }
            }
        }
        records.sort_by_key(|row| {
            let installed = row.installed == Some(true);
            let available = row.accessible == Some(true);
            (
                !installed && !available,
                !installed,
                row.enabled == Some(false),
            )
        });
        for row in &mut records {
            if row.kind == "mcp" && row.partial && row.accessible.is_none() {
                row.accessible = Some(false);
            }
        }
        if !self.missing.is_empty() {
            records.truncate(LIMIT - self.missing.len());
            records.extend(self.missing.iter().map(|&category| Capability {
                kind: "partial".into(),
                id: category.into(),
                partial: true,
                ..Default::default()
            }));
        }
        if records.len() > LIMIT {
            self.partial = true;
            records.truncate(LIMIT);
        }
        if self.partial && !records.iter().any(|row| row.partial) {
            if records.len() == LIMIT {
                records[LIMIT - 1].partial = true;
            } else {
                records.push(Capability {
                    partial: true,
                    ..Default::default()
                });
            }
        }
        event(Event::NativeInventory(records))
    }
}

impl Adapter {
    // At most one in-flight request per independent source, with a shared
    // authenticated process. Only an explicit refresh needs the app directory.
    pub(super) fn begin_discovery(&mut self, out: &mut Vec<Output>) {
        for rpc in [
            Rpc::NativeSkills,
            Rpc::Servers,
            Rpc::InstalledPlugins,
            Rpc::Installed,
        ] {
            out.push(self.discover(rpc, None));
        }
        if !self.config.installed_only {
            out.push(self.discover(Rpc::Apps, None));
        }
    }

    pub(super) fn discover(&mut self, rpc: Rpc, cursor: Option<&str>) -> Output {
        let params = match rpc {
            // Codex may push the entire app directory before *each* page.
            // Ask for a directory-sized page, but honor every cursor because
            // notifications can precede the final response by several rows.
            Rpc::Apps => json!({"limit":APP_PAGE,"cursor":cursor,"forceRefetch":false}),
            Rpc::Installed => json!({"forceRefresh":false}),
            Rpc::Plugins | Rpc::InstalledPlugins => json!({"cwds":[self.config.cwd]}),
            Rpc::Servers => {
                json!({"limit":SERVER_PAGE,"cursor":cursor,"detail":"toolsAndAuthOnly"})
            }
            Rpc::NativeSkills => json!({"cwds":[self.config.cwd],"forceReload":true}),
            _ => unreachable!(),
        };
        let idle = if self.config.installed_only {
            INSTALLED_IDLE
        } else {
            FULL_IDLE
        };
        let deadline = Instant::now() + idle;
        let output = self.request(rpc, params);
        self.discovery.deadlines.insert(self.next, deadline);
        output
    }

    pub(super) fn expire_discovery(&mut self, now: Instant) -> Vec<Output> {
        let inventory = &mut self.discovery;
        if !self.config.discovery || self.phase != Phase::Opening || inventory.deadlines.is_empty()
        {
            return vec![];
        }
        let total = inventory
            .opened
            .is_some_and(|start| now.saturating_duration_since(start) >= TOTAL);
        // Never convert an empty scan or local configuration alone to a
        // verified inventory. Leave those to the normal provider deadline.
        if !(total || inventory.deadlines.values().any(|&end| now >= end))
            || !inventory.rows.values().any(|item| {
                !item.partial && (item.installed == Some(true) || item.accessible == Some(true))
            })
        {
            return vec![];
        }
        inventory.deadlines.retain(|&id, end| {
            if !total && now < *end {
                return true;
            }
            let Some(rpc) = self.waiting.get(&id).copied() else {
                return false;
            };
            let category = match rpc {
                Rpc::Apps => "apps",
                Rpc::Installed => "installed",
                Rpc::Plugins | Rpc::InstalledPlugins => "plugins",
                Rpc::Servers => "mcp",
                Rpc::NativeSkills => "skills",
                _ => return true,
            };
            self.waiting.remove(&id);
            inventory.expired.insert(id, rpc);
            inventory.missing.insert(category);
            inventory.partial = true;
            false
        });
        if self.waiting.is_empty() {
            self.finish_discovery()
        } else {
            vec![]
        }
    }

    fn finish_discovery(&mut self) -> Vec<Output> {
        self.phase = Phase::Done;
        vec![self.discovery.finish(), event(Event::Probed)]
    }

    pub(super) fn discovered(&mut self, rpc: Rpc, v: &Value) -> Outputs {
        let inventory = &mut self.discovery;

        match rpc {
            Rpc::Apps => inventory.apps(&v["data"], false),
            Rpc::Installed => inventory.apps(&v["apps"], true),
            Rpc::Plugins | Rpc::InstalledPlugins => {
                inventory.partial |= inventory.plugins(v).is_err()
            }
            Rpc::Servers => inventory.partial |= inventory.servers(v).is_err(),
            Rpc::NativeSkills => {
                inventory.partial |= inventory.skills(v, &self.config.cwd).is_err()
            }
            _ => return Err(Error::Protocol),
        }
        let mut out = vec![];
        if !v["nextCursor"].is_null() {
            let cursors = inventory.cursors.entry(rpc.name()).or_default();
            if matches!(rpc, Rpc::Apps | Rpc::Servers)
                && let Some(cursor) = v["nextCursor"].as_str()
                && !cursor.is_empty()
                && cursor.len() <= 4096
                && cursors.len() < MAX_PAGES
                && cursors.insert(cursor.into())
            {
                out.push(self.discover(rpc, Some(cursor)));
            } else {
                inventory.partial = true;
            }
        }
        if self.waiting.is_empty() {
            return Ok(self.finish_discovery());
        } else {
            self.discovery.preview(&mut out);
        }
        Ok(out)
    }
}
