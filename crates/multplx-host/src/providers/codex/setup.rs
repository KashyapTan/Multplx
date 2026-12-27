//! No login side effects on Open. Codex owns credentials and OAuth callbacks.
use super::*;

// Delegation and scheduling belong to the host. Keep these restrictions
// local to this invocation, independent of the user's connector settings.
const HOST_OWNED: &[&str] = &["multi_agent", "multi_agent_v2", "goals"];
const PRIVATE_DISABLED: &[&str] = &["apps", "plugins", "skill_mcp_dependency_install"];

pub(super) fn profile_home(c: &Config) -> &std::path::Path {
    c.codex_home.as_deref().unwrap_or(&c.home)
}

pub(super) fn preview(c: &Config) -> bool {
    c.native_home.is_some() && c.probe && !c.native_login && c.account.is_none()
}

pub(super) fn validate(c: &Config) -> Result<()> {
    if c.provider != "codex"
        || !crate::providers::version::supported("codex", &c.version)
        || c.bridge.is_some()
    {
        return Err(Error::Unsupported);
    }
    if c.discovery && (!c.probe || !c.usage_only || c.existing_codex.is_none()) {
        return Err(Error::InvalidConfig);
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
    if c.existing_codex.is_none() && c.effort.as_deref() == Some("ultra") {
        return Err(Error::Model);
    }
    if c.resume.is_some() && !c.probe && (c.account.is_none() || key(&json!(c.resume)).is_err()) {
        return Err(Error::Resume);
    }
    if !c.native_disabled.is_empty()
        && (c.existing_codex.is_none()
            || c.probe
            || c.native_disabled.len() > MAX_EXCLUSIONS
            || c.native_disabled
                .iter()
                .any(|id| discovery::exclusion(id).is_none()))
    {
        return Err(Error::Policy);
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
    let native = c.existing_codex.is_some();
    if !native || !c.probe {
        crate::providers::policy::args(c, &mut args);
    }
    for feature in HOST_OWNED {
        args.extend(["-c".into(), format!("features.{feature}=false")]);
    }
    for flag in ["agents.enabled=false", "features.remote_control=false"] {
        args.extend(["-c".into(), flag.into()]);
    }
    if !native {
        // Preserve isolation when recovering a legacy private connection.
        for feature in PRIVATE_DISABLED {
            args.extend(["-c".into(), format!("features.{feature}=false")]);
        }
        let trust = format!(
            "projects={{{}={{trust_level=\"untrusted\"}}}}",
            json!(c.cwd)
        );
        for flag in [
            &trust[..],
            "skills.include_instructions=false",
            "features.shell_snapshot=false",
            "features.in_app_browser=false",
            "features.in_app_local_automation=false",
            "features.memories=false",
            "allow_login_shell=false",
            "model_provider=\"openai\"",
            "forced_login_method=\"chatgpt\"",
            "cli_auth_credentials_store=\"file\"",
        ] {
            args.extend(["-c".into(), flag.into()]);
        }
    }
    if !c.full_access && (!native || !c.probe) {
        for flag in [
            r#"approval_policy="on-request""#,
            r#"approvals_reviewer="user""#,
        ] {
            args.extend(["-c".into(), flag.into()]);
        }
    }
    if let Some(shell) = &c.codex_shell {
        shell.args(&mut args);
    }
    mcp::args(c, &mut args);
    for group in ["apps", "plugins", "mcp_servers"] {
        let settings = c
            .native_disabled
            .iter()
            .filter_map(|id| discovery::exclusion(id))
            .filter(|(kind, _)| *kind == group)
            .map(|(_, id)| format!("{}={{enabled=false}}", json!(id)))
            .collect::<Vec<_>>();
        if !settings.is_empty() {
            args.extend(["-c".into(), format!("{group}={{{}}}", settings.join(","))]);
        }
    }
    // Model and effort are public choices. Never put instructions or
    // credentials on argv. Saved threads can also require explicit overrides.
    if !c.implicit_model
        && let Some(model) = &c.model
    {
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

fn policy(c: &Config, v: &Value) -> Result<()> {
    if !v.is_object() {
        return Err(Error::Policy);
    }
    let native = c.existing_codex.is_some();
    if c.codex_shell.is_some() {
        shell::verify(c, &v["shell_environment_policy"])?;
    }
    // Account and catalog reads have no authority to start a thread.
    if native && c.probe {
        return Ok(());
    }
    if v["agents"]["enabled"] != false
        || HOST_OWNED.iter().any(|f| v["features"][f] != false)
        || v["features"]["remote_control"] == true
        || !crate::providers::policy::effective(c, v)
    {
        return Err(Error::Policy);
    }
    if native {
        for disable in &c.native_disabled {
            let (group, key) = discovery::exclusion(disable).ok_or(Error::Policy)?;
            if v[group][key]["enabled"] != false {
                return Err(Error::Policy);
            }
        }
        return Ok(());
    }
    if v["skills"]["include_instructions"] != false
        || v["features"]["skill_mcp_dependency_install"] != false
    {
        return Err(Error::CodexSkillIsolation);
    }
    if v["forced_login_method"] != "chatgpt"
        || PRIVATE_DISABLED.iter().any(|f| v["features"][f] != false)
        || v["model_provider"] != "openai"
        || v["cli_auth_credentials_store"] != "file"
        || v["projects"][c.cwd.to_str().ok_or(Error::InvalidConfig)?]["trust_level"] != "untrusted"
        || !v["notify"].is_null()
        || !v["openai_base_url"].is_null()
        || (!v["chatgpt_base_url"].is_null()
            && v["chatgpt_base_url"] != "https://chatgpt.com/backend-api/")
    {
        return Err(Error::Policy);
    }
    Ok(())
}

pub(super) fn quota(v: &Value) -> Result<()> {
    let limit = &v["rateLimits"];
    if v["ordinaryUsageAllowed"] == false
        || limit["spendControlReached"] == true
        || !limit["rateLimitReachedType"].is_null()
        || limit["rateLimitReached"] == true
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

    pub(super) fn authenticated(&mut self) -> Outputs {
        if self.config.existing_codex.is_some()
            && self.config.codex_workspace_approved
            && let Some(expected) = &self.config.account
        {
            self.identity.preserve_scope(expected)?;
        }
        let binding = self.identity.binding()?;
        match self.login_check.take() {
            Some(LoginCheck::Invalidated) => return Ok(self.recheck_login(Some(binding))),
            Some(LoginCheck::Rechecking(Some(first))) if first != binding => {
                return Err(Error::AccountChanged);
            }
            _ => {}
        }
        if self
            .config
            .account
            .as_ref()
            .is_some_and(|old| old != &binding)
        {
            return Err(if self.config.existing_codex.is_some() {
                Error::AccountChanged
            } else {
                Error::Auth
            });
        }
        if self.usage_probe.is_some() {
            return self.finish_usage();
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
        let mut out = vec![event(Event::Account(binding))];
        if self.config.probe
            && !self.config.usage_only
            && let Some(old) = self.identity.legacy()
        {
            out.push(event(Event::LegacyAccount(old)));
        }
        if self.config.discovery {
            self.discovery.preview(&mut out);
        }
        out.push(request);
        Ok(out)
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
                if self.config.existing_codex.is_some() {
                    if !v["config"]["model_provider"].is_null() {
                        self.provider = key(&v["config"]["model_provider"])?;
                    }
                    if self.model.is_empty()
                        && let Ok(model) = key(&v["config"]["model"])
                    {
                        self.model = model;
                        self.profile_default = true;
                    }
                }
                self.hooks.enabled = match &v["config"]["features"]["hooks"] {
                    Value::Null => true, // default in the supported Codex releases
                    Value::Bool(enabled) => *enabled,
                    _ => return Err(Error::CodexHooks),
                };
                if self.config.discovery {
                    self.discovery.configured(&v["config"]);
                }
                if !mcp::effective(&self.config, &v["config"]) {
                    return self.mcp_changed();
                }
                if !self.config.probe {
                    self.registrations.capture(&v["config"]);
                }
                self.request(Rpc::Requirements, json!({}))
            }
            Rpc::Requirements => {
                let r = v.get("requirements").ok_or(Error::Policy)?;
                if !r["allowLocal"].is_null() && r["allowLocal"] != true {
                    return Err(Error::CodexLocalPolicy);
                }
                if (!r.is_null() && !r.is_object())
                    || (self.config.full_access
                        && !crate::providers::policy::permits_full_access(&self.config, r))
                {
                    return Err(Error::Policy);
                }
                if self.config.existing_codex.is_none()
                    && !r["allowedLoginMethods"].is_null()
                    && !r["allowedLoginMethods"]
                        .as_array()
                        .is_some_and(|a| a.iter().any(|m| m == "chatgpt"))
                {
                    return Err(Error::CodexLoginPolicy);
                }
                if !r["allowedLoginMethods"].is_null() {
                    self.login_methods = Some(
                        r["allowedLoginMethods"]
                            .as_array()
                            .ok_or(Error::CodexLoginPolicy)?
                            .iter()
                            .filter_map(|v| v.as_str().map(str::to_owned))
                            .collect(),
                    );
                }
                self.registrations.requirements(r);
                self.hooks.requirements(r)?;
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
                if self.config.existing_codex.is_some() && v["requiresOpenaiAuth"] == false {
                    return Err(Error::AccountMetadata);
                }
                if matches!(self.login_check, Some(LoginCheck::Invalidated)) {
                    return Ok(self.recheck_login(None));
                }
                if self.login_check.is_some() {
                    return Err(Error::Auth);
                }
                if self.config.usage_only
                    || self.config.existing_codex.is_some()
                        && !preview(&self.config)
                        && (!self.config.native_login
                            || !self.config.probe
                            || self.config.account.is_some())
                {
                    return Err(Error::Auth);
                }
                if self.config.native_login
                    && self
                        .login_methods
                        .as_ref()
                        .is_some_and(|methods| !methods.iter().any(|m| m == "chatgpt"))
                {
                    return Err(Error::CodexLoginPolicy);
                }
                self.phase = Phase::SignedOut;
                return Ok(vec![event(Event::SignedOut)]);
            }
            Rpc::ConfirmLogout | Rpc::Account if v.get("account") == Some(&Value::Null) => {
                self.phase = Phase::Done;
                return Ok(vec![event(Event::LoggedOut)]);
            }
            Rpc::Account => {
                if self.login_check.is_some() && v["account"]["type"] != "chatgpt" {
                    return Err(Error::Auth);
                }
                if self.login_methods.as_ref().is_some_and(|methods| {
                    !methods.iter().any(|m| {
                        v["account"]["type"] == *m || m == "api" && v["account"]["type"] == "apiKey"
                    })
                }) {
                    return Err(Error::CodexLoginPolicy);
                }
                self.identity =
                    account::Identity::read(v, self.config.existing_codex.clone(), &self.provider)?;
                if !self.identity.needs_session() {
                    return self.authenticated();
                }
                self.request(
                    Rpc::Sessions,
                    json!({"refreshWorkspaceMetadata":self.config.existing_codex.is_some()}),
                )
            }
            Rpc::Sessions => {
                self.identity.session(
                    v,
                    self.config.codex_workspace_approved || preview(&self.config),
                )?;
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
                if self.config.usage_only
                    && !self.config.discovery
                    && self.config.existing_codex.is_some()
                    && self.identity.supports_usage()
                {
                    return self.read_usage(snapshot);
                }
                let mut out = vec![event(snapshot)];
                if self.config.probe {
                    if self.config.discovery {
                        self.begin_discovery(&mut out);
                        return Ok(out);
                    }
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
                } else if allowed == Some(true)
                    || (allowed.is_none() && self.config.existing_codex.is_some())
                {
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
        if self.config.native_login
            && self.config.existing_codex.is_some()
            && self.config.probe
            && self.config.account.is_none()
        {
            self.login_check = Some(LoginCheck::Initial);
        }
        Ok(vec![
            self.request(Rpc::Account, json!({"refreshToken":false})),
        ])
    }

    fn recheck_login(&mut self, first: Option<String>) -> Vec<Output> {
        self.login_check = Some(LoginCheck::Rechecking(first));
        vec![self.request(Rpc::Account, json!({"refreshToken":false}))]
    }

    fn models(&mut self, v: &Value) -> Outputs {
        for m in v["data"].as_array().ok_or(Error::Model)? {
            if m["hidden"] == true {
                continue;
            }
            let Ok(name) = key(&m["model"]) else {
                continue;
            };
            self.model_labels
                .record(&self.config, &name, &m["displayName"]);
            if m["isDefault"] == true {
                if let Some(previous) = &self.catalog_default {
                    self.ambiguous_default |= previous != &name;
                } else {
                    self.catalog_default = Some(name.clone());
                    if self.model.is_empty() {
                        self.model = name.clone();
                    }
                }
            }
            if m["inputModalities"]
                .as_array()
                .is_some_and(|a| a.iter().any(|m| m == "image"))
            {
                self.images.insert(name.clone());
            }
            let tiers = m["serviceTiers"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|t| key(&t["id"]).ok())
                .collect::<Vec<_>>();
            if !tiers.is_empty() {
                self.tiers.entry(name.clone()).or_insert(tiers);
            }
            let efforts = m["supportedReasoningEfforts"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|e| key(&e["reasoningEffort"]).ok())
                .filter(|e| self.config.existing_codex.is_some() || e != "ultra")
                .collect::<Vec<_>>();
            // Clearing an explicit effort must restore the verified model
            // default, even when a saved thread remembers an older choice.
            if self.config.apply_preferences
                && name == self.model
                && self.config.effort.is_none()
                && !efforts.is_empty()
            {
                self.config.effort = Some(key(&m["defaultReasoningEffort"])?);
            }
            self.models.entry(name).or_insert(efforts);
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
            if (self.config.implicit_model || self.config.model.is_none())
                && !self.profile_default
                && self.ambiguous_default
                || self
                    .config
                    .model
                    .as_ref()
                    .is_some_and(|model| model != &self.model)
            {
                return Err(Error::Model);
            }
            if self.config.options.iter().any(|(id, value)| {
                id != "serviceTier"
                    || self
                        .tiers
                        .get(&self.model)
                        .is_none_or(|tiers| !tiers.contains(value))
            }) {
                return Err(Error::Model);
            }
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
        // A hidden or removed preference cannot hide the rest of the catalog.
        // This orders a probe only. Dispatch still requires an exact match.
        let preferred = if self.config.probe
            && self.config.existing_codex.is_some()
            && !self.models.contains_key(&self.model)
        {
            self.catalog_default.as_ref()
        } else {
            Some(&self.model)
        };
        if let Some(index) = order.iter().position(|m| Some(m) == preferred) {
            order[..=index].rotate_right(1);
        } else if self.config.probe && self.config.existing_codex.is_none() {
            return Err(Error::Model);
        }
        let mut out = vec![event(Event::Models(order))];
        self.model_labels.emit(&mut out);
        if self.config.model_labels_only {
            self.phase = Phase::Done;
            out.push(event(Event::Probed));
            return Ok(out);
        }
        for (model, efforts) in &self.models {
            out.push(event(Event::Efforts {
                model: model.clone(),
                efforts: efforts.clone(),
            }));
        }
        for (model, values) in &self.tiers {
            out.push(event(Event::Controls {
                model: model.clone(),
                controls: vec![crate::protocol::ModelControl {
                    id: "serviceTier".into(),
                    name: "Service tier".into(),
                    category: Some("serviceTier".into()),
                    current: None,
                    values: values.clone(),
                    groups: Default::default(),
                }],
            }));
        }
        out.push(self.request(Rpc::Quota, json!({"supportsLunaReserve":false})));
        Ok(out)
    }
}
