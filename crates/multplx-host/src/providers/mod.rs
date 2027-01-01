//! A provider is a private, guarded process for one execution. The host
//! owns durable queue, recipient and release decisions. No command here
//! finds a session by PID, name, last activity or provider history.
pub mod claude;
pub mod codex;
pub mod common;
pub mod cursor;
pub mod cursor_bridge;
pub(crate) mod driver;
pub(crate) mod personal;
pub mod policy;
pub mod registry;
#[cfg(test)]
mod steering_tests;
pub(crate) mod version;

pub use common::*;
pub use driver::Driver;
pub use registry::Registry;

use crate::{
    attachments::Attachment,
    identity::{Action, Custody, ExecutionBinding, Launch, Lifetime},
    owner::{ExitProof, ProcessProof},
    protocol::{MAX_FRAME_BYTES, Target},
};
use serde_json::Value;
use std::{
    collections::HashSet,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        mpsc::{self, Receiver, SyncSender, TryRecvError, TrySendError},
    },
    time::{Duration, Instant},
};

const READ_SLICE: Duration = Duration::from_millis(15);
const HANDSHAKE: Duration = Duration::from_secs(90);
const LOGIN: Duration = Duration::from_secs(600);
const CANCEL_LOGIN: Duration = Duration::from_secs(2);
const INTERRUPT: Duration = Duration::from_secs(30);

// Reject unsupported formats before a Send can become a durable turn.
// The adapter still checks the chosen model's negotiated image capability.
pub(crate) fn validate_files(provider: &str, files: &[Attachment]) -> Result<(), String> {
    for file in files {
        match file.mime.as_str() {
            "text/plain" | "image/png" | "image/jpeg" | "image/webp" | "image/gif" => {}
            "application/pdf" if provider == "claude" => {}
            "application/pdf" => return Err("Remove the PDF or send it with Claude.".into()),
            _ => {
                return Err(
                    "Remove the unsupported file. Use plain text, PNG, JPEG, GIF or WebP.".into(),
                );
            }
        }
    }
    Ok(())
}

#[derive(Debug, Clone)]
pub enum Observation {
    Launched(ProcessProof),
    /// Vendor-owned browser login before the regular account probe.
    Authenticating(ProcessProof),
    AuthExited(ExitProof),
    /// The adapter acknowledged this execution's pending login cancellation.
    LoginCancelled,
    Event(Event),
    Failure(Error),
    Exited(ExitProof),
}

pub enum Control {
    Open,
    Login,
    CancelLogin,
    Compact,
    Start {
        id: String,
        text: String,
    },
    StartAttached {
        id: String,
        text: String,
        attachments: Vec<Attachment>,
    },
    Steer {
        id: String,
        text: String,
        attachments: Vec<Attachment>,
    },
    AnswerPrompt {
        id: String,
        text: String,
    },
    Decide {
        id: String,
        allow: bool,
    },
    ToolResult {
        id: String,
        result: Value,
        error: bool,
    },
    Interrupt,
    Shutdown,
}

impl Control {
    fn size(&self) -> usize {
        match self {
            Self::Start { id, text } | Self::AnswerPrompt { id, text } => id.len() + text.len(),
            Self::StartAttached {
                id,
                text,
                attachments,
            }
            | Self::Steer {
                id,
                text,
                attachments,
            } => {
                id.len()
                    + text.len()
                    + attachments
                        .iter()
                        .map(|a| a.name.len() + a.mime.len() + a.bytes.len())
                        .sum::<usize>()
            }
            Self::Decide { id, .. } => id.len(),
            Self::ToolResult { id, result, .. } => id.len() + result.to_string().len(),
            _ => 0,
        }
    }

    fn input(self, target: &Target) -> Result<(Action, Input), Error> {
        Ok(match self {
            Self::Compact => (
                Action::Send,
                Input::Compact {
                    session: target.session_id.clone().ok_or(Error::Stale)?,
                },
            ),
            Self::Start { id, text } => (Action::Send, Input::Start { id, text }),
            Self::StartAttached {
                id,
                text,
                attachments,
            } => (
                Action::Send,
                Input::StartAttached {
                    id,
                    text,
                    attachments,
                },
            ),
            Self::AnswerPrompt { id, text } => (Action::Respond, Input::AnswerPrompt { id, text }),
            Self::Decide { id, allow } => (Action::Respond, Input::Decide { id, allow }),
            Self::ToolResult { id, result, error } => {
                (Action::Respond, Input::ToolResult { id, result, error })
            }
            Self::Steer {
                id,
                text,
                attachments,
            } => (
                Action::Steer,
                Input::Steer {
                    session: target.session_id.clone().ok_or(Error::Stale)?,
                    turn: target.turn_id.clone().ok_or(Error::Stale)?,
                    id,
                    text,
                    attachments,
                },
            ),
            Self::Interrupt => (
                Action::Interrupt,
                Input::Interrupt {
                    session: target.session_id.clone().ok_or(Error::Stale)?,
                    turn: target.turn_id.clone().ok_or(Error::Stale)?,
                },
            ),
            _ => return Err(Error::Stale),
        })
    }
}

struct Envelope {
    target: Target,
    command: Control,
    bytes: usize,
}

// A callback can race a previously queued control. Consume each observed
// right once, before enqueueing. In particular a second Start or an expired
// approval must never reach (or tear down) the active process.
#[derive(Hash, Eq, PartialEq, Clone)]
enum Permit {
    Open,
    Login,
    CancelLogin,
    Start,
    Steer,
    Interrupt,
    Decide(String),
    Tool(String),
    Shutdown,
}

impl From<&Control> for Permit {
    fn from(c: &Control) -> Self {
        match c {
            Control::Open => Self::Open,
            Control::Login => Self::Login,
            Control::CancelLogin => Self::CancelLogin,
            Control::Compact | Control::Start { .. } | Control::StartAttached { .. } => Self::Start,
            Control::Interrupt => Self::Interrupt,
            Control::Steer { .. } => Self::Steer,
            Control::Decide { id, .. } | Control::AnswerPrompt { id, .. } => {
                Self::Decide(id.clone())
            }
            Control::ToolResult { id, .. } => Self::Tool(id.clone()),
            Control::Shutdown => Self::Shutdown,
        }
    }
}

struct Route {
    // Each guidance ID has exactly one use on this execution. A full
    // tool-reply mailbox must still leave room for an explicit Stop.
    steers: Option<HashSet<String>>,
    can_interrupt_and_follow_up: bool,
    follow_up_images: bool,
    suggestion_cancelled: bool,
    awaiting_suggestion: bool,
    interrupt: Option<Target>,
    permits: HashSet<Permit>,
    target: Target,
    bytes: usize,
}

/// Host-owned sender. Dropping it disconnects only this execution.
/// Acceptance into this channel never establishes provider delivery.
pub struct Execution {
    route: Arc<Mutex<Route>>,
    sender: SyncSender<Envelope>,
}

struct Local {
    guard: PathBuf,
    git_identity: Option<(String, String)>,
}

impl Execution {
    pub fn launch(
        config: Config,
        target: Target,
        root_id: String,
        home_lease: String,
        worktree_lease: Option<String>,
        callback: impl Fn(Observation) -> bool + Send + 'static,
    ) -> Result<Self, Error> {
        Self::launch_as(
            config,
            target,
            root_id,
            home_lease,
            worktree_lease,
            None,
            callback,
        )
    }

    pub fn launch_as(
        config: Config,
        target: Target,
        root_id: String,
        home_lease: String,
        worktree_lease: Option<String>,
        git_identity: Option<(String, String)>,
        callback: impl Fn(Observation) -> bool + Send + 'static,
    ) -> Result<Self, Error> {
        let guard = std::env::current_exe().map_err(|_| Error::Transport)?;
        Self::start(
            Local {
                guard,
                git_identity,
            },
            config,
            target,
            root_id,
            home_lease,
            worktree_lease,
            callback,
        )
    }

    /// The private helper is the guard executable in production. Integration
    /// tests pass the separately built helper instead of the test harness.
    pub fn launch_with(
        guard: PathBuf,
        config: Config,
        target: Target,
        root_id: String,
        home_lease: String,
        worktree_lease: Option<String>,
        callback: impl Fn(Observation) -> bool + Send + 'static,
    ) -> Result<Self, Error> {
        Self::start(
            Local {
                guard,
                git_identity: None,
            },
            config,
            target,
            root_id,
            home_lease,
            worktree_lease,
            callback,
        )
    }

    fn start(
        local: Local,
        config: Config,
        target: Target,
        root_id: String,
        home_lease: String,
        worktree_lease: Option<String>,
        callback: impl Fn(Observation) -> bool + Send + 'static,
    ) -> Result<Self, Error> {
        if target.validate().is_err()
            || target.turn_id.is_some()
            || target.is_side_chat() != (config.role == "side_chat")
            || target.is_worker_thread() && config.role != "worker"
            || target.session_id != config.resume
            || root_id.is_empty()
            || home_lease.is_empty()
            || worktree_lease.as_ref().is_some_and(|s| s.trim().is_empty())
            || config.writable && worktree_lease.is_none()
            || config.full_access && (config.probe || config.account.is_none())
        {
            return Err(Error::Stale);
        }
        if target.is_side_chat()
            && (config.library_mcp
                || !config.mcp_servers.is_empty()
                || !config.native_capabilities.is_empty()
                || config.native_command_message.is_some()
                || !config.tools.is_empty() && config.tools != crate::tools::schemas(&config.role))
        {
            return Err(Error::Policy);
        }
        let (sender, receiver) = mpsc::sync_channel(32);
        let route = Arc::new(Mutex::new(Route {
            interrupt: None,
            steers: None,
            can_interrupt_and_follow_up: false,
            follow_up_images: false,
            suggestion_cancelled: false,
            awaiting_suggestion: false,
            permits: HashSet::from([Permit::Shutdown]),
            target: target.clone(),
            bytes: 0,
        }));
        let worker = Worker {
            route: route.clone(),
            receiver,
            callback: Box::new(callback),
        };
        std::thread::Builder::new()
            .name("provider".into())
            .spawn(move || {
                let provider = config.provider.clone();
                let probe = config.probe;
                let discovery = config.discovery;
                let mut driver = match Driver::launch(
                    &local.guard,
                    config,
                    local.git_identity,
                    Some((&worker, &target)),
                ) {
                    Ok(d) => d,
                    Err(e) => {
                        (worker.callback)(Observation::Failure(e));
                        return;
                    }
                };
                let proof = driver.proof().clone();
                let binding = ExecutionBinding {
                    root_id,
                    assignment_generation: target.generation,
                    workflow_revision: None,
                    target,
                    home_lease,
                    worktree_lease,
                    provider,
                    account: String::new(),
                    launch: Launch {
                        token: proof.launch_id.clone(),
                        guard: Lifetime {
                            pid: proof.guard_pid,
                            birth: proof.guard_lifetime.clone(),
                        },
                        child: Lifetime {
                            pid: proof.child_pid,
                            birth: proof.child_lifetime.clone(),
                        },
                    },
                };
                let result = worker
                    .publish(Observation::Launched(proof))
                    .and_then(|()| worker.connect(&mut driver, binding, probe, discovery));
                if let Err(err) = result {
                    (worker.callback)(Observation::Failure(err));
                } else {
                    let trailer = driver.trailing_suggestion(|| {
                        !matches!(worker.receiver.try_recv(), Err(TryRecvError::Empty))
                            || !worker
                                .route
                                .lock()
                                .is_ok_and(|route| !route.suggestion_cancelled)
                    });
                    for event in trailer {
                        if worker.publish(Observation::Event(event)).is_err() {
                            break;
                        }
                    }
                }
                if let Ok(mut route) = worker.route.lock() {
                    route.awaiting_suggestion = false;
                }
                match driver.stop() {
                    Ok(exit) => {
                        (worker.callback)(Observation::Exited(exit));
                    }
                    Err(_) => {
                        (worker.callback)(Observation::Failure(Error::Uncertain));
                    }
                }
            })
            .map_err(|_| Error::Transport)?;
        Ok(Self { route, sender })
    }

    /// Presentation only. Until guard exit is verified the execution
    /// retains its original identity and all custody restrictions.
    pub(crate) fn awaiting_prompt_suggestion(&self) -> bool {
        self.route
            .lock()
            .is_ok_and(|route| route.awaiting_suggestion)
    }

    /// One-way opt-out for this execution only. Never wait on provider I/O.
    pub(crate) fn cancel_prompt_suggestion(&self) {
        if let Ok(mut route) = self.route.lock() {
            route.suggestion_cancelled = true;
        }
    }

    pub(crate) fn can_steer(&self, target: &Target) -> bool {
        self.route.lock().is_ok_and(|route| {
            route.target == *target
                && route.permits.contains(&Permit::Interrupt)
                && route.steers.as_ref().is_some_and(|seen| seen.len() < 4096)
        })
    }

    pub(crate) fn can_interrupt_and_follow_up(&self, target: &Target) -> bool {
        self.route.lock().is_ok_and(|route| {
            route.target == *target
                && route.permits.contains(&Permit::Interrupt)
                && route.can_interrupt_and_follow_up
        })
    }

    pub(crate) fn supports_follow_up(&self, target: &Target, files: &[Attachment]) -> bool {
        self.route.lock().is_ok_and(|route| {
            route.target == *target
                && route.can_interrupt_and_follow_up
                && files.len() <= 128
                && files.iter().map(|f| f.bytes.len()).sum::<usize>()
                    <= crate::protocol::MAX_ARTIFACT_BYTES
                && files.iter().all(|f| match f.mime.as_str() {
                    "image/png" | "image/jpeg" | "image/webp" | "image/gif" => {
                        route.follow_up_images
                    }
                    "text/plain" => std::str::from_utf8(&f.bytes).is_ok(),
                    _ => false,
                })
        })
    }

    /// Always supply the freshly resolved authority target. A stale control
    /// cannot be redirected to a later session, turn, or sibling execution.
    pub fn send(&self, target: &Target, command: Control) -> Result<(), Error> {
        let bytes = command.size();
        if bytes > MAX_FRAME_BYTES {
            return Err(Error::Oversize);
        }
        let mut route = self.route.lock().map_err(|_| Error::Uncertain)?;
        if *target != route.target {
            return Err(Error::Stale);
        }
        if route.bytes + bytes > MAX_FRAME_BYTES {
            return Err(Error::Busy);
        }
        let permit = Permit::from(&command);
        let steering = if let Control::Steer { id, .. } = &command {
            if !route.permits.contains(&Permit::Interrupt)
                || route
                    .steers
                    .as_ref()
                    .is_none_or(|seen| seen.contains(id) || seen.len() >= 4096)
            {
                return Err(Error::Stale);
            }
            Some(id.clone())
        } else if route.permits.contains(&permit) {
            None
        } else {
            return Err(Error::Stale);
        };
        if permit == Permit::Interrupt {
            route
                .permits
                .retain(|p| !matches!(p, Permit::Decide(_) | Permit::Interrupt));
            route.interrupt = Some(target.clone());
            return Ok(());
        }
        self.sender
            .try_send(Envelope {
                target: target.clone(),
                command,
                bytes,
            })
            .map_err(|err| match err {
                TrySendError::Full(_) => Error::Busy,
                TrySendError::Disconnected(_) => Error::Stale,
            })?;
        if let (Some(seen), Some(id)) = (&mut route.steers, steering) {
            seen.insert(id);
        }
        route.permits.remove(&permit);
        match permit {
            Permit::Shutdown => route.permits.clear(),
            Permit::Login => {
                route.permits.insert(Permit::CancelLogin);
            }
            _ => (),
        }
        route.bytes += bytes;
        Ok(())
    }
}

struct Worker {
    route: Arc<Mutex<Route>>,
    receiver: Receiver<Envelope>,
    callback: Box<dyn Fn(Observation) -> bool + Send>,
}

impl Worker {
    fn publish(&self, result: Observation) -> Result<(), Error> {
        {
            let mut route = self.route.lock().map_err(|_| Error::Uncertain)?;
            let grant = match &result {
                Observation::Event(Event::PromptSuggestion { .. } | Event::ThreadTitle { .. })
                    if route.suggestion_cancelled =>
                {
                    return Ok(());
                }
                Observation::Launched(_) => Some(Permit::Open),
                Observation::Event(Event::SignedOut) => {
                    route.permits.remove(&Permit::CancelLogin);
                    Some(Permit::Login)
                }
                Observation::Event(Event::Ready { .. }) => Some(Permit::Start),
                Observation::Event(Event::Started { .. }) => Some(Permit::Interrupt),
                Observation::Event(Event::Permission { id, .. })
                    if route.permits.contains(&Permit::Interrupt) =>
                {
                    Some(Permit::Decide(id.clone()))
                }
                Observation::Event(Event::Call { id, .. }) => Some(Permit::Tool(id.clone())),
                Observation::Event(Event::Resolved(id)) => {
                    route.permits.remove(&Permit::Decide(id.clone()));
                    None
                }
                Observation::LoginCancelled
                | Observation::Event(
                    Event::Probed
                    | Event::LoggedOut
                    | Event::Compacted { .. }
                    | Event::Ended { .. }
                    | Event::Blocked(_),
                ) => {
                    route.permits.clear();
                    None
                }
                _ => None,
            };
            if let Some(permit) = grant
                && route.permits.contains(&Permit::Shutdown)
            {
                route.permits.insert(permit);
            }
        }
        if !(self.callback)(result) {
            return Err(Error::Transport);
        }
        Ok(())
    }

    fn update(&self, target: &Target) -> Result<(), Error> {
        target.validate().map_err(|_| Error::Protocol)?;
        self.route.lock().map_err(|_| Error::Uncertain)?.target = target.clone();
        Ok(())
    }

    fn receive(&self, target: &Target) -> Result<Option<Control>, Error> {
        let mut route = self.route.lock().map_err(|_| Error::Uncertain)?;
        if let Some(expected) = route.interrupt.take() {
            return Ok((expected == *target).then_some(Control::Interrupt));
        }
        match self.receiver.try_recv() {
            Ok(message) => {
                route.bytes -= message.bytes;
                if matches!(
                    message.command,
                    Control::Decide { .. } | Control::AnswerPrompt { .. } | Control::Steer { .. }
                ) && !route.permits.contains(&Permit::Interrupt)
                {
                    // An explicit Stop can overtake guidance still waiting
                    // in the mailbox. Here we know no provider write occurred.
                    if message.target == *target
                        && let Control::Steer { id, .. } = message.command
                        && let Some(turn) = &target.turn_id
                    {
                        drop(route);
                        self.publish(Observation::Event(Event::Steer {
                            id,
                            turn: turn.clone(),
                            status: SteerStatus::Rejected,
                        }))?;
                    }
                    return Ok(None);
                }
                // An accepted control can become stale while a frame is being
                // read. Never rebind that control to the newer turn.
                Ok((message.target == *target).then_some(message.command))
            }
            Err(TryRecvError::Empty) => Ok(None),
            Err(TryRecvError::Disconnected) => Err(Error::Transport),
        }
    }

    fn connect(
        &self,
        driver: &mut Driver,
        mut binding: ExecutionBinding,
        probe: bool,
        discovery: bool,
    ) -> Result<(), Error> {
        let first = self
            .receiver
            .recv_timeout(HANDSHAKE)
            .map_err(|failure| match failure {
                mpsc::RecvTimeoutError::Timeout => Error::Deadline(Deadline::Launch),
                mpsc::RecvTimeoutError::Disconnected => Error::Transport,
            })?;
        if first.target != binding.target {
            return Err(Error::Stale);
        }
        match first.command {
            Control::Open => (),
            Control::Shutdown => return Ok(()),
            _ => return Err(Error::Stale),
        }
        let mut events = driver.open()?;
        let mut cancelling = false;
        let mut stage = if discovery {
            Deadline::Discovery
        } else {
            Deadline::Handshake
        };
        let mut until = Instant::now() + Duration::from_secs(stage.seconds());
        loop {
            let mut ready = false;
            for event in events {
                if cancelling && event == Event::SignedOut {
                    // Only Codex correlates this with a cancellation RPC.
                    // Closing an auth pipe alone cannot confirm a remote stop.
                    if binding.provider != "codex" {
                        return Err(Error::Unsupported);
                    }
                    return self.publish(Observation::LoginCancelled);
                }
                let done = matches!(event, Event::Blocked(_) | Event::Probed | Event::LoggedOut)
                    || (!probe && event == Event::SignedOut);
                match &event {
                    Event::Account(account) => binding.account = account.clone(),
                    Event::Ready { session, .. } => {
                        binding.target.session_id = Some(session.clone());
                        self.update(&binding.target)?;
                        ready = true;
                    }
                    Event::SignedOut if stage != Deadline::Login => {
                        stage = Deadline::Login;
                        until = Instant::now() + LOGIN;
                    }
                    _ => (),
                }
                self.publish(Observation::Event(event))?;
                if done {
                    return Ok(());
                }
            }
            if ready {
                return self.run_turn(driver, binding);
            }
            if Instant::now() >= until {
                return Err(Error::Deadline(stage));
            }
            events = match self.receive(&binding.target)? {
                Some(Control::Login) => driver.input(Input::Login)?,
                Some(Control::CancelLogin) => {
                    // A delayed login/start response may still supply the ID.
                    // Bound both that wait and the subsequent cancellation RPC.
                    cancelling = true;
                    stage = Deadline::CancelLogin;
                    until = Instant::now() + CANCEL_LOGIN;
                    driver.input(Input::CancelLogin)?
                }
                Some(Control::Shutdown) => return Ok(()),
                Some(_) => return Err(Error::Stale),
                None => driver.poll(READ_SLICE)?,
            };
        }
    }

    fn run_turn(&self, driver: &mut Driver, mut binding: ExecutionBinding) -> Result<(), Error> {
        let mut suggestion_cancelled = !driver.suggestions_enabled();
        let mut custody = Custody::bind(binding.clone(), driver);
        let mut ticket = custody.ticket(&binding.target).map_err(|_| Error::Stale)?;
        let mut deadline = Some(Instant::now() + HANDSHAKE);
        loop {
            if deadline.is_some_and(|d| Instant::now() >= d) {
                return Err(Error::Uncertain);
            }
            let (action, input) = match self.receive(&binding.target)? {
                Some(Control::Shutdown) => return Ok(()),
                Some(control) => {
                    if matches!(control, Control::Compact) {
                        deadline = Some(Instant::now() + Duration::from_secs(300));
                    }
                    let (action, input) = control.input(&binding.target)?;
                    if action == Action::Interrupt {
                        deadline = Some(Instant::now() + INTERRUPT);
                    }
                    (action, Some(input))
                }
                None => (Action::Observe, None),
            };
            let events = custody
                .dispatch(&ticket, Some(&binding), action, |driver| {
                    if !suggestion_cancelled
                        && self
                            .route
                            .lock()
                            .map_err(|_| Error::Uncertain)?
                            .suggestion_cancelled
                    {
                        suggestion_cancelled = true;
                        let mut events = driver.cancel_prompt_suggestion()?;
                        if let Some(input) = input {
                            events.extend(driver.input(input)?);
                        }
                        return Ok::<_, Error>(events);
                    }
                    match input {
                        Some(input) => driver.input(input),
                        None => driver.poll(READ_SLICE),
                    }
                })
                .map_err(|_| Error::Stale)??;
            for event in events {
                let done = matches!(
                    event,
                    Event::Compacted { .. } | Event::Ended { .. } | Event::Blocked(_)
                );
                if let Event::Started { turn } = &event {
                    ticket = custody
                        .observe_turn(&ticket, &binding, Some(turn.clone()))
                        .map_err(|_| Error::Stale)?;
                    binding.target.turn_id = Some(turn.clone());
                    self.update(&binding.target)?;
                    let (live, fallback, images) = custody
                        .dispatch(&ticket, Some(&binding), Action::Observe, |driver| {
                            (
                                driver.can_steer(),
                                driver.can_interrupt_and_follow_up(),
                                driver.can_follow_up_with_images(),
                            )
                        })
                        .map_err(|_| Error::Stale)?;
                    let mut route = self.route.lock().map_err(|_| Error::Uncertain)?;
                    route.steers = live.then(HashSet::new);
                    route.can_interrupt_and_follow_up = !live && fallback;
                    route.follow_up_images = fallback && images;
                    deadline = None;
                }
                if !suggestion_cancelled
                    && matches!(
                        event,
                        Event::Ended {
                            status: End::Completed,
                            ..
                        }
                    )
                    && custody
                        .dispatch(&ticket, Some(&binding), Action::Observe, |driver| {
                            driver.awaiting_prompt_suggestion()
                        })
                        .map_err(|_| Error::Stale)?
                {
                    let mut route = self.route.lock().map_err(|_| Error::Uncertain)?;
                    route.awaiting_suggestion = !route.suggestion_cancelled;
                }
                self.publish(Observation::Event(event))?;
                if done {
                    custody.fence();
                    return Ok(());
                }
            }
        }
    }
}
