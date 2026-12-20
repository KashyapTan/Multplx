//! Codex app-server v2 over the execution guard's private stdio channel.
//! One server, at most one submitted turn. No queue writes, steering, startup
//! messages or retries. A new execution rechecks the saved thread before load.
use super::common::*;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

mod account;
mod hooks;
pub(crate) use mcp::validate_inactive;
pub(crate) use setup::{app_preferences, skill_preferences, suppressed_feature};
mod mcp;
mod patch;
mod requests;
mod session;
mod shell;
pub use shell::ShellPolicy;
mod setup;
mod stream;

type Result<T> = std::result::Result<T, Error>;
type Outputs = Result<Vec<Output>>;

fn text(value: &Value) -> Result<&str> {
    value
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or(Error::Protocol)
}

fn key(value: &Value) -> Result<String> {
    let s = text(value)?;
    if s.len() > 256 || !s.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(Error::Protocol);
    }
    Ok(s.to_owned())
}

fn event(e: Event) -> Output {
    Output::Event(e)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    New,
    Opening,
    SignedOut,
    LoggingOut,
    Login,
    Cancel,
    Resuming,
    Ready,
    Confirming,
    Starting,
    Active,
    Stopping,
    Settling,
    Done,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Rpc {
    Init,
    ConfigRead,
    Requirements,
    Hooks,
    Account,
    Sessions,
    Logout,
    ConfirmLogout,
    Login,
    Cancel,
    Models,
    Quota,
    Skills,
    Mcp,
    NewThread,
    Inventory,
    Read,
    History,
    Queue,
    Resume,
    Background,
    Turn,
    Interrupt,
}
impl Rpc {
    fn name(self) -> &'static str {
        match self {
            Self::Init => "initialize",
            Self::ConfigRead => "config/read",
            Self::Hooks => "hooks/list",
            Self::Requirements => "configRequirements/read",
            Self::Account | Self::ConfirmLogout => "account/read",
            Self::Sessions => "accountSession/list",
            Self::Logout => "account/logout",
            Self::Login => "account/login/start",
            Self::Cancel => "account/login/cancel",
            Self::Models => "model/list",
            Self::Quota => "account/rateLimits/read",
            Self::Skills => "skills/list",
            Self::Mcp => "mcpServerStatus/list",
            Self::NewThread => "thread/start",
            Self::Inventory => "thread/loaded/list",
            Self::Read => "thread/read",
            Self::History => "thread/turns/list",
            Self::Queue => "thread/queue/list",
            Self::Resume => "thread/resume",
            Self::Background => "thread/backgroundTerminals/list",
            Self::Turn => "turn/start",
            Self::Interrupt => "turn/interrupt",
        }
    }
}

pub struct Adapter {
    config: Config,
    phase: Phase,
    next: u64,
    waiting: BTreeMap<u64, Rpc>,
    login: Option<String>,
    identity: account::Identity,
    hooks: hooks::Policy,
    session: String,
    mcp: Vec<McpStatus>,
    model: String,
    models: BTreeMap<String, Vec<String>>,
    images: BTreeSet<String>,
    history: session::History,
    turn: String,
    observed_start: Option<String>,
    accepted_start: Option<String>,
    end: Option<End>,
    requests: requests::Requests,
    tools: BTreeMap<String, String>,
    finals: BTreeSet<String>,
}

pub fn new(config: &Config) -> Result<Adapter> {
    setup::validate(config)?;
    Ok(Adapter {
        config: config.clone(),
        phase: Phase::New,
        next: 0,
        waiting: BTreeMap::new(),
        login: None,
        identity: Default::default(),
        hooks: Default::default(),
        session: config.resume.clone().unwrap_or_default(),
        mcp: vec![],
        model: config.model.clone().unwrap_or_default(),
        models: BTreeMap::new(),
        images: BTreeSet::new(),
        history: Default::default(),
        turn: String::new(),
        observed_start: None,
        accepted_start: None,
        end: None,
        requests: Default::default(),
        tools: BTreeMap::new(),
        finals: BTreeSet::new(),
    })
}

impl AdapterProtocol for Adapter {
    fn args(&self) -> Vec<String> {
        setup::args(&self.config)
    }
    fn env(&self) -> Vec<(String, String)> {
        vec![(
            "CODEX_HOME".into(),
            setup::profile_home(&self.config).display().to_string(),
        )]
    }
    fn handle(&mut self, input: Input) -> Outputs {
        match input {
            Input::Open if self.phase == Phase::New => {
                self.phase = Phase::Opening;
                Ok(vec![self.request(Rpc::Init,json!({
                    "clientInfo":{"name":"multplx","title":"Multplx","version":env!("CARGO_PKG_VERSION")},
                    "capabilities":{"experimentalApi":true,"requiredHumanApproval":true}
                }))])
            }
            Input::Login
                if self.phase == Phase::SignedOut && self.config.existing_codex.is_none() =>
            {
                self.phase = Phase::Login;
                Ok(vec![self.request(Rpc::Login, json!({"type":"chatgpt"}))])
            }
            Input::CancelLogin if self.phase == Phase::Login => self.cancel_login(),
            Input::Start { id, text } => self.start(id, text, vec![]),
            Input::StartAttached {
                id,
                text,
                attachments,
            } => self.start(id, text, attachments),
            Input::Interrupt { session, turn }
                if self.phase == Phase::Active && session == self.session && turn == self.turn =>
            {
                self.phase = Phase::Stopping;
                Ok(vec![self.request(
                    Rpc::Interrupt,
                    json!({"threadId":session,"turnId":turn}),
                )])
            }
            Input::ToolResult { id, result, error } => self.tool_reply(&id, result, error),
            Input::Decide { id, allow } if self.phase == Phase::Active => self.decide(&id, allow),
            Input::Frame(frame) if !matches!(self.phase, Phase::New | Phase::Done) => {
                let result = self.frame(frame);
                // A protocol conflict is fatal. Do not let later frames or
                // commands resurrect the same execution after a failed check.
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
    fn request(&mut self, kind: Rpc, params: Value) -> Output {
        self.next += 1;
        self.waiting.insert(self.next, kind);
        Output::Send(json!({"id":self.next,"method":kind.name(),"params":params}))
    }
    fn frame(&mut self, frame: Value) -> Outputs {
        if let Some(method) = frame.get("method") {
            let method = text(method)?;
            if let Some(id) = frame.get("id") {
                return self.server_request(id, method, &frame["params"]);
            }
            return self.notify(method, &frame["params"]);
        }
        let id = frame["id"].as_u64().ok_or(Error::Protocol)?;
        let rpc = self.waiting.remove(&id).ok_or(Error::Stale)?;
        if frame.get("error").is_some() {
            // A completion can win the interrupt race. The acknowledgement
            // itself never proves idle and never permits another send.
            if rpc == Rpc::Interrupt && self.phase == Phase::Settling {
                return Ok(vec![]);
            }
            if rpc == Rpc::Mcp {
                return self.status(&Value::Null);
            }
            if rpc == Rpc::Quota {
                // A failed refresh is unavailable evidence, never proof of
                // exhaustion or permission to bill another funding source.
                return self.setup(rpc, &Value::Null);
            }
            return Err(match rpc {
                // An unavailable identity check stops dispatch, but does not
                // establish that the CLI account changed or signed out.
                Rpc::Account | Rpc::Sessions
                    if self.config.existing_codex.is_some() && frame["error"]["code"] != 401 =>
                {
                    Error::Transport
                }
                Rpc::Login | Rpc::Account | Rpc::Cancel | Rpc::Sessions => Error::Auth,
                Rpc::Logout | Rpc::ConfirmLogout => Error::Uncertain,
                Rpc::Hooks => self.hooks.failure(),
                Rpc::Skills => Error::CodexSkillIsolation,
                Rpc::Models => Error::Model,
                Rpc::Resume | Rpc::Interrupt | Rpc::Turn => Error::Uncertain,
                _ if self.phase == Phase::Resuming => Error::Resume,
                _ if self.phase == Phase::Settling => Error::Uncertain,
                _ => Error::Protocol,
            });
        }
        let result = frame
            .get("result")
            .filter(|r| r.is_object())
            .ok_or(Error::Protocol)?;
        match rpc {
            Rpc::Init
            | Rpc::ConfigRead
            | Rpc::Requirements
            | Rpc::Hooks
            | Rpc::Login
            | Rpc::Cancel
            | Rpc::Account
            | Rpc::Sessions
            | Rpc::Logout
            | Rpc::ConfirmLogout
            | Rpc::Models
            | Rpc::Quota => self.setup(rpc, result),
            Rpc::Mcp => self.status(result),
            Rpc::Turn => self.started(&result["turn"], false),
            Rpc::Interrupt => Ok(vec![]),
            _ => self.session_response(rpc, result),
        }
    }
}
