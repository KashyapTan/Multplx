//! One guarded Claude Code process per turn. Only the host may queue work.
//! The registry gates real deployments separately from protocol qualification.
//! Only a provider-owned sign-in in the designated private profile is eligible.
//! Even a no-prompt CLI can write profile files. Never point this at an external home.
use super::common::*;
use crate::tools::Mcp;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};

mod control;
mod stream;

type Reply = Result<Vec<Output>, Error>;

#[derive(Default, PartialEq)]
enum Phase {
    #[default]
    New,
    Initializing,
    Checking,
    Hooks,
    Usage,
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
    subscription: String,
    discovery: Vec<Output>,
    turn: String,
    seen: HashSet<String>,
    interrupt: Option<String>,
    interrupt_confirmed: bool,
    result: Option<End>,
    lifecycle: Option<End>,
    initialized: bool,
    mcp: Mcp,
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
    // Changes to the binary require requalification of the lifecycle wire contract.
    if config.provider != "claude"
        || config.version != "2.1.332"
        || config.bridge.is_some()
        || config.logout
        || config.usage_only
    {
        return Err(Error::Unsupported);
    }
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
    for schema in &config.tools {
        if !token(&schema["name"])?.starts_with("mx_") || !schema["inputSchema"].is_object() {
            return Err(Error::Policy);
        }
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
            "default",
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

    fn env(&self) -> Vec<(String, String)> {
        vec![(
            "CLAUDE_CONFIG_DIR".into(),
            self.config.home.to_string_lossy().into_owned(),
        )]
    }

    fn handle(&mut self, input: Input) -> Reply {
        match input {
            Input::Open if self.phase == Phase::New => {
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
            Input::Frame(frame) if !matches!(self.phase, Phase::New | Phase::Finished) => {
                let result = self.frame(frame);
                if result.is_err()
                    && matches!(
                        self.phase,
                        Phase::Initializing | Phase::Checking | Phase::Hooks | Phase::Usage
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
    fn launch_settings(&self) -> Value {
        json!({
            "autoMemoryEnabled":false,
            "disableAllHooks":true,
            "disableClaudeAiConnectors":true,
            "permissions":{
                "ask": self.required_asks(),
                "blockReadsOutsideWorkingDirectories":true,
                "blockWritesOutsideWorkingDirectories":true
            }
        })
    }

    fn file_tools(&self) -> &'static [&'static str] {
        if self.config.probe {
            &[]
        } else if self.config.writable {
            &["Read", "Glob", "Grep", "Edit", "Write"]
        } else {
            &["Read", "Glob", "Grep"]
        }
    }

    fn required_asks(&self) -> Vec<&'static str> {
        let mut required = self.file_tools().to_vec();
        required.push("mcp__multplx__*");
        required
    }

    fn start(&mut self, id: String, content: Value) -> Reply {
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
        if r["current_permission_mode"] != "default" {
            return Err(Error::Policy);
        }
        let account = &r["account"];
        if account["apiProvider"] != "firstParty"
            || (!account["apiKeySource"].is_null() && account["apiKeySource"] != "none")
        {
            return Err(Error::Billing);
        }
        // The CLI owns sign-in. Never infer the account from a directory, token or model list.
        if account["tokenSource"] != "claude.ai" {
            return Err(Error::Auth);
        }
        // SignedOut would ask the host to begin a login. This adapter never
        // starts login, logout or a fallback authentication flow.
        self.subscription = token(&account["subscriptionType"])
            .map_err(|_| Error::Auth)?
            .to_owned();
        if !matches!(
            self.subscription.as_str(),
            "pro" | "max" | "team" | "enterprise" | "ultra"
        ) {
            return Err(Error::Billing);
        }
        let mut h = Sha256::new();
        h.update(b"claude\0firstParty\0claude.ai");
        for key in ["email", "organization", "subscriptionType"] {
            let v = account[key]
                .as_str()
                .filter(|v| !v.trim().is_empty() && !v.chars().any(char::is_control))
                .ok_or(Error::Auth)?;
            h.update([0]);
            h.update(v.as_bytes());
        }
        let binding = format!("{:x}", h.finalize());
        if self
            .config
            .account
            .as_ref()
            .is_some_and(|expected| *expected != binding)
        {
            return Err(Error::Auth);
        }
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
        let expected = self.launch_settings();
        if applied["outsideFileToolReadsBlocked"] != true
            || applied["outsideFileToolWritesBlocked"] != true
            || r["effective"] != expected
            || r["sources"] != json!([{"source":"flagSettings","settings":expected}])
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
        // This observation cannot enforce a spending limit. The release gate
        // remains closed until Anthropic qualifies the actual account route.
        if r["subscription_type"] != self.subscription
            || r["rate_limits_available"] != true
            || r["rate_limits"]["extra_usage"]["is_enabled"] != false
            || r.get("behaviors") != Some(&Value::Null)
        {
            return Err(Error::Billing);
        }
        let mut out = std::mem::take(&mut self.discovery);
        if self.config.probe {
            self.phase = Phase::Finished;
            out.push(event(Event::Probed));
        } else {
            self.phase = Phase::Ready;
            out.push(event(Event::Ready {
                session: self.session.clone(),
                model: self.model.clone(),
            }));
        }
        Ok(out)
    }
}
