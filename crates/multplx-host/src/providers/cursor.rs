//! Unified Grok Build 2.x ACP over private pipes. The installed legacy Cursor
//! CLI has a different authentication and launch contract, even with ACP v1.
//! https://docs.grok.com/build/cli/headless-scripting
//! https://agentclientprotocol.com/protocol/v1/authentication
use super::common::*;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::Component;
mod session;
mod tools;
use tools::Activity;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    New,
    Initialize,
    Status,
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
    phase: Phase,
    sequence: u64,
    capabilities: Value,
    binding: String,
    session: Option<String>,
    turn: Option<String>,
    started: bool,
    cancelling: bool,
    activity: Activity,
}

type Outputs = Result<Vec<Output>, Error>;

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
fn explicit_model(model: &str) -> bool {
    identifier(model)
        && !model.starts_with('-')
        && !matches!(
            model.to_ascii_lowercase().as_str(),
            "auto" | "default" | "router"
        )
}

pub fn new(config: &Config) -> Result<Adapter, Error> {
    let parts: Vec<_> = config.version.split('.').collect();
    if config.provider != "cursor"
        || parts.len() != 3
        || parts[0] != "2"
        || parts
            .iter()
            .any(|p| p.parse::<u32>().is_err() || !p.bytes().all(|b| b.is_ascii_digit()))
    {
        return Err(Error::Unsupported);
    }
    for path in [&config.cwd, &config.home] {
        if !path.is_absolute()
            || path.to_str().is_none()
            || path.components().any(|c| c == Component::ParentDir)
        {
            return Err(Error::InvalidConfig);
        }
    }
    if config.probe && config.resume.is_some() {
        return Err(Error::InvalidConfig);
    }
    if !config.probe {
        // ACP has no direct call channel for Multplx actions. Never silently
        // omit a required action set or downgrade a writable assignment.
        if config.writable || !config.tools.is_empty() || config.bridge.is_some() {
            return Err(Error::Policy);
        }
        if !config.model.as_deref().is_some_and(explicit_model)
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

    // Authentication confirms the selected credential profile, not a global
    // user ID. ACP forbids using display-only accounts or email as stable IDs.
    // The host supplies an isolated, canonical, user-selected credential home.
    let mut digest = Sha256::new();
    digest.update(b"cursor\0cached_token\0");
    digest.update(config.home.as_os_str().as_encoded_bytes());
    let binding = format!("cursor-profile-{:x}", digest.finalize());
    if config.account.as_ref().is_some_and(|a| *a != binding) {
        return Err(Error::Auth);
    }
    Ok(Adapter {
        config: config.clone(),
        phase: Phase::New,
        sequence: 0,
        capabilities: Value::Null,
        binding,
        session: None,
        turn: None,
        started: false,
        cancelling: false,
        activity: Activity::default(),
    })
}

impl AdapterProtocol for Adapter {
    fn args(&self) -> Vec<String> {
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
            Input::Open if self.phase == Phase::New => Ok(vec![self.request(
                Phase::Initialize,
                "initialize",
                json!({
                    "protocolVersion":1,"clientCapabilities":{},
                    "clientInfo":{"name":"multplx","version":env!("CARGO_PKG_VERSION")}
                }),
            )]),
            Input::Start { id, text } => self.prompt(id, text, &[]),
            Input::StartAttached {
                id,
                text,
                attachments,
            } => self.prompt(id, text, &attachments),
            Input::Interrupt { session, turn } => self.interrupt(&session, &turn),
            Input::Decide { id, allow } if self.phase == Phase::Prompt && !self.cancelling => {
                self.activity.decide(&id, allow)
            }
            Input::ToolResult { .. } => Err(Error::Unsupported),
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
        match (self.phase, code) {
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
