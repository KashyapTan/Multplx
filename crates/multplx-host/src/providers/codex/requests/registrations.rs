//! Per-execution projection of the effective Codex configuration. Retain
//! only registration IDs, filters and restrictions, never credentials or
//! endpoints. Discovery, display labels and server hints cannot issue grants.
use super::*;
use crate::providers::policy::SourceApprovals;

#[derive(Default)]
pub(in crate::providers::codex) struct Registrations {
    servers: BTreeMap<String, Rules>,
    plugins: BTreeMap<(String, String), Rules>,
    runtime_plugins: BTreeMap<String, Rules>,
    apps: BTreeMap<String, Rules>,
    disabled_plugins: BTreeSet<String>,
    disabled_apps: BTreeSet<String>,
    plugins_disabled: bool,
    apps_disabled: bool,
    managed_servers: ManagedScope,
    managed_apps: ManagedScope,
    managed_plugins: ManagedScope,
    managed: bool,
    incomplete: bool,
}

/// An eligible lookup, never a grant. The callback must still
/// match a unique live invocation and the thread must confirm this binding.
pub(super) enum Lookup {
    Plugin { id: String, tool: String },
    App(String),
}

// The protocol's reserved transport is the only one for which Codex
// authenticates appContext, source and account-link metadata.
pub(super) const APPS_TRANSPORT: &str = "codex_apps";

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
    tool_reviewers: BTreeSet<String>,
    link_reviews: BTreeMap<String, ReviewReason>,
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
    // AppToolsConfig serializes absent optional settings as null. These
    // placeholders inherit the app default, including an explicit prompt.
    // A reviewer chosen for another tool or link is not a global rule.
    fn app(entry: &Value) -> Self {
        let Some(mut app) = entry.as_object().cloned() else {
            return Self::read(entry);
        };
        if app.get("approvals_reviewer").is_some_and(Value::is_null) {
            app.remove("approvals_reviewer");
        }
        let mut reviewers = BTreeSet::new();
        for (name, tool) in app
            .get_mut("tools")
            .and_then(Value::as_object_mut)
            .into_iter()
            .flatten()
        {
            if let Some(fields) = tool.as_object_mut() {
                if fields
                    .remove("approvals_reviewer")
                    .is_some_and(|v| !v.is_null())
                {
                    reviewers.insert(name.clone());
                }
                fields.retain(|key, value| {
                    !value.is_null() || !matches!(key.as_str(), "enabled" | "approval_mode")
                });
            }
        }
        let mut links = BTreeMap::new();
        if let Some(rows) = app.get("links").and_then(Value::as_object) {
            for (id, row) in rows {
                if row.as_object().is_none_or(|fields| {
                    fields.keys().any(|name| {
                        !matches!(
                            name.as_str(),
                            "default_tools_approval_mode" | "approvals_reviewer"
                        )
                    })
                }) || !row["approvals_reviewer"].is_null()
                {
                    links.insert(id.clone(), ReviewReason::Source);
                } else if let Some(reason) = SourceApprovals::from_entry(row).requirement("") {
                    links.insert(id.clone(), reason);
                }
            }
            app.remove("links");
        }
        let mut rules = Self::read(&Value::Object(app));
        rules.tool_reviewers = reviewers;
        rules.link_reviews = links;
        rules
    }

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
            || entry["default_tools_enabled"] == false
            || entry.get("links").is_some_and(|v| {
                !v.is_null() && v.as_object().is_none_or(|links| !links.is_empty())
            })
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
            tool_reviewers: BTreeSet::new(),
            link_reviews: BTreeMap::new(),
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
        Ok(self
            .review
            .or_else(|| self.approvals.requirement(tool))
            .or_else(|| {
                self.tool_reviewers
                    .contains(tool)
                    .then_some(ReviewReason::Source)
            }))
    }

    fn check_app(
        &self,
        tool: &str,
        environment: &Value,
        link: &Value,
    ) -> Result<Option<ReviewReason>> {
        let review = self.check(tool, environment)?;
        let link_review = match link.as_str() {
            Some(id) => self.link_reviews.get(id).copied(),
            None => (!self.link_reviews.is_empty()).then_some(ReviewReason::Source),
        };
        Ok(review.or(link_review))
    }
}

impl Registrations {
    pub(in crate::providers::codex) fn capture(&mut self, config: &Value) {
        self.apps_disabled |= config["features"]["apps"] == false;
        self.plugins_disabled = config["features"]["plugins"] == false;
        self.incomplete = ["mcp_servers", "plugins", "apps"]
            .iter()
            .any(|&name| !config[name].is_null() && !config[name].is_object())
            || ["apps", "plugins"].iter().any(|&name| {
                config["features"]
                    .get(name)
                    .is_some_and(|v| !v.is_boolean())
            });
        for (name, server) in config["mcp_servers"].as_object().into_iter().flatten() {
            self.servers.insert(name.clone(), Rules::read(server));
        }
        for (id, plugin) in config["plugins"].as_object().into_iter().flatten() {
            if plugin["enabled"] == false
                || plugin["restricted"] == true
                || plugin["installed"] == false
                || !plugin["disabledReason"].is_null()
                || plugin["availability"] == "DISABLED_BY_ADMIN"
            {
                self.disabled_plugins.insert(id.clone());
            }
            // A normal Codex config/read contains only enabled=true. The
            // plugin's manifest and active server map belong to the provider.
            if plugin["enabled"] == true
                && plugin
                    .get("mcp_servers")
                    .is_none_or(|servers| servers.as_object().is_some_and(|m| m.is_empty()))
            {
                self.runtime_plugins.insert(id.clone(), Rules::read(plugin));
            }
            for (name, server) in plugin["mcp_servers"].as_object().into_iter().flatten() {
                self.plugins
                    .insert((id.clone(), name.clone()), Rules::read(server));
            }
        }
        for (id, app) in config["apps"].as_object().into_iter().flatten() {
            if id == "_default" && app.is_null() {
                continue;
            }
            self.apps.insert(id.clone(), Rules::app(app));
        }
    }

    pub(in crate::providers::codex) fn thread_exclusions(
        &mut self,
        settings: &Value,
    ) -> Result<()> {
        // Codex exposes saved thread exclusions even on versions that do
        // not filter plugin capabilities. Never expand permissions in-turn.
        if let Some(ids) = settings.get("disabledPluginIds") {
            self.disabled_plugins
                .extend(names(ids)?.ok_or(Error::Policy)?);
        }
        Ok(())
    }

    pub(in crate::providers::codex) fn app_updates(&mut self, apps: &Value) {
        let Some(apps) = apps.as_array() else {
            self.apps_disabled = true;
            return;
        };
        for app in apps {
            if app["isEnabled"] == false || app["isAccessible"] == false {
                let Ok(id) = key(&app["id"]) else {
                    self.apps_disabled = true;
                    return;
                };
                if self.disabled_apps.len() >= crate::protocol::NativeCapability::MAX_ITEMS {
                    self.apps_disabled = true;
                    return;
                }
                self.disabled_apps.insert(id);
            }
        }
    }

    pub(super) fn disabled(
        &self,
        plugin: Option<&str>,
        app: Option<&str>,
        legacy_app: Option<&str>,
    ) -> bool {
        plugin.is_some_and(|id| self.disabled_plugins.contains(id))
            || app
                .into_iter()
                .chain(legacy_app)
                .any(|id| self.apps_disabled || self.disabled_apps.contains(id))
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

    pub(super) fn lookup(&self, item: &Value) -> Option<Lookup> {
        let server = item["server"].as_str()?;
        if self.incomplete
            || self
                .servers
                .keys()
                .chain(self.plugins.keys().map(|(_, name)| name))
                .any(|name| crate::settings::same_server_name(name, server))
        {
            return None;
        }
        if let Some(id) = item["pluginId"].as_str() {
            let tool = item["tool"].as_str()?;
            return (self.runtime_plugins.contains_key(id)
                && item["appContext"].is_null()
                && server != APPS_TRANSPORT)
                .then(|| Lookup::Plugin {
                    id: id.to_owned(),
                    tool: tool.to_owned(),
                });
        }
        let id = item["appContext"]["connectorId"].as_str()?;
        (server == APPS_TRANSPORT
            && item["environmentId"].is_null()
            && id != "_default"
            && !self.apps.contains_key(id))
        .then(|| Lookup::App(id.to_owned()))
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
            if excluded("app", id) || self.disabled_apps.contains(id) {
                return Err(Error::Policy);
            }
            let link = &item["appContext"]["linkId"];
            let default = self
                .apps
                .get("_default")
                .map(|r| r.check_app(&tool, env, link))
                .transpose()?
                .flatten();
            let check = self
                .apps
                .get(id)
                .map(|r| r.check_app(&tool, env, link))
                .transpose()?;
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
            match self.plugins.get(&(id.clone(), server)) {
                Some(rules) => rules.check(&tool, env)?,
                None => self
                    .runtime_plugins
                    .get(&id)
                    .map(|rules| rules.check(&tool, env))
                    .transpose()?
                    .flatten()
                    .or(Some(ReviewReason::Multplx)),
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
