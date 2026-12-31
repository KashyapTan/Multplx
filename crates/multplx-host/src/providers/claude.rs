//! One guarded Claude Code process per host turn, including its live input.
//! The registry gates real deployments separately from protocol qualification.
//! The installed CLI owns sign-in, history, settings and refresh.
use super::common::*;
use crate::tools::Mcp;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};

mod account;
mod callback;
mod catalog;
mod compact;
mod control;
mod native;
mod profile;
mod usage;
pub(crate) use control::INTERACTIVE_REFUSAL;
pub(crate) use profile::{check_cli_launch, profile_pin, supports_cli_login, use_cli_profile};
mod steer;
mod stream;
mod suggestion;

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
    commands: steer::Commands,
    suggestion: suggestion::State,
    compact: compact::State,
    initialized: bool,
    mcp: Mcp,
    listed: bool,
    checks: callback::Checks,
    tools: HashMap<String, control::Tool>,
    pending: HashMap<String, String>,
    calls: HashMap<String, (String, Value)>,
    stream: stream::Blocks,
    native: native::Native,
    usage_available: bool,
    usage_reported: bool,
    usage_messages: stream::UsageMessages,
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

fn option(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 256
        && !s.starts_with('-')
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-:/[]".contains(&b))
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
        || config.discovery && (!config.probe || config.account.is_none())
        || config.native_login
            && (!profile::login_capable(config)
                || !config.probe
                || config.usage_only
                || config.private_login
                || config.account.is_some()
                || config.claude_home.is_none())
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
    if !config.probe && !option(&model) {
        return Err(Error::Model);
    }
    if !config.options.is_empty() || config.effort.as_deref().is_some_and(|v| !option(v)) {
        return Err(Error::Model);
    }
    // Only the fixed role tools can use the host's SDK server.
    // Native capabilities are authorized separately by the assignment.
    if !config.probe
        && !config.tools.is_empty()
        && config.tools != crate::tools::schemas(&config.role)
    {
        return Err(Error::Policy);
    }
    Ok(Adapter {
        suggestion: suggestion::State::new(config),
        config: config.clone(),
        session: session_id(config.resume.as_deref())?,
        model,
        ..Adapter::default()
    })
}

impl AdapterProtocol for Adapter {
    fn cancel_prompt_suggestion(&mut self) -> Vec<Output> {
        self.suggestion = suggestion::State::default();
        Vec::new()
    }

    fn awaiting_suggestion(&self) -> bool {
        self.suggestion.waiting
    }

    fn trailing_suggestion(&mut self, frame: &Value) -> Vec<Event> {
        self.suggestion_trailer(frame)
    }

    fn can_steer(&self) -> bool {
        self.phase == Phase::Running
            && self.initialized
            && !self.compact.active()
            && self.commands.enabled
            && self.interrupt.is_none()
            && self.result.is_none()
    }

    fn active_tick(&mut self, now: std::time::Instant) -> Reply {
        self.commands.check_deadline(now)?;
        Ok(vec![])
    }

    fn frame_limit(&self) -> usize {
        if self.phase == Phase::Running && self.initialized && !self.compact.active() {
            large::LIMIT
        } else {
            self.inventory_limit()
        }
    }

    fn large_frame(&mut self, bytes: &[u8]) -> Result<Value, Error> {
        if self.phase == Phase::Running && self.initialized && !self.compact.active() {
            return large::claude(bytes);
        }
        self.inventory_frame(bytes)
    }

    fn args(&self) -> Vec<String> {
        let mut tools = self.file_tools().to_vec();
        if self.skills_selected() {
            tools.push("Skill");
        }
        let file_tools = tools.join(",");
        let settings = self.launch_settings().to_string();
        let mut args = vec![
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--replay-user-messages",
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
        if self.suggestion.enabled {
            args.push("--prompt-suggestions");
        }
        // Print mode trusts the current project without an interactive prompt.
        // Only the explicit full-access grant can activate project hooks.
        if !self.config.probe && !self.full_access() {
            args.extend(["--setting-sources", "user"]);
        }
        if self.config.probe || self.config.prediction_only {
            args.push("--no-session-persistence");
        }
        if !self.config.probe {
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
        Some(["auth", "status", "--json"].map(String::from).into())
    }

    fn status(&mut self, code: i32, v: Value) -> Result<(), Error> {
        if !matches!(self.phase, Phase::New | Phase::SigningIn) || self.identity.is_some() {
            return Err(Error::Stale);
        }
        let allow_login = self.phase == Phase::New;
        self.phase = Phase::Finished;
        match account::Identity::read(&self.config, code, &v) {
            Err(e) => return Err(e),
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
        (self.phase == Phase::SigningIn).then(|| ["auth", "login"].map(String::from).into())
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
                    if !self.config.instructions.is_empty() {
                        init["appendSystemPrompt"] = json!(self.config.instructions);
                    }
                }
                Ok(vec![rpc("init", init)])
            }
            Input::Login | Input::CancelLogin => {
                Ok(vec![event(Event::Blocked(Error::Unsupported))])
            }
            Input::Compact { session } => self.compact(&session),
            Input::Start { id, text } => self.start(id, json!(text)),
            Input::StartAttached {
                id,
                text,
                attachments,
            } => self.start(id, steer::attached(text, attachments)?),
            Input::Steer {
                id,
                text,
                attachments,
                session,
                turn,
            } => self.steer(id, text, attachments, session, turn),
            Input::Interrupt { session, turn }
                if session == self.session
                    && !self.compact.active()
                    && turn == self.turn
                    && self.phase == Phase::Running
                    && self.interrupt.is_none() =>
            {
                let id = format!("stop-{turn}");
                self.interrupt = Some(id.clone());
                let mut request = json!({"subtype":"interrupt"});
                if self.commands.has_steers() {
                    request["cancel_queued"] = json!(true);
                }
                Ok(vec![rpc(&id, request)])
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
        crate::providers::policy::McpPolicy::for_config(&self.config).full()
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
            "permissions":{
                "ask": self.required_asks(),
                "blockReadsOutsideWorkingDirectories":!self.full_access(),
                "blockWritesOutsideWorkingDirectories":!self.full_access()
            }
        })
    }

    fn file_tools(&self) -> &'static [&'static str] {
        if self.config.probe || self.config.verify_checkpoint || self.config.prediction_only {
            &[]
        } else if self.full_access() {
            &["Read", "Glob", "Grep", "Edit", "Write", "Bash"]
        } else if self.config.writable {
            &["Read", "Glob", "Grep", "Edit", "Write"]
        } else {
            &["Read", "Glob", "Grep"]
        }
    }

    fn skills_selected(&self) -> bool {
        !self.config.probe
            && !self.config.verify_checkpoint
            && self
                .config
                .native_capabilities
                .iter()
                .any(|id| id.starts_with("skill:"))
    }

    fn required_asks(&self) -> Vec<&'static str> {
        let mut required = if self.full_access() {
            vec![]
        } else {
            self.file_tools().to_vec()
        };
        // Keep the SDK callback even under Full Access. Without this rule
        // Claude could execute an unassigned native server before this
        // adapter could check tool identity, assignment and credentials.
        required.push("mcp__*");
        if self.skills_selected() {
            required.push("Skill");
        }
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
        self.commands.submit(&self.turn, &id);
        self.phase = Phase::Sent;
        let invoke = self.config.native_command_message.as_ref() == Some(&id)
            && self.native.invocation(&content);
        Ok(vec![Output::Send(
            json!({"type":"user","session_id":self.session,
            "uuid":self.turn,"client_composed":!invoke,"parent_tool_use_id":null,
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
        let identity = self.identity.as_mut().ok_or(Error::Auth)?;
        identity.confirm(&r["account"])?;
        let binding = identity.binding.clone();
        let mut models = Vec::new();
        let mut levels = Vec::new();
        let mut labels = ModelLabels::default();
        for m in r["models"].as_array().into_iter().flatten() {
            if let Some(id) = m["resolvedModel"].as_str().filter(|s| option(s)) {
                labels.record(&self.config, id, &m["displayName"]);
                if models.iter().any(|s| s == id) {
                    continue;
                }
                models.push(id.to_owned());
                let efforts: Vec<_> = m["supportedEffortLevels"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str())
                    .filter(|level| option(level))
                    .take(128)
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
        if !self.config.usage_only && models.is_empty()
            || (!self.config.probe && !models.contains(&self.model))
        {
            return Err(Error::Model);
        }
        self.usage_available = r["capabilities"]
            .as_array()
            .is_some_and(|values| values.iter().any(|v| v == "get_usage_detached_v1"));
        self.compact = compact::State::from_init(r);
        self.native.initialize(r);
        self.native.select_skills(&self.config.native_capabilities);
        self.discovery = vec![event(Event::Account(binding)), event(Event::Models(models))];
        labels.emit(&mut self.discovery);
        if !self.config.model_labels_only {
            self.discovery.extend(levels);
        }
        if self.config.probe && !self.config.usage_only {
            for legacy in [&identity.legacy, &identity.prior_cli]
                .into_iter()
                .flatten()
            {
                self.discovery
                    .push(event(Event::LegacyAccount(legacy.clone())));
            }
        }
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
        if !self.config.probe {
            let expected = self.launch_settings();
            profile::managed::effective(r, &expected, self.full_access())?;
            self.checks.settings(r, &expected);
        }
        self.suggestion.settings(r);
        if self.config.prediction_only && self.suggestion.disabled_by_user {
            return Err(Error::Policy);
        }
        self.native.settings(r);
        self.phase = Phase::Hooks;
        Ok(vec![rpc("hooks", json!({"subtype":"get_hooks_listing"}))])
    }

    fn hooks(&mut self, r: &Value) -> Reply {
        // A provider hook can independently require a human decision.
        self.checks.hooks(r);
        self.native.hooks(r);
        if self.config.model_labels_only {
            return Ok(self.probed());
        }
        if !self.usage_available || self.config.discovery {
            return self.usage(&Value::Null);
        }
        self.phase = Phase::Usage;
        // Without skip_behaviors, the CLI scans other recent transcripts.
        Ok(vec![rpc(
            "usage",
            json!({"subtype":"get_usage","skip_behaviors":true}),
        )])
    }

    fn usage(&mut self, r: &Value) -> Reply {
        let identity = self.identity.as_ref().ok_or(Error::Auth)?;
        let (sample, restriction) = identity.usage(r);
        if self.config.probe {
            if !self.config.usage_only {
                self.discovery
                    .push(event(Event::AccountDisplay(identity.display())));
            }
            if self.config.discovery {
                self.phase = Phase::Inventory(0);
                let mut out = std::mem::take(&mut self.discovery);
                self.native.preview(&mut out);
                out.push(rpc("inventory-0", json!({"subtype":"mcp_status"})));
                return Ok(out);
            }
            if let Some(sample) = sample {
                self.discovery.push(event(sample));
            }
            return Ok(self.probed());
        }
        if let Some(reason) = restriction
            && !self.config.verify_checkpoint
        {
            return Err(reason);
        }
        if !self.config.tools.is_empty() {
            // SDK discovery runs concurrently with account checks. Never send
            // a prompt until this particular process has the role inventory.
            self.phase = Phase::Listing;
            return Ok(self.inventory_request().into_iter().collect());
        }
        if !self.config.native_capabilities.is_empty() {
            self.phase = Phase::Inventory(0);
            return Ok(vec![rpc("inventory-0", json!({"subtype":"mcp_status"}))]);
        }
        Ok(self.ready())
    }

    fn probed(&mut self) -> Vec<Output> {
        let mut out = std::mem::take(&mut self.discovery);
        if self.config.discovery {
            out.push(event(Event::NativeInventory(
                std::mem::take(&mut self.native).finish(),
            )));
        }
        self.phase = Phase::Finished;
        out.push(event(Event::Probed));
        out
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
