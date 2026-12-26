use super::*;
use std::{collections::BTreeSet, path::Path};

mod ambient;
mod credentials;
pub(crate) use credentials::check_credentials;
pub(super) use credentials::fixture;

mod inventory;
#[cfg(test)]
mod tests;

pub(crate) fn supports_cli_login() -> bool {
    true
}

fn profile_pin(config: &Config, profile: &Path) -> Result<String, Error> {
    let home = config.native_home.as_ref().ok_or(Error::Policy)?;
    if !crate::providers::version::supported("cursor", &config.version)
        || config.provider != "cursor"
        || !home.is_absolute()
        || !profile.is_absolute()
        || profile.components().any(|c| c == Component::ParentDir)
        || profile == home
        || profile.starts_with(&config.home)
    {
        return Err(Error::Policy);
    }
    // Pin the selected directory, not its mutable contents. A replacement
    // at the same path must not inherit standing consent or saved sessions.
    use std::os::unix::fs::MetadataExt;
    let meta = profile.symlink_metadata().map_err(|_| Error::Auth)?;
    if !meta.is_dir() || meta.uid() != nix::unistd::Uid::effective().as_raw() {
        return Err(Error::Policy);
    }
    let mut hash = Sha256::new();
    hash.update(meta.dev().to_le_bytes());
    hash.update(meta.ino().to_le_bytes());
    hash.update(b"cursor-cli\0");
    hash.update(home.as_os_str().as_encoded_bytes());
    hash.update([0]);
    hash.update(profile.as_os_str().as_encoded_bytes());
    // Project state and trust markers may be in a different tree from
    // settings (notably with XDG_CONFIG_HOME). Never transfer a profile
    // grant across a change of that tree. The CLI can create it on login.
    let data = crate::providers::driver::environment::cursor_data(home)?;
    if data != profile {
        if data == *home || data.starts_with(&config.home) {
            return Err(Error::Policy);
        }
        hash.update([0]);
        hash.update(data.as_os_str().as_encoded_bytes());
    }
    Ok(format!("{:x}", hash.finalize()))
}

pub(crate) fn use_cli_profile(config: &mut Config, profile: &Path) -> Result<String, Error> {
    if config.existing_native.is_some() || config.cursor_home.is_some() || config.private_login {
        return Err(Error::Policy);
    }
    let pin = profile_pin(config, profile)?;
    config.cursor_home = Some(profile.to_path_buf());
    Ok(pin)
}
/// Only a user decision on the host's exact verified directory can request
/// the CLI's persistent trust marker. The CLI owns pre-existing trust.
pub(crate) fn workspace_approval(profile: &str, cwd: &Path) -> Result<String, Error> {
    use std::os::unix::fs::MetadataExt;
    if profile.len() != 64
        || !profile.bytes().all(|c| c.is_ascii_hexdigit())
        || !cwd.is_absolute()
        || cwd.parent().is_none()
        || cwd.canonicalize().map_err(|_| Error::CursorWorkspace)? != cwd
    {
        return Err(Error::CursorWorkspace);
    }
    let meta = cwd.symlink_metadata().map_err(|_| Error::CursorWorkspace)?;
    if !meta.is_dir() || meta.uid() != nix::unistd::Uid::effective().as_raw() {
        return Err(Error::CursorWorkspace);
    }
    let mut hash = Sha256::new();
    hash.update(b"cursor-workspace-v1\0");
    hash.update(profile.as_bytes());
    hash.update(meta.dev().to_le_bytes());
    hash.update(meta.ino().to_le_bytes());
    hash.update(cwd.as_os_str().as_encoded_bytes());
    Ok(format!("{:x}", hash.finalize()))
}

fn check_workspace(config: &Config) -> Result<(), Error> {
    let Some(expected) = &config.cursor_workspace_approval else {
        return Ok(());
    };
    let pin = config.existing_native.as_deref().ok_or(Error::Policy)?;
    let profile = config
        .cursor_home
        .as_deref()
        .ok_or(Error::CursorWorkspace)?;
    if config.probe
        || config.verify_checkpoint
        || config.account.is_none()
        || config
            .native_home
            .as_ref()
            .is_none_or(|home| home.starts_with(&config.cwd))
        || &workspace_approval(pin, &config.cwd)? != expected
    {
        return Err(Error::CursorWorkspace);
    }
    config.check_profile_cwd(profile)
}

pub(crate) fn check_cli_launch(config: &Config) -> Result<(), Error> {
    // Keep stale grants invalid. A valid grant for an overlapping checkout
    // must still pass the independent identity and policy checks below.
    let workspace = check_workspace(config);
    if workspace != Err(Error::ProjectProfileOverlap) {
        workspace?;
    }
    let native = match (&config.existing_native, &config.cursor_home) {
        (None, None) if config.native_home.is_none() && !config.native_login => false,
        (Some(pin), Some(profile)) if !config.private_login => {
            if pin != &profile_pin(config, profile)? {
                return Err(Error::Auth);
            }
            true
        }
        _ => return Err(Error::Unsupported),
    };
    if config.native_login && (!config.probe || config.usage_only) {
        return Err(Error::Policy);
    }
    if config.usage_only && (!native || !config.probe || config.account.is_none()) {
        return Err(Error::Policy);
    }
    if config.discovery && (!native || !config.probe) {
        return Err(Error::Policy);
    }
    if config.retry_private_login
        || config.existing_codex.is_some()
        || config.codex_home.is_some()
        || config.codex_store.is_some()
        || config.claude_home.is_some()
        || config.logout
    {
        return Err(Error::Unsupported);
    }
    if !crate::providers::version::cursor_agent(&config.version) {
        if config.cursor_mcp.is_some() {
            return Err(Error::Policy);
        }
        return workspace;
    }
    // The host has already bound this connection to a verified account.
    // A turn must never choose a new account from the current CLI state.
    if !config.probe && config.account.is_none() {
        return Err(Error::Auth);
    }
    if config.writable && config.role != "implementer" {
        return Err(Error::Policy);
    }
    if !config.mcp_servers.is_empty()
        || config.bridge.is_some()
        || config.probe && (!config.tools.is_empty() || config.cursor_mcp.is_some())
        || config.tools.is_empty() && config.cursor_mcp.is_some()
    {
        return Err(Error::Policy);
    }
    if config.executable.file_name().is_none()
        || !config.executable.is_absolute()
        || config.executable.to_str().is_none()
    {
        return Err(Error::InvalidConfig);
    }
    // The native CLI owns normal settings, managed hooks and trust policy.
    // Keep isolation checks only for legacy private sessions.
    if native {
        workspace
    } else {
        ambient::check(config)
    }
}

#[derive(Default)]
pub(super) struct Agent {
    checked: bool,
    pub(super) reconfirmed: bool,
    pub(super) needs_login: bool,
    legacy: Option<String>,
    usage: crate::protocol::UsageDetails,
    pages: BTreeSet<String>,
    found: bool,
    pub(super) authenticated: bool,
    display: Option<String>,
    pub(super) changes: BTreeSet<String>,
    pub(super) questions: questions::Questions,
}

impl Agent {
    pub(super) fn capabilities(&self) -> Result<Value, Error> {
        if !self.checked || self.needs_login {
            return Err(Error::Auth);
        }
        Ok(
            json!({"session":{"configOptions":{"boolean":{}}},"_meta":{"parameterizedModelPicker":true}}),
        )
    }
}

fn part(v: &Value) -> Result<String, Error> {
    match v {
        Value::String(s) if identifier(s) => Ok(s.clone()),
        Value::Number(n) if n.is_u64() => Ok(n.to_string()),
        _ => Err(Error::Auth),
    }
}

fn masked(v: &Value) -> Option<String> {
    let (name, domain) = v.as_str()?.split_once('@')?;
    let first = |s: &str| s.chars().next().filter(|c| c.is_alphanumeric());
    Some(format!("{}…@{}…", first(name)?, first(domain)?))
}

fn identity(home: Option<&Path>, uid: &str, team: &str) -> String {
    let mut digest = Sha256::new();
    digest.update(b"cursor-agent\0");
    if let Some(path) = home {
        digest.update(path.as_os_str().as_encoded_bytes());
    }
    digest.update([0]);
    digest.update(uid);
    digest.update([0]);
    digest.update(team);
    let prefix = if home.is_none() { "cli:" } else { "" };
    format!("{prefix}cursor-{:x}", digest.finalize())
}

impl Adapter {
    pub(super) fn entrypoint(&self) -> String {
        self.config
            .executable
            .with_file_name("index.js")
            .display()
            .to_string()
    }

    pub(super) fn read_status(&mut self, code: i32, v: Value) -> Result<(), Error> {
        let agent = self.agent.as_mut().ok_or(Error::Unsupported)?;
        let native = self.config.existing_native.is_some();
        let reconfirm = native
            && self.phase == Phase::Opening
            && !agent.reconfirmed
            && agent.authenticated
            && self.config.account.is_some();
        if code != 0
            || !reconfirm
                && (!matches!(self.phase, Phase::New | Phase::Catalog) || agent.authenticated)
        {
            return Err(Error::Auth);
        }
        if native {
            if let Some(error) = v["message"].as_str().and_then(super::failure) {
                return Err(error);
            }
            if v["hasApiKey"] == true
                || v["authMethod"]
                    .as_str()
                    .is_some_and(|m| matches!(m, "api_key" | "api-key"))
            {
                return Err(Error::CursorCredential);
            }
        }
        // For a native login, require the standalone vendor login to exit
        // and a fresh authenticated status before starting ACP.
        let needs_login = (v["status"] == "unauthenticated" && v["hasAccessToken"] == false)
            || (v["status"] == "partially-authenticated" && v["hasAccessToken"] == true);
        if needs_login
            && v["isAuthenticated"] == false
            && v["hasRefreshToken"] == false
            && v["userInfo"].is_null()
            && self.phase == Phase::New
            && self.config.probe
            && (self.config.private_login || self.config.native_login)
            && self.config.account.is_none()
            && !agent.checked
        {
            agent.checked = true;
            agent.needs_login = native;
            return Ok(());
        }
        if v["status"] != "authenticated"
            || v["isAuthenticated"] != true
            || v["hasAccessToken"] != true
            || v["hasRefreshToken"] != true
        {
            return Err(Error::Auth);
        }
        // The CLI may report authenticated even when getMe failed. Missing
        // userInfo is never enough to bind a new or restored conversation.
        let user = &v["userInfo"];
        let metadata = if native {
            Error::AccountMetadata
        } else {
            Error::Auth
        };
        let uid = part(&user["userId"]).map_err(|_| metadata)?;
        let team = if user["teamId"].is_null() {
            if !user["teamName"].is_null() {
                return Err(metadata);
            }
            String::new()
        } else {
            part(&user["teamId"]).map_err(|_| metadata)?
        };
        if native {
            self.binding = identity(None, &uid, &team);
            if self.config.home.ends_with("cli-process") {
                agent.legacy = Some(identity(
                    Some(&self.config.home.with_file_name("profile")),
                    &uid,
                    &team,
                ));
            }
            if !team.is_empty() {
                agent.usage.organization = Some(
                    user["teamName"]
                        .as_str()
                        .and_then(|name| name.chars().find(|c| c.is_alphanumeric()))
                        .map_or_else(|| "Team".into(), |ch| format!("{ch}…")),
                );
            }
            agent.usage.subscription = user["subscriptionTier"]
                .as_str()
                .or_else(|| v["subscriptionTier"].as_str())
                .filter(|s| {
                    s.len() <= 64
                        && !s.is_empty()
                        && s.chars().all(|c| c.is_alphanumeric() || " -_+".contains(c))
                })
                .map(str::to_owned);
            agent.usage.spend_limit_reached = v["spendLimitReached"].as_bool();
            agent.usage.rate_limit_reached = v["rateLimitReached"].as_bool();
        } else {
            self.binding = identity(Some(&self.config.home), &uid, &team);
        }
        if self
            .config
            .account
            .as_ref()
            .is_some_and(|expected| expected != &self.binding)
        {
            return Err(if native {
                Error::AccountChanged
            } else {
                Error::Auth
            });
        }
        if reconfirm {
            if agent.usage.spend_limit_reached == Some(true)
                || agent.usage.rate_limit_reached == Some(true)
            {
                return Err(Error::Quota);
            }
            agent.reconfirmed = true;
        }
        agent.checked = true;
        agent.authenticated = true;
        agent.needs_login = false;
        agent.display = masked(&user["email"]);
        Ok(())
    }
    pub(super) fn after_initialize(&mut self) -> Outputs {
        if !self.agent.as_ref().ok_or(Error::Protocol)?.authenticated {
            if !self.config.probe || self.config.account.is_some() {
                return Err(Error::Auth);
            }
            self.phase = Phase::SignedOut;
            return Ok(vec![Output::Event(Event::SignedOut)]);
        }
        if self.config.usage_only {
            let mut out = self.account_events()?;
            out.push(Output::Event(Event::Probed));
            self.phase = Phase::Done;
            return Ok(out);
        }
        self.after_login()
    }
    pub(super) fn after_login(&mut self) -> Outputs {
        // The model extension requires authentication; it does not open a
        // browser, create a conversation, or submit an inference request.
        Ok(vec![self.request(
            Phase::Catalog,
            "cursor/list_available_models",
            json!({}),
        )])
    }
    fn account_events(&self) -> Outputs {
        let agent = self
            .agent
            .as_ref()
            .filter(|a| a.authenticated)
            .ok_or(Error::Auth)?;
        let mut out = vec![Output::Event(Event::Account(self.binding.clone()))];
        if self.config.probe
            && let Some(display) = &agent.display
        {
            out.push(Output::Event(Event::AccountDisplay(display.clone())));
        }
        if self.config.existing_native.is_some() {
            let denied = agent.usage.spend_limit_reached == Some(true)
                || agent.usage.rate_limit_reached == Some(true);
            if !self.config.probe && denied {
                return Err(Error::Quota);
            }
            if self.config.probe {
                if let Some(binding) = &agent.legacy {
                    out.push(Output::Event(Event::LegacyAccount(binding.clone())));
                }
                out.push(Output::Event(Event::AccountUsage {
                    account: self.binding.clone(),
                    details: Box::new(agent.usage.clone()),
                    observed_at_ms: std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_millis() as u64,
                    allowed: denied.then_some(false),
                    primary: None,
                    secondary: None,
                    primary_minutes: None,
                    secondary_minutes: None,
                    primary_reset_at: None,
                    secondary_reset_at: None,
                }));
                if self.config.discovery {
                    out.push(Output::Event(Event::NativeInventory(inventory::discover(
                        &self.config,
                    ))));
                }
            }
        }
        Ok(out)
    }

    pub(super) fn can_reopen_agent_session(&self) -> bool {
        let sessions = &self.capabilities["sessionCapabilities"];
        sessions["list"].is_object()
            && (self.capabilities["loadSession"] == true || sessions["resume"].is_object())
    }

    pub(super) fn catalog(&mut self, result: &Value) -> Outputs {
        let mut out = self.account_events()?;
        let models = result["models"]
            .as_array()
            .filter(|models| !models.is_empty() && models.len() <= 4096)
            .ok_or(Error::Model)?;
        let mut names = Vec::new();
        let mut counts = std::collections::BTreeMap::<&str, usize>::new();
        for model in models {
            if let Ok(id) = field(model, "value") {
                *counts.entry(id).or_default() += 1;
            }
        }
        let mut details = vec![];
        let mut labels = ModelLabels::default();
        for entry in models {
            let Ok(name) = field(entry, "value") else {
                continue;
            };
            if !(explicit_model(name) || name == "auto") || counts[name] != 1 {
                continue;
            }
            names.push(name.to_owned());
            for key in ["name", "displayName", "label"] {
                labels.record(&self.config, name, &entry[key]);
            }
            let effort = controls::selector(entry, "effort")
                .ok()
                .flatten()
                .filter(|s| s.values.len() <= 128);
            if !self.config.probe && self.config.model.as_deref() == Some(name) {
                if self
                    .config
                    .effort
                    .as_ref()
                    .is_some_and(|v| effort.as_ref().is_none_or(|s| !s.values.contains(v)))
                {
                    return Err(Error::Model);
                }
                controls::validate_options(entry, &self.config)?;
            }
            if self.config.probe {
                if let Some(effort) = effort {
                    details.push(Output::Event(Event::Efforts {
                        model: name.into(),
                        efforts: effort.values,
                    }));
                }
                let controls = controls::extra(entry);
                if !controls.is_empty() {
                    details.push(Output::Event(Event::Controls {
                        model: name.into(),
                        controls,
                    }));
                }
            }
        }
        if names.is_empty() {
            return Err(Error::Model);
        }
        if self.config.probe {
            out.push(Output::Event(Event::Models(names)));
            labels.emit(&mut out);
            if !self.config.model_labels_only {
                out.extend(details);
            }
            out.push(Output::Event(Event::Probed));
            self.phase = Phase::Done;
        } else {
            if !self
                .config
                .model
                .as_ref()
                .is_some_and(|m| names.contains(m))
            {
                return Err(Error::Model);
            }
            if self.config.resume.is_some() {
                if !self.can_reopen_agent_session() {
                    return Err(Error::Resume);
                }
                out.push(self.request(
                    Phase::Listing,
                    "session/list",
                    json!({"cwd":self.config.cwd}),
                ));
            } else {
                out.push(self.open_session()?);
            }
        }
        Ok(out)
    }

    pub(super) fn listed(&mut self, result: &Value) -> Outputs {
        let expected = self.config.resume.as_deref().ok_or(Error::Resume)?;
        let agent = self.agent.as_mut().ok_or(Error::Resume)?;
        for saved in result["sessions"]
            .as_array()
            .ok_or(Error::Resume)?
            .iter()
            .filter(|s| s["sessionId"] == expected)
        {
            if agent.found || saved["cwd"].as_str() != self.config.cwd.to_str() {
                return Err(Error::Resume);
            }
            agent.found = true;
        }
        if !result["nextCursor"].is_null() {
            let cursor = result["nextCursor"]
                .as_str()
                .filter(|s| !s.is_empty() && s.len() <= 4096 && !s.chars().any(char::is_control))
                .ok_or(Error::Resume)?;
            if agent.pages.len() >= 128 || !agent.pages.insert(cursor.into()) {
                return Err(Error::Resume);
            }
            return Ok(vec![self.request(
                Phase::Listing,
                "session/list",
                json!({"cwd":self.config.cwd,"cursor":cursor}),
            )]);
        }
        if !agent.found {
            return Err(Error::Resume);
        }
        Ok(vec![self.open_session()?])
    }
}
