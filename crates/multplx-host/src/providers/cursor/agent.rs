//! Cursor Agent 2026.10.01 ACP. The vendored node and entrypoint are pinned
//! as one package. No shell, global profile, SDK key or user PATH is used.
use super::*;
use std::{collections::BTreeSet, path::Path};

pub(super) const RELEASE: &str = "2026.10.01-e373342";

// This release checks for LOGIN during ACP startup. A previously saved API
// key can cause the CLI to clear authentication, even before initialize.
// Neither status nor about identifies that condition. Never run either
// against the external profile or attempt to examine its credentials.
pub(crate) fn supports_cli_login() -> bool {
    false
}
pub(crate) fn use_cli_profile(_: &mut Config, _: &Path) -> Result<String, Error> {
    Err(Error::Unsupported)
}
pub(crate) fn check_cli_launch(config: &Config) -> Result<(), Error> {
    if config.existing_native.is_some()
        || config.cursor_home.is_some()
        || config.existing_codex.is_some()
        || config.codex_home.is_some()
        || config.codex_store.is_some()
        || config.claude_home.is_some()
        || config.logout
        || config.usage_only
    {
        return Err(Error::Unsupported);
    }
    if config.version != RELEASE {
        if config.cursor_mcp.is_some() {
            return Err(Error::Policy);
        }
        return Ok(());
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
    // ACP can start user/project plugins and MCP servers independently of
    // mcpServers. Project trust cannot be inferred from the assignment.
    let mut paths = vec![config.home.clone(), config.home.join(".cursor")];
    if !config.probe {
        if config.cwd.starts_with(&config.home) || config.home.starts_with(&config.cwd) {
            return Err(Error::Policy);
        }
        paths.push(config.cwd.join(".cursor"));
        for name in [".mcp.json", ".envrc"] {
            absent(&config.cwd.join(name))?;
        }
    }
    for dir in paths {
        if dir.symlink_metadata().is_ok_and(|m| !m.is_dir()) {
            return Err(Error::Policy);
        }
        for name in [
            "mcp.json",
            "hooks.json",
            "plugins",
            "cli.json",
            "worktrees.json",
        ] {
            absent(&dir.join(name))?;
        }
    }
    Ok(())
}
fn absent(path: &Path) -> Result<(), Error> {
    match path.symlink_metadata() {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        _ => Err(Error::Policy),
    }
}

#[derive(Default)]
pub(super) struct Agent {
    checked: bool,
    pub(super) authenticated: bool,
    display: Option<String>,
    pub(super) changes: BTreeSet<String>,
    pub(super) questions: questions::Questions,
}

impl Agent {
    pub(super) fn capabilities(&self) -> Result<Value, Error> {
        if !self.checked {
            return Err(Error::Auth);
        }
        Ok(json!({"_meta":{"parameterizedModelPicker":true}}))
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
        if code != 0 || !matches!(self.phase, Phase::New | Phase::Catalog) || agent.authenticated {
            return Err(Error::Auth);
        }
        if v["status"] == "unauthenticated"
            && v["isAuthenticated"] == false
            && v["hasAccessToken"] == false
            && v["hasRefreshToken"] == false
            && self.phase == Phase::New
            && self.config.probe
            && self.config.private_login
            && self.config.account.is_none()
            && !agent.checked
        {
            agent.checked = true;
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
        let uid = part(&user["userId"])?;
        let team = if user["teamId"].is_null() {
            String::new()
        } else {
            part(&user["teamId"])?
        };
        let mut hash = Sha256::new();
        hash.update(b"cursor-agent\0");
        hash.update(self.config.home.as_os_str().as_encoded_bytes());
        hash.update([0]);
        hash.update(uid);
        hash.update([0]);
        hash.update(team);
        self.binding = format!("cursor-{:x}", hash.finalize());
        if self
            .config
            .account
            .as_ref()
            .is_some_and(|expected| expected != &self.binding)
        {
            return Err(Error::Auth);
        }
        agent.checked = true;
        agent.authenticated = true;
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
    pub(super) fn catalog(&mut self, result: &Value) -> Outputs {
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
        let models = result["models"].as_array().ok_or(Error::Model)?;
        if models.is_empty() || models.len() > 4096 {
            return Err(Error::Model);
        }
        let mut names = Vec::new();
        let mut seen = BTreeSet::new();
        let mut efforts = vec![];
        for entry in models {
            let name = field(entry, "value")?;
            // Auto is a named choice on Cursor's free plan. Never substitute
            // it when a different model was selected.
            if !(explicit_model(name) || name == "auto") || !seen.insert(name) {
                return Err(Error::Model);
            }
            names.push(name.to_owned());
            if let Some((_, available)) = session::selector(entry, "thought_level")? {
                if self.config.model.as_deref() == Some(name)
                    && self
                        .config
                        .effort
                        .as_ref()
                        .is_some_and(|e| !available.contains(e))
                {
                    return Err(Error::Model);
                }
                efforts.push(Output::Event(Event::Efforts {
                    model: name.into(),
                    efforts: available,
                }));
            } else if self.config.model.as_deref() == Some(name) && self.config.effort.is_some() {
                return Err(Error::Model);
            }
        }
        if self.config.probe {
            out.push(Output::Event(Event::Models(names)));
            out.extend(efforts);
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
                if !self.capabilities["sessionCapabilities"]["list"].is_object()
                    || self.capabilities["loadSession"] != true
                {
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
        let mut matches = result["sessions"]
            .as_array()
            .ok_or(Error::Resume)?
            .iter()
            .filter(|s| s["sessionId"] == expected);
        let saved = matches.next().ok_or(Error::Resume)?;
        if matches.next().is_some()
            || saved["cwd"].as_str() != self.config.cwd.to_str()
            || !result["nextCursor"].is_null()
        {
            return Err(Error::Resume);
        }
        Ok(vec![self.open_session()?])
    }
}
