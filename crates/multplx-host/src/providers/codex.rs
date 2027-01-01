//! Codex app-server v2 over the execution guard's private stdio channel.
//! One server, at most one submitted turn. No queue writes, startup
//! messages or retries. A new execution rechecks the saved thread before load.
use super::common::*;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

mod account;
mod catalog;
mod compact;
mod discovery;
mod hooks;
mod mcp;
mod patch;
mod requests;
pub(crate) use requests::INTERACTIVE_REFUSAL;
mod session;
mod shell;
pub use shell::ShellPolicy;
mod setup;
mod stream;
mod suggestions;
pub(super) use suggestions::sample_notice;

fn global_warning(params: &Value) -> bool {
    params.get("threadId") == Some(&Value::Null)
        && params["message"].is_string()
        && params.as_object().is_some_and(|fields| fields.len() == 2)
}

mod usage;

pub const MAX_EXCLUSIONS: usize = 256;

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

// Only a matching native browser completion opens this window. No account
// may be published until any overlapping update has been checked once.
enum LoginCheck {
    Initial,
    Invalidated,
    Rechecking(Option<String>),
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
    TokenUsage,
    Apps,
    Installed,
    Plugins,
    InstalledPlugins,
    Servers,
    NativeSkills,
    Skills,
    Mcp,
    NativeServer,
    NativeApps,
    NewThread,
    Inventory,
    Read,
    History,
    Queue,
    Resume,
    Background,
    Turn,
    Compact,
    Steer,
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
            Self::TokenUsage => "account/usage/read",
            Self::Apps => "app/list",
            Self::Installed | Self::NativeApps => "app/installed",
            Self::Plugins => "plugin/list",
            Self::InstalledPlugins => "plugin/installed",
            Self::Servers => "mcpServerStatus/list",
            Self::NativeSkills => "skills/list",
            Self::Skills => "skills/list",
            Self::Mcp | Self::NativeServer => "mcpServerStatus/list",
            Self::NewThread => "thread/start",
            Self::Inventory => "thread/loaded/list",
            Self::Read => "thread/read",
            Self::History => "thread/turns/list",
            Self::Queue => "thread/queue/list",
            Self::Resume => "thread/resume",
            Self::Background => "thread/backgroundTerminals/list",
            Self::Turn => "turn/start",
            Self::Compact => "thread/compact/start",
            Self::Steer => "turn/steer",
            Self::Interrupt => "turn/interrupt",
        }
    }
}

pub struct Adapter {
    config: Config,
    phase: Phase,
    next: u64,
    waiting: BTreeMap<u64, Rpc>,
    compaction: Option<compact::Progress>,
    suggestion: suggestions::Suggestion,
    steers: BTreeMap<u64, Option<String>>,
    steer_ids: BTreeSet<String>,
    login: Option<String>,
    login_check: Option<LoginCheck>,
    identity: account::Identity,
    usage_probe: Option<usage::Pending>,
    hooks: hooks::Policy,
    session: String,
    mcp: Vec<McpStatus>,
    mcp_pending: BTreeMap<u64, mcp::Pending>,
    provider: String,
    login_methods: Option<Vec<String>>,
    tiers: BTreeMap<String, Vec<String>>,
    skills: BTreeMap<String, Option<String>>,
    discovery: discovery::Inventory,
    model: String,
    catalog_default: Option<String>,
    profile_default: bool,
    ambiguous_default: bool,
    models: BTreeMap<String, Vec<String>>,
    model_labels: ModelLabels,
    images: BTreeSet<String>,
    history: session::History,
    turn: String,
    observed_start: Option<String>,
    accepted_start: Option<String>,
    end: Option<End>,
    requests: requests::Requests,
    tools: BTreeMap<String, String>,
    registrations: requests::Registrations,
    mcp_sources: BTreeMap<String, requests::ActiveMcp>,
    mcp_integrations: BTreeMap<String, Integration>,
    finals: BTreeSet<String>,
}

pub fn new(config: &Config) -> Result<Adapter> {
    setup::validate(config)?;
    Ok(Adapter {
        config: config.clone(),
        phase: Phase::New,
        next: 0,
        waiting: BTreeMap::new(),
        compaction: None,
        suggestion: Default::default(),
        steers: BTreeMap::new(),
        steer_ids: BTreeSet::new(),
        login: None,
        login_check: None,
        identity: Default::default(),
        usage_probe: None,
        hooks: Default::default(),
        session: config.resume.clone().unwrap_or_default(),
        mcp: vec![],
        mcp_pending: BTreeMap::new(),
        provider: "openai".into(),
        login_methods: None,
        tiers: BTreeMap::new(),
        skills: BTreeMap::new(),
        discovery: discovery::Inventory::default(),
        model: if config.implicit_model {
            String::new()
        } else {
            config.model.clone().unwrap_or_default()
        },
        profile_default: false,
        ambiguous_default: false,
        catalog_default: None,
        models: BTreeMap::new(),
        model_labels: ModelLabels::default(),
        images: BTreeSet::new(),
        history: Default::default(),
        turn: String::new(),
        observed_start: None,
        accepted_start: None,
        end: None,
        requests: Default::default(),
        tools: BTreeMap::new(),
        registrations: Default::default(),
        mcp_sources: BTreeMap::new(),
        mcp_integrations: BTreeMap::new(),
        finals: BTreeSet::new(),
    })
}

impl AdapterProtocol for Adapter {
    fn discard_unsent_sample(&mut self) {
        self.config.prompt_suggestions = false;
        self.config.thread_title = false;
        self.suggestion = Default::default();
    }

    fn cancel_prompt_suggestion(&mut self) -> Vec<Output> {
        self.config.prompt_suggestions = false;
        self.config.thread_title = false;
        self.retire_sample().into_iter().collect()
    }

    fn awaiting_suggestion(&self) -> bool {
        self.pending_tail()
    }

    fn trailing_suggestion(&mut self, frame: &Value) -> Vec<Event> {
        self.sample_tail(frame)
    }

    fn active_tick(&mut self, now: std::time::Instant) -> Outputs {
        let mut out = self.expire_verifications(now);
        out.extend(self.expire_sample(now));
        Ok(out)
    }

    fn can_steer(&self) -> bool {
        self.phase == Phase::Active && self.compaction.is_none()
    }

    fn discovery_tick(&mut self, now: std::time::Instant) -> Vec<Output> {
        if self.config.discovery {
            self.expire_discovery(now)
        } else if self.config.usage_only {
            self.expire_usage(now)
        } else {
            self.expire_mcp(now)
        }
    }

    fn frame_limit(&self) -> usize {
        if matches!(self.phase, Phase::Active | Phase::Stopping)
            || self.waiting.values().any(|rpc| *rpc == Rpc::History)
        {
            large::LIMIT
        } else {
            self.catalog_limit()
        }
    }
    fn frame_overflow(&self) -> Error {
        if self.phase == Phase::Resuming
            && self.waiting.len() == 1
            && self.waiting.values().next() == Some(&Rpc::History)
        {
            Error::ResumeOversize
        } else {
            Error::Oversize
        }
    }

    fn large_frame(&mut self, bytes: &[u8]) -> Result<Value> {
        // Existing catalog requests and pushes can overlap tool output. They
        // keep their original RPC allowlist and individual byte ceilings.
        if matches!(self.phase, Phase::Active | Phase::Stopping)
            && let Ok(frame) = large::codex(bytes)
        {
            let params = &frame["params"];
            let turn = if frame["method"] == "turn/completed" {
                &params["turn"]["id"]
            } else {
                &params["turnId"]
            };
            if params["threadId"] != self.session || turn != &self.turn {
                return Err(Error::Stale);
            }
            return Ok(frame);
        }
        if let Some((&id, _)) = self.waiting.iter().find(|(_, rpc)| **rpc == Rpc::History) {
            match large::history(bytes, id) {
                Ok((frame, original)) => {
                    self.history.bind_payload(original);
                    return Ok(frame);
                }
                Err(Error::ResumeOversize) => return Err(Error::ResumeOversize),
                Err(_) => {}
            }
        }
        self.catalog_frame(bytes)
    }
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
                if self.config.discovery {
                    self.discovery.opened = Some(std::time::Instant::now());
                }
                Ok(vec![self.request(Rpc::Init,json!({
                    "clientInfo":{"name":"multplx","title":"Multplx","version":env!("CARGO_PKG_VERSION")},
                    "capabilities":{"experimentalApi":true,"requiredHumanApproval":true}
                }))])
            }
            Input::Login
                if self.phase == Phase::SignedOut
                    && (self.config.existing_codex.is_none() || self.config.native_login) =>
            {
                self.phase = Phase::Login;
                Ok(vec![self.request(Rpc::Login, json!({"type":"chatgpt"}))])
            }
            Input::CancelLogin if self.phase == Phase::Login => self.cancel_login(),
            Input::Compact { session } => self.compact(&session),
            Input::Start { id, text } => self.start(id, text, vec![]),
            Input::StartAttached {
                id,
                text,
                attachments,
            } => self.start(id, text, attachments),
            Input::Steer {
                session,
                turn,
                id,
                text,
                attachments,
            } if session == self.session && turn == self.turn => self.steer(id, text, attachments),
            Input::Interrupt { session, turn }
                if self.phase == Phase::Active
                    && self.compaction.is_none()
                    && session == self.session
                    && turn == self.turn =>
            {
                self.phase = Phase::Stopping;
                let mut out =
                    vec![self.request(Rpc::Interrupt, json!({"threadId":session,"turnId":turn}))];
                out.extend(self.retire_sample());
                Ok(out)
            }
            Input::ToolResult { id, result, error } => self.tool_reply(&id, result, error),
            Input::AnswerPrompt { id, text } if self.phase == Phase::Active => {
                self.answer_prompt(&id, &text)
            }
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

// Codex reports macOS sandbox startup failures as an internal RPC error.
// Keep raw provider text (including local paths) out of diagnostics.
fn sandbox_denied(error: &Value) -> bool {
    if error["code"] != -32603 {
        return false;
    }
    let Some(message) = error["message"].as_str() else {
        return false;
    };
    let message = message.to_ascii_lowercase();
    (message.contains("failed to load agents.md instructions")
        || message.contains("fs sandbox helper failed")
        || message.contains("sandbox-exec: sandbox_apply:"))
        && (message.contains("operation not permitted") || message.contains("permission denied"))
}

fn provider_error(v: &Value) -> Option<Error> {
    let detail = v
        .get("codexErrorInfo")
        .unwrap_or(&v["data"]["codexErrorInfo"]);
    let message = v["message"].as_str().unwrap_or_default();
    if matches!(v["code"].as_i64(), Some(429 | 402))
        || matches!(
            detail.as_str(),
            Some(
                "usageLimitExceeded"
                    | "rateLimitExceeded"
                    | "creditsExhausted"
                    | "sessionBudgetExceeded"
                    | "apiKeySpendLimitExceeded"
                    | "projectSpendLimitExceeded"
                    | "organizationSpendLimitExceeded"
                    | "gatewaySpendLimitExceeded"
            )
        )
        || matches!(
            v["data"]["code"].as_str(),
            Some(
                "insufficient_quota"
                    | "rate_limit_exceeded"
                    | "usage_limit_reached"
                    | "spend_control_reached"
            )
        )
    {
        return Some(Error::Quota);
    }
    match detail.as_str() {
        Some("serverOverloaded") => Some(Error::Outage),
        Some("unauthorized") => Some(Error::InvalidAuth),
        Some("inferenceHookDenied") => Some(Error::OrganizationPolicy),
        Some("modelNotFound") => Some(Error::Model),
        _ => crate::providers::driver::environment::failure(message),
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
                if self.compaction.is_some() {
                    return Err(Error::Policy);
                }
                let mut out = self.server_request(id, method, &frame["params"])?;
                // A normal host tool can run before the answer. Wait for it
                // to settle without revoking the turn's unused suggestion.
                // A request after sampling still invalidates that sample.
                let host_call = matches!(out.as_slice(), [Output::Event(Event::Call { .. })]);
                if !self.settled() && (!host_call || self.suggestion.request.is_some()) {
                    out.extend(self.retire_sample());
                }
                return Ok(out);
            }
            return self.notify(method, &frame["params"]);
        }
        let id = frame["id"].as_u64().ok_or(Error::Protocol)?;
        if let Some(out) = self.sample_reply(id, &frame) {
            return Ok(out);
        }
        if self.discovery.expired.remove(&id).is_some() {
            if frame.get("params").is_some()
                || frame.get("result").is_some() == frame.get("error").is_some()
            {
                return Err(Error::Protocol);
            }
            // Discard exactly one reply to this retired request. All other
            // unsolicited IDs remain fatal protocol conflicts.
            return Ok(vec![]);
        }
        if let Some(pending) = self.steers.get_mut(&id) {
            // A late or repeated reply is neither a turn failure nor a new
            // grant. Only this RPC and this exact turn can confirm delivery.
            let Some(message) = pending.take() else {
                return Ok(vec![]);
            };
            self.waiting.remove(&id);
            let status = match (frame.get("result"), frame.get("error"), frame.get("params")) {
                (Some(result), None, None) if result["turnId"] == self.turn => {
                    SteerStatus::Accepted
                }
                (None, Some(error), None)
                    if error["code"].is_i64() && error["message"].is_string() =>
                {
                    SteerStatus::Rejected
                }
                _ => SteerStatus::Unconfirmed,
            };
            return Ok(vec![event(Event::Steer {
                id: message,
                turn: self.turn.clone(),
                status,
            })]);
        }
        let rpc = self.waiting.remove(&id).ok_or(Error::Stale)?;
        self.discovery.deadlines.remove(&id);
        if rpc == Rpc::TokenUsage {
            return self.usage_response(&frame);
        }
        if rpc == Rpc::Compact {
            return self.compact_reply(&frame);
        }
        if matches!(rpc, Rpc::Mcp | Rpc::NativeServer | Rpc::NativeApps) {
            if frame.get("params").is_some()
                || frame.get("error").is_some() == frame.get("result").is_some()
            {
                return Err(Error::Protocol);
            }
            // Only structured Codex errors identify provider-wide restrictions.
            // An HTTP 401 from an individual server does not invalidate the CLI account.
            if let Some(error) = frame.get("error") {
                match error
                    .get("codexErrorInfo")
                    .unwrap_or(&error["data"]["codexErrorInfo"])
                    .as_str()
                {
                    Some("inferenceHookDenied") => return Err(Error::OrganizationPolicy),
                    Some("unauthorized") => return Err(Error::InvalidAuth),
                    _ => {}
                }
                let reason =
                    if error["code"] == 401 || provider_error(error) == Some(Error::InvalidAuth) {
                        "auth_required"
                    } else {
                        "unavailable"
                    };
                if rpc != Rpc::Mcp {
                    return self.verification_reply(id, Err(reason));
                }
                return self.mcp_status(id, Err(reason));
            }
            if rpc != Rpc::Mcp {
                return self.verification_reply(id, Ok(&frame["result"]));
            }
            return self.mcp_status(id, Ok(&frame["result"]));
        }
        if rpc == Rpc::InstalledPlugins
            && !self.config.installed_only
            && frame["error"]["code"] == -32601
        {
            return Ok(vec![self.discover(Rpc::Plugins, None)]);
        }
        if matches!(
            rpc,
            Rpc::Apps
                | Rpc::Installed
                | Rpc::Plugins
                | Rpc::InstalledPlugins
                | Rpc::Servers
                | Rpc::NativeSkills
        ) {
            let page = if frame.get("error").is_some() {
                &Value::Null
            } else {
                &frame["result"]
            };
            return self.discovered(rpc, page);
        }
        if rpc == Rpc::Skills && self.config.existing_codex.is_some() {
            let page = if frame.get("error").is_some() {
                &Value::Null
            } else {
                &frame["result"]
            };
            return self.session_response(rpc, page);
        }
        if frame.get("error").is_some() {
            // A completion can win the interrupt race. The acknowledgement
            // itself never proves idle and never permits another send.
            if rpc == Rpc::Interrupt && self.phase == Phase::Settling {
                return Ok(vec![]);
            }
            if rpc == Rpc::Sessions
                && frame["error"]["code"] == -32601
                && (self.config.codex_workspace_approved || setup::preview(&self.config))
            {
                // A server without the optional session catalog must still
                // supply the complete user/workspace pair via account/read.
                self.identity.missing_catalog()?;
                return self.authenticated();
            }
            if let Some(error) = provider_error(&frame["error"]) {
                if rpc == Rpc::Quota && error == Error::Quota {
                    return self.setup(rpc, &json!({"ordinaryUsageAllowed":false}));
                }
                if rpc != Rpc::Quota
                    || matches!(error, Error::OrganizationPolicy | Error::InvalidAuth)
                {
                    return Err(error);
                }
            }
            if rpc == Rpc::Quota {
                // A failed refresh is unavailable evidence, never proof of
                // exhaustion or permission to bill another funding source.
                return self.setup(rpc, &Value::Null);
            }
            if matches!(rpc, Rpc::NewThread | Rpc::Resume) && sandbox_denied(&frame["error"]) {
                return Err(Error::CodexSandboxLaunch);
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
            Rpc::Turn => self.started(&result["turn"], false),
            Rpc::Interrupt => Ok(vec![]),
            _ => self.session_response(rpc, result),
        }
    }
}
