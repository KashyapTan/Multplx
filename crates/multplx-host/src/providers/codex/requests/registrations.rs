//! Per-execution projection of the effective Codex configuration. Retain
//! only registration IDs, filters and restrictions, never credentials or
//! endpoints. Discovery, display labels and server hints cannot issue grants.
use super::*;
use crate::providers::policy::SourceApprovals;

#[derive(Default)]
pub(in crate::providers::codex) struct Registrations {
    servers: BTreeMap<String, Rules>,
    plugins: BTreeMap<(String, String), Rules>,
    apps: BTreeMap<String, Rules>,
    disabled_plugins: BTreeSet<String>,
    plugins_disabled: bool,
    apps_disabled: bool,
    managed_servers: ManagedScope,
    managed_apps: ManagedScope,
    managed_plugins: ManagedScope,
    managed: bool,
}

/// Resolve only exact, named maps to a narrower scope. Unknown shapes
/// and wildcard rules cannot demonstrate that a callback is exempt.
#[derive(Default)]
struct ManagedScope {
    all: bool,
    disabled: bool,
    entries: BTreeMap<String, bool>,
}

impl ManagedScope {
    fn read(&mut self, value: &Value) {
        let Some(entries) = value.as_object() else {
            self.all = true;
            return;
        };
        for (id, entry) in entries {
            let enabled = entry["enabled"] != false;
            self.disabled |= !enabled && matches!(id.as_str(), "*" | "_default");
            if !entry.is_object()
                || id.is_empty()
                || matches!(id.as_str(), "default" | "_default")
                || !id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'@' | b'.' | b'-' | b'_'))
            {
                self.all = true;
            }
            // Retain explicit denials even if the source also has an
            // unknown/global requirement or names a nonstandard ID.
            self.entries.insert(id.clone(), enabled);
        }
    }

    fn review(&self, id: &str) -> Result<bool> {
        if self.disabled {
            return Err(Error::Policy);
        }
        match self.entries.get(id) {
            Some(false) => Err(Error::Policy),
            Some(true) => Ok(true),
            None => Ok(self.all),
        }
    }
}

struct Rules {
    enabled: bool,
    environment: Option<String>,
    only: Option<BTreeSet<String>>,
    excluded: BTreeSet<String>,
    approvals: SourceApprovals,
    review: Option<ReviewReason>,
}

fn names(value: &Value) -> Result<Option<BTreeSet<String>>> {
    if value.is_null() {
        return Ok(None);
    }
    let items = value.as_array().ok_or(Error::Policy)?;
    items.iter().map(key).collect::<Result<_>>().map(Some)
}

impl Rules {
    fn read(entry: &Value) -> Self {
        let only = names(&entry["enabled_tools"]);
        let excluded = names(&entry["disabled_tools"]);
        let mut invalid = !entry.is_object()
            || entry["enabled"] != true
                && !entry["command"].is_string()
                && !entry["url"].is_string()
            || entry.as_object().is_some_and(|fields| {
                fields.keys().any(|name| {
                    let normalized = name.to_ascii_lowercase().replace('_', "");
                    name != "default_tools_approval_mode"
                        && (normalized.contains("approval")
                            || normalized.contains("permission")
                            || normalized.contains("policy"))
                })
            })
            || !matches!(entry.get("enabled"), None | Some(Value::Bool(_)))
            || !entry["tools"].is_null() && !entry["tools"].is_object()
            || !entry["environment_id"].is_null() && key(&entry["environment_id"]).is_err()
            || only.is_err()
            || excluded.is_err();
        let mut excluded = excluded.ok().flatten().unwrap_or_default();
        for (name, tool) in entry["tools"].as_object().into_iter().flatten() {
            if tool["enabled"] == false {
                excluded.insert(name.clone());
            }
            invalid |= tool.as_object().is_none_or(|fields| {
                fields
                    .keys()
                    .any(|name| !matches!(name.as_str(), "enabled" | "approval_mode"))
            }) || !matches!(tool.get("enabled"), None | Some(Value::Bool(_)));
        }
        // An app can prohibit destructive or open-world tools. We cannot
        // prove an effect from an untrusted annotation, so preserve review.
        let review = if matches!(
            entry["source"].as_str(),
            Some("organization" | "managed" | "policy")
        ) {
            Some(ReviewReason::Organization)
        } else if invalid
            || entry["destructive_enabled"] == false
            || entry["open_world_enabled"] == false
        {
            Some(ReviewReason::Source)
        } else {
            None
        };
        Self {
            enabled: entry["enabled"] != false,
            environment: key(&entry["environment_id"]).ok(),
            only: only.ok().flatten(),
            excluded,
            approvals: SourceApprovals::from_entry(entry),
            review,
        }
    }

    fn check(&self, tool: &str, environment: &Value) -> Result<Option<ReviewReason>> {
        if !self.enabled
            || self.excluded.contains(tool)
            || self
                .only
                .as_ref()
                .is_some_and(|tools| !tools.contains(tool))
        {
            return Err(Error::Policy);
        }
        if self.environment.as_deref().unwrap_or("local") != environment.as_str().unwrap_or("local")
        {
            return Ok(Some(ReviewReason::Provider));
        }
        Ok(self.review.or_else(|| self.approvals.requirement(tool)))
    }
}

impl Registrations {
    pub(in crate::providers::codex) fn capture(&mut self, config: &Value) {
        self.apps_disabled = config["features"]["apps"] == false;
        self.plugins_disabled = config["features"]["plugins"] == false;
        for (name, server) in config["mcp_servers"].as_object().into_iter().flatten() {
            self.servers.insert(name.clone(), Rules::read(server));
        }
        for (id, plugin) in config["plugins"].as_object().into_iter().flatten() {
            if plugin["enabled"] == false {
                self.disabled_plugins.insert(id.clone());
            }
            for (name, server) in plugin["mcp_servers"].as_object().into_iter().flatten() {
                self.plugins
                    .insert((id.clone(), name.clone()), Rules::read(server));
            }
        }
        for (id, app) in config["apps"].as_object().into_iter().flatten() {
            self.apps.insert(id.clone(), Rules::read(app));
        }
    }

    pub(in crate::providers::codex) fn requirements(&mut self, requirements: &Value) {
        for (name, value) in requirements.as_object().into_iter().flatten() {
            if value.is_null() {
                continue;
            }
            match name.as_str() {
                "mcpServers" => self.managed_servers.read(value),
                "apps" => self.managed_apps.read(value),
                "plugins" => self.managed_plugins.read(value),
                _ => {
                    let name = name.to_ascii_lowercase().replace('_', "");
                    self.managed |= name.contains("mcp")
                        || name.contains("toolapproval")
                        || name.starts_with("apps")
                        || name.starts_with("plugins");
                }
            }
        }
    }

    fn managed_review(
        &self,
        server: &str,
        app: Option<&str>,
        plugin: Option<&str>,
    ) -> Result<bool> {
        // Do not short circuit: a denial from any scope must still win.
        let mut review = self.managed_servers.review(server)? || self.managed;
        if let Some(app) = app {
            review |= self.managed_apps.review(app)?;
        }
        if let Some(plugin) = plugin {
            review |= self.managed_plugins.review(plugin)?;
        }
        Ok(review)
    }

    // Native activity may still be reported with an inactive feature.
    // Observing it never grants a callback on that feature's authority.
    pub(super) fn allows_prompt(&self, item: &Value) -> bool {
        (!self.plugins_disabled || item["pluginId"].is_null())
            && (!self.apps_disabled
                || item["appContext"].is_null() && item["connectorId"].is_null())
    }

    pub(super) fn check(&self, item: &Value, adapter: &Adapter) -> Result<Option<ReviewReason>> {
        let server = key(&item["server"])?;
        let tool = key(&item["tool"])?;
        let app = &item["appContext"]["connectorId"];
        let plugin = &item["pluginId"];
        let mut managed = self.managed_review(&server, app.as_str(), plugin.as_str())?;
        let env = &item["environmentId"];
        let excluded = |kind: &str, id: &str| {
            adapter
                .config
                .native_disabled
                .contains(&format!("{kind}:{id}"))
        };
        if plugin
            .as_str()
            .is_some_and(|id| excluded("plugin", id) || self.disabled_plugins.contains(id))
        {
            return Err(Error::Policy);
        }
        let server_rules = self
            .servers
            .get(&server)
            .map(|r| r.check(&tool, env))
            .transpose()?;
        let check_app = |id: &str| -> Result<Option<ReviewReason>> {
            if excluded("app", id) {
                return Err(Error::Policy);
            }
            let default = self
                .apps
                .get("_default")
                .map(|r| r.check(&tool, env))
                .transpose()?
                .flatten();
            let check = self.apps.get(id).map(|r| r.check(&tool, env)).transpose()?;
            Ok(default.or(check.unwrap_or(Some(ReviewReason::Multplx))))
        };
        // The activity feed also identifies apps by top-level connectorId.
        // Never use it to grant authority or ignore its explicit denials.
        let top = &item["connectorId"];
        if !top.is_null() && top != app {
            let id = key(top)?;
            managed |= self.managed_apps.review(&id)?;
            check_app(&id)?;
        }
        let mut review = if !app.is_null() {
            check_app(&key(app)?)?
        } else if !plugin.is_null() {
            let id = key(plugin)?;
            match self.plugins.get(&(id, server)) {
                Some(rules) => rules.check(&tool, env)?,
                None => Some(ReviewReason::Multplx),
            }
        } else if let Some(reason) = server_rules {
            reason
        } else if adapter.mcp.iter().any(|s| {
            s.name == server && s.status == "active" && s.tools.binary_search(&tool).is_ok()
        }) {
            // Injected server. The separately pinned transport and exact
            // tool were already rechecked by Adapter::mcp_tool.
            None
        } else {
            Some(ReviewReason::Multplx)
        };
        review = server_rules.flatten().or(review);
        if managed
            || matches!(
                item["source"].as_str(),
                Some("managed" | "policy" | "organization")
            )
        {
            review = Some(ReviewReason::Organization);
        } else if adapter.hooks.automatic_approval
            || !app.is_null() && !plugin.is_null()
            || !top.is_null() && top != app
            || !item["linkId"].is_null() && item["linkId"] != item["appContext"]["linkId"]
            || item
                .get("requiredHumanApproval")
                .is_some_and(|v| v != false)
        {
            review = Some(ReviewReason::Provider);
        }
        Ok(review)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_matching_or_global_requirements_need_review() {
        for (requirements, expected) in [
            (json!({"mcpServers":{}, "apps":{}, "plugins":{}}), Ok(false)),
            (json!({"mcpServers":{"other":{"enabled":false}}}), Ok(false)),
            (json!({"apps":{"other":{"enabled":true}}}), Ok(false)),
            (
                json!({"plugins":{"other@catalog":{"enabled":true}}}),
                Ok(false),
            ),
            (json!({"mcpServers":{"fixture":{"enabled":true}}}), Ok(true)),
            (json!({"apps":{"app":{"enabled":true}}}), Ok(true)),
            (
                json!({"plugins":{"current@catalog":{"enabled":true}}}),
                Ok(true),
            ),
            (
                json!({"mcpServers":{"fixture":{"enabled":false}}}),
                Err(Error::Policy),
            ),
            (
                json!({"apps":{"app":{"enabled":false}}}),
                Err(Error::Policy),
            ),
            (
                json!({"plugins":{"current@catalog":{"enabled":false}}}),
                Err(Error::Policy),
            ),
            (json!({"mcpServers":{"*":{"enabled":true}}}), Ok(true)),
            (
                json!({"mcpServers":{"*":{"enabled":false}}}),
                Err(Error::Policy),
            ),
            (
                json!({"apps":{"_default":{"enabled":false}}}),
                Err(Error::Policy),
            ),
            (
                json!({"unknownMcpRequirement":true,"apps":{"app":{"enabled":false}}}),
                Err(Error::Policy),
            ),
            (
                json!({"apps":{"_default":{"approval_mode":"prompt"}}}),
                Ok(true),
            ),
            (json!({"mcpServers":["future-format"]}), Ok(true)),
            (json!({"unknownMcpRequirement":true}), Ok(true)),
        ] {
            let mut registrations = Registrations::default();
            registrations.requirements(&requirements);
            assert_eq!(
                registrations.managed_review("fixture", Some("app"), Some("current@catalog")),
                expected,
                "{requirements}"
            );
        }
    }
}
