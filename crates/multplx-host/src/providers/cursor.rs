//! Cursor Agent and unified Grok Build have distinct ACP 1 contracts. Never
//! negotiate between them on an authentication failure.
//! https://docs.grok.com/build/cli/headless-scripting
//! https://agentclientprotocol.com/protocol/v1/authentication
use super::common::*;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::Component;
mod agent;
mod controls;
mod questions;
mod session;
pub(crate) use agent::{
    check_cli_launch, check_credentials, supports_cli_login, use_cli_profile, workspace_approval,
};
pub(crate) use session::plan_notice;
mod tools;
use tools::Activity;
pub(super) use tools::permission_id;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    New,
    Initialize,
    Status,
    SignedOut,
    Catalog,
    Listing,
    Configuring,
    Authenticate,
    Opening,
    Ready,
    Prompt,
    Closing(End),
    Done,
}

/// One negotiated conversation and at most one prompt per guarded execution.
/// The next execution resumes the exact session after the host verifies exit.
pub struct Adapter {
    config: Config,
    agent: Option<agent::Agent>,
    phase: Phase,
    sequence: u64,
    capabilities: Value,
    binding: String,
    session: Option<String>,
    turn: Option<String>,
    started: bool,
    suggestion: Option<String>,
    suggestion_withdrawn: bool,
    pending_context: Option<crate::protocol::ContextWindow>,
    cancelling: bool,
    activity: Activity,
}

type Outputs = Result<Vec<Output>, Error>;

// Classify only CLI error fields, before accepting a turn. An unavailable
// entitlement does not prove the user is signed out or permit a CLI switch.
pub(super) fn failure(message: &str) -> Option<Error> {
    let reason = message.to_ascii_lowercase().replace(['_', '-'], " ");
    let access_denied = [
        "does not have access to",
        "do not have access to",
        "don't have access to",
        "doesn't have access to",
    ]
    .iter()
    .any(|pattern| reason.contains(pattern))
        && [
            "model",
            "grok build",
            "cursor agent",
            "subscription",
            "plan",
        ]
        .iter()
        .any(|scope| reason.contains(scope));
    if access_denied
        || [
            "not entitled",
            "no entitlement",
            "missing entitlement",
            "entitlement required",
            "entitlement denied",
            "insufficient entitlement",
            "not enabled for your account",
            "not available on your plan",
            "model access denied",
        ]
        .iter()
        .any(|pattern| reason.contains(pattern))
    {
        return Some(Error::CursorEntitlement);
    }
    crate::providers::driver::environment::failure(message)
}

fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 256
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.:/+".contains(&b))
}
fn field<'a>(object: &'a Value, key: &str) -> Result<&'a str, Error> {
    object[key]
        .as_str()
        .filter(|s| identifier(s))
        .ok_or(Error::Protocol)
}

// Cursor can join a call handle and a function handle with LF. Keep both
// parts in the identity without ever passing a newline into the host. Map
// literal IDs in our reserved namespace too, so they cannot alias a pair.
pub(super) fn tool_id(call: &Value) -> Result<String, Error> {
    const PREFIX: &str = "cursor-call-";
    let id = call["toolCallId"].as_str().ok_or(Error::Protocol)?;
    if identifier(id) {
        if !id.starts_with(PREFIX) {
            return Ok(id.to_owned());
        }
    } else if id.len() > 256
        || !id.split_once('\n').is_some_and(|(first, second)| {
            first.starts_with("call-")
                && first.len() > 5
                && identifier(first)
                && second.starts_with("fc_")
                && second.len() > 3
                && identifier(second)
        })
    {
        return Err(Error::Protocol);
    }
    Ok(format!("{PREFIX}{:x}", Sha256::digest(id.as_bytes())))
}

fn explicit_model(model: &str) -> bool {
    identifier(model)
        && !model.starts_with('-')
        && !matches!(
            model.to_ascii_lowercase().as_str(),
            "auto" | "default" | "router"
        )
}

pub fn new(config: &Config) -> Result<Adapter, Error> {
    let legacy = super::version::supported("cursor", &config.version);
    if config.provider != "cursor" || !legacy && !super::version::generic_acp(&config.version) {
        return Err(Error::Unsupported);
    }
    if (config.full_access || !config.options.is_empty() || config.native_login) && !legacy {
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
    for path in [&config.cwd, &config.home] {
        if !path.is_absolute()
            || path.to_str().is_none()
            || path.components().any(|c| c == Component::ParentDir)
        {
            return Err(Error::InvalidConfig);
        }
    }
    check_cli_launch(config)?;
    if config.probe && config.resume.is_some() {
        return Err(Error::InvalidConfig);
    }
    if !config.probe {
        // ACP has no direct call channel for Multplx actions. Never silently
        // omit a required action set or downgrade a writable assignment.
        if !legacy && (config.writable || !config.tools.is_empty()) || config.bridge.is_some() {
            return Err(Error::Policy);
        }
        if !config
            .model
            .as_deref()
            .is_some_and(|m| explicit_model(m) || legacy && m == "auto")
            || config
                .effort
                .as_deref()
                .is_some_and(|e| !identifier(e) || e.starts_with('-'))
        {
            return Err(Error::Model);
        }
        if config
            .resume
            .as_deref()
            .is_some_and(|s| !identifier(s) || config.account.is_none())
        {
            return Err(Error::Resume);
        }
    }

    // Generic ACP can confirm only a selected profile. Cursor Agent
    // replaces this placeholder with its verified CLI user and team.
    let mut digest = Sha256::new();
    digest.update(b"cursor\0cached_token\0");
    digest.update(config.home.as_os_str().as_encoded_bytes());
    let binding = format!("cursor-profile-{:x}", digest.finalize());
    if !legacy && config.account.as_ref().is_some_and(|a| *a != binding) {
        return Err(Error::Auth);
    }
    let mut activity = Activity::default();
    activity.cursor = legacy;
    activity.writable = legacy && (config.writable || config.full_access);
    Ok(Adapter {
        config: config.clone(),
        agent: legacy.then(agent::Agent::default),
        phase: Phase::New,
        sequence: 0,
        capabilities: Value::Null,
        binding,
        session: None,
        turn: None,
        started: false,
        suggestion: None,
        suggestion_withdrawn: false,
        pending_context: None,
        cancelling: false,
        activity,
    })
}

impl Adapter {
    fn replaying(&self) -> Option<&str> {
        if self.phase == Phase::Opening
            && !self.capabilities["sessionCapabilities"]["resume"].is_object()
        {
            self.config.resume.as_deref()
        } else {
            None
        }
    }
}

impl AdapterProtocol for Adapter {
    fn cancel_prompt_suggestion(&mut self) -> Vec<Output> {
        self.config.prompt_suggestions = false;
        self.suggestion = None;
        self.suggestion_withdrawn = false;
        Vec::new()
    }

    fn frame_limit(&self) -> usize {
        if self.phase == Phase::Prompt || self.replaying().is_some() {
            large::LIMIT
        } else {
            crate::protocol::MAX_FRAME_BYTES
        }
    }

    fn frame_overflow(&self) -> Error {
        if self.replaying().is_some() {
            Error::ResumeOversize
        } else {
            Error::Oversize
        }
    }

    fn large_frame(&mut self, bytes: &[u8]) -> Result<Value, Error> {
        if self.frame_limit() != large::LIMIT {
            return Err(Error::Oversize);
        }
        large::cursor(bytes, self.replaying())
    }

    fn can_interrupt_and_follow_up(&self) -> bool {
        // This is a new guarded execution on the same saved conversation.
        // The host releases its queued input only after cancellation and exit.
        self.agent.is_some()
            && self.phase == Phase::Prompt
            && self.started
            && !self.cancelling
            && self.can_reopen_agent_session()
    }

    fn can_follow_up_with_images(&self) -> bool {
        self.can_interrupt_and_follow_up() && self.supports_images()
    }

    fn env(&self) -> Vec<(String, String)> {
        if self.agent.is_some() {
            if self.config.existing_native.is_some() {
                let mut env = vec![("CURSOR_INVOKED_AS".into(), "cursor-agent".into())];
                if agent::fixture(&self.config) {
                    env.push(("AGENT_CLI_CREDENTIAL_STORE".into(), "file".into()));
                }
                return env;
            }
            return vec![
                (
                    "CURSOR_CONFIG_DIR".into(),
                    self.config.home.display().to_string(),
                ),
                ("AGENT_CLI_CREDENTIAL_STORE".into(), "file".into()),
                ("CURSOR_INVOKED_AS".into(), "cursor-agent".into()),
            ];
        }
        vec![]
    }
    fn recheck_status(&self) -> bool {
        self.agent.as_ref().is_some_and(|agent| {
            self.phase == Phase::Catalog && !agent.authenticated
                || self.phase == Phase::Opening
                    && self.config.existing_native.is_some()
                    && !agent.reconfirmed
        })
    }
    fn login_args(&self) -> Option<Vec<String>> {
        (self.config.native_login && self.agent.as_ref().is_some_and(|a| a.needs_login))
            .then(|| vec![self.entrypoint(), "login".into()])
    }
    fn status_args(&self) -> Option<Vec<String>> {
        self.agent.as_ref().map(|_| {
            vec![
                self.entrypoint(),
                "status".into(),
                "--format".into(),
                "json".into(),
            ]
        })
    }
    fn status(&mut self, code: i32, value: Value) -> Result<(), Error> {
        self.read_status(code, value)
    }
    fn args(&self) -> Vec<String> {
        if self.agent.is_some() {
            // Use the same effective turn grant as Claude and MCP callbacks.
            // Keep explicit provider questions independent of folder trust.
            let sandbox = if super::policy::McpPolicy::for_config(&self.config).full() {
                "disabled"
            } else {
                "enabled"
            };
            let mut args = vec![self.entrypoint(), "--sandbox".into(), sandbox.into()];
            if self.config.cursor_workspace_approval.is_some() {
                args.push("--trust".into());
            }
            if !self.config.probe && self.mode() == "ask" {
                args.extend(["--mode".into(), "ask".into()]);
            }
            // Cursor's codebase worker can hold the checkout for five minutes
            // after ACP exits, blocking the next turn's occupancy check. Skip
            // it on every native ACP launch, including read-only predictions.
            args.extend(["--disable-codebase-ref".into(), "acp".into()]);
            return args;
        }
        let mut args = vec![
            "--no-auto-update",
            "--no-subagents",
            "--no-memory",
            "--disable-web-search",
            "--sandbox",
            "read-only",
            "--tools",
            "Read,Grep,Glob",
        ];
        if !self.config.probe {
            if let Some(model) = &self.config.model {
                args.extend(["--model", model]);
            }
            if let Some(effort) = &self.config.effort {
                args.extend(["--effort", effort]);
            }
        }
        args.extend(["agent", "stdio"]);
        args.into_iter().map(String::from).collect()
    }

    fn handle(&mut self, input: Input) -> Outputs {
        match input {
            Input::Login if self.phase == Phase::SignedOut => Ok(vec![self.authenticate()]),
            // No ACP v1 cancel-auth acknowledgement. The owner stops this
            // child and must report the browser result as unconfirmed.
            Input::CancelLogin if self.phase == Phase::Authenticate && self.agent.is_some() => {
                self.phase = Phase::Done;
                Err(Error::Uncertain)
            }
            Input::Open if self.phase == Phase::New => {
                let mut capabilities = if let Some(agent) = &self.agent {
                    agent.capabilities()?
                } else {
                    json!({})
                };
                if self.config.prompt_suggestions
                    && !self.config.prediction_only
                    && !self.config.probe
                {
                    capabilities["session"]["promptSuggestions"] = json!({});
                }
                Ok(vec![self.request(
                    Phase::Initialize,
                    "initialize",
                    json!({
                        "protocolVersion":1,"clientCapabilities":capabilities,
                        "clientInfo":{"name":"multplx","version":env!("CARGO_PKG_VERSION")}
                    }),
                )])
            }
            // Cursor's interactive UI owns summarizeAction. ACP advertises
            // custom commands and skills too, so even an advertised /compact
            // could send a normal user prompt instead of compacting context.
            Input::Compact { session }
                if self.phase == Phase::Ready && self.session.as_ref() == Some(&session) =>
            {
                Err(Error::Unsupported)
            }
            Input::Start { id, text } => self.prompt(id, text, &[]),
            Input::StartAttached {
                id,
                text,
                attachments,
            } => self.prompt(id, text, &attachments),
            // Cursor's interactive CLI can steer, but its ACP v1 handlePrompt
            // cancels the previous request first. Neither ACP transport here
            // negotiates an in-turn input with a delivery acknowledgement.
            // Decline late controls without disturbing the original prompt.
            Input::Steer { id, turn, .. } => Ok(vec![Output::Event(Event::Steer {
                id,
                turn,
                status: SteerStatus::Rejected,
            })]),
            Input::Interrupt { session, turn } => self.interrupt(&session, &turn),
            Input::Decide { id, allow } if self.phase == Phase::Prompt && !self.cancelling => {
                self.activity.decide(&id, allow)
            }
            Input::ToolResult { id, error, .. } => self.answered(&id, error),
            Input::Frame(frame) => {
                let result = self.frame(frame);
                if result.is_err() {
                    self.phase = Phase::Done;
                }
                result
            }
            _ => Err(Error::Stale),
        }
    }
}

impl Adapter {
    fn request(&mut self, next: Phase, method: &str, params: Value) -> Output {
        self.phase = next;
        self.sequence += 1;
        Output::Send(json!({"jsonrpc":"2.0","id":self.sequence,"method":method,"params":params}))
    }

    fn frame(&mut self, frame: Value) -> Outputs {
        if frame["jsonrpc"] != "2.0" || matches!(self.phase, Phase::New | Phase::Done) {
            return Err(Error::Protocol);
        }
        if let Some(method) = frame.get("method") {
            if frame.get("result").is_some() || frame.get("error").is_some() {
                return Err(Error::Protocol);
            }
            let method = method.as_str().ok_or(Error::Protocol)?;
            if let Some(id) = frame.get("id") {
                if !(id.as_str().is_some_and(identifier) || id.is_i64()) {
                    return Err(Error::Protocol);
                }
                if method == "session/request_permission" {
                    return self.permission(id, &frame["params"]);
                }
                if self.agent.is_some() && method.starts_with("cursor/") {
                    return self.extension(id, method, &frame["params"]);
                }
                return Ok(vec![Output::Send(json!({"jsonrpc":"2.0","id":id,
                    "error":{"code":-32601,"message":"Unsupported method"}}))]);
            }
            match method {
                "session/update" => self.update(&frame["params"]),
                "auth/status_update" => self.status_update(&frame["params"]),
                _ => Ok(vec![]),
            }
        } else {
            let matches = if self.phase == Phase::Prompt {
                frame["id"].as_str() == self.turn.as_deref()
            } else {
                self.phase != Phase::Ready && frame["id"].as_u64() == Some(self.sequence)
            };
            if !matches || frame.get("result").is_some() == frame.get("error").is_some() {
                return Err(Error::Stale);
            }
            if let Some(err) = frame.get("error") {
                return self.rpc_error(err);
            }
            let result = &frame["result"];
            if !result.is_object() {
                return Err(Error::Protocol);
            }
            match self.phase {
                Phase::Initialize => self.initialized(result),
                Phase::Catalog => self.catalog(result),
                Phase::Listing => self.listed(result),
                Phase::Configuring => self.configured(result),
                Phase::Status => match result["state"].as_str() {
                    Some("authenticated") => Ok(vec![self.authenticate()]),
                    Some("unauthenticated") => self.signed_out(),
                    _ => Err(Error::Auth),
                },
                Phase::Authenticate => self.authenticated(result),
                Phase::Opening => self.opened(result),
                Phase::Prompt => self.finished(result),
                Phase::Closing(status) => self.ended(status),
                _ => Err(Error::Stale),
            }
        }
    }

    fn initialized(&mut self, response: &Value) -> Outputs {
        if response["protocolVersion"] != 1
            || !response["agentCapabilities"].is_object()
            || response
                .pointer("/agentInfo/version")
                .is_some_and(|v| v != &self.config.version)
        {
            return Err(Error::Unsupported);
        }
        let methods = response["authMethods"].as_array().ok_or(Error::Auth)?;
        let mut known = std::collections::HashSet::new();
        let mut cached = false;
        for m in methods {
            let id = field(m, "id")?;
            if !known.insert(id) {
                return Err(Error::Protocol);
            }
            if m.get("type").is_some_and(|t| t != "agent") {
                continue;
            }
            cached |= id == "cached_token";
        }
        if self.agent.is_some() {
            if !methods.iter().any(|method| {
                method["id"] == "cursor_login"
                    && method.get("type").is_none_or(|kind| kind == "agent")
            }) {
                return Err(Error::Billing);
            }
            self.capabilities = response["agentCapabilities"].clone();
            return self.after_initialize();
        }
        if !cached {
            return Err(Error::Billing);
        }
        self.capabilities = response["agentCapabilities"].clone();
        match &self.capabilities["auth"]["status"] {
            Value::Object(_) => Ok(vec![self.request(Phase::Status, "auth/status", json!({}))]),
            Value::Null => Ok(vec![self.authenticate()]),
            _ => Err(Error::Protocol),
        }
    }

    fn authenticate(&mut self) -> Output {
        if self.agent.is_some() {
            return self.request(
                Phase::Authenticate,
                "authenticate",
                json!({"methodId":"cursor_login"}),
            );
        }
        self.request(
            Phase::Authenticate,
            "authenticate",
            json!({
                "methodId":"cached_token","_meta":{"headless":true}
            }),
        )
    }

    fn authenticated(&mut self, result: &Value) -> Outputs {
        // ACP authenticate succeeds with an empty result. A challenge or
        // alternate credential response cannot authorize a session.
        if !result.as_object().is_some_and(|fields| {
            fields
                .iter()
                .all(|(key, value)| key == "_meta" && value.is_object())
        }) {
            return Err(Error::Auth);
        }
        if self.agent.is_some() {
            return self.after_login();
        }
        if self.config.probe {
            // cached_token is local to the pinned private profile. ACP does
            // not establish a billing source, stable identity, or model list.
            // Keep this separate from a qualified Account / Probed receipt.
            self.phase = Phase::Done;
            return Ok(vec![Output::Event(Event::Blocked(Error::Billing))]);
        }
        Ok(vec![
            Output::Event(Event::Account(self.binding.clone())),
            self.open_session()?,
        ])
    }

    fn signed_out(&mut self) -> Outputs {
        self.phase = Phase::Done;
        if self.config.probe {
            // SignedOut makes the shared setup handler request Login. The
            // Cursor connection is cache-only and must stop here instead.
            return Err(Error::Auth);
        }
        Ok(vec![Output::Event(Event::SignedOut)])
    }

    fn status_update(&mut self, status: &Value) -> Outputs {
        if !self.capabilities["auth"]["status"].is_object() {
            return Err(Error::Protocol);
        }
        // The notification is a hint. Never advance on it, even if it says
        // authenticated. A change after binding needs a fresh verification.
        match self.phase {
            Phase::Status | Phase::Authenticate if status["state"] == "authenticated" => Ok(vec![]),
            Phase::Prompt | Phase::Closing(_) => Err(Error::Uncertain),
            _ => Err(Error::Auth),
        }
    }

    fn rpc_error(&mut self, error: &Value) -> Outputs {
        let code = error["code"].as_i64().ok_or(Error::Protocol)?;
        if self.agent.is_some()
            && self.phase == Phase::Opening
            && (error["message"]
                .as_str()
                .is_some_and(|message| message.contains("Workspace Trust Required"))
                || error["data"]["workspacePath"].is_string())
        {
            return Err(Error::CursorWorkspace);
        }
        if !self.started && !matches!(self.phase, Phase::Closing(_)) {
            for field in [
                &error["data"]["code"],
                &error["message"],
                &error["data"]["message"],
            ] {
                if let Some(error) = field.as_str().and_then(failure) {
                    return Err(error);
                }
            }
            let reason = error["message"]
                .as_str()
                .unwrap_or_default()
                .to_ascii_lowercase();
            if [
                "rate limit reached",
                "rate limit exceeded",
                "spending limit reached",
                "spend limit reached",
                "usage limit reached",
                "quota exceeded",
            ]
            .iter()
            .any(|text| reason.contains(text))
            {
                return Err(Error::Quota);
            }
        }
        if self.agent.is_some() && self.phase == Phase::Authenticate {
            return Err(Error::Auth);
        }
        match (self.phase, code) {
            (Phase::Configuring, _) => Err(Error::Model),
            (Phase::Listing, -32602) => Err(Error::Resume),
            (Phase::Authenticate, -32000) => self.signed_out(),
            (Phase::Closing(_), _) => Err(Error::Uncertain),
            (Phase::Prompt, _) if self.started => Err(Error::Uncertain),
            (_, -32000) => Err(Error::Auth),
            (_, -32601) => Err(Error::Unsupported),
            (Phase::Opening, _) if self.config.resume.is_some() => Err(Error::Resume),
            _ => Err(Error::Protocol),
        }
    }
}
