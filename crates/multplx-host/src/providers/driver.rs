//! Exactly one private pipe and one serialized sender per live execution.
//! The adapter validates provider-specific wire evidence. This layer enforces
//! the shared lifecycle before any send and before publishing an observation.
mod auth;
mod prediction;
pub(crate) use prediction::{CURSOR_BUDGET, CursorPreparation, predict};
pub(crate) mod environment;
use super::{claude, codex, common::*, cursor, cursor_bridge::Bridge};
use crate::owner::{ExitProof, Guard, ProcessProof};
use crate::protocol::MAX_FRAME_BYTES;
use std::{collections::HashSet, io, path::Path, process::Command, time::Duration};

const MAX_MODELS: usize = 4096;
pub(super) const MAX_BATCH: usize = 128;

fn adapter(config: &Config) -> Result<Box<dyn AdapterProtocol>, Error> {
    if config.model_labels_only
        && (!config.probe
            || config.account.is_none()
            || config.native_login
            || config.private_login
            || config.retry_private_login
            || config.logout
            || config.usage_only
            || config.discovery
            || config.resume.is_some()
            || config.writable
            || config.full_access
            || config.existing_codex.is_none() && config.existing_native.is_none())
    {
        return Err(Error::Policy);
    }
    if config.discovery && !(config.probe && config.usage_only && config.account.is_some()) {
        return Err(Error::Policy);
    }
    if (config.logout || config.git_scope.is_some() || !config.mcp_servers.is_empty())
        && config.provider != "codex"
    {
        return Err(Error::Unsupported);
    }
    Ok(match config.provider.as_str() {
        "codex" => Box::new(codex::new(config)?),
        "claude" => Box::new(claude::new(config)?),
        "cursor" => Box::new(cursor::new(config)?),
        _ => return Err(Error::Unsupported),
    })
}

pub(super) fn command(config: &Config, adapter: &dyn AdapterProtocol) -> Result<Command, Error> {
    let mut cmd = command_base(config, adapter)?;
    cmd.args(adapter.args());
    Ok(cmd)
}

fn command_base(config: &Config, adapter: &dyn AdapterProtocol) -> Result<Command, Error> {
    for path in [&config.executable, &config.home, &config.cwd] {
        if !path.is_absolute() || path.canonicalize().as_ref().ok() != Some(path) {
            if path == &config.executable
                && config.provider == "cursor"
                && config.installation_pin.is_some()
            {
                return Err(Error::CursorPackage);
            }
            return Err(Error::InvalidConfig);
        }
    }
    if config.sha256.len() != 64
        || !config.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        || config.executable.starts_with(&config.cwd)
        || config.version.trim().is_empty()
        || config.bridge.is_some()
        || config.probe && config.resume.is_some()
    {
        return Err(Error::InvalidConfig);
    }
    if config.resume.is_some() && config.account.is_none() {
        return Err(Error::Resume);
    }
    let codex = config.existing_codex.is_some()
        || config.codex_home.is_some()
        || config.codex_store.is_some();
    let native = config.existing_native.is_some()
        || config.claude_home.is_some()
        || config.cursor_home.is_some();
    if (config.private_login || config.native_login)
        && (!config.probe || config.logout || config.usage_only)
        || config.native_login && (!(native || codex) || config.account.is_some())
        || config.native_home.is_some() && !(native || codex)
        || codex && config.provider != "codex"
        || native
            && (config.existing_native.is_none()
                || !matches!(config.provider.as_str(), "claude" | "cursor"))
        || (codex || native) && (config.logout || config.private_login)
    {
        return Err(Error::Policy);
    }
    if config.installation_pin.is_some()
        || codex
        || matches!(config.provider.as_str(), "claude" | "cursor")
    {
        super::Registry::check_cli_launch(config)?;
    }
    if config.provider == "codex" && !codex && !config.probe {
        super::personal::check_private(config)?;
    }
    let mut cmd = Command::new(&config.executable);
    // Codex receives cwd via the thread protocol. Do not load a project
    // config as part of provider discovery or sign-in.
    let cwd = if config.probe || config.provider == "codex" {
        &config.home
    } else {
        &config.cwd
    };
    cmd.current_dir(cwd);
    if let Some(home) = &config.native_home {
        environment::configure_native(&mut cmd, &config.provider, home)?;
    } else {
        // Retained private connections and controlled fixture peers must
        // never acquire the real user's profile or cloud configuration.
        cmd.env_clear().env("HOME", &config.home);
        if config.provider != "codex" {
            cmd.env("PATH", "/usr/bin:/bin");
        }
        if let Some(profile) = &config.claude_home {
            cmd.env("HOME", profile.parent().ok_or(Error::Policy)?);
        }
        if let Some(profile) = &config.cursor_home {
            cmd.env("CURSOR_CONFIG_DIR", profile);
        }
    }
    if config.provider == "claude" {
        cmd.env("DISABLE_AUTOUPDATER", "1");
    }
    for (key, value) in adapter.env() {
        let allowed = match (config.provider.as_str(), key.as_str()) {
            ("codex", "CODEX_HOME") => {
                Path::new(&value) == config.codex_home.as_ref().unwrap_or(&config.home)
            }
            ("claude", "CLAUDE_CONFIG_DIR") => !native && Path::new(&value) == config.home,
            ("cursor", "CURSOR_CONFIG_DIR") => !native && Path::new(&value) == config.home,
            ("cursor", "AGENT_CLI_CREDENTIAL_STORE") => {
                value == "file"
                    && (!native
                        || cfg!(all(feature = "host-fixtures", debug_assertions))
                            && option_env!("MULTPLX_TEST_CURSOR_NODE_SHA256")
                                == Some(config.launch_sha256()))
            }
            ("cursor", "CURSOR_INVOKED_AS") => value == "cursor-agent",
            _ => false,
        };
        if !allowed {
            return Err(Error::Policy);
        }
        cmd.env(key, value);
    }
    Ok(cmd)
}

// Search the verified tool directory first. Keep project author
// metadata scoped to this child and never read or write global Git settings.
pub(super) fn git_env(
    cmd: &mut Command,
    directory: &Path,
    identity: Option<(String, String)>,
) -> Result<(), Error> {
    if !directory.is_absolute() || directory.as_os_str().as_encoded_bytes().contains(&b':') {
        return Err(Error::InvalidConfig);
    }
    if let Some((name, email)) = &identity
        && (!id(name)
            || !id(email)
            || name.contains(['<', '>'])
            || email.contains(['<', '>'])
            || !email.contains('@'))
    {
        return Err(Error::InvalidConfig);
    }
    // Keep the verified Git first without losing native tool directories.
    let path = cmd
        .get_envs()
        .find_map(|(key, value)| (key == "PATH").then_some(value).flatten())
        .filter(|path| *path != "/usr/bin:/bin")
        .unwrap_or_else(|| std::ffi::OsStr::new("/usr/bin:/bin:/usr/sbin:/sbin"));
    let path = std::env::join_paths(
        std::iter::once(directory.to_path_buf())
            .chain(std::env::split_paths(path).filter(|p| p != directory)),
    )
    .map_err(|_| Error::Environment)?;
    cmd.env("PATH", path)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_COUNT", "2")
        .env("GIT_CONFIG_KEY_0", "gc.auto")
        .env("GIT_CONFIG_VALUE_0", "0")
        .env("GIT_CONFIG_KEY_1", "core.hooksPath")
        .env("GIT_CONFIG_VALUE_1", "/dev/null");
    if let Some((name, email)) = identity {
        for kind in ["AUTHOR", "COMMITTER"] {
            cmd.env(format!("GIT_{kind}_NAME"), &name);
            cmd.env(format!("GIT_{kind}_EMAIL"), &email);
        }
    }
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
enum Phase {
    New,
    Opening,
    SignedOut,
    Login,
    Ready,
    Submitted,
    Compacting,
    Active,
    Interrupting,
    Terminal,
}

fn id(value: &str) -> bool {
    !value.trim().is_empty() && value.len() <= 512 && !value.chars().any(char::is_control)
}

struct Session {
    config: Config,
    phase: Phase,
    account: Option<String>,
    session: Option<String>,
    turn: Option<String>,
    models: Option<Vec<String>>,
    model_labels_seen: bool,
    permissions: HashSet<String>,
    calls: HashSet<String>,
    tools: HashSet<String>,
    seen: HashSet<(bool, String)>,
}

impl Session {
    fn new(config: Config) -> Self {
        Self {
            config,
            phase: Phase::New,
            account: None,
            session: None,
            turn: None,
            models: None,
            model_labels_seen: false,
            permissions: HashSet::new(),
            calls: HashSet::new(),
            tools: HashSet::new(),
            seen: HashSet::new(),
        }
    }

    /// After a verified interrupt only the existing child can stop the
    /// thread. An installation change fences ordinary messages. Allow only
    /// the exact turn interruption and its read-only settlement probes.
    fn stop_frame(&self, frame: &serde_json::Value) -> bool {
        use serde_json::json;
        let (Some(session), Some(turn), Some(id)) =
            (&self.session, &self.turn, frame["id"].as_u64())
        else {
            return false;
        };
        if self.phase != Phase::Interrupting || self.config.provider != "codex" {
            return false;
        }
        let method = &frame["method"];
        let params = match method.as_str() {
            Some("turn/interrupt") => json!({"threadId":session,"turnId":turn}),
            Some("thread/read" | "thread/queue/list" | "thread/backgroundTerminals/list") => {
                json!({"threadId":session})
            }
            _ => return false,
        };
        *frame == json!({"id":id,"method":method,"params":params})
    }

    fn request(&mut self, input: &Input) -> Result<(), Error> {
        match input {
            Input::Login
                if self.config.probe
                    && self.phase == Phase::SignedOut
                    && (self.config.native_login && self.config.provider == "codex"
                        || self.config.existing_codex.is_none()
                            && self.config.existing_native.is_none()
                            && (self.config.provider == "codex"
                                || self.config.provider == "cursor"
                                    && self.config.private_login)) =>
            {
                self.phase = Phase::Login
            }
            Input::CancelLogin if self.phase == Phase::Login => self.phase = Phase::Opening,
            Input::Compact { session }
                if self.phase == Phase::Ready
                    && !self.config.verify_checkpoint
                    && self.config.resume.as_ref() == Some(session)
                    && self.session.as_ref() == Some(session) =>
            {
                self.phase = Phase::Compacting;
            }
            Input::Start { id: message, text }
            | Input::StartAttached {
                id: message, text, ..
            } => {
                if let Input::StartAttached { attachments, .. } = input
                    && (attachments.is_empty()
                        || attachments.len() > 128
                        || attachments.iter().map(|a| a.bytes.len()).sum::<usize>()
                            > crate::protocol::MAX_ARTIFACT_BYTES)
                {
                    return Err(Error::Oversize);
                }
                if self.phase != Phase::Ready {
                    return Err(Error::Busy);
                }
                if !id(message) || text.is_empty() && matches!(input, Input::Start { .. }) {
                    return Err(Error::InvalidConfig);
                }
                if text.len() > MAX_FRAME_BYTES {
                    return Err(Error::Oversize);
                }
                self.phase = Phase::Submitted;
            }
            Input::Steer {
                session,
                turn,
                id: message,
                text,
                attachments,
            } if self.phase == Phase::Active
                && self.session.as_ref() == Some(session)
                && self.turn.as_ref() == Some(turn)
                && id(message)
                && (!text.is_empty() || !attachments.is_empty()) => {}
            Input::Interrupt { session, turn }
                if self.phase == Phase::Active
                    && self.session.as_ref() == Some(session)
                    && self.turn.as_ref() == Some(turn) =>
            {
                self.phase = Phase::Interrupting;
            }
            Input::AnswerPrompt { id, .. }
                if self.config.provider == "codex"
                    && id.starts_with("codex-input.")
                    && self.phase == Phase::Active
                    && self.permissions.remove(id) => {}
            Input::Decide { id, .. }
                if self.phase == Phase::Active && self.permissions.remove(id) => {}
            Input::ToolResult { id, .. }
                if matches!(self.phase, Phase::Active | Phase::Interrupting)
                    && self.calls.remove(id) => {}
            _ => return Err(Error::Stale),
        }
        Ok(())
    }

    fn pending(&mut self, permission: bool, key: &str) -> Result<(), Error> {
        if self.phase != Phase::Active
            || !id(key)
            || self.seen.len() >= 4096
            || self.calls.len() + self.permissions.len() >= 128
            || !self.seen.insert((permission, key.into()))
        {
            return Err(Error::Protocol);
        }
        if permission {
            self.permissions.insert(key.into());
        } else {
            self.calls.insert(key.into());
        }
        Ok(())
    }

    // A single model-list reply expands to a catalog, up to one effort
    // list and one controls list per model, and ordinary setup operations.
    // Bound the expansion independently so a quota request or Ready event
    // can accompany the catalog on a probe, a new session or a resume.
    fn check_batch(&self, outputs: &[Output]) -> Result<(), Error> {
        if outputs.len() <= MAX_BATCH {
            return Ok(());
        }
        if !matches!(self.phase, Phase::Opening | Phase::Login)
            || outputs.len() > MAX_BATCH + 1 + 2 * MAX_MODELS
        {
            return Err(Error::Oversize);
        }
        let mut catalogs = outputs.iter().filter_map(|output| match output {
            Output::Event(Event::Models(models)) => Some(models),
            _ => None,
        });
        let models = catalogs.next().ok_or(Error::Oversize)?;
        if models.len() > MAX_MODELS || catalogs.next().is_some() {
            return Err(Error::Oversize);
        }
        let names: HashSet<_> = models.iter().collect();
        let mut seen = HashSet::new();
        for output in outputs {
            let (model, controls) = match output {
                Output::Event(Event::Efforts { model, .. }) => (model, false),
                Output::Event(Event::Controls { model, .. }) => (model, true),
                _ => continue,
            };
            if !names.contains(model) || !seen.insert((model, controls)) {
                return Err(Error::Model);
            }
        }
        if outputs.len() - 1 - seen.len() > MAX_BATCH {
            return Err(Error::Oversize);
        }
        Ok(())
    }

    fn observe(&mut self, event: &Event) -> Result<(), Error> {
        let opening = matches!(self.phase, Phase::Opening | Phase::Login);
        let running = matches!(self.phase, Phase::Active | Phase::Interrupting);
        match event {
            Event::LoggedOut if opening && self.config.probe && self.config.logout => {
                self.phase = Phase::Terminal;
            }
            Event::AccountUsage {
                account,
                observed_at_ms,
                ..
            } if (opening
                || running
                    && self.config.provider == "codex"
                    && self.config.existing_codex.is_some())
                && !self.config.logout
                && *observed_at_ms > 0
                && self.account.as_ref() == Some(account) => {}
            Event::AutomaticApproval
                if opening
                    && self.config.provider == "codex"
                    && self.config.probe
                    && !self.config.logout
                    && self.account.is_some() => {}
            Event::AccountDisplay(label)
                if opening
                    && self.config.probe
                    && !self.config.logout
                    && self.account.is_some()
                    && id(label) => {}
            Event::SignedOut if opening && !self.config.logout && !self.config.usage_only => {
                self.account = None;
                self.models = None;
                self.phase = if self.config.probe {
                    Phase::SignedOut
                } else {
                    Phase::Terminal
                };
            }
            Event::LoginUrl(url)
                if self.phase == Phase::Login
                    && url.starts_with("https://")
                    && url.len() <= 8192
                    && !url.chars().any(char::is_whitespace) => {}
            Event::Account(account) => {
                if !opening
                    || !id(account)
                    || account.starts_with("cli:")
                        != (self.config.existing_codex.is_some()
                            || self.config.existing_native.is_some())
                    || self.config.account.as_ref().is_some_and(|a| a != account)
                    || self.account.as_ref().is_some_and(|a| a != account)
                {
                    return Err(Error::Auth);
                }
                self.account = Some(account.clone());
            }
            Event::LegacyAccount(binding)
                if opening && self.config.probe && self.account.is_some() && id(binding) => {}
            Event::NativePreview(_) | Event::NativeInventory(_)
                if opening
                    && self.config.probe
                    && self.config.discovery
                    && self.account.is_some() => {}
            Event::Controls { model, controls }
                if opening && id(model) && controls.len() <= 128 => {}
            Event::Efforts { model, efforts }
                if opening
                    && id(model)
                    && efforts.len() <= 128
                    && efforts.iter().all(|e| id(e)) => {}
            Event::Models(models) if opening => {
                if (models.is_empty() && !self.config.usage_only)
                    || models.len() > MAX_MODELS
                    || !models.iter().all(|m| id(m))
                {
                    return Err(Error::Model);
                }
                self.models = Some(models.clone());
                self.model_labels_seen = false;
            }
            Event::ModelLabels(labels)
                if opening
                    && self.config.probe
                    && !self.config.usage_only
                    && !self.config.logout
                    && self.account.is_some()
                    && !self.model_labels_seen =>
            {
                let models = self.models.as_ref().ok_or(Error::Model)?;
                let ids: HashSet<_> = models.iter().collect();
                if labels.is_empty()
                    || labels.len() > ids.len()
                    || labels
                        .iter()
                        .any(|(id, label)| !ids.contains(id) || !ModelLabels::valid(label))
                {
                    return Err(Error::Model);
                }
                self.model_labels_seen = true;
            }
            Event::Probed
                if opening
                    && self.config.probe
                    && !self.config.logout
                    && self.account.is_some()
                    && (self.models.is_some()
                        || self.config.usage_only
                        || self.config.provider == "cursor") =>
            {
                self.phase = Phase::Terminal
            }
            Event::McpStatus(rows)
                if opening
                    && !self.config.probe
                    && !rows.is_empty()
                    && rows.len() == self.config.mcp_servers.len()
                    && rows
                        .iter()
                        .zip(&self.config.mcp_servers)
                        .all(|(row, server)| {
                            row.name == server.name && row.revision == server.revision
                        }) => {}
            Event::Ready { session, model } if opening && !self.config.probe => {
                if self.account.is_none() {
                    return Err(Error::Auth);
                }
                if !id(session) || self.config.resume.as_ref().is_some_and(|s| s != session) {
                    return Err(Error::Resume);
                }
                if !id(model)
                    || self.config.model.as_ref().is_some_and(|m| m != model)
                    || self
                        .models
                        .as_ref()
                        .is_some_and(|list| !list.contains(model))
                {
                    return Err(Error::Model);
                }
                self.session = Some(session.clone());
                self.phase = Phase::Ready;
            }
            Event::Compacted { session }
                if self.phase == Phase::Compacting && self.session.as_ref() == Some(session) =>
            {
                self.phase = Phase::Terminal;
            }
            Event::Started { turn } if self.phase == Phase::Submitted && id(turn) => {
                self.turn = Some(turn.clone());
                self.phase = Phase::Active;
            }
            Event::Permission { id, .. } => self.pending(true, id)?,
            Event::Call { id, name, args } => {
                if !args.is_object()
                    || !self
                        .config
                        .tools
                        .iter()
                        .any(|t| t["name"].as_str() == Some(name))
                {
                    return Err(Error::Policy);
                }
                self.pending(false, id)?;
            }
            Event::Resolved(key) if running && self.seen.contains(&(true, key.clone())) => {
                self.permissions.remove(key);
            }
            Event::Tool {
                id: key,
                name,
                active,
                ..
            } if running && id(key) && id(name) => {
                if *active {
                    if self.tools.len() >= 128 && !self.tools.contains(key) {
                        return Err(Error::Oversize);
                    }
                    self.tools.insert(key.clone());
                } else {
                    self.tools.remove(key);
                }
            }
            Event::Delta { item, .. }
            | Event::Final { item, .. }
            | Event::WorkSummary { item, .. }
            | Event::DisplayOnly { item, .. }
            | Event::Images { item, .. }
                if running && id(item) => {}
            Event::FinalAnswer { item, .. }
                if running && id(item) && self.config.provider == "codex" => {}
            Event::Steer {
                id: message, turn, ..
            } if running && id(message) && self.turn.as_ref() == Some(turn) => {}
            Event::Usage { .. } | Event::ContextWindow(_)
                if running || self.phase == Phase::Compacting => {}
            Event::PromptSuggestion { turn, .. } | Event::SuggestionHandled { turn }
                if self.phase == Phase::Active
                    && self.config.prompt_suggestions
                    && matches!(self.config.provider.as_str(), "claude" | "codex" | "cursor")
                    && self.turn.as_ref() == Some(turn) => {}
            Event::ThreadTitle { turn, .. }
                if self.phase == Phase::Active
                    && self.config.thread_title
                    && self.config.provider == "codex"
                    && self.turn.as_ref() == Some(turn) => {}
            Event::SampleUsage { turn, .. }
                if running
                    && (self.config.prompt_suggestions || self.config.thread_title)
                    && self.config.provider == "codex"
                    && self.turn.as_ref() == Some(turn) => {}
            Event::Progress(_) if self.phase != Phase::Terminal => {}
            Event::CommandRefused(_) if running && self.config.provider == "codex" => {}
            Event::Ended { turn, .. } if running && self.turn.as_ref() == Some(turn) => {
                if !(self.tools.is_empty() && self.calls.is_empty() && self.permissions.is_empty())
                {
                    return Err(Error::Uncertain);
                }
                self.phase = Phase::Terminal;
            }
            Event::Blocked(_) => self.phase = Phase::Terminal,
            _ => return Err(Error::Protocol),
        }
        Ok(())
    }
}

// Consume the live route exactly once at the send boundary. A foreground
// cancellation can arrive while the worker waits for the assistant frame.
pub(super) struct SamplePermit(pub(super) super::Arc<super::Mutex<super::Route>>);

impl SamplePermit {
    pub(super) fn authorize(self, turn: &str) -> bool {
        self.0.lock().is_ok_and(|route| {
            !route.suggestion_cancelled
                && route.permits.contains(&super::Permit::Interrupt)
                && route.target.turn_id.as_deref() == Some(turn)
        })
    }
}

pub struct Driver {
    guard: Guard,
    guard_exe: std::path::PathBuf,
    bridge: Option<Bridge>,
    adapter: Box<dyn AdapterProtocol>,
    state: Session,
    sample: Option<SamplePermit>,
}

impl Driver {
    pub(super) fn can_steer(&self) -> bool {
        self.adapter.can_steer()
    }

    pub(super) fn can_interrupt_and_follow_up(&self) -> bool {
        self.adapter.can_interrupt_and_follow_up()
    }

    pub(super) fn can_follow_up_with_images(&self) -> bool {
        self.adapter.can_follow_up_with_images()
    }

    pub fn spawn(config: Config) -> Result<Self, Error> {
        Self::spawn_with(
            &std::env::current_exe().map_err(|_| Error::Transport)?,
            config,
        )
    }

    pub fn spawn_with(guard_exe: &Path, config: Config) -> Result<Self, Error> {
        Self::launch(guard_exe, config, None, None)
    }

    pub(super) fn launch(
        guard_exe: &Path,
        mut config: Config,
        git_identity: Option<(String, String)>,
        route: Option<(&super::Worker, &super::Target)>,
    ) -> Result<Self, Error> {
        let bridge = Bridge::bind(guard_exe, &mut config)?;
        let mut adapter = adapter(&config)?;
        auth::prepare(guard_exe, &config, adapter.as_mut(), route)?;
        let mut command = command(&config, adapter.as_ref())?;
        if let Some(scope) = &config.git_scope {
            if git_identity.is_some() && !config.writable_checkout() {
                return Err(Error::Policy);
            }
            let directory = crate::projects::git_directory().map_err(|_| Error::Policy)?;
            if directory.join("git") != scope.program() {
                return Err(Error::Policy);
            }
            git_env(&mut command, &directory, git_identity)?;
        } else if config.provider != "codex" && config.writable_checkout() && !config.probe {
            let directory = crate::projects::git_directory().map_err(|_| Error::Policy)?;
            git_env(&mut command, &directory, git_identity)?;
        } else if git_identity.is_some() {
            return Err(Error::Policy);
        }
        if config.provider == "cursor" {
            cursor::check_credentials(&config, &command)?;
        }
        let guard = Guard::spawn_verified(guard_exe, command, config.launch_sha256())
            .map_err(|_| Error::Transport)?;
        Ok(Self {
            guard,
            guard_exe: guard_exe.to_owned(),
            bridge,
            adapter,
            sample: route
                .filter(|_| {
                    (config.prompt_suggestions || config.thread_title) && config.provider == "codex"
                })
                .map(|(worker, _)| SamplePermit(worker.route.clone())),
            state: Session::new(config),
        })
    }

    pub fn proof(&self) -> &ProcessProof {
        self.guard.proof()
    }

    /// Host persists process proof before acknowledging this private pipe.
    pub fn open(&mut self) -> Result<Vec<Event>, Error> {
        if self.state.phase != Phase::New {
            return Err(Error::Stale);
        }
        self.state.phase = Phase::Opening;
        if self.guard.ready().is_err() {
            self.state.phase = Phase::Terminal;
            return Err(Error::Transport);
        }
        self.apply(Input::Open)
    }

    pub fn input(&mut self, input: Input) -> Result<Vec<Event>, Error> {
        self.state.request(&input)?;
        if matches!(input, Input::Compact { .. }) {
            let config = &self.state.config;
            if config.provider == "codex" && config.existing_codex.is_none() {
                super::personal::check_private(config)?;
            } else {
                super::Registry::check_cli_launch(config)?;
            }
        }
        if let Input::Steer { id, turn, .. } = &input {
            // Recheck the same pinned profile as the initial input, before
            // changing adapter state. Refusal leaves the current turn intact.
            let config = &self.state.config;
            let check = if config.provider == "codex" && config.existing_codex.is_none() {
                super::personal::check_private(config)
            } else {
                super::Registry::check_cli_launch(config)
            };
            if !self.can_steer() || check.is_err() {
                return Ok(vec![Event::Steer {
                    id: id.clone(),
                    turn: turn.clone(),
                    status: super::SteerStatus::Rejected,
                }]);
            }
        }
        self.apply(input)
    }

    pub(super) fn cancel_prompt_suggestion(&mut self) -> Result<Vec<Event>, Error> {
        let outputs = self.adapter.cancel_prompt_suggestion();
        self.apply_outputs(outputs)
    }

    pub fn poll(&mut self, timeout: Duration) -> Result<Vec<Event>, Error> {
        if matches!(self.state.phase, Phase::New | Phase::Terminal) {
            return Err(Error::Stale);
        }
        let result = self.read_frame(timeout).and_then(|mut events| {
            if self.state.phase == Phase::Active {
                let outputs = self.adapter.active_tick(std::time::Instant::now())?;
                if !outputs.is_empty() {
                    events.extend(self.apply_outputs(outputs)?);
                }
            }
            if self.state.phase == Phase::Opening
                && (self.state.config.discovery
                    || self.state.config.provider == "codex" && self.state.config.usage_only
                    || !self.state.config.mcp_servers.is_empty())
            {
                let outputs = self.adapter.discovery_tick(std::time::Instant::now());
                if !outputs.is_empty() {
                    events.extend(self.apply_outputs(outputs)?);
                }
            }
            Ok(events)
        });
        if result.is_err() {
            self.state.phase = Phase::Terminal;
        }
        result
    }

    fn read_frame(&mut self, timeout: Duration) -> Result<Vec<Event>, Error> {
        if let Some(bridge) = &mut self.bridge
            && self.state.permissions.is_empty()
            && let Some(event) = bridge.poll(
                self.state.phase == Phase::Active,
                self.guard.proof(),
                self.state.phase == Phase::Submitted,
            )?
        {
            self.state.observe(&event)?;
            return Ok(vec![event]);
        }
        let Some(line) = self
            .guard
            .recv_frame(timeout, self.adapter.frame_limit())
            .map_err(|e| {
                if e.kind() == std::io::ErrorKind::FileTooLarge {
                    self.adapter.frame_overflow()
                } else {
                    Error::Transport
                }
            })?
        else {
            return Ok(vec![]);
        };
        let frame = if line.len() > MAX_FRAME_BYTES {
            self.adapter.large_frame(&line)?
        } else {
            serde_json::from_slice(&line).map_err(|_| Error::Protocol)?
        };
        if let Some(bridge) = &mut self.bridge
            && matches!(self.state.phase, Phase::Submitted | Phase::Active)
        {
            // The adapter must validate this frame before another poll can
            // release an ACP-correlated call on the active execution.
            bridge.observe(&frame)?;
        }
        self.exchange(Input::Frame(frame))
    }

    fn apply(&mut self, input: Input) -> Result<Vec<Event>, Error> {
        let result = self.exchange(input);
        if result.is_err() {
            self.state.phase = Phase::Terminal;
        }
        result
    }

    fn exchange(&mut self, input: Input) -> Result<Vec<Event>, Error> {
        if let Some(bridge) = &mut self.bridge
            && let Input::Decide { id, allow } = &input
        {
            bridge.decide(id, *allow)?;
        }
        if let Some(bridge) = &mut self.bridge
            && let Input::ToolResult { id, result, error } = &input
            && id.starts_with("mcp.")
        {
            bridge.result(id, result.clone(), *error)?;
            return Ok(vec![]);
        }
        let outputs = self.adapter.handle(input)?;
        self.apply_outputs(outputs)
    }

    fn apply_outputs(&mut self, outputs: Vec<Output>) -> Result<Vec<Event>, Error> {
        let mut events = Vec::new();
        self.state.check_batch(&outputs)?;
        if self.adapter.recheck_status() {
            let c = &self.state.config;
            let after_login = self.state.phase == Phase::Login && c.private_login;
            let before_session = self.state.phase == Phase::Opening
                && !c.probe
                && c.existing_native.is_some()
                && c.account.is_some();
            if c.provider != "cursor" || !(after_login || before_session) {
                return Err(Error::Policy);
            }
            // Hold session/new or session/load until a fresh status confirms
            // the same Cursor user and team after catalog discovery.
            auth::status(&self.guard_exe, c, self.adapter.as_mut())?;
        }
        for output in outputs {
            if self.state.phase == Phase::Terminal {
                return Err(Error::Protocol);
            }
            match output {
                Output::Send(value) => {
                    let c = &self.state.config;
                    if c.provider == "codex"
                        && matches!(
                            value["method"].as_str(),
                            Some("thread/start" | "thread/resume" | "turn/start")
                        )
                    {
                        if c.existing_codex.is_some() {
                            super::Registry::check_cli_launch(c)?;
                        } else {
                            super::personal::check_private(c)?;
                        }
                    }
                    let line = serde_json::to_vec(&value).map_err(|_| Error::Protocol)?;
                    if line.len() > MAX_FRAME_BYTES {
                        return Err(Error::Oversize);
                    }
                    if c.provider == "codex"
                        && value["method"] == "thread/sample"
                        && !self.sample.take().is_some_and(|permit| {
                            self.state
                                .turn
                                .as_deref()
                                .is_some_and(|turn| permit.authorize(turn))
                        })
                    {
                        self.adapter.discard_unsent_sample();
                        continue;
                    }
                    if self.state.stop_frame(&value) {
                        self.guard.send_stop(&line)
                    } else {
                        self.guard.send(&line)
                    }
                    .map_err(|_| Error::Transport)?;
                    if c.provider == "codex"
                        && c.prompt_suggestions
                        && value["method"] == "thread/sample"
                    {
                        // A launch or an unsent sample has spent nothing. Once
                        // sent, even a silent or timed-out answer is final.
                        if let Some(turn) = self.state.turn.clone() {
                            events.push(Event::SuggestionHandled { turn });
                        }
                    }
                }
                Output::CloseStdin => self.guard.close_stdin().map_err(|_| Error::Transport)?,
                Output::Event(event) => {
                    if matches!(event, Event::Ready { .. })
                        && self.bridge.as_ref().is_some_and(|b| !b.ready())
                    {
                        return Err(Error::Policy);
                    }
                    self.state.observe(&event)?;
                    events.push(event);
                }
            }
        }
        Ok(events)
    }

    pub(super) fn suggestions_enabled(&self) -> bool {
        self.state.config.prompt_suggestions || self.state.config.thread_title
    }

    pub(super) fn awaiting_prompt_suggestion(&self) -> bool {
        self.state.phase == Phase::Terminal
            && self.suggestions_enabled()
            && matches!(self.state.config.provider.as_str(), "claude" | "codex")
            && self.adapter.awaiting_suggestion()
    }

    /// The terminal event has already been delivered and controls revoked.
    /// Only read the pending suggestion and its optional usage. Never send
    /// or let a missing/malformed trailer change the outcome of the turn.
    pub(super) fn trailing_suggestion(
        &mut self,
        mut cancelled: impl FnMut() -> bool,
    ) -> Vec<Event> {
        let provider = self.state.config.provider.as_str();
        if !self.awaiting_prompt_suggestion() {
            return Vec::new();
        }
        // Codex confirms a pending request and also checks the original
        // request deadline. Claude can silently skip a cold conversation.
        let limit = if provider == "codex" {
            // Honor the adapter's eight-second deadline. New input still
            // cancels the sample immediately, without delaying the answer.
            Duration::from_secs(8)
        } else {
            // Claude can emit its native event several seconds after
            // result. The foreground already accepts new input, which
            // cancels this read on the next READ_SLICE.
            Duration::from_secs(5)
        };
        let until = std::time::Instant::now() + limit;
        while !cancelled() && self.adapter.awaiting_suggestion() {
            let Some(remaining) = until.checked_duration_since(std::time::Instant::now()) else {
                break;
            };
            let Ok(line) = self
                .guard
                .recv_bounded(remaining.min(super::READ_SLICE), MAX_FRAME_BYTES)
            else {
                break;
            };
            let Some(line) = line else {
                continue;
            };
            let Ok(frame) = serde_json::from_slice(&line) else {
                break;
            };
            let mut events = self.adapter.trailing_suggestion(&frame);
            if !events.is_empty() {
                let expired = cancelled() || std::time::Instant::now() >= until;
                events.retain(|event| match event {
                    Event::PromptSuggestion { turn, .. } if !expired => {
                        self.state.config.prompt_suggestions
                            && Some(turn) == self.state.turn.as_ref()
                    }
                    Event::ThreadTitle { turn, .. } if !expired => {
                        provider == "codex"
                            && self.state.config.thread_title
                            && Some(turn) == self.state.turn.as_ref()
                    }
                    Event::SampleUsage { turn, .. } if provider == "codex" => {
                        Some(turn) == self.state.turn.as_ref()
                    }
                    _ => false,
                });
                return events;
            }
        }
        Vec::new()
    }

    pub fn stop(&mut self) -> io::Result<ExitProof> {
        self.state.phase = Phase::Terminal;
        self.bridge = None;
        self.guard.stop()
    }

    pub fn try_exit(&mut self) -> io::Result<Option<ExitProof>> {
        let proof = self.guard.try_exit();
        if !matches!(proof, Ok(None)) {
            self.bridge = None;
            self.state.phase = Phase::Terminal;
        }
        proof
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::attachments::Attachment;
    use serde_json::json;

    fn opening() -> Session {
        let mut s = Session::new(Config {
            account: Some("a".into()),
            resume: Some("s".into()),
            model: Some("m".into()),
            tools: vec![json!({"name":"mx_inspect"})],
            ..Config::default()
        });
        s.phase = Phase::Opening;
        s
    }
    fn ready() -> Event {
        Event::Ready {
            session: "s".into(),
            model: "m".into(),
        }
    }
    fn active() -> Session {
        let mut s = opening();
        s.observe(&Event::Account("a".into())).unwrap();
        s.observe(&ready()).unwrap();
        s.request(&Input::Start {
            id: "id".into(),
            text: "message".into(),
        })
        .unwrap();
        s.observe(&Event::Started { turn: "t".into() }).unwrap();
        s
    }
    fn end() -> Event {
        Event::Ended {
            turn: "t".into(),
            status: End::Interrupted,
        }
    }

    #[test]
    fn suggestion_delivery_requires_an_opted_in_matching_active_provider_turn() {
        let offer = |turn: &str| Event::PromptSuggestion {
            turn: turn.into(),
            text: "Check the tests".into(),
        };
        let usage = Event::SampleUsage {
            turn: "t".into(),
            response: "result".into(),
            model: Some("m".into()),
            input: 12,
            output: 3,
            cached_input: Some(6),
        };
        for provider in ["codex", "claude", "cursor"] {
            let mut session = active();
            session.config.provider = provider.into();
            assert_eq!(session.observe(&offer("t")), Err(Error::Protocol));
            assert_eq!(session.observe(&usage), Err(Error::Protocol));
            let title = |turn: &str| Event::ThreadTitle {
                turn: turn.into(),
                text: "Release plan".into(),
            };
            assert_eq!(session.observe(&title("t")), Err(Error::Protocol));
            session.config.thread_title = true;
            assert_eq!(session.observe(&title("stale")), Err(Error::Protocol));
            assert_eq!(session.observe(&title("t")).is_ok(), provider == "codex");
            assert_eq!(session.observe(&usage).is_ok(), provider == "codex");
            assert_eq!(session.observe(&offer("t")), Err(Error::Protocol));
            session.config.thread_title = false;
            session.config.prompt_suggestions = true;
            assert_eq!(session.observe(&offer("stale")), Err(Error::Protocol));
            session.observe(&offer("t")).unwrap();
            assert_eq!(session.observe(&usage).is_ok(), provider == "codex");
            session.observe(&end()).unwrap();
            assert_eq!(session.observe(&offer("t")), Err(Error::Protocol));
            assert_eq!(session.observe(&usage), Err(Error::Protocol));
        }
    }

    #[test]
    fn preflight_fences_account_session_login_and_model_drift() {
        let mut s = opening();
        assert_eq!(s.observe(&ready()), Err(Error::Auth));
        assert_eq!(s.request(&Input::Login), Err(Error::Stale));
        assert_eq!(s.observe(&Event::Account("b".into())), Err(Error::Auth));
        s.observe(&Event::Account("a".into())).unwrap();
        assert_eq!(
            s.observe(&Event::Ready {
                session: "another".into(),
                model: "m".into()
            }),
            Err(Error::Resume)
        );
        assert_eq!(s.observe(&Event::Models(vec![])), Err(Error::Model));
        s.observe(&Event::Models(vec!["other".into()])).unwrap();
        assert_eq!(s.observe(&ready()), Err(Error::Model));
        s.observe(&Event::SignedOut).unwrap();
        assert_eq!(s.phase, Phase::Terminal);

        let mut probe = opening();
        probe.config.provider = "codex".into();
        probe.config.probe = true;
        probe.observe(&Event::SignedOut).unwrap();
        probe.request(&Input::Login).unwrap();
        assert_eq!(
            probe.observe(&Event::LoginUrl("http://unsafe.invalid/".into())),
            Err(Error::Protocol)
        );
        probe.request(&Input::CancelLogin).unwrap();
        assert_eq!(probe.request(&Input::CancelLogin), Err(Error::Stale));
    }

    #[test]
    fn native_probes_gate_login_and_inventory_independently() {
        let mut probe = opening();
        probe.config.probe = true;
        probe.config.provider = "codex".into();
        probe.config.existing_codex = Some("profile".into());
        probe.config.account = None;
        probe.observe(&Event::SignedOut).unwrap();
        assert_eq!(probe.request(&Input::Login), Err(Error::Stale));
        probe.config.native_login = true;
        probe.request(&Input::Login).unwrap();
        probe
            .observe(&Event::Account("cli:verified".into()))
            .unwrap();
        probe
            .observe(&Event::LegacyAccount("prior".into()))
            .unwrap();
        let preview = Event::NativePreview(vec![]);
        assert_eq!(probe.observe(&preview), Err(Error::Protocol));
        let inventory = Event::NativeInventory(vec![]);
        assert_eq!(probe.observe(&inventory), Err(Error::Protocol));
        probe.config.usage_only = true;
        probe.config.discovery = true;
        probe.observe(&preview).unwrap();
        probe.observe(&inventory).unwrap();
        probe.observe(&Event::Models(vec![])).unwrap();
        probe.observe(&Event::Probed).unwrap();
        assert_eq!(probe.phase, Phase::Terminal);
    }

    #[test]
    fn model_labels_require_a_verified_probe_and_known_catalog_ids() {
        let labels = |id: &str, label: &str| Event::ModelLabels([(id.into(), label.into())].into());
        let valid = labels("m", "Astra");
        let mut probe = opening();
        probe.config.probe = true;
        assert_eq!(probe.observe(&valid), Err(Error::Protocol));
        probe.observe(&Event::Account("a".into())).unwrap();
        assert_eq!(probe.observe(&valid), Err(Error::Model));
        probe.observe(&Event::Models(vec!["m".into()])).unwrap();
        probe.config.usage_only = true;
        assert_eq!(probe.observe(&valid), Err(Error::Protocol));
        probe.config.usage_only = false;
        probe.config.probe = false;
        assert_eq!(probe.observe(&valid), Err(Error::Protocol));
        probe.config.probe = true;
        assert_eq!(
            probe.observe(&labels("unknown", "Astra")),
            Err(Error::Model)
        );
        assert_eq!(probe.observe(&labels("m", "bad\nname")), Err(Error::Model));
        probe.observe(&valid).unwrap();
        assert_eq!(probe.observe(&valid), Err(Error::Protocol));
        probe.observe(&Event::Probed).unwrap();
    }

    fn catalog(count: usize, controls: bool) -> Vec<Output> {
        let names: Vec<_> = (0..count).map(|i| format!("model-{i}")).collect();
        let mut outputs = vec![Output::Event(Event::Models(names.clone()))];
        for model in names {
            outputs.push(Output::Event(Event::Efforts {
                model: model.clone(),
                efforts: vec!["high".into()],
            }));
            if controls {
                outputs.push(Output::Event(Event::Controls {
                    model,
                    controls: vec![crate::protocol::ModelControl {
                        id: "serviceTier".into(),
                        name: "Service tier".into(),
                        category: None,
                        current: None,
                        values: vec!["fast".into()],
                        groups: Default::default(),
                    }],
                }));
            }
        }
        outputs
    }

    #[test]
    fn large_catalogs_allow_setup_commands_and_terminal_events_on_probe_and_turn() {
        for probe in [true, false] {
            let mut session = opening();
            session.config.probe = probe;
            let mut codex = catalog(64, true);
            codex.push(Output::Send(json!({"method":"account/rateLimits/read"})));
            assert_eq!(codex.len(), 130);
            session.check_batch(&codex).unwrap();
            let mut claude = vec![Output::Event(Event::Account("a".into()))];
            claude.extend(catalog(126, false));
            claude.push(Output::Event(if probe {
                Event::Probed
            } else {
                Event::Ready {
                    session: "s".into(),
                    model: "model-0".into(),
                }
            }));
            assert_eq!(claude.len(), 129);
            session.check_batch(&claude).unwrap();
            session.config.model = Some("model-0".into());
            for output in claude {
                if let Output::Event(event) = output {
                    session.observe(&event).unwrap();
                }
            }
            assert_eq!(
                session.phase,
                if probe { Phase::Terminal } else { Phase::Ready }
            );
        }
    }

    #[test]
    fn only_bounded_catalog_expansion_gets_extra_space_during_opening() {
        let session = opening();
        let ordinary = Output::Event(Event::Progress("progress".into()));
        assert_eq!(
            session.check_batch(&vec![ordinary; MAX_BATCH + 1]),
            Err(Error::Oversize)
        );
        let mut mixed = catalog(MAX_MODELS, true);
        mixed.extend(vec![Output::Send(json!({})); MAX_BATCH]);
        session.check_batch(&mixed).unwrap();
        assert_eq!(active().check_batch(&mixed), Err(Error::Oversize));
        mixed.push(Output::CloseStdin);
        assert_eq!(session.check_batch(&mixed), Err(Error::Oversize));
        let mut duplicate = catalog(64, true);
        duplicate.push(duplicate[1].clone());
        assert_eq!(session.check_batch(&duplicate), Err(Error::Model));
        assert_eq!(
            session.check_batch(&catalog(MAX_MODELS + 1, false)),
            Err(Error::Oversize)
        );
    }

    #[test]
    fn refusal_note_is_only_valid_on_an_active_codex_turn() {
        let note = Event::CommandRefused(crate::providers::CommandRefusal::ReadOnly);
        let mut other = active();
        other.config.provider = "claude".into();
        assert_eq!(other.observe(&note), Err(Error::Protocol));
        let mut codex = active();
        codex.config.provider = "codex".into();
        codex.observe(&note).unwrap();
        assert!(codex.permissions.is_empty());
        codex.observe(&end()).unwrap();
        assert_eq!(codex.observe(&note), Err(Error::Protocol));
    }

    #[test]
    fn permission_and_tool_effects_must_be_settled_on_the_selected_turn() {
        let mut s = active();
        let ask = Event::Permission {
            reason: crate::protocol::ReviewReason::Provider,
            id: "p".into(),
            summary: "Write?".into(),
        };
        let allow = Input::Decide {
            id: "p".into(),
            allow: true,
        };
        assert_eq!(s.request(&allow), Err(Error::Stale));
        s.observe(&ask).unwrap();
        s.request(&allow).unwrap();
        assert_eq!(s.request(&allow), Err(Error::Stale));
        assert_eq!(s.observe(&ask), Err(Error::Protocol));
        s.observe(&Event::Permission {
            reason: crate::protocol::ReviewReason::Provider,
            id: "q".into(),
            summary: "Again?".into(),
        })
        .unwrap();
        let bad = Event::Call {
            id: "c".into(),
            name: "unknown".into(),
            args: json!({}),
        };
        assert_eq!(s.observe(&bad), Err(Error::Policy));
        s.observe(&Event::Call {
            id: "c".into(),
            name: "mx_inspect".into(),
            args: json!({}),
        })
        .unwrap();
        let tool = |active| Event::Tool {
            id: "i".into(),
            name: "read".into(),
            active,
            activity: ToolActivity::cursor("read", None),
        };
        s.observe(&tool(true)).unwrap();
        let interrupt = |turn: &str| Input::Interrupt {
            session: "s".into(),
            turn: turn.into(),
        };
        assert_eq!(s.request(&interrupt("wrong")), Err(Error::Stale));
        s.request(&interrupt("t")).unwrap();
        assert_eq!(s.request(&interrupt("t")), Err(Error::Stale));
        assert_eq!(
            s.request(&Input::Decide {
                id: "q".into(),
                allow: true
            }),
            Err(Error::Stale)
        );
        assert_eq!(s.observe(&end()), Err(Error::Uncertain));
        s.observe(&Event::Resolved("q".into())).unwrap();
        assert_eq!(s.observe(&end()), Err(Error::Uncertain));
        s.request(&Input::ToolResult {
            id: "c".into(),
            result: json!({}),
            error: false,
        })
        .unwrap();
        assert_eq!(s.observe(&end()), Err(Error::Uncertain));
        s.observe(&tool(false)).unwrap();
        s.observe(&end()).unwrap();
        assert_eq!(s.phase, Phase::Terminal);
        assert_eq!(s.observe(&end()), Err(Error::Protocol));
    }

    #[test]
    fn frames_and_attachments_cannot_bypass_the_single_sender() {
        let mut s = opening();
        s.observe(&Event::Account("a".into())).unwrap();
        s.observe(&ready()).unwrap();
        let submit = |n| Input::StartAttached {
            id: "request".into(),
            text: String::new(),
            attachments: vec![Attachment {
                name: "sample".into(),
                mime: "text/plain".into(),
                bytes: vec![1; n],
            }],
        };
        assert_eq!(s.request(&submit(MAX_FRAME_BYTES)), Err(Error::Oversize));
        assert_eq!(s.request(&Input::Frame(json!({}))), Err(Error::Stale));
        s.request(&submit(4)).unwrap();
        assert_eq!(s.request(&submit(4)), Err(Error::Busy));
        assert_eq!(s.phase, Phase::Submitted);
    }

    #[test]
    fn project_author_and_git_path_are_child_scoped() {
        let identity = Some(("Author".into(), "dev@example.invalid".into()));
        let mut child = Command::new("/test");
        child.env_clear();
        assert_eq!(
            git_env(&mut child, Path::new("/test:/path"), identity.clone()),
            Err(Error::InvalidConfig)
        );
        assert_eq!(
            git_env(
                &mut child,
                Path::new("/test"),
                Some(("bad\nname".into(), "dev@example.invalid".into()))
            ),
            Err(Error::InvalidConfig)
        );
        assert_eq!(child.get_envs().count(), 0);
        git_env(&mut child, Path::new("/test"), identity.clone()).unwrap();
        git_env(&mut child, Path::new("/test"), identity).unwrap();
        let env: std::collections::HashMap<_, _> = child
            .get_envs()
            .map(|(k, v)| (k.to_str().unwrap(), v.unwrap().to_str().unwrap()))
            .collect();
        assert_eq!(env["GIT_CONFIG_GLOBAL"], "/dev/null");
        assert_eq!(env["GIT_CONFIG_KEY_1"], "core.hooksPath");
        assert_eq!(env["PATH"], "/test:/usr/bin:/bin:/usr/sbin:/sbin");
        assert_eq!(env["GIT_AUTHOR_NAME"], "Author");
        assert_eq!(env["GIT_COMMITTER_EMAIL"], "dev@example.invalid");
    }
}

#[cfg(test)]
mod scoped_stop {
    use super::*;
    use serde_json::json;

    #[test]
    fn control_path_never_accepts_starts_mutations_or_unrelated_ids() {
        let mut state = Session::new(Config {
            provider: "codex".into(),
            ..Default::default()
        });
        state.session = Some("current".into());
        state.turn = Some("active".into());
        state.phase = Phase::Active;
        let exact = json!({"id":1,"method":"turn/interrupt","params":{"threadId":"current","turnId":"active"}});
        assert!(!state.stop_frame(&exact));
        state
            .request(&Input::Interrupt {
                session: "current".into(),
                turn: "active".into(),
            })
            .unwrap();
        assert!(state.stop_frame(&exact));
        for method in [
            "thread/read",
            "thread/queue/list",
            "thread/backgroundTerminals/list",
        ] {
            assert!(
                state.stop_frame(&json!({"id":2,"method":method,"params":{"threadId":"current"}}))
            );
        }
        for value in [
            json!({"id":3,"method":"turn/start","params":{"threadId":"current","turnId":"active"}}),
            json!({"id":3,"method":"turn/interrupt","params":{"threadId":"current","turnId":"other"}}),
            json!({"id":3,"method":"thread/read","params":{"threadId":"other"}}),
            json!({"id":3,"method":"thread/read","params":{"threadId":"current","input":"other"}}),
            json!({"id":3,"method":"thread/read","params":{"threadId":"current"},"other":true}),
        ] {
            assert!(!state.stop_frame(&value));
        }
        state.config.provider = "other".into();
        assert!(!state.stop_frame(&exact));
    }
}
