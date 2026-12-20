//! No login side effects on Open. Codex owns credentials and OAuth callbacks.
use super::*;

// Only switches forced off at launch and verified on config/read are
// eligible for reuse regardless of the profile's own feature selection.
const DISABLED: &[&str] = &[
    "multi_agent",
    "multi_agent_v2",
    "apps",
    "plugins",
    "skill_mcp_dependency_install",
    "goals",
];
const SHARED_DISABLED: &[&str] = &[
    "mcp_connection_sharing",
    "remote_plugin",
    "auth_elicitation",
    "api_key_model_discovery",
    "local_thread_store_compression",
    "background_paginated_rollout_migration",
];

pub(crate) fn suppressed_feature(name: &str) -> bool {
    DISABLED.contains(&name) || SHARED_DISABLED.contains(&name)
}

pub(super) fn profile_home(c: &Config) -> &std::path::Path {
    c.codex_home.as_deref().unwrap_or(&c.home)
}

pub(super) fn validate(c: &Config) -> Result<()> {
    if c.provider != "codex"
        || !crate::providers::version::supported("codex", &c.version)
        || c.bridge.is_some()
    {
        return Err(Error::Unsupported);
    }
    if c.verify_checkpoint && (c.resume.is_none() || c.probe || c.apply_preferences) {
        return Err(Error::Policy);
    }
    if c.full_access && (c.probe || c.account.is_none()) {
        return Err(Error::Policy);
    }
    if !c.home.is_absolute()
        || !c.cwd.is_absolute()
        || c.home.to_str().is_none()
        || c.cwd.to_str().is_none_or(|s| s.contains(char::is_control))
        || (c.writable && (c.home.starts_with(&c.cwd) || c.cwd.starts_with(&c.home)))
    {
        return Err(Error::InvalidConfig);
    }
    if (c.logout || c.usage_only)
        && (!c.probe || c.account.is_none() || c.resume.is_some() || (c.logout && c.usage_only))
    {
        return Err(Error::InvalidConfig);
    }
    if let Some(profile) = c.existing_codex.as_deref() {
        // Only the registry selects a profile and pins its source. The
        // provider owns its credential store, refresh and login lifecycle.
        let home = c.codex_home.as_deref().ok_or(Error::InvalidConfig)?;
        let digest = |value: &str| {
            value.len() == 64
                && value
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        };
        if !digest(profile)
            || !matches!(c.codex_store.as_deref(), Some("file" | "auto" | "keyring"))
            || !home.is_absolute()
            || home.to_str().is_none_or(|p| p.contains(char::is_control))
            || home
                .components()
                .any(|c| c == std::path::Component::ParentDir)
            || [&c.home, &c.cwd]
                .iter()
                .any(|p| p.starts_with(home) || home.starts_with(p))
            || c.logout
            || !c.mcp_servers.is_empty()
            || (!c.probe
                && (c.account.is_none()
                    || c.cwd.starts_with(&c.home)
                    || c.home.starts_with(&c.cwd)))
            || c.account
                .as_deref()
                .is_some_and(|id| !id.strip_prefix("cli:").is_some_and(digest))
        {
            return Err(Error::InvalidConfig);
        }
    } else if c.codex_shell.is_some()
        || c.codex_home.is_some()
        || c.codex_store.is_some()
        || c.account
            .as_deref()
            .is_some_and(|id| id.starts_with("cli:"))
    {
        return Err(Error::Auth);
    }
    if c.effort.as_deref() == Some("ultra") {
        return Err(Error::Model);
    }
    if c.resume.is_some() && !c.probe && (c.account.is_none() || key(&json!(c.resume)).is_err()) {
        return Err(Error::Resume);
    }
    mcp::validate(c)?;
    let mut names = BTreeSet::new();
    for tool in &c.tools {
        let name = text(&tool["name"])?;
        if !name.starts_with("mx_")
            || !names.insert(name)
            || tool["inputSchema"]["type"] != "object"
            || !tool["description"].is_string()
        {
            return Err(Error::InvalidConfig);
        }
    }
    crate::providers::policy::validate(c)
}

pub(super) fn args(c: &Config) -> Vec<String> {
    let mut args = vec!["app-server".into(), "--listen".into(), "stdio://".into()];
    // Without an explicit trust decision, thread/start with a writable cwd
    // persists trust in the provider home. Keep project config disabled even
    // when the user authorized edits to the checkout.
    let trust = format!(
        "projects={{{}={{trust_level=\"untrusted\"}}}}",
        json!(c.cwd)
    );
    crate::providers::policy::args(c, &mut args);
    for feature in DISABLED {
        args.extend(["-c".into(), format!("features.{feature}=false")]);
    }
    for flag in [
        &trust[..],
        "agents.enabled=false",
        "skills.include_instructions=false",
        "features.shell_snapshot=false",
        "features.in_app_browser=false",
        "features.in_app_local_automation=false",
        "features.remote_control=false",
        "features.memories=false",
        "allow_login_shell=false",
        "model_provider=\"openai\"",
    ] {
        args.extend(["-c".into(), flag.into()]);
    }
    if !c.full_access {
        for flag in [
            r#"approval_policy="on-request""#,
            r#"approvals_reviewer="user""#,
        ] {
            args.extend(["-c".into(), flag.into()]);
        }
    }
    // Forced login constraints may cause Codex to invalidate a mismatched
    // login. Only use such constraints for an app-owned private login.
    if c.existing_codex.is_none() {
        args.extend(["-c".into(), "forced_login_method=\"chatgpt\"".into()]);
        args.extend(["-c".into(), "cli_auth_credentials_store=\"file\"".into()]);
    } else {
        if let Some(shell) = &c.codex_shell {
            shell.args(&mut args);
        }
        // A personal notifier is independent of Codex's trusted hook system.
        // Suppress it inside this process without changing the CLI profile.
        args.extend(["-c".into(), "notify=[]".into()]);
        for feature in SHARED_DISABLED {
            args.extend(["-c".into(), format!("features.{feature}=false")]);
        }
    }
    mcp::args(c, &mut args);
    // Model and effort are public choices. Never put instructions or
    // credentials on argv. Saved threads can also require explicit overrides.
    if let Some(model) = &c.model {
        args.extend(["-c".into(), format!("model={}", json!(model))]);
    }
    if let Some(effort) = &c.effort {
        args.extend([
            "-c".into(),
            format!("model_reasoning_effort={}", json!(effort)),
        ]);
    }
    args
}

// Selection metadata persists in config/read even for disabled connectors.
// No plugin, notification command or external MCP server may be inherited.
fn records(value: &Value, allowed: impl Fn(&str, &Value) -> bool) -> bool {
    value.is_null()
        || value.as_object().is_some_and(|entries| {
            entries.values().all(|row| {
                row.as_object()
                    .is_some_and(|fields| fields.iter().all(|(key, value)| allowed(key, value)))
            })
        })
}

// App settings are inert when features.apps is false. Check the same closed
// schema before launch and after the vendor has expanded defaults.
pub(crate) fn app_preferences(apps: &Value) -> bool {
    records(apps, |key, value| match key {
        "enabled" | "destructive_enabled" | "open_world_enabled" | "default_tools_enabled" => {
            value.is_null() || value.is_boolean()
        }
        "default_tools_approval_mode" | "approvals_reviewer" => {
            value.is_null() || value.is_string()
        }
        "omit_tools_from" => {
            value.is_null()
                || value
                    .as_array()
                    .is_some_and(|a| a.iter().all(Value::is_string))
        }
        "tools" | "links" => records(value, |key, item| match key {
            "enabled" => item.is_null() || item.is_boolean(),
            "approval_mode" | "default_tools_approval_mode" | "approvals_reviewer" => {
                item.is_null() || item.is_string()
            }
            _ => false,
        }),
        _ => false,
    })
}

// Skill opt-outs and bundled selection may be retained by Codex, but the
// personal catalog must not be automatically added to model instructions.
pub(crate) fn skill_preferences(skills: &Value) -> bool {
    skills.as_object().is_some_and(|settings| {
        settings.iter().all(|(key, value)| match key.as_str() {
            "include_instructions" => value.is_boolean(),
            "bundled" => value
                .as_object()
                .is_some_and(|fields| fields.iter().all(|(k, v)| k == "enabled" && v.is_boolean())),
            "config" => value.as_array().is_some_and(|rows| {
                rows.iter().all(|row| {
                    row["enabled"].is_boolean()
                        && (row["path"].is_string() || row["name"].is_string())
                        && row.as_object().is_some_and(|r| {
                            r.iter().all(|(key, value)| match key.as_str() {
                                "path" | "name" => value.as_str().is_some_and(|s| {
                                    !s.is_empty() && !s.contains(char::is_control)
                                }),
                                "enabled" => true,
                                _ => false,
                            })
                        })
                })
            }),
            _ => false,
        })
    })
}

fn inactive_extensions(v: &Value) -> bool {
    let plugins = records(&v["plugins"], |key, value| match key {
        "enabled" | "auto_provision" => value.is_boolean(),
        "remote_plugin_id" | "release_id" => value.is_string(),
        _ => false,
    });
    let hooks = v["hooks"].is_null()
        || v["hooks"].as_object().is_some_and(|events| {
            events.iter().all(|(event, handlers)| {
                if event == "state" {
                    records(handlers, |key, value| match key {
                        "enabled" => value.is_boolean(),
                        "trusted_hash" | "trusted_content_hash" => value.is_string(),
                        _ => false,
                    })
                } else {
                    handlers.as_array().is_some_and(Vec::is_empty)
                }
            })
        });
    plugins && hooks
}

fn policy(c: &Config, v: &Value) -> Result<()> {
    if !skill_preferences(&v["skills"])
        || v["skills"]["include_instructions"] != false
        || v["features"]["skill_mcp_dependency_install"] != false
    {
        return Err(Error::CodexSkillIsolation);
    }
    if c.existing_codex.is_some() {
        if v["allow_login_shell"] != false {
            return Err(Error::CodexPreference("allow_login_shell in config.toml"));
        }
        shell::verify(c, &v["shell_environment_policy"])?;
        let inherited = ["profiles", "model_providers"];
        if !v["forced_login_method"].is_null() || !v["forced_chatgpt_workspace_id"].is_null() {
            return Err(Error::CodexLoginPolicy);
        }
        if !app_preferences(&v["apps"]) || v["features"]["apps"] != false {
            return Err(Error::CodexApps);
        }
        if !v["notify"].is_null() && v["notify"] != json!([]) {
            return Err(Error::CodexNotify);
        }
        if !v["profile"].is_null()
            || !inactive_extensions(v)
            || SHARED_DISABLED.iter().any(|f| v["features"][f] != false)
            || [
                "instructions",
                "model_instructions_file",
                "developer_instructions",
                "compact_prompt",
                "shell",
                "shell_environment_policy_override",
                "model_catalog_json",
            ]
            .iter()
            .any(|k| !v[k].is_null())
            || inherited
                .iter()
                .any(|k| !v[k].is_null() && !v[k].as_object().is_some_and(|t| t.is_empty()))
        {
            return Err(Error::Policy);
        }
    } else if v["forced_login_method"] != "chatgpt" {
        return Err(Error::Policy);
    }
    if v["agents"]["enabled"] != false
        || DISABLED.iter().any(|f| v["features"][f] != false)
        || v["model_provider"] != "openai"
        // Compare the configured storage policy. In Auto the provider owns
        // the secure-store choice and fallback. We never resolve it ourselves.
        || v["cli_auth_credentials_store"] != c.codex_store.as_deref().unwrap_or("file")
        || !crate::providers::policy::effective(c, v)
        || v["projects"][c.cwd.to_str().ok_or(Error::InvalidConfig)?]["trust_level"] != "untrusted"
        || (c.existing_codex.is_none() && !v["notify"].is_null())
        || !v["openai_base_url"].is_null()
        || (!v["chatgpt_base_url"].is_null()
            && v["chatgpt_base_url"] != "https://chatgpt.com/backend-api/")
    {
        return Err(Error::Policy);
    }
    Ok(())
}

// A shared credential must never be reconfigured by a managed endpoint,
// login or store override. Only accept requirements checked by this adapter.
fn shared_requirements(r: &Value) -> bool {
    r.is_null()
        || r.as_object().is_some_and(|fields| {
            fields.iter().all(|(key, value)| {
                value.is_null()
                    || match key.as_str() {
                        "hooks" | "allowedLoginMethods" | "allowLocal" => true,
                        "allowManagedHooksOnly" => value.is_boolean(),
                        "featureRequirements" => value.as_object().is_some_and(|m| {
                            m.iter()
                                .all(|(key, value)| key == "hooks" && value.is_boolean())
                        }),
                        _ => false,
                    }
            })
        })
}

pub(super) fn quota(v: &Value) -> Result<()> {
    let limit = &v["rateLimits"];
    if !limit.is_object() {
        return Err(Error::Protocol);
    }
    if v["ordinaryUsageAllowed"] == false
        || limit["spendControlReached"] == true
        || !limit["rateLimitReachedType"].is_null()
        || ["primary", "secondary"].iter().any(|field| {
            limit[field]["usedPercent"]
                .as_f64()
                .is_some_and(|p| p >= 100.)
        })
    {
        return Err(Error::Quota);
    }
    Ok(())
}

impl Adapter {
    pub(super) fn prepare_submission(&mut self) -> Output {
        // Ready allows the host to durably mark the queued input as sent.
        // Recheck the CLI owner after opening or resuming the thread, before
        // accepting any prompt or attachments from the host.
        if self.config.existing_codex.is_some() {
            self.phase = Phase::Confirming;
            self.request(Rpc::Account, json!({"refreshToken":false}))
        } else {
            self.ready()
        }
    }

    fn ready(&mut self) -> Output {
        self.phase = Phase::Ready;
        event(Event::Ready {
            session: self.session.clone(),
            model: self.model.clone(),
        })
    }

    fn authenticated(&mut self) -> Outputs {
        let binding = self.identity.binding()?;
        if self
            .config
            .account
            .as_ref()
            .is_some_and(|old| old != &binding)
        {
            return Err(Error::Auth);
        }
        if self.phase == Phase::Confirming {
            return Ok(vec![self.ready()]);
        }
        if self.config.logout {
            self.phase = Phase::LoggingOut;
            return Ok(vec![self.request(Rpc::Logout, json!({}))]);
        }
        let request = if self.config.usage_only {
            self.request(Rpc::Quota, json!({"supportsLunaReserve":false}))
        } else {
            self.request(Rpc::Models, json!({"limit":100}))
        };
        Ok(vec![event(Event::Account(binding)), request])
    }

    pub(super) fn setup(&mut self, rpc: Rpc, v: &Value) -> Outputs {
        let next = match rpc {
            Rpc::Init => {
                if v["codexHome"] != json!(profile_home(&self.config))
                    || !text(&v["userAgent"])?
                        .starts_with(&format!("multplx/{} ", self.config.version))
                {
                    return Err(Error::Unsupported);
                }
                return Ok(vec![
                    Output::Send(json!({"method":"initialized","params":{}})),
                    self.request(
                        Rpc::ConfigRead,
                        json!({"cwd":self.config.cwd,"includeLayers":false}),
                    ),
                ]);
            }
            Rpc::ConfigRead => {
                policy(&self.config, &v["config"])?;
                self.hooks.enabled = match &v["config"]["features"]["hooks"] {
                    Value::Null => true, // default in the supported Codex releases
                    Value::Bool(enabled) => *enabled,
                    _ => return Err(Error::CodexHooks),
                };
                if !mcp::effective(&self.config, &v["config"]) {
                    return self.mcp_changed();
                }
                self.request(Rpc::Requirements, json!({}))
            }
            Rpc::Requirements => {
                let r = v.get("requirements").ok_or(Error::Policy)?;
                if (!r.is_null() && !r.is_object())
                    || (self.config.full_access
                        && !crate::providers::policy::permits_full_access(&self.config, r))
                {
                    return Err(Error::Policy);
                }
                if !r["allowLocal"].is_null() && r["allowLocal"] != true {
                    return Err(Error::CodexLocalPolicy);
                }
                if !r["allowedLoginMethods"].is_null()
                    && !r["allowedLoginMethods"]
                        .as_array()
                        .is_some_and(|a| a.iter().any(|m| m == "chatgpt"))
                {
                    return Err(Error::CodexLoginPolicy);
                }
                self.hooks.requirements(r)?;
                if self.config.existing_codex.is_some() && !shared_requirements(r) {
                    return Err(Error::CodexManagedProfile);
                }
                if self.hooks.enabled {
                    self.request(Rpc::Hooks, json!({"cwds":[self.config.cwd]}))
                } else {
                    self.request(Rpc::Account, json!({"refreshToken":false}))
                }
            }
            Rpc::Hooks => {
                self.hooks.inspect(&self.config, v)?;
                self.request(Rpc::Account, json!({"refreshToken":false}))
            }
            Rpc::Account if v.get("account") == Some(&Value::Null) && !self.config.logout => {
                if self.config.usage_only || self.config.existing_codex.is_some() {
                    return Err(Error::Auth);
                }
                self.phase = Phase::SignedOut;
                return Ok(vec![event(Event::SignedOut)]);
            }
            Rpc::ConfirmLogout | Rpc::Account if v.get("account") == Some(&Value::Null) => {
                self.phase = Phase::Done;
                return Ok(vec![event(Event::LoggedOut)]);
            }
            Rpc::Account => {
                self.identity = account::Identity::read(v, self.config.existing_codex.clone())?;
                if !self.identity.needs_session() {
                    return self.authenticated();
                }
                self.request(
                    Rpc::Sessions,
                    json!({"refreshWorkspaceMetadata":self.config.existing_codex.is_some()}),
                )
            }
            Rpc::Sessions => {
                self.identity
                    .session(v, self.config.codex_workspace_approved)?;
                return self.authenticated();
            }
            Rpc::Logout => self.request(Rpc::ConfirmLogout, json!({"refreshToken":false})),
            Rpc::ConfirmLogout => return Err(Error::Auth),
            Rpc::Login => {
                if v["type"] != "chatgpt" {
                    return Err(Error::Billing);
                }
                self.login = Some(key(&v["loginId"])?);
                if self.phase == Phase::Cancel {
                    return self.cancel_login();
                }
                let url = text(&v["authUrl"])?;
                if !url.starts_with("https://auth.openai.com/")
                    || url.len() > 8192
                    || url.contains(char::is_whitespace)
                    || url.contains(char::is_control)
                {
                    return Err(Error::Auth);
                }
                return Ok(vec![event(Event::LoginUrl(url.into()))]);
            }
            Rpc::Cancel => {
                if v["status"] != "canceled" {
                    return Err(Error::Auth);
                }
                self.login = None;
                self.phase = Phase::SignedOut;
                return Ok(vec![event(Event::SignedOut)]);
            }
            Rpc::Models => return self.models(v),
            Rpc::Quota => {
                let (snapshot, allowed) = self.identity.usage(v)?;
                let mut out = vec![event(snapshot)];
                if self.config.probe {
                    self.phase = Phase::Done;
                    if !self.config.usage_only {
                        let mut label = self.identity.display();
                        if self.hooks.managed {
                            label.push_str(" · Managed hooks");
                        }
                        if self.hooks.automatic_approval {
                            out.push(event(Event::AutomaticApproval));
                        }
                        out.push(event(Event::AccountDisplay(label)));
                    }
                    out.push(event(Event::Probed));
                } else if allowed == Some(true) {
                    out.extend(self.open_thread()?);
                } else {
                    self.phase = Phase::Done;
                    out.push(event(Event::Blocked(if allowed.is_some() {
                        Error::Quota
                    } else {
                        Error::Billing
                    })));
                }
                return Ok(out);
            }
            _ => return Err(Error::Protocol),
        };
        Ok(vec![next])
    }

    pub(super) fn cancel_login(&mut self) -> Outputs {
        self.phase = Phase::Cancel;
        if self.login.is_none() {
            return Ok(vec![]);
        }
        Ok(vec![
            self.request(Rpc::Cancel, json!({"loginId":self.login})),
        ])
    }
    pub(super) fn login_completed(&mut self, p: &Value) -> Outputs {
        if self.login.is_none() || p["loginId"] != json!(self.login) {
            return Err(Error::Stale);
        }
        if self.phase == Phase::Cancel {
            // A failed login notification can accompany cancellation. A
            // successful one contradicts cancellation, even if the RPC wins.
            if p["success"] != false {
                return Err(Error::Auth);
            }
            return Ok(vec![]);
        }
        if self.phase != Phase::Login || p["success"] != true {
            return Err(Error::Auth);
        }
        self.login = None;
        self.phase = Phase::Opening;
        Ok(vec![
            self.request(Rpc::Account, json!({"refreshToken":false})),
        ])
    }

    fn models(&mut self, v: &Value) -> Outputs {
        for m in v["data"].as_array().ok_or(Error::Model)? {
            if m["hidden"] == true {
                continue;
            }
            let name = key(&m["model"])?;
            if m["isDefault"] == true && self.model.is_empty() {
                self.model = name.clone();
            }
            if m["inputModalities"]
                .as_array()
                .is_some_and(|a| a.iter().any(|m| m == "image"))
            {
                self.images.insert(name.clone());
            }
            let efforts = m["supportedReasoningEfforts"]
                .as_array()
                .ok_or(Error::Model)?
                .iter()
                .map(|e| key(&e["reasoningEffort"]))
                .filter(|e| !matches!(e,Ok(s) if s=="ultra"))
                .collect::<Result<Vec<_>>>()?;
            // Clearing an explicit effort must restore the verified model
            // default, even when a saved thread remembers an older choice.
            if self.config.apply_preferences
                && name == self.model
                && self.config.effort.is_none()
                && !efforts.is_empty()
            {
                self.config.effort = Some(key(&m["defaultReasoningEffort"])?);
            }
            if self.models.insert(name, efforts).is_some() {
                return Err(Error::Model);
            }
        }
        if let Some(cursor) = v["nextCursor"].as_str() {
            if self.next > 64 {
                return Err(Error::Oversize);
            }
            return Ok(vec![
                self.request(Rpc::Models, json!({"cursor":cursor,"limit":100})),
            ]);
        }
        if self.models.is_empty() {
            return Err(Error::Model);
        }
        if !self.config.probe {
            let supported = self.models.get(&self.model).ok_or(Error::Model)?;
            if self
                .config
                .effort
                .as_ref()
                .is_some_and(|e| !supported.contains(e))
            {
                return Err(Error::Model);
            }
        }
        // The host uses the first entry for Account default. Preserve
        // Codex's explicit selection ahead of the alphabetic list.
        let mut order: Vec<_> = self.models.keys().cloned().collect();
        if let Some(index) = order.iter().position(|m| m == &self.model) {
            order[..=index].rotate_right(1);
        } else if self.config.probe {
            return Err(Error::Model);
        }
        let mut out = vec![event(Event::Models(order))];
        for (model, efforts) in &self.models {
            out.push(event(Event::Efforts {
                model: model.clone(),
                efforts: efforts.clone(),
            }));
        }
        out.push(self.request(Rpc::Quota, json!({"supportsLunaReserve":false})));
        Ok(out)
    }
}
