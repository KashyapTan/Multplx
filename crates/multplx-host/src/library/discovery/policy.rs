use super::Candidate;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

#[derive(Default)]
pub(in crate::library) struct Policy {
    disabled: BTreeSet<String>,
    plugins: BTreeSet<(&'static str, String)>,
    paths: BTreeSet<PathBuf>,
    manual: BTreeSet<String>,
    servers: BTreeSet<(&'static str, String)>,
    unsafe_servers: BTreeSet<&'static str>,
    unsafe_skills: BTreeSet<&'static str>,
    deny_all_skills: bool,
    worker_limits: BTreeMap<(&'static str, String), String>,
}

impl Policy {
    pub(super) fn unreadable(&mut self, source: &'static str) {
        self.unsafe_servers.insert(source);
        self.unsafe_skills.insert(source);
    }

    pub(super) fn load(&mut self, source: &'static str, file: &Path, home: &Path, data: &Value) {
        for field in ["plugins", "enabledPlugins"] {
            if let Some(table) = data[field].as_object() {
                for (name, value) in table {
                    if value == false || value["enabled"] == false || value["disabled"] == true {
                        self.plugins
                            .insert((source, name.split('@').next().unwrap_or(name).to_owned()));
                    }
                }
            }
        }
        if let Some(plugins) = data["disabledPlugins"].as_array() {
            for name in plugins.iter().filter_map(Value::as_str) {
                self.plugins
                    .insert((source, name.split('@').next().unwrap_or(name).to_owned()));
            }
        }
        if self.skill_settings(file, home, data).is_none() || self.skill_permissions(data).is_none()
        {
            self.unsafe_skills.insert(source);
        }
        if self.server_settings(source, data).is_none() {
            self.unsafe_servers.insert(source);
        }
    }

    // Do not accept a worker-provided command, credential mapping or endpoint.
    // Only retain opt-outs and digests of definitions with tool restrictions.
    pub(super) fn worktree(
        &mut self,
        source: &'static str,
        file: &Path,
        home: &Path,
        data: &Value,
    ) {
        self.load(source, file, home, data);
        let key = if source == "codex" {
            "mcp_servers"
        } else {
            "mcpServers"
        };
        let Some(value) = data.get(key) else {
            return;
        };
        let Some(entries) = value.as_object() else {
            self.unsafe_servers.insert(source);
            return;
        };
        for (name, entry) in entries {
            if !entry.is_object()
                || entry.get("enabled").is_some_and(|v| v != true)
                || entry.get("disabled").is_some_and(|v| v != false)
            {
                self.servers.insert((source, name.to_owned()));
            } else if [
                "enabled_tools",
                "disabled_tools",
                "enabledTools",
                "disabledTools",
                "allowedTools",
                "tools",
            ]
            .iter()
            .any(|k| entry.get(k).is_some())
            {
                let digest = super::servers::fingerprint(entry);
                let id = (source, name.to_owned());
                if self
                    .worker_limits
                    .insert(id.clone(), digest.clone())
                    .is_some_and(|old| old != digest)
                {
                    self.servers.insert(id);
                }
            }
        }
    }

    pub(super) fn worker_denies(&self, source: &'static str, name: &str, entry: &Value) -> bool {
        self.worker_limits
            .get(&(source, name.to_owned()))
            .is_some_and(|hash| *hash != super::servers::fingerprint(entry))
    }

    fn skill_settings(&mut self, file: &Path, home: &Path, data: &Value) -> Option<()> {
        if let Some(overrides) = data.get("skillOverrides") {
            for (name, setting) in overrides.as_object()? {
                match setting.as_str()? {
                    "off" => {
                        self.disabled.insert(name.to_owned());
                    }
                    "user-invocable-only" => {
                        self.manual.insert(name.to_owned());
                    }
                    "on" | "default" => (),
                    _ => return None,
                }
            }
        }
        if let Some(settings) = data.get("skills") {
            if let Some(list) = settings.as_array() {
                for path in list {
                    if let Some(path) = path.as_str()?.strip_prefix('-') {
                        self.disable_path(file, home, path)?;
                    }
                }
            } else if let Some(rules) = settings.as_object()?.get("config") {
                for rule in rules.as_array()? {
                    if !rule["enabled"].as_bool()? {
                        if let Some(name) = rule.get("name") {
                            self.disabled.insert(name.as_str()?.to_owned());
                        }
                        if let Some(path) = rule.get("path") {
                            self.disable_path(file, home, path.as_str()?)?;
                        } else {
                            rule["name"].as_str()?;
                        }
                    }
                }
            }
        }
        if let Some(values) = data.get("disabledSkills") {
            for name in values.as_array()? {
                self.disabled.insert(name.as_str()?.to_owned());
            }
        }
        Some(())
    }

    fn disable_path(&mut self, file: &Path, home: &Path, path: &str) -> Option<()> {
        if path.is_empty()
            || Path::new(path)
                .components()
                .any(|p| p == std::path::Component::ParentDir)
        {
            return None;
        }
        let dir = file.parent()?;
        if let Some(rest) = path.strip_prefix("~/") {
            self.paths.insert(home.join(rest));
        } else {
            self.paths.insert(dir.join(path));
            if let Some(parent) = dir.parent() {
                self.paths.insert(parent.join(path));
            }
        }
        Some(())
    }

    fn skill_permissions(&mut self, data: &Value) -> Option<()> {
        if let Some(permissions) = data.get("permissions") {
            for field in ["deny", "ask"] {
                if let Some(values) = permissions.as_object()?.get(field) {
                    for rule in values.as_array()? {
                        let rule = rule.as_str()?;
                        if rule == "Skill" || rule == "Skill(*)" {
                            self.deny_all_skills = true;
                        } else if let Some(name) = rule
                            .strip_prefix("Skill(")
                            .and_then(|s| s.strip_suffix(')'))
                        {
                            self.disabled.insert(name.trim_end_matches(":*").to_owned());
                        }
                    }
                }
            }
        }
        Some(())
    }

    fn server_settings(&mut self, source: &'static str, data: &Value) -> Option<()> {
        for field in [
            "disabledMcpServers",
            "disabledMcpjsonServers",
            "deniedMcpServers",
        ] {
            if let Some(values) = data.get(field) {
                for server in values.as_array()? {
                    let name = server.as_str().or_else(|| server["serverName"].as_str())?;
                    self.servers.insert((source, name.to_owned()));
                }
            }
        }
        if let Some(permissions) = data.get("permissions") {
            for field in ["deny", "ask"] {
                if let Some(values) = permissions.as_object()?.get(field) {
                    for rule in values.as_array()? {
                        let rule = rule.as_str()?;
                        if let Some(mcp) = rule.strip_prefix("mcp__") {
                            let name = mcp.split("__").next()?;
                            if name.is_empty() || name.contains('*') {
                                return None;
                            }
                            self.servers.insert((source, name.to_owned()));
                        }
                    }
                }
            }
        }
        if data.get("allowedMcpServers").is_some() || data["disableAllMcpServers"] == true {
            return None;
        }
        Some(())
    }

    pub(super) fn plugin_disabled(
        &self,
        source: &'static str,
        plugin: &str,
        item: &Candidate,
    ) -> bool {
        self.plugins.contains(&(source, plugin.to_owned()))
            || self.disabled.contains(&format!("{plugin}:{}", item.name))
            || self.server_disabled(source, &format!("plugin_{plugin}_{}", item.name))
    }

    pub(super) fn server_disabled(&self, source: &'static str, name: &str) -> bool {
        self.servers.contains(&(source, name.to_owned()))
    }

    pub(super) fn server_restricted(&self, source: &str) -> bool {
        self.unsafe_servers.contains(source)
    }

    pub(in crate::library) fn skill(&self, dir: &Path, item: &mut Candidate) {
        self.skill_path(dir, item, None);
    }

    pub(super) fn skill_path(&self, dir: &Path, item: &mut Candidate, linked_source: Option<&str>) {
        let source = linked_source.unwrap_or(&item.source);
        if self.unsafe_skills.contains(source)
            || (source == "shared" && !self.unsafe_skills.is_empty())
        {
            item.blocked = Some("The source skill settings could not be verified.".into());
            item.payload = None;
        }
        // A link's folder name may differ from the frontmatter name.
        let alias = dir
            .file_name()
            .and_then(|n| n.to_str())
            .filter(|_| linked_source.is_some());
        item.manual |= self.manual.contains(&item.name)
            || alias.is_some_and(|name| self.manual.contains(name));
        if self.deny_all_skills
            || self.disabled.contains(&item.name)
            || alias.is_some_and(|name| self.disabled.contains(name))
            || self.paths.contains(dir)
            || self.paths.contains(&dir.join("SKILL.md"))
        {
            item.disabled = true;
            item.blocked =
                Some("Disabled in the source settings. Enable it there and scan again.".into());
            item.payload = None;
        }
    }
}
