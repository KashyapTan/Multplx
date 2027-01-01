//! The private foreground controller. Only this serialized handler commits the
//! root state. Provider I/O and each direction of transport run independently.

use crate::{
    attachments::Attachments,
    coordinator::{Tree, evidence::Ledger, timing::Timing},
    projects::Projects,
    protocol::*,
    providers::{Control, Registry},
    queue::{self, QueueCommand, QueueEffect, QueueState},
    queue::{Outcome, TurnEvent},
    settings,
    store::{Domain, Home, Lease, Receipt, Store, StoreError},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{Arc, mpsc},
    time::{Duration, Instant},
    time::{SystemTime, UNIX_EPOCH},
};

mod accounts;
mod actions;
mod application;
mod bridge;
mod compact;
mod delivery;
mod diagnostics;
mod events;
mod handoff;
mod inspection;
mod lifecycle;
mod media;
mod model_routes;
mod native;
mod observations;
mod peers;
mod performance;
mod personal;
mod preferences;
mod private_https;
mod provider;
mod recovery;
mod references;
mod secret_use;
mod servers;
mod session_pulls;
mod sessions;
mod setup;
mod side_chat;
mod skills;
mod steering;
mod suggestions;
mod titles;
mod transport;
mod trust;
mod updates;
mod usage;
mod widgets;
use provider::{Run, Update};
pub use transport::{HostFailure, serve};

const MAIN: &str = "main";

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

#[derive(Clone, Serialize, Deserialize)]
struct State {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    peers: BTreeMap<String, peers::Note>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    brew_handoff: Option<crate::upgrade::homebrew::BrewHandoff>,
    // Older images omitted both the original default and explicit opt-outs.
    // Preserve that choice on upgrade and always persist both values now.
    #[serde(default)]
    prompt_suggestions_enabled: bool,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    workspace_approval: BTreeMap<String, String>,
    #[serde(default)]
    application: application::Configuration,
    #[serde(default)]
    native: native::Inventory,
    #[serde(default)]
    observations: observations::History,
    #[serde(default, skip_serializing_if = "usage::History::is_empty")]
    usage_history: usage::History,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    usage_revision: Option<u64>,
    // Preserve absence through Store::open's lease publication. A missing
    // field identifies the format before users could set delegation policy.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "preferences::saved_default"
    )]
    default_permission: Option<FileAccess>,
    #[serde(default, skip_serializing_if = "events::History::is_empty")]
    history: events::History,
    /// Legacy images have a single root conversation named "main".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    selected_session: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    retained_threads: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    side_chats: BTreeMap<String, side_chat::Binding>,
    chats: BTreeMap<String, Chat>,
    #[serde(default)]
    upgrades: crate::upgrade::Upgrades,
    tree: Tree,
    timing: Timing,
    ledger: Ledger,
    projects: Projects,
    attachments: Attachments,
    #[serde(default, skip_serializing_if = "crate::media::Index::is_empty")]
    images: crate::media::Index,
    providers: BTreeMap<String, setup::Account>,
    // A pending private Codex adoption drops its login, but may verify
    // original checkpoints with the same personal instructions consent.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    guidance_upgrade: Option<(String, String)>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hooks_upgrade: Option<(String, String)>,
    operations: BTreeMap<String, setup::Operation>,
    #[serde(default)]
    pending_quits: std::collections::BTreeSet<String>,
}

/// A new delegation freezes the verified effort, including an intentional
/// provider default. Older chats continue to use their existing preferences.
#[derive(Clone, Serialize, Deserialize)]
struct AssignedEffort {
    // A delegation pins the catalog entry before launch. Remember whether
    // it was an implicit default so a stale catalog cannot pick the model.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    implicit_model: bool,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    options: BTreeMap<String, String>,
    effort: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Chat {
    agent: Agent,
    /// User-facing only. The saved provider and peer label never changes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    title: Option<titles::Title>,
    // Direct composer message ID -> selections. A provider acknowledgement
    // activates the grant, independently of projected transcript clipping.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    references: BTreeMap<String, references::Selection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pending_handoff: Option<handoff::Intent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    handoff: Option<handoff::Transfer>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    work_log: BTreeMap<String, crate::protocol::WorkDetail>,
    // Only canonical PR identifiers from matched creation results survive.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    created_pulls: BTreeMap<String, u64>,
    // Valid only alongside the same Codex thread's cumulative token count.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    usage_cache: Option<(u64, u64)>,
    // Thread creation pins the dynamic tool inventory. Existing Codex
    // threads predate the image tool if this owner-only marker is absent.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    image_tool_advertised: bool,
    // A saved orchestrator default belongs to new sessions. Missing on
    // legacy chats until the first change to the workspace defaults.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    session_defaults: Option<settings::Selection>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    follow_up: Option<(Target, String)>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    assigned_permission: Option<FileAccess>,
    // A model-only save on a pre-permissions chat keeps its original
    // implicit role scope, without turning it into a delegation limit.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    legacy_model_only: bool,
    // Also fence stale model-only saves before the first explicit preference.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    initial_preference_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    assigned_effort: Option<AssignedEffort>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    routes: Option<model_routes::Grants>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    awaiting_model: Option<model_routes::Pending>,
    queue: QueueState,
    execution: Option<provider::Dispatch>,
    #[serde(default)]
    recovery: Vec<recovery::Orphan>,
    permissions: Vec<Question>,
    #[serde(default)]
    routed: std::collections::BTreeSet<String>,
    #[serde(default)]
    account: Option<String>,
    #[serde(default)]
    exits: BTreeMap<String, crate::owner::ExitProof>,
}

impl Domain for State {
    fn homes(&self) -> Vec<Home> {
        self.chats
            .values()
            .map(|chat| Home {
                id: chat.agent.target.lease_id().to_owned(),
                parent: chat
                    .agent
                    .target
                    .lease_parent(
                        chat.agent
                            .parent_id
                            .as_ref()
                            .and_then(|id| self.chats.get(id))
                            .map(|parent| &parent.agent.target),
                    )
                    .map(str::to_owned),
                generation: chat.agent.target.generation,
            })
            .collect()
    }
}

impl State {
    fn concurrency_settings(&self) -> serde_json::Value {
        serde_json::json!({
            "limit": self.tree.concurrency(),
            "active": self.tree.active_background(),
            "min": MIN_ACTIVE_TURNS
        })
    }

    fn initial(lease: &Lease) -> Self {
        let chat = Self::new_main(lease);
        Self {
            peers: Default::default(),
            brew_handoff: None,
            prompt_suggestions_enabled: true,
            workspace_approval: BTreeMap::new(),
            application: application::Configuration::new_workspace(),
            native: Default::default(),
            observations: Default::default(),
            usage_history: Default::default(),
            usage_revision: None,
            default_permission: Some(FileAccess::FullAccess),
            history: Default::default(),
            upgrades: crate::upgrade::Upgrades::default(),
            tree: Tree::new(&chat.agent.target, DEFAULT_ACTIVE_TURNS, 1),
            timing: Timing::default(),
            ledger: Ledger::default(),
            projects: Projects::default(),
            attachments: Attachments::default(),
            images: Default::default(),
            providers: BTreeMap::new(),
            guidance_upgrade: None,
            hooks_upgrade: None,
            operations: BTreeMap::new(),
            pending_quits: Default::default(),
            selected_session: None,
            retained_threads: BTreeMap::new(),
            side_chats: BTreeMap::new(),
            chats: BTreeMap::from([(MAIN.into(), chat)]),
        }
    }

    fn new_main(lease: &Lease) -> Chat {
        let target = Target {
            home_id: lease.root_id.clone(),
            owner_id: lease.owner_id.clone(),
            epoch: lease.epoch,
            conversation_id: MAIN.into(),
            task_id: MAIN.into(),
            attempt_id: "main-1".into(),
            generation: 1,
            revision: 1,
            execution_id: "initial".into(),
            session_id: None,
            turn_id: None,
        };
        let agent = Agent {
            side_source_unavailable: false,
            target,
            name: "Orchestrator".into(),
            role: "orchestrator".into(),
            provider: "codex".into(),
            state: "idle".into(),
            queue: vec![],
            messages: vec![],
            reason: None,
            parent_id: None,
            project_id: None,
            requested_model: None,
            actual_model: None,
            preferences: None,
            usage: None,
            context_window: None,
            parent_delivered: None,
            completed_at_ms: None,
            reported_blocker: None,
            pending_application_approval: None,
            project_profile_overlap: None,
            needs_session_recovery: false,
            follow_up_message_id: None,
            prompt_suggestion: None,
            prompt_reply_at_ms: None,
            chat_reference: None,
            chat_references: Default::default(),
            saved_images: vec![],
            can_compact: false,
            can_handoff: false,
            handoff_pending: false,
            handoff_unavailable: None,
            handoff_account_changed: false,
            handoff_id: None,
            compact_unavailable: None,
            compaction: None,
            can_steer: false,
            can_interrupt_and_follow_up: false,
            can_resume_chat: false,
            paused: false,
            archived: false,
            graph_hidden: false,
            can_archive: false,
            archive_blocker: None,
            reporting_blocker: None,
            accepted_by_user: false,
            retirement_blocker: None,
            completion_blocker: None,
            cancellation_blocker: None,
            history_truncated: false,
            has_pending_effects: None,
            turn_verification: None,
            question_account_matches: None,
            work_log: Default::default(),
            sent_file_previews: Default::default(),
        };
        Chat {
            agent,
            title: None,
            pending_handoff: None,
            handoff: None,
            work_log: Default::default(),
            created_pulls: Default::default(),
            references: Default::default(),
            usage_cache: None,
            image_tool_advertised: true,
            session_defaults: None,
            follow_up: None,
            assigned_permission: Some(FileAccess::FullAccess),
            initial_preference_revision: Some(0),
            legacy_model_only: false,
            assigned_effort: None,
            routes: None,
            awaiting_model: None,
            queue: QueueState::new(MAIN),
            execution: None,
            recovery: vec![],
            permissions: vec![],
            routed: Default::default(),
            account: None,
            exits: Default::default(),
        }
    }

    fn check(&self, target: &Target) -> Result<(), Fault> {
        if self
            .chats
            .get(&target.conversation_id)
            .is_some_and(|c| c.agent.target == *target)
        {
            Ok(())
        } else {
            Err(Fault(
                "stale_target",
                "This conversation changed. Refresh before continuing.".into(),
            ))
        }
    }
}

struct Fault(&'static str, String);

impl From<StoreError> for Fault {
    fn from(err: StoreError) -> Self {
        if matches!(err, StoreError::Conflict) {
            Self(
                "conflict",
                "Request ID already used for another action.".into(),
            )
        } else {
            Self("storage", err.to_string())
        }
    }
}

impl From<String> for Fault {
    fn from(message: String) -> Self {
        Self("invalid_state", message)
    }
}

impl Chat {
    // Upgrade reviews bind to the work itself. Applying an installation
    // hold changes the available UI actions, even when no work changed.
    fn project_work(&self, state: &State) -> Agent {
        let mut agent = self.agent.clone();
        agent.prompt_suggestion = None;
        agent.prompt_reply_at_ms = None;
        agent.work_log.clear();
        agent.has_pending_effects = Some(self.has_pending_effects());
        let live = self.active_guidance_target();
        agent.can_steer &= live;
        agent.can_interrupt_and_follow_up &= live && agent.provider == "cursor";
        if !agent.target.is_worker_thread() {
            agent.parent_delivered = state.tree.delivered(&agent.target).ok();
        }
        agent.follow_up_message_id = self
            .follow_up
            .as_ref()
            .filter(|(opened, id)| {
                crate::coordinator::same_assignment(opened, &agent.target)
                    && self.queue.accepted_send(id)
            })
            .map(|(_, id)| id.clone());
        agent.queue = self.queue.items();
        for item in &mut agent.queue {
            if let Some((id, _)) = item.id.rsplit_once('@') {
                item.routed = if self.routed.contains(id) {
                    Some(true)
                } else {
                    self.queue.routed(id)
                };
                if item.routed == Some(false) {
                    item.client_message_id = Some(id.to_owned());
                } else if item.routed == Some(true)
                    && let Some(answer) = state.tree.queued_answer(&agent.target, id, &item.text)
                {
                    item.text = format!("Answer · {answer}");
                }
            }
        }
        agent.paused = self.queue.paused();
        agent.state = self.queue.state().into();
        agent.reason = self.queue.reason().map(str::to_owned).or(agent.reason);
        if self.queue.active().is_none() && state.timing.active(&agent.target) {
            agent.state = "busy".into();
            agent.reason = Some("Waiting on runtime timer".into());
        } else if self.queue.active().is_none()
            && let Ok(status) = state.tree.state(&agent.target)
            && status != "idle"
        {
            agent.state = status.into();
            if status == "blocked" && agent.reason.is_none() {
                agent.reason = state.tree.waiting_reason(&agent.target).map(str::to_owned);
            }
        } else if self.queue.ready() {
            agent.state = "blocked".into();
            agent.reason.get_or_insert_with(|| {
                if state.providers.contains_key(&agent.provider) {
                    state
                        .tree
                        .waiting_reason(&agent.target)
                        .unwrap_or("Waiting for provider or prerequisite verification.")
                        .into()
                } else {
                    "Connect a verified provider to start saved messages.".into()
                }
            });
        }
        if agent.state == "idle"
            && agent.reason.is_none()
            && agent.parent_id.is_some()
            && agent.queue.is_empty()
            && state.ledger.recorded_by_assignment(&agent.target)
        {
            agent.reason = Some("Evidence recorded. Completion is still pending.".into());
        }
        if self.awaiting_model.is_some() {
            agent.state = "blocked".into();
            agent.reason = Some("Choose a model in Inbox for this assignment.".into());
        } else {
            self.project_account(state, &mut agent);
        }
        agent
    }

    fn project(&self, state: &State) -> Agent {
        let mut agent = self.project_work(state);
        self.project_compaction(state, &mut agent);
        // This is evidence for the last failed project reservation. A
        // separate owner, usage or installation hold takes precedence.
        if agent.project_profile_overlap.is_some()
            && (!agent.paused
                || agent.state != "failed"
                || agent.project_id.is_none()
                || agent.queue.is_empty()
                || self.launch_account(state).is_err()
                || state.upgrades.blocked(&agent.provider).is_some())
        {
            agent.project_profile_overlap = None;
        }
        agent
    }

    fn apply(&mut self, id: &str, command: &Command) -> Result<Option<QueueEffect>, Fault> {
        if let Command::Edit { item_id, .. }
        | Command::Hold { item_id, .. }
        | Command::Delete { item_id, .. }
        | Command::CancelEdit { item_id, .. } = command
            && item_id
                .rsplit_once('@')
                .is_some_and(|(id, _)| self.routed.contains(id))
        {
            return Err(Fault(
                "invalid_state",
                "A routed assignment or answer cannot be edited as a draft.".into(),
            ));
        }
        if matches!(command, Command::Send { .. }) && id.starts_with("peer-") {
            return Err(Fault("conflict", "Reserved message identifier.".into()));
        }
        let operation = match command.clone() {
            Command::Send {
                target,
                text,
                mode,
                attachments,
                ..
            } => QueueCommand::Send {
                message: queue::Message {
                    id: id.into(),
                    text,
                    attachments,
                },
                mode,
                expected_turn: target.turn_id,
            },
            Command::Edit {
                item_id,
                text,
                attachments,
                ..
            } => QueueCommand::Edit {
                item_id,
                text,
                attachments,
            },
            Command::Hold { item_id, .. } => QueueCommand::Hold { item_id },
            Command::CancelEdit { item_id, .. } => QueueCommand::CancelEdit { item_id },
            Command::Delete { item_id, .. } => QueueCommand::Delete { item_id },
            Command::Stop { target } => QueueCommand::Stop {
                turn_id: target.turn_id,
            },
            Command::Resume { target, .. } => {
                self.queue.check_follow_up(&target)?;
                QueueCommand::Resume
            }
            Command::Archive { .. }
                if (self.agent.parent_id.is_some() || self.agent.target.is_worker_thread())
                    && self.queue.active().is_none()
                    && self.queue.items().is_empty() =>
            {
                self.agent.archived = true;
                return Ok(None);
            }
            Command::Open { .. } => {
                self.agent.archived = false;
                return Ok(None);
            }
            _ => {
                return Err(Fault(
                    "unsupported",
                    "This action is unavailable for this conversation.".into(),
                ));
            }
        };
        let fresh = matches!(command, Command::Send { .. }) && self.can_name_new_chat();
        let effect = self.queue.apply(&format!("command:{id}"), operation)?;
        self.update_title_source(id, command, fresh);
        if matches!(effect, Some(QueueEffect::Interrupt { .. }))
            && let Command::Send {
                target,
                mode: BusyMode::InterruptAndFollowUp,
                ..
            } = command
        {
            self.queue.bind_follow_up(target);
        }
        Ok(effect)
    }
}

struct Host {
    session_pulls: std::cell::RefCell<session_pulls::Index>,
    brew_handoff: Option<crate::upgrade::homebrew::BrewHandoff>,
    suggestions: suggestions::Offers,
    previews: BTreeMap<String, setup::Account>,
    signed_out: std::collections::BTreeSet<String>,
    last_failure: BTreeMap<String, diagnostics::Failure>,
    // Drop owned MCP children before releasing the workspace writer lease.
    local_servers: Option<crate::library::mcp::LocalServers>,
    widgets: widgets::Runtime,
    secrets: secret_use::Reviews,
    store: Store<State>,
    connected: bool,
    quitting: bool,
    home: PathBuf,
    registry: Arc<Registry>,
    runtime: crate::upgrade::Runtime,
    runs: BTreeMap<String, Run>,
    pending_exit_checks: std::collections::VecDeque<(Instant, Target)>,
    bridge: bridge::Pending,
    inbox: mpsc::Receiver<Update>,
    updates: mpsc::SyncSender<Update>,
    last_tick: Instant,
    schedule: bool,
    diagnostics: BTreeMap<String, String>,
    deferred: BTreeMap<String, Request>,
    readers: BTreeMap<String, Target>,
    application_reads: BTreeMap<String, application::PendingRead>,
    // An expired read still occupies its slot until the thread exits.
    read_classes: BTreeMap<String, inspection::ReadClass>,
    change_deadlines: BTreeMap<String, Option<Instant>>,
    results: Vec<Reply>,
}

impl Host {
    fn open(home: &Path) -> Result<Self, HostFailure> {
        let store = Store::open(home, State::initial)?;
        Self::restore(home, store, crate::upgrade::Runtime::current())
            .map_err(|_| HostFailure::Recovery)
    }

    fn restore(
        home: &Path,
        mut store: Store<State>,
        runtime: crate::upgrade::Runtime,
    ) -> Result<Self, String> {
        let lease = store.lease();
        let mut state = store.state().clone();
        state.validate_sessions()?;
        // A settled handoff is consumed at the first owner change. No
        // later application launch inherits this installation exception.
        let brew_handoff = state
            .brew_handoff
            .take()
            .filter(|h| h.resumes(lease.epoch, store.cursor()));
        if state
            .chats
            .get(MAIN)
            .ok_or("Missing main conversation")?
            .agent
            .target
            .owner_id
            != lease.owner_id
        {
            state.restore_application_reviews();
            state.migrate_permissions()?;
            state.hold_legacy_profiles();
            for op in state.operations.values_mut().filter(|op| !op.completed) {
                op.completed = true;
                op.failed = Some(
                    "Setup was interrupted. Recheck the installed state before retrying.".into(),
                );
            }
            for chat in state.chats.values_mut() {
                let previous = chat.agent.target.clone();
                if let Some(execution) = chat.execution.as_mut() {
                    execution.lost.get_or_insert_with(|| previous.clone());
                }
                chat.agent.target.owner_id.clone_from(&lease.owner_id);
                chat.agent.target.epoch = lease.epoch;
                chat.queue.recover();
                chat.stop_handoff(
                    "The host restarted. Check the previous turn before trying again.",
                );
                chat.close_steers();
                state.tree.update_target(&chat.agent.target)?;
                state.timing.recover(&previous, &chat.agent.target);
                // Earlier hosts paused unsent internal messages on cancellation.
                // Never infer disposition for a running or uncertain execution.
                if state.tree.state(&chat.agent.target)? == "cancelled"
                    && chat.no_execution_effects()
                    && !state.timing.active(&chat.agent.target)
                    && state.tree.quiescent(&chat.agent.target).is_ok()
                {
                    chat.retain_cancelled_routes();
                }
                for question in &mut chat.permissions {
                    question.status = "uncertain".into();
                }
                state.history.restore(chat);
            }
            state.recover_compactions()?;
            state.expire_images(now());
            store.commit(state).map_err(|e| e.to_string())?;
        }
        let home = home.canonicalize().map_err(|e| e.to_string())?;
        let registry = Arc::new(Registry::load(&home));
        let (updates, inbox) = mpsc::sync_channel(128);
        let mut host = Self {
            session_pulls: Default::default(),
            brew_handoff,
            suggestions: Default::default(),
            previews: BTreeMap::new(),
            signed_out: Default::default(),
            last_failure: BTreeMap::new(),
            local_servers: None,
            widgets: widgets::Runtime::new(&home),
            secrets: Default::default(),
            runtime,
            registry,
            home,
            updates,
            inbox,
            runs: BTreeMap::new(),
            pending_exit_checks: Default::default(),
            bridge: bridge::Pending::default(),
            last_tick: Instant::now(),
            schedule: false,
            diagnostics: BTreeMap::new(),
            deferred: BTreeMap::new(),
            readers: BTreeMap::new(),
            application_reads: BTreeMap::new(),
            read_classes: BTreeMap::new(),
            change_deadlines: BTreeMap::new(),
            results: vec![],
            store,
            connected: false,
            quitting: false,
        };
        host.recheck().map_err(|e| e.1)?;
        host.refresh_plan().map_err(|e| e.1)?;
        let _ = host.store.state().attachments.collect(&host.home);
        let _ = host.store.state().images.collect(&host.home);
        Ok(host)
    }

    fn snapshot(&self) -> Snapshot {
        self.project_session(self.store.state().selected_session(), true)
    }

    // A background provider must see its own session even when the user
    // has switched away. The global history list is for the app only.
    fn snapshot_for(&self, cid: &str) -> Snapshot {
        let session = self.store.state().session_of(cid).unwrap_or_default();
        self.project_session(session, false)
    }

    fn project_session(&self, session: &str, include_history: bool) -> Snapshot {
        let lease = self.store.lease();
        let state = self.store.state();
        let providers = self.provider_info();
        let visible = |t: &Target| state.session_of(&t.conversation_id) == Some(session);
        let (mut side_chats, mut agents): (Vec<_>, Vec<_>) = state
            .chats
            .values()
            .filter(|chat| {
                visible(&chat.agent.target)
                    && (include_history || !chat.agent.target.is_side_chat())
            })
            .map(|chat| {
                let mut agent = chat.project(state);
                if include_history && !chat.work_log.is_empty() {
                    for row in &agent.messages {
                        if let Some(detail) = chat.work_log.get(&row.id) {
                            agent.work_log.insert(row.id.clone(), detail.clone());
                        }
                    }
                }
                if agent.state == "uncertain" {
                    let run = self.runs.get(&agent.target.execution_id);
                    chat.project_verification(&mut agent, run.map(|r| &r.target));
                    if run.is_none()
                        && agent.turn_verification == Some(TurnVerification::Unverified)
                        && let Ok(path) = self.recovery_path(state, &agent.target)
                    {
                        agent.turn_verification = Some(match path {
                            queue::Isolation::PreviousOwner => TurnVerification::OwnerLost,
                            queue::Isolation::ExitedBeforeAck => TurnVerification::ExitedBeforeAck,
                            queue::Isolation::ExitedInterrupt | queue::Isolation::ExitedFailure => {
                                TurnVerification::ExitedUnconfirmed
                            }
                        });
                    }
                }
                chat.project_submission(&mut agent);
                if agent.target.is_side_chat() {
                    agent.parent_id = Some(
                        state.side_chats[&agent.target.conversation_id]
                            .source
                            .clone(),
                    );
                    agent.side_source_unavailable = state.side_source(&agent.target).is_err()
                        || agent.question_account_matches != Some(true);
                    agent.can_compact = false;
                } else if include_history {
                    state.project_references(chat, &mut agent);
                    state.project_sent_files(&mut agent);
                }
                chat.project_assignment_actions(state, &mut agent);
                if include_history && agent.parent_id.is_some() && !agent.target.is_side_chat() {
                    self.project_handoff(state, chat, &mut agent);
                }
                agent.needs_session_recovery =
                    self.needs_session_recovery(state, chat, &agent, &providers);
                agent.can_resume_chat = include_history
                    && agent.state == "interrupted"
                    && !agent.needs_session_recovery
                    && self.can_resume_chat(state, chat);
                if chat.awaiting_model.is_none()
                    && agent.paused
                    && !agent.queue.is_empty()
                    && let Some(reason) = state.upgrades.blocked(&agent.provider)
                {
                    agent.reason = Some(reason);
                }
                agent
            })
            .partition(|agent| agent.target.is_side_chat());
        side_chats.sort_by_key(|a| state.side_chats[&a.target.conversation_id].ordinal);
        let mut side_questions: Vec<_> = side_chats
            .iter()
            .flat_map(|agent| {
                state.chats[&agent.target.conversation_id]
                    .permissions
                    .iter()
                    .cloned()
            })
            .collect();
        self.decorate_bridge_prompts(&mut side_questions);
        if include_history {
            state.project_peer_status(&mut agents);
        }
        agents.sort_by_key(|a| !a.target.is_main());
        state.project_task_statuses(&mut agents);
        let mut questions = state.session_questions(session);
        let history = include_history.then(|| state.session_page(None));
        self.decorate_bridge_prompts(&mut questions);
        let mut snapshot = Snapshot {
            prompt_suggestions_enabled: include_history.then_some(state.prompt_suggestions_enabled),
            workspace_session_id: Some(session.to_owned()),
            workspace_sessions: vec![],
            workspace_sessions_before: None,
            workspace_background_active_count: None,
            workspace_background_pending_count: None,
            application_revision: Some(state.application.revision),
            native_revision: Some(state.native.revision()),
            widget_revision: include_history.then_some(self.widgets.revision),
            secret_requests: if include_history && session == state.selected_session() {
                self.secret_reviews()
            } else {
                Vec::new()
            },
            widget_error: self
                .widgets
                .error
                .filter(|_| include_history)
                .map(str::to_owned),
            usage_revision: include_history.then_some(state.usage_revision.unwrap_or_default()),
            model_requests: state.model_requests_for(session),
            inbox_counts: Some(state.session_counts(session, &questions)),
            owner_id: lease.owner_id.clone(),
            home_id: lease.root_id.clone(),
            cursor: self.store.cursor(),
            service: ServiceMode::Foreground,
            read_only: false,
            observed_at_ms: now(),
            empty_worker_threads: agents
                .iter()
                .filter(|a| {
                    include_history
                        && state.empty_worker_thread(&state.chats[&a.target.conversation_id])
                })
                .map(|a| a.target.conversation_id.clone())
                .collect(),
            agents,
            side_chats,
            side_questions,
            questions,
            evidence: state
                .tree
                .evidence_rows()
                .filter(|e| e.target.as_ref().is_some_and(visible))
                .cloned()
                .collect(),
            providers,
            projects: state.projects.list(),
            groups: state.projects.groups(),
            session_pull_requests: vec![],
            session_pull_request_count: None,
            session_pull_request_revision: None,
        };
        self.project_preferences(&mut snapshot);
        if let Some(page) = history {
            page.install(&mut snapshot);
            self.describe_session_pulls(&mut snapshot);
            self.suggestions.project(state, &mut snapshot);
            self.project_suggestion_reads(&mut snapshot);
        }
        // Keep full transcripts on disk. Clip only older conversation history
        // from a large projection so a verbose peer cannot hide controls.
        while let Ok(bytes) = serde_json::to_vec(&snapshot) {
            if let Some(room) = (MAX_FRAME_BYTES - 4096).checked_sub(bytes.len()) {
                // Fill only spare capacity. Extra PRs have a separate read path.
                if snapshot.session_pull_request_count.is_some() {
                    self.fill_session_pulls(&mut snapshot, room);
                }
                break;
            }
            if snapshot
                .agents
                .iter()
                .chain(&snapshot.side_chats)
                .any(|a| !a.work_log.is_empty())
            {
                for agent in snapshot.agents.iter_mut().chain(&mut snapshot.side_chats) {
                    agent.work_log.clear();
                }
                continue;
            }
            // Optional guidance cannot displace transcript rows or controls.
            if snapshot
                .agents
                .iter()
                .chain(&snapshot.side_chats)
                .any(|a| a.prompt_suggestion.is_some())
            {
                for agent in snapshot.agents.iter_mut().chain(&mut snapshot.side_chats) {
                    agent.prompt_suggestion = None;
                }
                continue;
            }
            if snapshot.shrink_session_page(bytes.len() - (MAX_FRAME_BYTES - 4096)) {
                continue;
            }
            // A busy peer must not erase a just-released user row from an
            // otherwise empty chat. Drop those rows only as a last resort.
            let keep_inputs = snapshot
                .agents
                .iter()
                .chain(&snapshot.side_chats)
                .any(|agent| {
                    agent.messages.len() > 1
                        || agent.messages.first().is_some_and(|m| m.role != "user")
                });
            let mut changed = false;
            for agent in snapshot.agents.iter_mut().chain(&mut snapshot.side_chats) {
                if keep_inputs && matches!(&agent.messages[..], [row] if row.role == "user") {
                    continue;
                }
                let n = agent.messages.len().div_ceil(2);
                changed |= n > 0;
                agent.history_truncated |= n > 0;
                for row in agent.messages.drain(..n) {
                    if row.role == "user" {
                        agent.chat_references.remove(&row.id);
                        agent.sent_file_previews.remove(&row.id);
                    }
                }
            }
            if !changed {
                break;
            }
        }
        snapshot
    }

    // A Stop can be part of a team pause. Keep review for outstanding
    // children, answers, effects, or an unverified provider session.
    fn can_resume_chat(&self, state: &State, chat: &Chat) -> bool {
        let target = &chat.agent.target;
        chat.queue.can_resume_chat()
            && target.is_main()
            && target.session_id.is_some()
            && chat.pending_handoff.is_none()
            && !chat.agent.needs_session_recovery
            && !state
                .upgrades
                .session_unavailable(&chat.agent.provider, target)
            && state.upgrades.blocked(&chat.agent.provider).is_none()
            && !state.setup_pending(&chat.agent.provider, true)
            && state.tree.state(target) == Ok("idle")
            && chat.launch_account(state).is_ok()
            && self.lifecycle_ready(state, target).is_ok()
            && state.tree.quiescent(target).is_ok()
            && !chat.agent.messages.iter().any(|m| {
                matches!(
                    m.status.as_str(),
                    "steer_pending" | "steer_submitted" | "steer_unconfirmed"
                )
            })
    }

    fn handle(&mut self, req: &Request) -> Result<Reply, Fault> {
        let previous = self.store.cursor();
        // Reuse all ordinary resume checks, retaining the stricter wire
        // intent for receipt replay and the final atomic queue check.
        let result = if let Command::ResumeChat { target, account } = &req.command {
            let resume = Request {
                command: Command::Resume {
                    target: target.clone(),
                    account: Some(account.clone()),
                },
                ..req.clone()
            };
            self.handle_approved(&resume, req, None)
        } else {
            self.handle_approved(req, req, None)
        };
        if previous != self.store.cursor() {
            self.prune_suggestions();
            self.widgets.reconcile(self.store.state());
            self.reconcile_secrets()?;
        }
        result
    }

    // A confirmed proposal and its effect share a request identity and one
    // store transaction. Retry the user's confirmation, never the effect.
    fn handle_approved(
        &mut self,
        req: &Request,
        original: &Request,
        approved: Option<application::Configuration>,
    ) -> Result<Reply, Fault> {
        if approved.is_some() {
            let confirmed = matches!(&original.command,
                Command::Settings { action: SettingsAction::Application { request }, .. }
                    if matches!(request.as_ref(), crate::application::Request::Decide { allow: true, .. }));
            // The main Inbox can confirm an action for a child. The proposal
            // binds the child target, which is checked again before dispatch.
            let child_action = original.command.target().is_some_and(|t| {
                t.is_main()
                    && req
                        .command
                        .target()
                        .is_some_and(|subject| self.store.state().same_session(t, subject))
            }) && matches!(
                req.command,
                Command::SetPreferences { .. }
                    | Command::Open { .. }
                    | Command::HideFromGraph { .. }
                    | Command::RestoreToGraph { .. }
                    | Command::Complete { .. }
                    | Command::Archive { .. }
                    | Command::Resume { .. }
                    | Command::Retire { .. }
                    | Command::Cleanup { .. }
                    | Command::Cancel { .. }
            );
            if !confirmed
                || req.id != original.id
                || (!child_action && req.command.target() != original.command.target())
                || matches!(
                    &req.command,
                    Command::PrivateHttpsExecute { .. }
                        | Command::Settings {
                            action: SettingsAction::SecretUse { .. }
                                | SettingsAction::Application { .. }
                                | SettingsAction::TrustWorkspace { .. }
                                | SettingsAction::Widgets { .. },
                            ..
                        }
                )
            {
                return Err(Fault(
                    "invalid_request",
                    "The proposed operation changed.".into(),
                ));
            }
            req.validate()?;
        }
        // Cleanup only drops ephemeral access. It must work even when
        // persistent storage becomes unavailable after a viewer attached.
        if self.connected && self.widgets.cleanup(&req.command) {
            if let Command::ReleaseWidgetViewer { viewer } = &req.command {
                self.release_secret_viewer(viewer.as_deref())?;
            }
            return Ok(Reply::Settings {
                id: req.id.clone(),
                value: serde_json::Value::Null,
            });
        }
        self.store.verify()?;
        let id = req.id.clone();
        if matches!(req.command, Command::Hello) {
            if !self.connected {
                self.local_servers = crate::library::mcp::LocalServers::start(&self.home);
            }
            self.connected = true;
        }
        if !self.connected {
            return Err(Fault("hello_required", "Connect first.".into()));
        }
        if matches!(req.command, Command::Health) {
            let lease = self.store.lease();
            return Ok(Reply::Settings {
                id,
                value: serde_json::json!({
                    "owner_id": lease.owner_id,
                    "home_id": lease.root_id,
                    "cursor": self.store.cursor(),
                }),
            });
        }
        let Some(target) = req.command.target() else {
            return Ok(Reply::Snapshot {
                id,
                snapshot: Box::new(self.snapshot()),
            });
        };
        let key = format!("app:{id}");
        // Private authorizations and their effects have no durable receipt.
        let private = matches!(
            req.command,
            Command::PrivateHttpsExecute { .. }
                | Command::Settings {
                    action: SettingsAction::SecretUse { .. },
                    ..
                }
        );
        if !private && let Some(prior) = self.store.lookup(&key, original)? {
            return self.recover_receipt(req, prior);
        }
        self.store.state().check(target)?;
        self.store.state().verify_session_inputs(&req.command)?;
        self.store
            .state()
            .check_side_command(target, &req.command)?;
        if !self
            .store
            .state()
            .in_selected_session(&target.conversation_id)
        {
            return Err(Fault(
                "stale_target",
                "Return to this session before continuing.".into(),
            ));
        }
        if private {
            if !target.is_main() || approved.is_some() {
                return Err(Fault(
                    "invalid_request",
                    "Use the main conversation.".into(),
                ));
            }
            req.validate()?;
            return match &req.command {
                Command::Settings {
                    action: SettingsAction::SecretUse { request, viewer },
                    ..
                } => self.review_secret(id, target, request, viewer.as_deref()),
                Command::PrivateHttpsExecute {
                    request, viewer, ..
                } => self.execute_private_https(req, target, request, viewer.as_deref()),
                _ => unreachable!(),
            };
        }
        if let Command::Settings {
            action: SettingsAction::Widgets { request, viewer },
            ..
        } = &req.command
        {
            if !target.is_main() {
                return Err(Fault(
                    "invalid_request",
                    "Use the main conversation.".into(),
                ));
            }
            // Keep widget data and ephemeral render leases out of the root
            // journal. Registry and document mutations use their own CAS.
            return Ok(self.widget_request(id, target, request, viewer.as_deref()));
        }
        if let Command::Settings {
            action: SettingsAction::UsageSummary { days },
            ..
        } = &req.command
        {
            if !target.is_main() {
                return Err(Fault(
                    "invalid_request",
                    "Use the main conversation.".into(),
                ));
            }
            // At most 30 days per provider. Never clone conversations, start
            // a provider, or run a profile scan to refresh this projection.
            let value = self.store.state().usage_summary(*days)?;
            return Ok(Reply::Settings { id, value });
        }
        if let Command::SearchChatReferences {
            draft,
            query,
            before,
            limit,
            ..
        } = &req.command
        {
            return self.search_chat_references(
                id,
                target,
                &query.0,
                before.as_deref(),
                *limit,
                *draft,
            );
        }
        if let Command::ReadWorkspaceSessions { before, .. } = &req.command {
            return self.read_sessions(id, target, before);
        }
        if matches!(
            req.command,
            Command::CreateWorkspaceSession { .. }
                | Command::PreviewWorkerThread { .. }
                | Command::CreateWorkerThread { .. }
                | Command::SelectWorkspaceSession { .. }
        ) {
            return self.navigate_session(req, target, &key);
        }
        if let Command::ReadSessionPullRequests {
            revision, offset, ..
        } = &req.command
        {
            return self.read_session_pulls(id, target, revision, *offset);
        }
        if let Command::InspectSend { request_id, .. } | Command::InspectEdit { request_id, .. } =
            &req.command
        {
            return self.inspect_submission(
                id,
                target,
                request_id,
                matches!(req.command, Command::InspectEdit { .. }),
            );
        }
        if let Command::Settings {
            action: SettingsAction::Application { request },
            ..
        } = &req.command
        {
            if !target.is_main() {
                return Err(Fault(
                    "invalid_request",
                    "Use the main conversation.".into(),
                ));
            }
            return self.application(req, target, request);
        }
        if matches!(req.command, Command::ReadPerformance { .. }) {
            if !target.is_main() {
                return Err(Fault(
                    "invalid_request",
                    "Use the main conversation.".into(),
                ));
            }
            return performance::read(id, target).ok_or_else(|| {
                Fault(
                    "metrics_unavailable",
                    "Runtime counters unavailable.".into(),
                )
            });
        }
        if let Some(reply) = self.event_command(req, target, &key)? {
            return Ok(reply);
        }
        if matches!(
            &req.command,
            Command::Connect { .. }
                | Command::ChooseModels { cancel: false, .. }
                | Command::ApprovePlan { approved: true, .. }
                | Command::SignOut { .. }
                | Command::VerifyAccount { .. }
                | Command::RefreshUsage { .. }
                | Command::AdoptProvider { .. }
                | Command::UpdateProviderCli { .. }
                | Command::SyncProvider { .. }
                | Command::Update { .. }
                | Command::SetPreferences { .. }
                | Command::SetModel { .. }
                | Command::Handoff { .. }
                | Command::Compact { .. }
                | Command::Resume { .. }
                | Command::ReplaceSession { .. }
        ) {
            self.recheck()?;
        }
        // Keep the original wire request as the durable receipt identity,
        // including when the owner chooses an existing recovery/probe path.
        let automatic = self.automatic_command(req)?;
        let req = automatic.as_deref().unwrap_or(req);
        if self.store.state().chats[&target.conversation_id]
            .awaiting_model
            .is_some()
            && !matches!(
                req.command,
                Command::Cancel { .. }
                    | Command::HideFromGraph { .. }
                    | Command::RestoreToGraph { .. }
                    | Command::ReadEvents { .. }
                    | Command::ReadEvidence { .. }
                    | Command::ReadChatImage { .. }
                    | Command::SaveChatImage { .. }
                    | Command::Open { .. }
            )
        {
            return Err(Fault(
                "blocked",
                "Choose a model in Inbox for this assignment.".into(),
            ));
        }
        if matches!(
            req.command,
            Command::Send { .. }
                | Command::StartSideChat { .. }
                | Command::Compact { .. }
                | Command::Handoff { .. }
                | Command::Resume { .. }
                | Command::Batch { .. }
                | Command::ChooseModels { cancel: false, .. }
        ) {
            self.refresh_plan()?;
        }
        let main = target.is_main();
        // Capture only the specific roots needed by background inspections.
        // Copying every transcript here also delays unrelated owner work.
        if approved.is_none() && inspection::background(&req.command, main) {
            return self.inspect(req, target);
        }
        let mut next = self.store.state().clone();
        if let Some(configuration) = approved {
            if next.application.revision.checked_add(1) != Some(configuration.revision) {
                return Err(Fault(
                    "conflict",
                    "The proposal changed. Review it again.".into(),
                ));
            }
            next.application = configuration;
        }
        self.validate_assignment_action(&next, &req.command)?;
        let mut compact = None;
        let mut control = None;
        let mut message = "Saved".to_owned();
        let mut setup = false;
        let mut quit = false;
        let cid = &target.conversation_id;
        match &req.command {
            Command::StartSideChat { text, .. } => {
                next.start_side_chat(self.store.lease(), &self.home, target, &id, text)?;
            }
            Command::Handoff { .. } => {
                (message, control) = self.handoff(&mut next, req)?;
            }
            Command::Compact { .. } => {
                self.lifecycle_ready(&next, target)?;
                next.reserve_compaction(target, &id)?;
                compact = Some(target.clone());
                message = "Context compaction requested.".into();
            }
            Command::Update { action, .. } if main => {
                let agents = next.inventory();
                match action {
                    UpdateAction::ConfirmHomebrew { .. } => {
                        self.require_update_drain()?;
                        let handoff = self.brew_handoff.as_ref().ok_or(
                            "Review the changed app and helper in Updates & recovery.".to_owned(),
                        )?;
                        message = next.upgrades.confirm_brew(handoff, action, &agents)?;
                    }
                    UpdateAction::Status => {
                        return Ok(Reply::Settings {
                            id,
                            value: next.upgrades.status(),
                        });
                    }
                    UpdateAction::Rollback {
                        component,
                        expected,
                    } => {
                        if self.runs.values().any(|r| r.provider == *component)
                            || !self.deferred.is_empty()
                        {
                            return Err("Drain setup and active sessions first.".to_owned().into());
                        }
                        next.operations
                            .insert(id.clone(), setup::Operation::default());
                        let accepted =
                            self.store
                                .accept(&key, original, next, "saved", "Rollback saved")?;
                        let mut state = self.store.state().clone();
                        self.store.verify()?;
                        let result =
                            state
                                .upgrades
                                .rollback(&self.registry, component, expected, &agents);
                        // Keep only the native binding for the installation
                        // that the registry verified and restored.
                        if result.is_ok()
                            && !state.providers.get(component).is_some_and(|account| {
                                account.cli_profile.is_some()
                                    && state
                                        .upgrades
                                        .prior_installation(component)
                                        .is_some_and(|prior| prior.sha256 == account.digest)
                            })
                        {
                            state.providers.remove(component);
                        }
                        let op = state.operations.get_mut(&id).unwrap();
                        op.completed = true;
                        op.failed = result.err();
                        self.store.commit(state)?;
                        self.recheck()?;
                        return self.recover_receipt(req, accepted);
                    }
                    UpdateAction::Recover {
                        component,
                        expected,
                        approve_codex_hooks,
                    } if next.upgrades.requires_resume(component) => {
                        return self.start_upgrade(
                            original,
                            next,
                            component,
                            expected,
                            *approve_codex_hooks,
                        );
                    }
                    _ => message = next.upgrades.apply(action, &agents)?,
                }
            }
            Command::InspectBatch {
                request_id,
                original_target,
                items,
                ..
            } if main => {
                if original_target.conversation_id != target.conversation_id {
                    return Err(Fault(
                        "stale_target",
                        "Batch belongs to another session.".into(),
                    ));
                }
                let original = Request {
                    v: VERSION,
                    id: request_id.clone(),
                    command: Command::Batch {
                        target: original_target.clone(),
                        items: items.clone(),
                    },
                };
                let prior = self
                    .store
                    .lookup(&format!("app:{request_id}"), &original)?
                    .ok_or_else(|| Fault("unconfirmed", "Batch receipt not found".into()))?;
                return Ok(receipt(id, prior));
            }
            Command::SetCommitIdentity {
                project_id,
                name,
                email,
                ..
            } if main => {
                next.projects.set_commit_identity(project_id, name, email)?;
            }
            Command::ReadEvidence { evidence_id, .. } => {
                return Ok(Reply::Artifact {
                    id,
                    evidence_id: evidence_id.clone(),
                    text: next.ledger.read(target, evidence_id)?,
                    truncated: false,
                });
            }
            Command::SaveChatImage { image_id, .. } => {
                next.save_image(&self.home, target, image_id)?;
                message = "Image saved to Artifacts.".into();
            }
            Command::AddAttachment { path, .. } => {
                self.check_registration(target, &id)?;
                next.attachments
                    .add(&self.home, target, &id, Path::new(path))?;
            }
            Command::RemoveAttachment { attachment_id, .. } => {
                next.attachments.remove(target, attachment_id)?
            }
            Command::AddProject { path, .. } if main => {
                next.projects.add(&self.home, Path::new(path))?;
            }
            Command::SelectProject { project_id, .. } if main => {
                next.projects.select(project_id)?;
                let chat = next.chat(target)?;
                // Changing back cannot reinstate a previous turn's approvals,
                // including those still being prepared in the background.
                if chat.agent.project_id.as_ref() != Some(project_id)
                    && let Some(execution) = &mut chat.execution
                {
                    execution.library_revoked = true;
                    execution.library = None;
                    execution.listed.clear();
                }
                chat.agent.project_id = Some(project_id.clone());
            }
            Command::CreateGroup { .. }
            | Command::RenameGroup { .. }
            | Command::DeleteGroup { .. }
            | Command::SetGroupMember { .. }
                if main =>
            {
                next.projects.change_group(&req.command)?
            }
            Command::RenameProject { .. }
            | Command::ReviewProject { .. }
            | Command::LocateProject { .. }
                if main =>
            {
                message = next.projects.change_project(&self.home, &req.command)?
            }
            Command::ChooseModels {
                request_id,
                revision,
                choices,
                cancel,
                ..
            } => {
                next.choose_models(target, request_id, revision, choices, *cancel)?;
                next.check_space()?;
                message = if *cancel {
                    "Pending assignments cancelled."
                } else {
                    "Model choices saved."
                }
                .into();
            }
            Command::Batch { items, .. } if main => {
                next.batch(&self.home, target, &key, items)?;
            }
            Command::Answer {
                question_id, text, ..
            } if !question_id.starts_with("codex-input.") => {
                let answer = next.tree.answer(target, &key, question_id, text)?;
                next.route(target, answer)?;
            }
            Command::Answer { question_id, .. } | Command::Decide { question_id, .. } => {
                let chat = next.chat(target)?;
                if chat.queue.state() != "blocked" {
                    return Err("Permission is no longer live".to_owned().into());
                }
                if matches!(req.command, Command::Answer { .. })
                    && (chat.agent.provider != "codex"
                        || target.session_id.is_none()
                        || target.turn_id.is_none())
                {
                    return Err("The provider question is no longer live.".to_owned().into());
                }
                let q = chat
                    .permissions
                    .iter_mut()
                    .find(|q| q.id == *question_id && q.target == *target && q.status == "pending")
                    .ok_or("Permission is no longer pending".to_owned())?;
                q.status = "saved".into();
                control = Some(match &req.command {
                    Command::Answer { text, .. } => {
                        next.history.answer_prompt(target, question_id, text)?;
                        Control::AnswerPrompt {
                            id: question_id.clone(),
                            text: text.clone(),
                        }
                    }
                    Command::Decide { allow, .. } => {
                        if *allow && question_id.starts_with("codex-input.") {
                            return Err("Enter a response to this question.".to_owned().into());
                        }
                        next.history.decision(target, question_id, *allow)?;
                        Control::Decide {
                            id: question_id.clone(),
                            allow: *allow,
                        }
                    }
                    _ => unreachable!(),
                });
            }
            Command::HideFromGraph { .. }
            | Command::RestoreToGraph { .. }
            | Command::Complete { .. }
                if !main =>
            {
                message = self.assignment_action(&mut next, req)?;
            }
            Command::Cleanup { .. } if !main => message = next.cleanup(target)?,
            Command::Retire { .. } if !main => {
                message = self.retire(&mut next, target)?;
            }
            Command::Cancel { .. } if !main => {
                if next.tree.completion(target)?.is_some() {
                    next.tree.decline(target)?;
                    message =
                        "Assignment cancelled. The report stays in history without acceptance."
                            .into();
                } else {
                    control = next.cancel(target, &key)?.map(|_| Control::Interrupt);
                }
            }
            Command::Resume { .. }
                if matches!(next.tree.state(target)?, "cancelled" | "retired") =>
            {
                return Err("This assignment is closed.".to_owned().into());
            }
            Command::Quit { .. }
            | Command::QuitConfirmed { .. }
            | Command::QuitForUpdate { .. }
                if main =>
            {
                match req.command {
                    Command::QuitForUpdate { cursor, .. } => {
                        self.recheck()?;
                        self.require_drain(cursor, true)?;
                        next.brew_handoff =
                            next.upgrades.prepare_brew(&id, self.store.lease().epoch)?;
                    }
                    Command::QuitConfirmed { cursor, .. } => self.require_drain(cursor, false)?,
                    _ => {}
                }
                quit = true;
                next.pending_quits.insert(id.clone());
                next.fence()?;
            }
            Command::SetModel { .. } | Command::SetPreferences { .. } => {
                self.save_preferences(&mut next, target, &req.command)?;
                next.check_space()?;
            }
            Command::Reconcile { .. } => {
                message = self.reconcile(&mut next, req)?;
            }
            Command::EndSession { .. }
            | Command::ReplaceSession { .. }
            | Command::Transfer { .. } => {
                control = self.lifecycle(&mut next, req)?;
            }
            Command::Settings {
                action: SettingsAction::PersonalInstructions { auth_source },
                ..
            } if main => {
                return self.personal_read(target, *auth_source, id);
            }
            Command::Settings {
                action:
                    SettingsAction::SavePersonalInstructions {
                        auth_source,
                        expected,
                        text,
                    },
                ..
            } if main => {
                self.personal_save(&mut next, target, *auth_source, expected, &text.0)?;
                message = "Personal instructions saved.".into();
            }
            Command::Settings {
                action: SettingsAction::Permissions,
                ..
            } if main => {
                return Ok(Reply::Settings {
                    id,
                    value: serde_json::json!({"permission": next.default_permission}),
                });
            }
            Command::Settings {
                action:
                    SettingsAction::SavePermissions {
                        expected,
                        permission,
                    },
                ..
            } if main => {
                if Some(*expected) != next.default_permission {
                    return Err(Fault(
                        "conflict",
                        "The default permissions changed. Refresh settings.".into(),
                    ));
                }
                // Even a conversation with no turns has its own reviewed
                // scope. Only future sessions and delegations use the default.
                next.default_permission = Some(*permission);
            }
            Command::Settings {
                action: SettingsAction::Concurrency,
                ..
            } if main => {
                return Ok(Reply::Settings {
                    id,
                    value: next.concurrency_settings(),
                });
            }
            Command::Settings {
                action: SettingsAction::SetPromptSuggestions { enabled, expected },
                ..
            } => {
                if !main {
                    return Err(Fault(
                        "invalid_request",
                        "Use the main conversation.".into(),
                    ));
                }
                if next.prompt_suggestions_enabled != *expected {
                    return Err(Fault(
                        "conflict",
                        "Prompt suggestions changed. Refresh settings.".into(),
                    ));
                }
                next.prompt_suggestions_enabled = *enabled;
            }
            Command::Settings {
                action: SettingsAction::SaveConcurrency { expected, limit },
                ..
            } if main => {
                if *expected != next.tree.concurrency() {
                    return Err(Fault(
                        "conflict",
                        "Concurrent agents changed. Refresh settings.".into(),
                    ));
                }
                // This setting lives in the tree. Publish it with the app
                // receipt, then let normal scheduling recheck pending work.
                next.tree.set_concurrency(*limit)?;
            }
            Command::Settings {
                action:
                    SettingsAction::ReviewWorkspace {
                        provider,
                        conversation_id,
                    },
                ..
            } if main => {
                return Ok(Reply::Settings {
                    id,
                    value: self.review_workspace(provider, conversation_id)?,
                });
            }
            Command::Settings {
                action:
                    SettingsAction::TrustWorkspace {
                        provider,
                        conversation_id,
                        token,
                    },
                ..
            } if main => {
                self.trust_workspace(&mut next, provider, conversation_id, token)?;
                message = "Workspace approved.".into();
            }
            Command::Settings {
                action: SettingsAction::ProviderDiagnostics { provider },
                ..
            } if main => {
                return Ok(Reply::Settings {
                    id,
                    value: self.provider_diagnostics(provider)?,
                });
            }
            Command::Settings { action, .. } if main && action.is_read() => {
                return Err(Fault("invalid_request", "This action is read-only.".into()));
            }
            Command::ApprovePlan {
                provider,
                account,
                auth_source,
                approved,
                ..
            } if main => {
                self.set_plan_approval(&mut next, provider, account, *auth_source, *approved)?;
            }
            Command::Disconnect {
                provider, account, ..
            } if main => {
                self.disconnect(&mut next, provider, account)?;
            }
            Command::AdoptProvider { .. }
            | Command::SyncProvider { .. }
            | Command::UpdateProviderCli { .. }
            | Command::Connect { .. }
            | Command::SignOut { .. }
            | Command::VerifyAccount { .. }
            | Command::RefreshUsage { .. }
            | Command::CancelLogin { .. }
            | Command::Settings { .. }
                if main =>
            {
                self.stage_setup(&mut next, req)?;
                setup = true;
            }
            command => {
                if matches!(original.command, Command::ResumeChat { .. })
                    && !self.can_resume_chat(&next, &next.chats[cid])
                {
                    return Err(Fault(
                        "stale_target",
                        "The chat changed. Review the conversation before resuming.".into(),
                    ));
                }
                next.check_intake(cid, command)?;
                let mut chat_stop = false;
                match command {
                    Command::Resume { .. } => {
                        for message in next.chats[cid].queue.pending_messages() {
                            next.check_references(target, &message.id)?;
                        }
                    }
                    Command::Send {
                        text,
                        mode,
                        attachments,
                        ..
                    } => {
                        if *mode != BusyMode::Queue {
                            self.check_steer(&next, target, *mode)?;
                        }
                        next.pin_human(&self.home, target, text, attachments)?;
                        if *mode == BusyMode::InterruptAndFollowUp && !attachments.is_empty() {
                            // Validate the current recipient and content before
                            // cancelling. The new handoff repeats these checks.
                            let input = queue::Message {
                                id: id.clone(),
                                text: text.clone(),
                                attachments: attachments.clone(),
                            };
                            let files = next.turn_attachments(&self.home, target, &input)?;
                            if !self
                                .runs
                                .get(&target.execution_id)
                                .is_some_and(|run| run.execution.supports_follow_up(target, &files))
                            {
                                return Err(Fault("blocked", "This session cannot accept these attachments. The turn is still running.".into()));
                            }
                        }
                        match next.tree.state(target)? {
                            "completed" | "failed" => {
                                next.idle(target)?;
                                let new = next.tree.follow_up(target, &key, text)?;
                                let chat = next.chat(target)?;
                                chat.follow_up = Some((new.clone(), id.clone()));
                                chat.follow_up_references(&new);
                                chat.agent.target = new;
                            }
                            "retired" | "cancelled" => {
                                return Err("This assignment is closed.".to_owned().into());
                            }
                            _ => {}
                        }
                    }
                    Command::Edit {
                        text, attachments, ..
                    } => {
                        next.pin_human(&self.home, target, text, attachments)?;
                    }
                    Command::Stop { .. } => {
                        // A previous Stop, lost acknowledgement or terminal event can
                        // change eligibility without rotating the target. Reject
                        // a late app Stop before it pauses the replacement queue.
                        if let Some(turn) = &target.turn_id {
                            let chat = &next.chats[cid];
                            chat_stop = main
                                && matches!(original.command, Command::Stop { .. })
                                && chat.active_guidance_target()
                                && chat.execution.as_ref().is_some_and(|d| d.tools.is_empty());
                            if chat.agent.archived
                                || !matches!(chat.queue.state(), "busy" | "blocked")
                                || chat
                                    .queue
                                    .active()
                                    .and_then(|a| a.provider_turn_id.as_ref())
                                    != Some(turn)
                            {
                                return Err(Fault(
                                    "stale_target",
                                    "This turn can no longer be stopped. Check the conversation."
                                        .into(),
                                ));
                            }
                        }
                        next.timing.cancel(target);
                    }
                    _ => {}
                }
                let chat = next.chats.get_mut(cid).unwrap();
                let effect = chat.apply(&id, command)?;
                if chat_stop && matches!(effect, Some(QueueEffect::Interrupt { .. })) {
                    chat.queue.mark_chat_stop();
                }
                next.stage_references(cid, &id, command)?;
                control = match effect {
                    None => None,
                    Some(QueueEffect::Interrupt { .. }) => Some(Control::Interrupt),
                    Some(QueueEffect::Steer { mut message, .. }) => {
                        let attachments = next.turn_attachments(&self.home, target, &message)?;
                        let chat = next.chat(target)?;
                        let row = chat.submission_row(&message, "steer_pending", Some(now()));
                        chat.agent.messages.push(row);
                        next.attach_references(cid, &mut message);
                        Some(Control::Steer {
                            id: message.id,
                            text: message.text,
                            attachments,
                        })
                    }
                    Some(QueueEffect::Start { .. }) => {
                        return Err("Unexpected queue release".to_owned().into());
                    }
                };
            }
        }
        if matches!(
            req.command,
            Command::StartSideChat { .. }
                | Command::Send { .. }
                | Command::Batch { .. }
                | Command::Edit { .. }
        ) {
            next.check_space()?;
        }
        let collect = match req.command {
            Command::Send { .. } | Command::Edit { .. } => {
                next.attachments.discard_registrations(target, &id)?
            }
            Command::RemoveAttachment { .. } => true,
            _ => false,
        };
        let receipt = self.store.accept(&key, original, next, "saved", &message).map_err(|e| {
            if matches!(req.command, Command::Settings { action: SettingsAction::SavePersonalInstructions { .. }, .. }) {
                Fault("unconfirmed", "The file may have changed. Reload before editing and check the account connection.".into())
            } else { e.into() }
        })?;
        if matches!(req.command, Command::Send { .. } | Command::Handoff { .. }) {
            self.clear_suggestion(target);
        }
        if let Command::Disconnect { provider, .. } = &req.command {
            self.diagnostics.remove(provider);
            self.previews.remove(provider);
            self.signed_out.remove(provider);
            self.last_failure.remove(provider);
        }
        if collect {
            let _ = self.store.state().attachments.collect(&self.home);
        }
        self.quitting = quit;
        self.cancel_bridges();
        self.schedule = !quit;
        if let Some(target) = compact {
            self.launch_compaction(target)?;
        }
        if let Some(control) = control {
            self.submit(target, control)?;
        }
        if setup {
            self.begin_setup(req)?;
            if matches!(
                req.command,
                Command::AdoptProvider { .. }
                    | Command::UpdateProviderCli { .. }
                    | Command::SyncProvider { .. }
                    | Command::CancelLogin { .. }
                    | Command::SignOut { .. }
                    | Command::VerifyAccount { .. }
                    | Command::RefreshUsage { .. }
                    | Command::Settings {
                        action: SettingsAction::ImportLegacy { .. }
                            | SettingsAction::RollbackLegacy { .. },
                        ..
                    }
            ) && self
                .store
                .state()
                .operations
                .get(&id)
                .is_some_and(|op| !op.completed)
            {
                // A rejected launch can finish synchronously. Defer only
                // pending operations so the client gets exactly one reply.
                self.deferred.insert(id.clone(), original.clone());
            }
        }
        self.recover_receipt(req, receipt)
    }
}

fn receipt(id: String, receipt: Receipt) -> Reply {
    Reply::Receipt {
        id,
        attachment_id: None,
        submission_state: None,
        cursor: receipt.cursor,
        status: receipt.status,
        message: receipt.message,
    }
}

#[cfg(test)]
mod tests;
