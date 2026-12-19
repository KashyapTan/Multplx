//! One guarded Claude Code process per turn. Only the host may queue work.
//! The registry gates real deployments separately from protocol qualification.
//! The vendor CLI owns sign-in, history and refresh. A shared profile always
//! requires explicit selection and can never initiate a login or logout.
use super::common::*;
use crate::tools::Mcp;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};

mod account;
mod control;
mod profile;
pub(crate) use profile::{check_cli_launch, supports_cli_login, use_cli_profile};
mod stream;

type Reply = Result<Vec<Output>, Error>;

#[derive(Default, PartialEq)]
enum Phase {
    #[default]
    New,
    SigningIn,
    Initializing,
    Checking,
    Hooks,
    Usage,
    Listing,
    Inventory(u8),
    Ready,
    Sent,
    Running,
    Finished,
}

#[derive(Default)]
pub struct Adapter {
    config: Config,
    phase: Phase,
    session: String,
    model: String,
    identity: Option<account::Identity>,
    discovery: Vec<Output>,
    turn: String,
    seen: HashSet<String>,
    interrupt: Option<String>,
    interrupt_confirmed: bool,
    result: Option<End>,
    lifecycle: Option<End>,
    initialized: bool,
    mcp: Mcp,
    listed: bool,
    tools: HashMap<String, control::Tool>,
    pending: HashMap<String, String>,
    calls: HashMap<String, (String, Value)>,
    stream: stream::Blocks,
}

fn token(v: &Value) -> Result<&str, Error> {
    v.as_str()
        .filter(|s| {
            !s.is_empty()
                && s.len() <= 256
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        })
        .ok_or(Error::Protocol)
}

fn uuid(bytes: &[u8], version: u8) -> String {
    let mut v = [0; 16];
    v.copy_from_slice(&bytes[..16]);
    v[6] = version << 4 | (v[6] & 15);
    v[8] = 128 | (v[8] & 63);
    let s = format!("{:032x}", u128::from_be_bytes(v));
    format!(
        "{}-{}-{}-{}-{}",
        &s[..8],
        &s[8..12],
        &s[12..16],
        &s[16..20],
        &s[20..]
    )
}

fn session_id(resume: Option<&str>) -> Result<String, Error> {
    if let Some(s) = resume {
        if s.len() != 36
            || !s.bytes().enumerate().all(|(i, c)| {
                if matches!(i, 8 | 13 | 18 | 23) {
                    c == b'-'
                } else {
                    c.is_ascii_hexdigit()
                }
            })
        {
            return Err(Error::Resume);
        }
        return Ok(s.into());
    }
    let mut bytes = [0u8; 16];
    use std::io::Read;
    std::fs::File::open("/dev/urandom")
        .and_then(|mut source| source.read_exact(&mut bytes))
        .map_err(|_| Error::Transport)?;
    Ok(uuid(&bytes, 4))
}

fn rpc(id: &str, request: Value) -> Output {
    Output::Send(json!({"type":"control_request", "request_id":id, "request":request}))
}

fn event(e: Event) -> Output {
    Output::Event(e)
}

pub fn new(config: &Config) -> Result<Adapter, Error> {
    // The initialization and stream must report this verified build.
    if config.provider != "claude"
        || !super::version::supported("claude", &config.version)
        || config.bridge.is_some()
        || config.logout
        || !config.mcp_servers.is_empty()
        || config.codex_home.is_some()
        || config.existing_codex.is_some()
        || config.cursor_home.is_some()
        || config.usage_only && (!config.probe || config.account.is_none())
        || config.retry_private_login
            && (!config.private_login
                || config.account.is_some()
                || config.existing_native.is_some())
        || config.private_login
            && (!config.probe || config.claude_home.is_some() || config.usage_only)
    {
        return Err(Error::Unsupported);
    }
    if config.verify_checkpoint
        && (config.resume.is_none()
            || config.apply_preferences
            || config.probe
            || !config.tools.is_empty())
    {
        return Err(Error::Policy);
    }
    if config.full_access && config.probe {
        return Err(Error::Policy);
    }
    check_cli_launch(config)?;
    if config.probe && config.resume.is_some() {
        return Err(Error::Resume);
    }
    if !config.probe && config.account.is_none() {
        return Err(Error::Auth);
    }
    let model = config.model.clone().unwrap_or_default();
    if !config.probe && (!model.starts_with("claude-") || token(&json!(model)).is_err()) {
        return Err(Error::Model);
    }
    if config
        .effort
        .as_deref()
        .is_some_and(|v| !matches!(v, "low" | "medium" | "high" | "xhigh" | "max"))
    {
        return Err(Error::Model);
    }
    // As with the ACP bridge, the host's fixed role contract is the only
    // permitted inventory. Probes never send tool definitions.
    if !config.probe
        && !config.tools.is_empty()
        && config.tools != crate::tools::schemas(&config.role)
    {
        return Err(Error::Policy);
    }
    Ok(Adapter {
        config: config.clone(),
        session: session_id(config.resume.as_deref())?,
        model,
        ..Adapter::default()
    })
}

impl AdapterProtocol for Adapter {
    fn args(&self) -> Vec<String> {
        let file_tools = self.file_tools().join(",");
        let settings = self.launch_settings().to_string();
        let mut args = vec![
            "--safe-mode",
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--replay-user-messages",
            "--disable-slash-commands",
            "--setting-sources",
            "",
            "--strict-mcp-config",
            "--tools",
            &file_tools,
            "--permission-mode",
            self.permission_mode(),
            "--permission-prompt-tool",
            "stdio",
            "--settings",
            &settings,
            "--system-prompt-snapshot",
            "off",
        ];
        if self.config.probe {
            args.push("--no-session-persistence");
        } else {
            args.extend([
                if self.config.resume.is_some() {
                    "--resume"
                } else {
                    "--session-id"
                },
                &self.session,
                "--model",
                &self.model,
            ]);
            if let Some(effort) = &self.config.effort {
                args.extend(["--effort", effort]);
            }
        }
        args.into_iter().map(str::to_owned).collect()
    }

    fn status_args(&self) -> Option<Vec<String>> {
        Some(
            [
                "--safe-mode",
                "--setting-sources",
                "",
                "auth",
                "status",
                "--json",
            ]
            .map(String::from)
            .into(),
        )
    }

    fn status(&mut self, code: i32, v: Value) -> Result<(), Error> {
        if !matches!(self.phase, Phase::New | Phase::SigningIn) || self.identity.is_some() {
            return Err(Error::Stale);
        }
        let allow_login = self.phase == Phase::New;
        self.phase = Phase::Finished;
        match account::Identity::read(&self.config, code, &v) {
            // An explicit retry must first reconfirm the rejected private
            // plan. Never launch again on the post-login status check.
            Err(Error::ClaudePlan) if allow_login && self.config.retry_private_login => {
                self.phase = Phase::SigningIn;
            }
            Err(e) => return Err(e),
            Ok(_) if allow_login && self.config.retry_private_login => return Err(Error::Stale),
            Ok(None) if allow_login => self.phase = Phase::SigningIn,
            Ok(None) => return Err(Error::Auth),
            Ok(Some(identity)) => {
                self.identity = Some(identity);
                self.phase = Phase::New;
            }
        }
        Ok(())
    }

    fn login_args(&self) -> Option<Vec<String>> {
        // Use the native browser flow. The host never collects a URL or code.
        (self.phase == Phase::SigningIn).then(|| {
            [
                "--safe-mode",
                "--setting-sources",
                "",
                "auth",
                "login",
                "--claudeai",
            ]
            .map(String::from)
            .into()
        })
    }

    fn env(&self) -> Vec<(String, String)> {
        if self.config.claude_home.is_some() {
            // Setting CLAUDE_CONFIG_DIR even to ~/.claude selects another macOS login.
            return vec![];
        }
        vec![(
            "CLAUDE_CONFIG_DIR".into(),
            self.config.home.to_string_lossy().into_owned(),
        )]
    }

    fn handle(&mut self, input: Input) -> Reply {
        match input {
            Input::Open if self.phase == Phase::New => {
                if self.identity.is_none() {
                    return Err(Error::Auth);
                }
                self.phase = Phase::Initializing;
                // A probe carries no project prompt, tool definitions or session to resume.
                let mut init = json!({"subtype":"initialize","sdkMcpServers":[]});
                if !self.config.probe {
                    if !self.config.tools.is_empty() {
                        init["sdkMcpServers"] = json!(["multplx"]);
                    }
                    init["appendSystemPrompt"] = json!(self.config.instructions);
                }
                Ok(vec![rpc("init", init)])
            }
            Input::Login | Input::CancelLogin => {
                Ok(vec![event(Event::Blocked(Error::Unsupported))])
            }
            Input::Start { id, text } => self.start(id, json!(text)),
            Input::StartAttached {
                id,
                text,
                attachments,
            } => {
                let mut content = vec![json!({"type":"text","text":text})];
                let mut remaining = 512 * 1024usize;
                for file in attachments {
                    remaining = remaining
                        .checked_sub(file.bytes.len())
                        .ok_or(Error::Oversize)?;
                    let kind = match file.mime.as_str() {
                        "image/png" | "image/jpeg" | "image/gif" | "image/webp" => "image",
                        "application/pdf" => "document",
                        "text/plain" => {
                            let body =
                                String::from_utf8(file.bytes).map_err(|_| Error::InvalidConfig)?;
                            content.push(
                                json!({"type":"text","text":format!("{}\n{}",file.name,body)}),
                            );
                            continue;
                        }
                        _ => return Err(Error::Unsupported),
                    };
                    content.push(
                        json!({"type":kind,"source":{"type":"base64","media_type":file.mime,
                        "data":crate::attachments::base64(&file.bytes)}}),
                    );
                }
                self.start(id, Value::Array(content))
            }
            Input::Interrupt { session, turn }
                if session == self.session
                    && turn == self.turn
                    && self.phase == Phase::Running
                    && self.interrupt.is_none()
                    && self.result.is_none() =>
            {
                let id = format!("stop-{turn}");
                self.interrupt = Some(id.clone());
                Ok(vec![rpc(&id, json!({"subtype":"interrupt"}))])
            }
            Input::Decide { id, allow } => self.decision(id, allow),
            Input::ToolResult { id, result, error } => self.tool_result(id, result, error),
            Input::Frame(frame)
                if !matches!(self.phase, Phase::New | Phase::SigningIn | Phase::Finished) =>
            {
                let result = self.frame(frame);
                if result.is_err()
                    && matches!(
                        self.phase,
                        Phase::Initializing
                            | Phase::Checking
                            | Phase::Hooks
                            | Phase::Usage
                            | Phase::Listing
                            | Phase::Inventory(_)
                    )
                {
                    self.discovery.clear();
                    self.phase = Phase::Finished;
                }
                result
            }
            _ => Err(Error::Stale),
        }
    }
}

impl Adapter {
    fn full_access(&self) -> bool {
        self.config.full_access && !self.config.verify_checkpoint
    }

    fn permission_mode(&self) -> &'static str {
        if self.full_access() {
            "bypassPermissions"
        } else {
            "default"
        }
    }

    fn launch_settings(&self) -> Value {
        json!({
            "autoMemoryEnabled":false,
            "disableAllHooks":true,
            "disableClaudeAiConnectors":true,
            "permissions":{
                "ask": self.required_asks(),
                "blockReadsOutsideWorkingDirectories":!self.full_access(),
                "blockWritesOutsideWorkingDirectories":!self.full_access()
            }
        })
    }

    fn file_tools(&self) -> &'static [&'static str] {
        if self.config.probe || self.config.verify_checkpoint {
            &[]
        } else if self.full_access() {
            &["Read", "Glob", "Grep", "Edit", "Write", "Bash"]
        } else if self.config.writable {
            &["Read", "Glob", "Grep", "Edit", "Write"]
        } else {
            &["Read", "Glob", "Grep"]
        }
    }

    fn required_asks(&self) -> Vec<&'static str> {
        // Explicit asks take precedence even in bypassPermissions. Leave
        // any provider prompts to the normal guarded stdio decision path.
        if self.full_access() {
            return vec![];
        }
        let mut required = self.file_tools().to_vec();
        required.push("mcp__multplx__*");
        required
    }

    fn start(&mut self, id: String, content: Value) -> Reply {
        if self.config.verify_checkpoint {
            return Err(Error::Policy);
        }
        if self.phase != Phase::Ready {
            return Err(Error::Busy);
        }
        if id.is_empty() || content == "" {
            return Err(Error::InvalidConfig);
        }
        let digest = Sha256::digest(format!("{}\0{id}", self.session));
        self.turn = uuid(&digest, 8);
        self.phase = Phase::Sent;
        Ok(vec![Output::Send(
            json!({"type":"user","session_id":self.session,
            "uuid":self.turn,"client_composed":true,"parent_tool_use_id":null,
            "message":{"role":"user","content":content}}),
        )])
    }

    fn initialized(&mut self, r: &Value) -> Reply {
        if r["claude_code_version"] != self.config.version {
            return Err(Error::Unsupported);
        }
        if r["session_state"] != "idle" || r["resumes_deferred_tool"] == true {
            return Err(Error::Uncertain);
        }
        if r["current_permission_mode"] != self.permission_mode() {
            return Err(Error::Policy);
        }
        let identity = self.identity.as_ref().ok_or(Error::Auth)?;
        identity.confirm(&r["account"])?;
        let binding = identity.binding.clone();
        let mut models = Vec::new();
        let mut levels = Vec::new();
        for m in r["models"].as_array().ok_or(Error::Model)? {
            if let Ok(id) = token(&m["resolvedModel"])
                && id.starts_with("claude-")
                && !models.iter().any(|s| s == id)
            {
                models.push(id.to_owned());
                let efforts: Vec<_> = m["supportedEffortLevels"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str())
                    .filter(|level| matches!(*level, "low" | "medium" | "high" | "xhigh" | "max"))
                    .map(str::to_owned)
                    .collect();
                if !self.config.probe
                    && id == self.model
                    && self
                        .config
                        .effort
                        .as_ref()
                        .is_some_and(|value| !efforts.contains(value))
                {
                    return Err(Error::Model);
                }
                if !efforts.is_empty() {
                    levels.push(event(Event::Efforts {
                        model: id.to_owned(),
                        efforts,
                    }));
                }
            }
        }
        if models.is_empty() || (!self.config.probe && !models.contains(&self.model)) {
            return Err(Error::Model);
        }
        if !r["capabilities"]
            .as_array()
            .is_some_and(|values| values.iter().any(|v| v == "get_usage_detached_v1"))
        {
            return Err(Error::Unsupported);
        }
        // Defer all account and model publication until the same process has
        // proved the effective policy and subscription state.
        self.discovery = vec![event(Event::Account(binding)), event(Event::Models(models))];
        self.discovery.extend(levels);
        self.phase = Phase::Checking;
        Ok(vec![rpc("settings", json!({"subtype":"get_settings"}))])
    }

    fn settings(&mut self, r: &Value) -> Reply {
        let applied = &r["applied"];
        if !self.config.probe
            && (applied["model"] != self.model
                || self
                    .config
                    .effort
                    .as_ref()
                    .is_some_and(|e| applied["effort"] != *e))
        {
            return Err(Error::Model);
        }
        profile::managed::effective(r, self.launch_settings())?;
        if applied["outsideFileToolReadsBlocked"] != !self.full_access()
            || applied["outsideFileToolWritesBlocked"] != !self.full_access()
        {
            return Err(Error::Policy);
        }
        self.phase = Phase::Hooks;
        Ok(vec![rpc("hooks", json!({"subtype":"get_hooks_listing"}))])
    }

    fn hooks(&mut self, r: &Value) -> Reply {
        // Safe mode alone does not rule out managed hooks or forced plugins.
        if r["safeMode"]["managedHooksStillApply"] != false
            || r["policy"]["allDisabled"] != true
            || r["policy"]["policyHookCount"] != 0
            || r["hooks"] != json!([])
            || r["events"] != json!([])
        {
            return Err(Error::Policy);
        }
        self.phase = Phase::Usage;
        // Without skip_behaviors, the CLI scans other recent transcripts.
        Ok(vec![rpc(
            "usage",
            json!({"subtype":"get_usage","skip_behaviors":true}),
        )])
    }

    fn usage(&mut self, r: &Value) -> Reply {
        // This is a current observation, not a spending limit. Recheck on
        // every process before any turn can be submitted.
        let identity = self.identity.as_ref().ok_or(Error::Auth)?;
        if r["subscription_type"] != identity.plan
            || r["rate_limits_available"] != true
            || r["rate_limits"]["extra_usage"]["is_enabled"] != false
            || r.get("behaviors") != Some(&Value::Null)
        {
            return Err(Error::Billing);
        }
        if !self.config.probe && !self.config.tools.is_empty() {
            // SDK discovery runs concurrently with account checks. Never send
            // a prompt until this particular process has the role inventory.
            self.phase = Phase::Listing;
            return Ok(self.inventory_request().into_iter().collect());
        }
        if self.config.probe {
            let mut out = std::mem::take(&mut self.discovery);
            if !self.config.usage_only {
                out.push(event(Event::AccountDisplay(identity.display())));
            }
            if let Some(sample) = identity.usage(&r["rate_limits"]) {
                out.push(event(sample));
            } else if self.config.usage_only {
                // No window sample does not mean the user reached a limit.
                return Err(Error::Protocol);
            }
            self.phase = Phase::Finished;
            out.push(event(Event::Probed));
            return Ok(out);
        }
        Ok(self.ready())
    }

    fn ready(&mut self) -> Vec<Output> {
        let mut out = std::mem::take(&mut self.discovery);
        self.phase = Phase::Ready;
        out.push(event(Event::Ready {
            session: self.session.clone(),
            model: self.model.clone(),
        }));
        out
    }
}
