//! Bounded complementary inventory. Never execute manifests, expand arbitrary
//! environment variables or follow plugin entries outside a provider root.
use super::*;
use std::collections::VecDeque;

pub(super) struct Plugin {
    root: Root,
    name: String,
    manifest: String,
    restricted: bool,
}

impl Plugin {
    pub(super) fn expand(&self, entry: &Value) -> Value {
        let mut copy = entry.clone();
        let Some(base) = self.root.dir.to_str() else {
            return copy;
        };
        let expand = |value: &mut Value| {
            if let Some(text) = value.as_str() {
                for var in [
                    "CLAUDE_PLUGIN_ROOT",
                    "CODEX_PLUGIN_ROOT",
                    "CURSOR_PLUGIN_ROOT",
                    "pluginRoot",
                ] {
                    let marker = format!("${{{var}}}");
                    if let Some(rest) = text.strip_prefix(&marker)
                        && (rest.is_empty() || rest.starts_with('/'))
                    {
                        *value = Value::String(format!("{base}{rest}"));
                        break;
                    }
                }
            }
        };
        for field in ["command", "cwd", "envFile", "env_file"] {
            if let Some(value) = copy.get_mut(field) {
                expand(value);
            }
        }
        if let Some(args) = copy.get_mut("args").and_then(Value::as_array_mut) {
            args.iter_mut().for_each(expand);
        }
        if let Some(vars) = copy.get_mut("env").and_then(Value::as_object_mut) {
            vars.values_mut().for_each(expand);
        }
        if self.root.source == "codex"
            && let Some(fields) = copy.as_object_mut()
        {
            // Plugin manifests also use the cross-client JSON shape.
            // Never override a second, conflicting spelling.
            for (old, new) in [
                ("headers", "http_headers"),
                ("enabledTools", "enabled_tools"),
                ("disabledTools", "disabled_tools"),
            ] {
                if !fields.contains_key(new)
                    && let Some(v) = fields.remove(old)
                {
                    fields.insert(new.into(), v);
                }
            }
        }
        copy
    }

    pub(super) fn bind(&self, item: &mut Candidate, personal: &Policy, local: &Policy) {
        item.plugin = Some(self.name.clone());
        item.warnings.push(format!("From plugin {}. Review dependencies and permissions before sharing outside the original provider.", self.name));
        item.fingerprint =
            servers::fingerprint(&serde_json::json!([self.manifest, item.fingerprint]));
        if [personal, local]
            .iter()
            .any(|policy| policy.plugin_disabled(self.root.source, &self.name, item))
        {
            item.disabled = true;
            item.blocked = Some(
                "Disabled in plugin settings. Check the original provider and refresh.".into(),
            );
        } else if self.restricted {
            item.blocked = Some("This plugin has execution requirements or restrictions. Use it through its original provider.".into());
        }
        if item.blocked.is_some() {
            item.payload = None;
        }
    }
}

impl Inventory<'_> {
    pub(super) fn plugins(
        &mut self,
        root: &Root,
        roots: &[Root],
        personal: &Policy,
        local: &Policy,
    ) {
        let mut folders = VecDeque::from([(root.dir.join("plugins"), 0)]);
        let mut remaining = 512;
        while let Some((parent, depth)) = folders.pop_front() {
            if self.full() {
                break;
            }
            self.watch(&parent, true);
            let Ok(children) = open(&parent, true).and_then(|d| files::names(&d)) else {
                continue;
            };
            for child in children {
                if remaining == 0 || self.full() {
                    self.warn(LIMIT);
                    return;
                }
                remaining -= 1;
                let dir = parent.join(&child);
                if depth == 0 && matches!(child.as_str(), "cache" | "local" | "installed") {
                    folders.push_back((dir, 1));
                    continue;
                }
                if open(&dir, true).is_err() {
                    continue;
                }
                let path = dir.join(format!(".{}-plugin/plugin.json", root.source));
                self.watch(&path, false);
                for name in [".mcp.json", "mcp.json"] {
                    self.watch(&dir.join(name), false);
                }
                let manifest = match files::config(&path) {
                    Ok(data) => data,
                    Err(e) if e.kind() == ErrorKind::NotFound => Value::Null,
                    Err(_) => {
                        self.warn("Check the plugin manifest permissions and JSON in the original provider.");
                        continue;
                    }
                };
                if manifest.is_null()
                    && open(&dir.join("skills"), true).is_err()
                    && open(&dir.join(".mcp.json"), false).is_err()
                    && open(&dir.join("mcp.json"), false).is_err()
                {
                    if depth > 0 && depth < 3 {
                        folders.push_back((dir, depth + 1));
                    }
                    continue;
                }
                let name = manifest["name"].as_str().unwrap_or_else(|| {
                    if depth == 3 {
                        parent
                            .file_name()
                            .and_then(|s| s.to_str())
                            .unwrap_or(&child)
                    } else {
                        &child
                    }
                });
                if !visible(name) || skills::sensitive(name) {
                    self.warn("Check the name in a plugin manifest.");
                    continue;
                }
                let hooks = dir.join("hooks/hooks.json");
                let plugin = Plugin {
                    root: Root {
                        dir,
                        source: root.source,
                        project: root.project,
                        custom: root.custom,
                    },
                    name: name.to_owned(),
                    manifest: servers::fingerprint(&manifest),
                    restricted: manifest["enabled"] == false
                        || manifest["disabled"] == true
                        || ["hooks", "permissions", "allowedTools", "dependencies"]
                            .iter()
                            .any(|key| manifest.get(key).is_some())
                        || !matches!(open(&hooks,false), Err(e) if e.kind()==ErrorKind::NotFound),
                };
                if self.wants(root.source, "skill", root.project) {
                    self.skills(
                        &plugin.root,
                        roots,
                        personal,
                        local,
                        Some(&plugin),
                        "skills",
                    );
                }
                if !self.wants(root.source, "mcp", root.project) {
                    continue;
                }
                let mut documents = vec![];
                if manifest["mcpServers"].is_object() || manifest["mcp_servers"].is_object() {
                    documents.push((path, manifest));
                }
                for config in [".mcp.json", "mcp.json"] {
                    let path = plugin.root.dir.join(config);
                    match files::config(&path) {
                        Ok(data) => {
                            let data=if data.get("mcpServers").is_some() || data.get("mcp_servers").is_some() {data} else {
                                serde_json::json!({"mcpServers":data})
                            };
                            documents.push((path,data));
                        }
                        Err(e) if e.kind()==ErrorKind::NotFound=>(),
                        Err(_)=>self.warn("Check the plugin MCP configuration permissions and JSON in the original provider."),
                    }
                }
                for (path, data) in documents {
                    self.servers(
                        Document {
                            source: root.source,
                            path,
                            data,
                            project: root.project,
                            custom: root.custom,
                        },
                        personal,
                        local,
                        Some(&plugin),
                    );
                }
            }
        }
    }
}
