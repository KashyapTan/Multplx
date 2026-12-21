//! Optional, account-bound discovery. Never serialize a provider object or
//! promote an inventory observation to a Multplx permission.
use super::*;
use crate::protocol::NativeCapability as Capability;

const LIMIT: usize = Capability::MAX_ITEMS;
// Leave room for installed apps, MCP tools and skills discovered after a
// saturated directory. Only the highest-priority LIMIT records are emitted.
const ACTIVE_RESERVE: usize = 8192;
const APP_PAGE: usize = 6000;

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
    cursors: BTreeSet<String>,
    pub(super) partial: bool,
}

fn name(v: &Value) -> Option<&str> {
    v.as_str().filter(|s| {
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
            self.configured.extend(servers.keys().cloned());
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
        Some(self.rows.entry(id.clone()).or_insert_with(|| Capability {
            id,
            kind: kind.into(),
            name: title.into(),
            description: description.into(),
            ..Default::default()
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
                if row.installed != Some(true) {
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

    fn servers(&mut self, v: &Value) -> Result<()> {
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
            row.partial = !server["toolsError"].is_null();
            row.accessible = match server["runtimeStatus"].as_str() {
                _ if row.partial || row.authenticated == Some(false) => Some(false),
                Some("connected") => Some(true),
                Some("failed" | "disabled" | "cancelled") => Some(false),
                _ => None,
            };
            let server_row = row.clone();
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

    fn skills(&mut self, v: &Value, cwd: &std::path::Path) -> Result<()> {
        for entry in rows(&v["data"])? {
            if entry["cwd"] != json!(cwd) {
                self.partial = true;
                continue;
            }
            self.partial |= entry["errors"].as_array().is_some_and(|a| !a.is_empty());
            for skill in rows(&entry["skills"])? {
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
                row.enabled = skill["enabled"].as_bool();
                row.accessible = row.enabled;
                if row.enabled == Some(true) && skill_mention(&skill["name"]).is_some() {
                    row.invocation = Some(format!("${title}"));
                }
            }
        }
        Ok(())
    }
}

impl Adapter {
    pub(super) fn discover(&mut self, rpc: Rpc, cursor: Option<&str>) -> Output {
        let params = match rpc {
            // Codex may push the entire app directory before *each* page.
            // Ask for a directory-sized page, but honor every cursor because
            // notifications can precede the final response by several rows.
            Rpc::Apps => json!({"limit":APP_PAGE,"cursor":cursor,"forceRefetch":false}),
            Rpc::Installed => json!({"forceRefresh":false}),
            Rpc::Plugins | Rpc::InstalledPlugins => json!({"cwds":[self.config.cwd]}),
            Rpc::Servers => json!({"limit":1,"cursor":cursor,"detail":"toolsAndAuthOnly"}),
            Rpc::NativeSkills => json!({"cwds":[self.config.cwd],"forceReload":true}),
            _ => unreachable!(),
        };
        self.request(rpc, params)
    }

    pub(super) fn discovered(&mut self, rpc: Rpc, v: &Value) -> Outputs {
        let inventory = &mut self.discovery;
        let next = match rpc {
            Rpc::Apps => {
                inventory.apps(&v["data"], false);
                Rpc::Installed
            }
            Rpc::Installed => {
                inventory.apps(&v["apps"], true);
                Rpc::InstalledPlugins
            }
            Rpc::Plugins | Rpc::InstalledPlugins => {
                inventory.partial |= inventory.plugins(v).is_err();
                Rpc::Servers
            }
            Rpc::Servers => {
                inventory.partial |= inventory.servers(v).is_err();
                Rpc::NativeSkills
            }
            Rpc::NativeSkills => {
                inventory.partial |= inventory.skills(v, &self.config.cwd).is_err();
                let mut records: Vec<_> =
                    std::mem::take(&mut inventory.rows).into_values().collect();
                records.sort_by_key(|row| {
                    let installed = row.installed == Some(true);
                    let available = row.accessible == Some(true);
                    (
                        !installed && !available,
                        !installed,
                        row.enabled == Some(false),
                    )
                });
                if records.len() > LIMIT {
                    inventory.partial = true;
                    records.truncate(LIMIT);
                }
                if inventory.partial {
                    if let Some(first) = records.first_mut() {
                        first.partial = true;
                    } else {
                        records.push(Capability {
                            partial: true,
                            ..Default::default()
                        });
                    }
                }
                self.phase = Phase::Done;
                return Ok(vec![
                    event(Event::NativeInventory(records)),
                    event(Event::Probed),
                ]);
            }
            _ => return Err(Error::Protocol),
        };
        if !v["nextCursor"].is_null() {
            if matches!(rpc, Rpc::Apps | Rpc::Servers)
                && let Some(cursor) = v["nextCursor"].as_str()
                && !cursor.is_empty()
                && cursor.len() <= 4096
                && inventory.cursors.len() < 256
                && inventory.cursors.insert(cursor.into())
            {
                return Ok(vec![self.discover(rpc, Some(cursor))]);
            }
            inventory.partial = true;
        }
        inventory.cursors.clear();
        Ok(vec![self.discover(next, None)])
    }
}
