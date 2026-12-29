//! One durable turn queue per conversation. The host serializes transitions,
//! checks authority, commits state and the outer receipt, then executes each
//! returned effect once. An active ticket survives a crash, never as a request
//! to resend. Provider signals are observations, not task delivery evidence.

use std::collections::{BTreeMap, BTreeSet, VecDeque};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub use crate::protocol::BusyMode as Mode;
use crate::protocol::{QueueItem, Target};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Message {
    pub id: String,
    pub text: String,
    pub attachments: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueueCommand {
    Send {
        message: Message,
        mode: Mode,
        expected_turn: Option<String>,
    },
    Hold {
        item_id: String,
    },
    Edit {
        item_id: String,
        text: String,
        attachments: Vec<String>,
    },
    CancelEdit {
        item_id: String,
    },
    Delete {
        item_id: String,
    },
    Stop {
        turn_id: Option<String>,
    },
    Resume,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QueueEffect {
    Start {
        turn_id: String,
        message: Message,
    },
    /// Additional input on this ticket only. Never an entry for release().
    Steer {
        turn_id: String,
        provider_turn_id: String,
        message: Message,
    },
    Interrupt {
        turn_id: String,
        provider_turn_id: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    Completed,
    Interrupted,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnEvent {
    Started {
        provider_turn_id: String,
    },
    Blocked {
        reason: String,
    },
    Unblocked,
    PermissionDenied,
    Uncertain {
        reason: String,
    },
    Terminal {
        outcome: Outcome,
    },
    /// Exact turn ended, same session idle, no outstanding tool effects.
    Verified {
        provider_turn_id: String,
        outcome: Outcome,
    },
    /// Verified after explicitly resolving conflicting terminal observations.
    Reconciled {
        provider_turn_id: String,
        outcome: Outcome,
    },
    /// A requested Stop prevented submission, with no launch or a verified exit.
    StoppedBeforeSubmission,
    /// Authoritative proof the provider never received this submission.
    NotSubmitted {
        reason: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Pending {
    message: Message,
    mode: Mode,
    revision: u64,
    held: bool,
    // Never send an interruption follow-up into an unrelated session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    follow_up: Option<Box<Target>>,
    // Persisted replacement drafts from earlier versions retain their position.
    replaces: Option<String>,
}

impl Pending {
    fn unsent_route(&self, routed: &BTreeSet<String>, requests: &BTreeMap<String, String>) -> bool {
        !self.held
            && self.mode == Mode::Queue
            && self.replaces.is_none()
            && self.message.attachments.is_empty()
            && routed.contains(&self.message.id)
            && requests.contains_key(&format!("routed:{}", self.message.id))
    }

    fn token(&self) -> String {
        format!("{}@{}", self.message.id, self.revision)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActiveTurn {
    /// Local reservation, never substituted for a provider turn ID.
    pub turn_id: String,
    pub provider_turn_id: Option<String>,
    pub message: Message,
    mode: Mode,
    revision: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    follow_up: Option<Box<Target>>,
    stopping: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    permission_denied: bool,
    interrupt_issued: bool,
    owner_lost: bool,
    blocked: Option<String>,
    uncertain: Option<String>,
    terminal: Option<Outcome>,
    conflict: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Isolation {
    PreviousOwner,
    ExitedInterrupt,
    ExitedFailure,
    ExitedBeforeAck,
}

impl ActiveTurn {
    pub(crate) fn confirmed_stop(&self) -> bool {
        self.stopping
            && self.interrupt_issued
            && !self.permission_denied
            && self.uncontested_terminal(Outcome::Interrupted)
    }

    pub(crate) fn uncertain_without_outcome(&self) -> bool {
        self.uncertain.is_some()
            && !self.owner_lost
            && !self.permission_denied
            && !self.conflict
            && self.blocked.is_none()
            && self.terminal.is_none()
    }

    pub(crate) fn interrupted_without_outcome(&self) -> bool {
        self.stopping && self.interrupt_issued && self.uncertain_without_outcome()
    }

    pub(crate) fn failed_without_outcome(&self) -> bool {
        !self.stopping && !self.interrupt_issued && self.uncertain_without_outcome()
    }

    pub(crate) fn unacknowledged_exit(&self) -> bool {
        self.provider_turn_id.is_none()
            && !self.interrupt_issued
            && self.uncertain_without_outcome()
    }

    pub(crate) fn denied(&self) -> bool {
        !self.stopping && self.permission_denied && self.terminal == Some(Outcome::Interrupted)
    }

    pub(crate) fn completed_cleanly(&self) -> bool {
        !self.stopping && !self.permission_denied && self.uncontested_terminal(Outcome::Completed)
    }

    pub(crate) fn uncontested_terminal(&self, outcome: Outcome) -> bool {
        self.terminal == Some(outcome)
            && !self.owner_lost
            && !self.conflict
            && self.uncertain.is_none()
            && self.blocked.is_none()
    }

    fn interrupt(&mut self) -> Option<QueueEffect> {
        if !self.stopping
            || self.interrupt_issued
            || self.owner_lost
            || self.terminal.is_some()
            || self.uncertain.is_some()
        {
            return None;
        }
        let provider_turn_id = self.provider_turn_id.clone()?;
        self.interrupt_issued = true;
        Some(QueueEffect::Interrupt {
            turn_id: self.turn_id.clone(),
            provider_turn_id,
        })
    }

    fn bind(&mut self, id: String) -> Result<(), String> {
        if id.trim().is_empty() || self.provider_turn_id.as_ref().is_some_and(|old| old != &id) {
            return Err("Provider turn does not match this reservation".into());
        }
        self.provider_turn_id = Some(id);
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
enum ChatStop {
    Requested,
    Confirmed,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Pause {
    // Only a direct Stop followed by verified interruption can offer the
    // empty chat action. New work or a replacement pause invalidates it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    chat_stop: Option<ChatStop>,
    failed: bool,
    reason: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueueState {
    conversation_id: String,
    pending: VecDeque<Pending>,
    active: Option<ActiveTurn>,
    pause: Option<Pause>,
    serial: u64,
    // Dedupe also covers internal enqueue and control requests. The store
    // retains the original outer receipt, including the acceptance cursor.
    requests: BTreeMap<String, String>,
    message_ids: BTreeSet<String>,
    // Store only the request IDs of applied composer edits. The normal
    // request digest remains authoritative for exact replay.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    edit_ids: BTreeSet<String>,
}

impl QueueState {
    pub fn new(conversation_id: impl Into<String>) -> Self {
        Self {
            conversation_id: conversation_id.into(),
            pending: VecDeque::new(),
            active: None,
            pause: None,
            serial: 0,
            requests: BTreeMap::new(),
            message_ids: BTreeSet::new(),
            edit_ids: BTreeSet::new(),
        }
    }

    pub fn conversation_id(&self) -> &str {
        &self.conversation_id
    }
    pub fn active(&self) -> Option<&ActiveTurn> {
        self.active.as_ref()
    }
    pub(crate) fn pending_route(&self, routed: &BTreeSet<String>) -> bool {
        self.pending.iter().any(|p| routed.contains(&p.message.id))
    }

    /// Return only intact, never-reserved host routes. The assignment owner
    /// must additionally prove each one against its actual Inbox receipt.
    pub(crate) fn pending_notices(
        &self,
        routed: &BTreeSet<String>,
    ) -> Option<BTreeMap<&str, &Message>> {
        let mut notices = BTreeMap::new();
        for item in &self.pending {
            let id = item.message.id.as_str();
            if !routed.contains(id) && self.routed(id) == Some(true) {
                return None;
            }
            if routed.contains(id)
                && (item.revision != 1
                    || !item.unsent_route(routed, &self.requests)
                    || item.follow_up.is_some()
                    || !self.message_ids.contains(id)
                    || notices.insert(id, &item.message).is_some())
            {
                return None;
            }
        }
        Some(notices)
    }

    pub(crate) fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }

    pub(crate) fn mark_chat_stop(&mut self) {
        if let Some(pause) = &mut self.pause {
            pause.chat_stop = self.pending.is_empty().then_some(ChatStop::Requested);
        }
    }

    pub(crate) fn can_resume_chat(&self) -> bool {
        self.active.is_none()
            && self.pending.is_empty()
            && self
                .pause
                .as_ref()
                .is_some_and(|p| p.chat_stop == Some(ChatStop::Confirmed) && !p.failed)
    }

    pub fn paused(&self) -> bool {
        self.pause.is_some()
    }

    /// Pausing is orthogonal to the pending brief. A released ticket, even
    /// one later restored after non-submission, is no longer pristine.
    pub(crate) fn original_brief(&self, id: &str, text: &str) -> bool {
        self.serial == 0
            && self.active.is_none()
            && self.pending.len() == 1
            && self.pending.front().is_some_and(|p| {
                p.mode == Mode::Queue
                    && !p.held
                    && p.replaces.is_none()
                    && p.revision == 1
                    && p.message.id == id
                    && p.message.text == text
                    && p.message.attachments.is_empty()
            })
            && self.requests.contains_key(&format!("routed:{id}"))
    }

    pub(crate) fn bind_follow_up(&mut self, target: &Target) {
        let pending = self.pending.front_mut().expect("accepted follow-up");
        debug_assert_eq!(pending.mode, Mode::InterruptAndFollowUp);
        pending.follow_up = Some(Box::new(target.clone()));
    }

    pub(crate) fn check_follow_up(&self, target: &Target) -> Result<(), String> {
        if let Some(bound) = self.pending.front().and_then(|p| p.follow_up.as_ref())
            && (!crate::coordinator::same_assignment(bound, target)
                || bound.session_id.is_none()
                || bound.session_id != target.session_id)
        {
            return Err(
                "The original session changed. Edit or delete the saved follow-up before resuming."
                    .into(),
            );
        }
        Ok(())
    }

    pub(crate) fn hold_changed_follow_up(&mut self, target: &Target) -> bool {
        if let Err(reason) = self.check_follow_up(target) {
            self.pause(false, reason);
            return true;
        }
        false
    }

    pub fn ready(&self) -> bool {
        self.active.is_none() && !self.paused() && self.pending.front().is_some_and(|p| !p.held)
    }

    /// Projection only. Missing historical receipts do not establish that
    /// an item was submitted from a user's composer.
    pub(crate) fn routed(&self, id: &str) -> Option<bool> {
        if self.requests.contains_key(&format!("routed:{id}")) {
            Some(true)
        } else {
            self.requests
                .contains_key(&format!("command:{id}"))
                .then_some(false)
        }
    }

    /// Both indexes outlive removal. A command receipt alone might be for
    /// an edit or stop, while a message ID alone could be an internal route.
    pub(crate) fn accepted_send(&self, id: &str) -> bool {
        self.message_ids.contains(id) && self.routed(id) == Some(false)
    }

    pub(crate) fn accepted_edit(&self, id: &str) -> bool {
        self.edit_ids.contains(id) && self.requests.contains_key(&format!("command:{id}"))
    }

    pub(crate) fn outstanding(&self, id: &str) -> bool {
        self.active.as_ref().is_some_and(|a| a.message.id == id)
            || self.pending.iter().any(|p| p.message.id == id)
    }

    /// Preview only direct composer input. Avoid copying a background queue
    /// (including routed briefs and answers) for a session's history title.
    pub(crate) fn first_direct_message(&self) -> Option<&str> {
        self.active
            .iter()
            .map(|a| &a.message)
            .chain(self.pending.iter().map(|p| &p.message))
            .find(|message| self.routed(&message.id) == Some(false))
            .map(|message| message.text.as_str())
    }

    pub(crate) fn pending_messages(&self) -> impl Iterator<Item = &Message> {
        self.pending.iter().map(|item| &item.message)
    }

    /// Retained direct sends visible in the projected chat. Do not expose
    /// routed assignments, pending edits or the queue's request receipts.
    pub(crate) fn direct_pending(&self) -> impl Iterator<Item = &Message> {
        self.pending
            .iter()
            .map(|p| &p.message)
            .filter(|m| self.accepted_send(&m.id))
    }

    pub fn items(&self) -> Vec<QueueItem> {
        self.pending
            .iter()
            .map(|p| QueueItem {
                client_message_id: None,
                routed: None,
                id: p.token(),
                text: p.message.text.clone(),
                held: p.held,
                attachments: p.message.attachments.clone(),
            })
            .collect()
    }

    pub fn state(&self) -> &'static str {
        if let Some(a) = &self.active {
            if a.uncertain.is_some() || a.terminal.is_some() {
                "uncertain"
            } else if a.stopping {
                "stopping"
            } else if a.blocked.is_some() {
                "blocked"
            } else if a.provider_turn_id.is_none() {
                "starting"
            } else {
                "busy"
            }
        } else if let Some(p) = &self.pause {
            if p.failed { "failed" } else { "interrupted" }
        } else {
            "idle"
        }
    }

    pub fn reason(&self) -> Option<&str> {
        if let Some(a) = &self.active {
            a.uncertain
                .as_deref()
                .or_else(|| {
                    a.terminal
                        .map(|_| "Waiting for verified idle and safe tool state")
                })
                .or(a.blocked.as_deref())
        } else {
            self.pause.as_ref().map(|p| p.reason.as_str())
        }
    }

    pub(crate) fn hold_after_compaction(&mut self) {
        self.pause(
            false,
            "Compaction unconfirmed. Check this conversation before resuming.",
        );
    }

    /// Only the host can prove a typed quota rejection and process absence.
    /// Do not turn the submitted input back into a pending queue entry.
    pub(crate) fn close_quota_turn(&mut self) -> Result<(), String> {
        if !self
            .active
            .as_ref()
            .is_some_and(ActiveTurn::uncertain_without_outcome)
        {
            return Err("The quota failure no longer matches this turn.".into());
        }
        self.active = None;
        Ok(())
    }

    /// Automatic isolation is narrower than an explicit recovery. It can
    /// never unlock a paused queue, release pending work, or override Stop.
    pub(crate) fn close_failed_exit(&mut self) -> Result<ActiveTurn, String> {
        if self.paused()
            || self.has_pending()
            || !self
                .active
                .as_ref()
                .is_some_and(ActiveTurn::failed_without_outcome)
        {
            return Err("Review the previous turn before continuing.".into());
        }
        Ok(self.active.take().expect("checked active turn"))
    }

    /// The provider mailbox refused the interrupt. Keep the queue paused
    /// and the reservation intact until normal, verified settlement.
    pub(crate) fn refuse_interrupt(&mut self) {
        if let Some(active) = &mut self.active {
            active.stopping = false;
            active.interrupt_issued = false;
        }
    }

    pub(crate) fn saved_route(&self, id: &str) -> Option<&Message> {
        self.pending
            .iter()
            .find(|p| p.message.id == id && self.routed(id) == Some(true))
            .map(|p| &p.message)
    }

    /// Move exactly the consented, host-routed continuation to the front.
    /// It subsumes an unsent brief (also supplied at launch) or an earlier
    /// unsent continuation. Return superseded revisions and continuations
    /// for the transcript. Keep every other entry and edit token.
    pub(crate) fn prioritize_handoff(
        &mut self,
        input: &str,
        previous: Option<&str>,
        revised: Option<&str>,
        routed: &BTreeSet<String>,
        was_paused: bool,
    ) -> Result<(bool, Vec<Message>), String> {
        let Some(last) = self.pending.back() else {
            return Err("Missing handoff message.".into());
        };
        if self.active.is_some()
            || last.message.id != input
            || !last.unsent_route(routed, &self.requests)
        {
            return Err("The queue changed before handoff.".into());
        }
        let next = self.pending.pop_back().expect("checked continuation");
        let brief = format!("brief-{}", self.conversation_id);
        let mut history = Vec::new();
        self.pending.retain(|item| {
            if !item.unsent_route(routed, &self.requests) {
                return true;
            }
            let id = item.message.id.as_str();
            if Some(id) == previous || Some(id) == revised {
                history.push(item.message.clone());
                return false;
            }
            id != brief
        });
        let hold_saved = (was_paused && !self.pending.is_empty())
            || self
                .pending
                .iter()
                .any(|item| !item.unsent_route(routed, &self.requests));
        self.pending.push_front(next);
        self.pause = None;
        Ok((hold_saved, history))
    }

    pub(crate) fn hold_after_handoff(&mut self) {
        if self.has_pending() && !self.paused() {
            self.pause(
                false,
                "Review saved messages before resuming with the new model.",
            );
        }
    }

    fn pause(&mut self, failed: bool, reason: impl Into<String>) {
        self.pause = Some(Pause {
            chat_stop: None,
            failed,
            reason: reason.into(),
        });
    }

    /// The host has already verified exit. This path never sends an interrupt.
    pub(crate) fn end_session(&mut self) -> Result<(), String> {
        if self.active.is_some() || !self.pending.is_empty() {
            return Err("Drain this conversation before ending its session.".into());
        }
        self.pause(
            false,
            "Session ended. Resume to continue the saved conversation.",
        );
        Ok(())
    }

    pub(crate) fn hold_for_archive(&mut self) {
        if self.active.is_none() && !self.paused() && !self.pending.is_empty() {
            self.pause(false, "Review saved messages and resume when ready.");
        }
    }

    pub(crate) fn hold_for_account(&mut self) {
        if self.active.is_none() && !self.paused() && !self.pending.is_empty() {
            self.pause(false, "Review the provider account and resume saved work.");
        }
    }

    pub(crate) fn hold_for_upgrade(&mut self) {
        if self.active.is_none() && !self.pending.is_empty() && !self.paused() {
            self.pause(
                false,
                "Review the installation in Updates & recovery before resuming.",
            );
        }
    }

    pub(crate) fn replace_session(&mut self) -> Result<(), String> {
        if self.active.is_some() || (!self.pending.is_empty() && !self.paused()) {
            return Err("Pause outstanding messages before replacing the session.".into());
        }
        self.pause(
            false,
            "Session replaced. Review saved messages before resuming.",
        );
        Ok(())
    }

    /// Call once after loss of the previous writer. No admission, interrupt
    /// or retry follows from reconstructing a saved queue.
    pub fn recover(&mut self) {
        if let Some(a) = &mut self.active {
            a.owner_lost = true;
            a.uncertain
                .get_or_insert_with(|| "Check the previous turn before resuming".into());
        }
        if !self.paused() && (self.active.is_some() || !self.pending.is_empty()) {
            self.pause(false, "Queue paused after restart");
        }
    }

    /// Consume only untouched internal notices. Keep both dedupe indexes,
    /// even after removal. A released and restored ticket has revision > 1.
    pub(crate) fn retire_notices(&mut self, notices: &BTreeSet<String>, routed: &BTreeSet<String>) {
        if self.paused() || self.active.is_some() {
            return;
        }
        self.pending.retain(|p| {
            let id = &p.message.id;
            !(p.revision == 1
                && p.mode == Mode::Queue
                && !p.held
                && p.replaces.is_none()
                && p.message.attachments.is_empty()
                && notices.contains(id)
                && routed.contains(id)
                && self.message_ids.contains(id)
                && self.requests.contains_key(&format!("routed:{id}")))
        });
    }

    /// Retain both dedupe indexes when a pending host route is no longer
    /// addressed to this assignment. Never consume a draft or active turn.
    pub(crate) fn discard_first_route(
        &mut self,
        id: &str,
        routed: &BTreeSet<String>,
    ) -> Result<(), String> {
        if !self.ready()
            || !self
                .pending
                .front()
                .is_some_and(|p| p.message.id == id && p.unsent_route(routed, &self.requests))
        {
            return Err("Pending route changed.".into());
        }
        self.pending.pop_front();
        Ok(())
    }

    pub(crate) fn pending_count(&self) -> usize {
        self.pending.len()
    }

    pub(crate) fn only_unsent_routes(&self, routed: &BTreeSet<String>) -> bool {
        self.pending
            .iter()
            .all(|p| p.unsent_route(routed, &self.requests))
    }

    /// An assignment may close with an unsent brief, decision or notice.
    /// Move only proven internal queue entries into history. Neither the
    /// active ticket nor user drafts, edits and retry receipts are consumed.
    pub(crate) fn take_unsent_routes(&mut self, routed: &BTreeSet<String>) -> Vec<Message> {
        self.take_routes_matching(routed, |_| true)
    }

    pub(crate) fn take_routes_matching(
        &mut self,
        routed: &BTreeSet<String>,
        matches: impl Fn(&str) -> bool,
    ) -> Vec<Message> {
        let mut history = Vec::new();
        self.pending.retain(|p| {
            if p.unsent_route(routed, &self.requests) && matches(&p.message.id) {
                history.push(p.message.clone());
                false
            } else {
                true
            }
        });
        history
    }

    /// Called only after the host independently proves custody separation.
    /// Preserve a definitely unsent input, never replay an uncertain one.
    pub(crate) fn isolate(
        &mut self,
        isolation: Isolation,
        submitted: bool,
        routed: &BTreeSet<String>,
        cancelled: bool,
    ) -> Result<(ActiveTurn, Vec<Message>), String> {
        let active = self
            .active
            .as_ref()
            .filter(|a| match isolation {
                Isolation::PreviousOwner => a.owner_lost && a.uncertain.is_some(),
                Isolation::ExitedInterrupt => submitted && a.interrupted_without_outcome(),
                Isolation::ExitedFailure => submitted && a.failed_without_outcome(),
                Isolation::ExitedBeforeAck => submitted && a.unacknowledged_exit(),
            })
            .ok_or("The active turn no longer matches the recovery evidence.")?;
        if cancelled && !active.stopping {
            return Err("The cancelled assignment has no matching stop request.".into());
        }
        if !submitted {
            if active.provider_turn_id.is_some()
                || active.terminal.is_some()
                || active.blocked.is_some()
            {
                return Err("Submission evidence is contradictory.".into());
            }
            let index = usize::from(
                self.pending
                    .front()
                    .is_some_and(|p| p.replaces.as_ref() == Some(&active.turn_id)),
            );
            self.pending.insert(
                index,
                Pending {
                    message: active.message.clone(),
                    mode: active.mode,
                    follow_up: active.follow_up.clone(),
                    revision: advance(active.revision)?,
                    held: false,
                    replaces: None,
                },
            );
        }
        if cancelled {
            // Preserve draft tokens and edits. The host separately retains
            // proven unsent internal messages in the cancelled job's history.
            self.pause(false, "Cancelled assignment. Previous execution isolated.");
            return Ok((self.active.take().expect("checked active turn"), vec![]));
        }
        // Correlated replies belong to the old attempt. Keep a historical copy
        // instead of injecting instructions into a successor's first turn.
        let mut history = Vec::new();
        self.pending.retain_mut(|p| {
            p.replaces = None;
            if submitted && isolation == Isolation::PreviousOwner && routed.contains(&p.message.id)
            {
                history.push(p.message.clone());
                false
            } else {
                true
            }
        });
        self.pause(false, "Review any changes before resuming the queue.");
        Ok((self.active.take().expect("checked active turn"), history))
    }

    fn check_target(&self, id: &Option<String>) -> Result<(), String> {
        if self
            .active
            .as_ref()
            .and_then(|a| a.provider_turn_id.as_ref())
            != id.as_ref()
        {
            return Err("The selected turn changed. Reload this conversation".into());
        }
        Ok(())
    }

    fn position(&self, token: &str) -> Result<usize, String> {
        self.pending
            .iter()
            .position(|p| p.token() == token)
            .ok_or_else(|| "Message changed or already dispatched".into())
    }

    fn validate_message(&self, msg: &Message) -> Result<(), String> {
        if msg.id.trim().is_empty()
            || (msg.text.trim().is_empty() && msg.attachments.is_empty())
            || msg.attachments.iter().any(|a| a.trim().is_empty())
        {
            return Err("Missing message identity, content or attachment reference".into());
        }
        if serde_json::to_vec(msg).map_err(|e| e.to_string())?.len() > 64 * 1024 {
            return Err("Message exceeds 64 KiB".into());
        }
        let bytes = |m: &Message| {
            m.text.len() + m.id.len() + m.attachments.iter().map(String::len).sum::<usize>()
        };
        let others = self
            .pending
            .iter()
            .map(|p| &p.message)
            .chain(self.active.iter().map(|a| &a.message))
            .filter(|m| m.id != msg.id);
        if bytes(msg) + others.map(bytes).sum::<usize>() > 16 * 1024 * 1024 {
            return Err("Queue is full".into());
        }
        Ok(())
    }

    /// Identical retries return no new effect, even after the target changes.
    pub fn apply(
        &mut self,
        request_id: &str,
        command: QueueCommand,
    ) -> Result<Option<QueueEffect>, String> {
        if request_id.trim().is_empty() || self.conversation_id.trim().is_empty() {
            return Err("Missing request or conversation identity".into());
        }
        let intent =
            serde_json::to_vec(&(&self.conversation_id, &command)).map_err(|e| e.to_string())?;
        let digest = format!("{:x}", Sha256::digest(intent));
        if let Some(existing) = self.requests.get(request_id) {
            return if existing == &digest {
                Ok(None)
            } else {
                Err("Conflicting request ID".into())
            };
        }
        let edit = matches!(command, QueueCommand::Edit { .. });
        let effect = self.mutate(command)?;
        if edit && let Some(id) = request_id.strip_prefix("command:") {
            self.edit_ids.insert(id.into());
        }
        self.requests.insert(request_id.to_owned(), digest);
        Ok(effect)
    }

    fn mutate(&mut self, command: QueueCommand) -> Result<Option<QueueEffect>, String> {
        use QueueCommand::*;
        match command {
            Send {
                message,
                mode,
                expected_turn,
            } => {
                self.check_target(&expected_turn)?;
                if self.message_ids.contains(&message.id) {
                    return Err("Message ID already used".into());
                }
                if self.pending.len() + usize::from(self.active.is_some()) >= 4096 {
                    return Err("Queue is full".into());
                }
                self.validate_message(&message)?;
                if mode != Mode::Queue {
                    let Some(active) = self
                        .active
                        .as_ref()
                        .filter(|_| !self.paused() && self.state() == "busy")
                    else {
                        return Err(
                            "Steer needs a running turn. Review this draft before sending.".into(),
                        );
                    };
                    let provider_turn_id = expected_turn.ok_or("Missing provider turn")?;
                    self.message_ids.insert(message.id.clone());
                    if mode == Mode::InterruptAndFollowUp {
                        self.pending.push_front(Pending {
                            message,
                            mode,
                            revision: 1,
                            held: false,
                            follow_up: None,
                            replaces: Some(active.turn_id.clone()),
                        });
                        let active = self.active.as_mut().expect("busy turn");
                        active.stopping = true;
                        return Ok(active.interrupt());
                    }
                    return Ok(Some(QueueEffect::Steer {
                        turn_id: active.turn_id.clone(),
                        provider_turn_id,
                        message,
                    }));
                }
                self.message_ids.insert(message.id.clone());
                if let Some(pause) = &mut self.pause {
                    pause.chat_stop = None;
                }
                self.pending.push_back(Pending {
                    follow_up: None,
                    message,
                    mode,
                    revision: 1,
                    held: false,
                    replaces: None,
                });
            }
            Hold { item_id } => {
                let index = self.position(&item_id)?;
                if self.pending.iter().any(|p| p.held) {
                    return Err("Finish the current edit first".into());
                }
                let p = &mut self.pending[index];
                p.revision = advance(p.revision)?;
                p.held = true;
            }
            Edit {
                item_id,
                text,
                attachments,
            } => {
                let index = self.position(&item_id)?;
                let p = &self.pending[index];
                if !p.held {
                    return Err("Reserve the message before editing".into());
                }
                let message = Message {
                    id: p.message.id.clone(),
                    text,
                    attachments,
                };
                self.validate_message(&message)?;
                let p = &mut self.pending[index];
                p.revision = advance(p.revision)?;
                // Saving an edit on a recovered, paused conversation is a
                // fresh user instruction for that conversation. CancelEdit
                // never changes the original recipient.
                if self.active.is_none() && p.follow_up.is_some() {
                    p.follow_up = None;
                    p.replaces = None;
                    p.mode = Mode::Queue;
                }
                p.message = message;
                p.held = false;
            }
            CancelEdit { item_id } => {
                let index = self.position(&item_id)?;
                let p = &mut self.pending[index];
                if !p.held {
                    return Err("Message is not held for editing".into());
                }
                p.revision = advance(p.revision)?;
                p.held = false;
            }
            Delete { item_id } => {
                let index = self.position(&item_id)?;
                if self
                    .pending
                    .remove(index)
                    .is_some_and(|p| p.replaces.is_some())
                {
                    self.pause(false, "Replacement deleted. Resume to run queued messages");
                }
            }
            Stop { turn_id } => {
                self.check_target(&turn_id)?;
                self.pause(false, "Queue paused by Stop");
                if let Some(a) = &mut self.active {
                    a.stopping = true;
                    return Ok(a.interrupt());
                }
            }
            Resume => {
                if self.active.is_some() {
                    return Err("Verify the previous turn ended before resuming".into());
                }
                self.pause = None;
            }
        }
        Ok(None)
    }

    /// Only the admission owner calls this, after checking capacity, authority
    /// and provider readiness. Reserve exactly one ticket before any I/O.
    pub fn release(&mut self) -> Result<Option<QueueEffect>, String> {
        if !self.ready() {
            return Ok(None);
        }
        self.serial = advance(self.serial)?;
        let turn_id = format!("{}#{}", self.conversation_id, self.serial);
        let p = self
            .pending
            .pop_front()
            .expect("ready requires a pending item");
        self.active = Some(ActiveTurn {
            turn_id: turn_id.clone(),
            provider_turn_id: None,
            message: p.message.clone(),
            revision: p.revision,
            mode: p.mode,
            follow_up: p.follow_up,
            stopping: false,
            permission_denied: false,
            interrupt_issued: false,
            owner_lost: false,
            blocked: None,
            uncertain: None,
            terminal: None,
            conflict: false,
        });
        Ok(Some(QueueEffect::Start {
            turn_id,
            message: p.message,
        }))
    }

    /// The host validates session and execution before passing an observation
    /// with the original local ticket. A late frame cannot advance a successor.
    pub fn observe(
        &mut self,
        turn_id: &str,
        event: TurnEvent,
    ) -> Result<Option<QueueEffect>, String> {
        use TurnEvent::*;
        let a = self
            .active
            .as_mut()
            .filter(|a| a.turn_id == turn_id)
            .ok_or("Observation does not match the active ticket")?;
        let follow_up = self.pending.front().is_some_and(|p| {
            p.mode == Mode::InterruptAndFollowUp && p.replaces.as_deref() == Some(turn_id)
        });
        let reconciled = matches!(event, Reconciled { .. });
        match event {
            Started { provider_turn_id } => {
                // A first, late binding proves an uncertain start reached
                // this provider. It cannot settle a lost interrupt or grant
                // a new owner authority over the previous execution.
                let first = a.provider_turn_id.is_none();
                a.bind(provider_turn_id)?;
                if first && !a.owner_lost && a.terminal.is_none() {
                    a.uncertain = None;
                }
                return Ok(a.interrupt());
            }
            Blocked { reason } => a.blocked = Some(reason),
            Unblocked => a.blocked = None,
            PermissionDenied => a.permission_denied = true,
            Uncertain { reason } => {
                a.uncertain = Some(reason);
                if follow_up {
                    self.pause(
                        false,
                        "Cancellation unconfirmed. Review the saved follow-up before resuming.",
                    );
                }
            }
            Terminal { outcome } => {
                if a.terminal.is_some_and(|old| old != outcome) {
                    a.conflict = true;
                    a.uncertain = Some("Conflicting terminal observations".into());
                }
                a.terminal = Some(outcome);
            }
            Verified {
                provider_turn_id,
                outcome,
            }
            | Reconciled {
                provider_turn_id,
                outcome,
            } => {
                a.bind(provider_turn_id)?;
                if !reconciled && (a.conflict || a.terminal.is_some_and(|old| old != outcome)) {
                    a.uncertain = Some("Reconcile conflicting terminal observations".into());
                    a.conflict = true;
                    return Ok(None);
                }
                if a.blocked.is_some() {
                    a.terminal = Some(outcome);
                    return Ok(None);
                }
                let stopping = a.stopping;
                let denied = a.denied();
                let confirmed = outcome == Outcome::Interrupted && a.confirmed_stop();
                if let Some(pause) = &mut self.pause {
                    pause.chat_stop =
                        (confirmed && !reconciled && pause.chat_stop == Some(ChatStop::Requested))
                            .then_some(ChatStop::Confirmed);
                }
                self.active = None;
                if outcome == Outcome::Failed {
                    self.pause(true, "Turn failed. Check the result before resuming");
                } else if follow_up && !confirmed {
                    self.pause(
                        false,
                        "Cancellation unconfirmed. Review the saved follow-up before resuming.",
                    );
                } else if outcome == Outcome::Interrupted && !stopping {
                    self.pause(
                        false,
                        if denied {
                            "Command denied. Codex ended the turn without running it."
                        } else {
                            "Turn interrupted unexpectedly"
                        },
                    );
                }
            }
            StoppedBeforeSubmission | NotSubmitted { .. } => {
                if matches!(event, StoppedBeforeSubmission)
                    && (!a.stopping
                        || a.owner_lost
                        || a.uncertain.is_some()
                        || self.pause.is_none())
                {
                    return Err("No matching stop before submission".into());
                }
                if a.provider_turn_id.is_some() || a.terminal.is_some() || a.blocked.is_some() {
                    return Err("Cannot discard evidence of an existing turn".into());
                }
                let revision = advance(a.revision)?;
                let a = self.active.take().expect("active ticket checked above");
                let index = usize::from(
                    self.pending
                        .front()
                        .is_some_and(|p| p.replaces.as_deref() == Some(turn_id)),
                );
                self.pending.insert(
                    index,
                    Pending {
                        message: a.message,
                        mode: a.mode,
                        follow_up: a.follow_up,
                        revision,
                        held: false,
                        replaces: None,
                    },
                );
                if let NotSubmitted { reason } = event {
                    self.pause(true, reason);
                } else {
                    self.pause(
                        false,
                        "Stopped before sending. Review the queue before resuming.",
                    );
                }
            }
        }
        Ok(None)
    }
}

fn advance(n: u64) -> Result<u64, String> {
    n.checked_add(1)
        .ok_or_else(|| "Queue sequence exhausted".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn send(text: &str, attachments: Vec<String>) -> QueueCommand {
        QueueCommand::Send {
            message: Message {
                id: "one".into(),
                text: text.into(),
                attachments,
            },
            mode: Mode::Queue,
            expected_turn: None,
        }
    }

    #[test]
    fn resume_chat_needs_direct_verified_interruption_not_just_an_empty_pause() {
        let mut q = QueueState::new("main");
        q.apply("one", send("first", vec![])).unwrap();
        q.release().unwrap();
        let id = q.active().unwrap().turn_id.clone();
        let turn = "live".to_owned();
        q.observe(
            &id,
            TurnEvent::Started {
                provider_turn_id: turn.clone(),
            },
        )
        .unwrap();
        q.apply(
            "stop",
            QueueCommand::Stop {
                turn_id: Some(turn.clone()),
            },
        )
        .unwrap();
        for (direct, outcome, expected) in [
            (false, Outcome::Interrupted, false),
            (true, Outcome::Failed, false),
            (true, Outcome::Completed, false),
            (true, Outcome::Interrupted, true),
        ] {
            let mut copy = q.clone();
            if direct {
                copy.mark_chat_stop();
            }
            copy.observe(&id, TurnEvent::Terminal { outcome }).unwrap();
            assert!(!copy.can_resume_chat());
            copy.observe(
                &id,
                TurnEvent::Verified {
                    provider_turn_id: turn.clone(),
                    outcome,
                },
            )
            .unwrap();
            assert!(copy.paused() && copy.items().is_empty());
            assert_eq!(copy.can_resume_chat(), expected);
            copy.end_session().unwrap();
            assert!(!copy.can_resume_chat());
        }
        q.mark_chat_stop();
        q.observe(
            &id,
            TurnEvent::Uncertain {
                reason: "Lost acknowledgement".into(),
            },
        )
        .unwrap();
        q.close_quota_turn().unwrap();
        assert!(!q.can_resume_chat());
    }

    #[test]
    fn limits_and_invalid_edits_are_atomic() {
        let mut queue = QueueState::new("a");
        assert!(queue.apply("", QueueCommand::Resume).is_err());
        assert!(queue.apply("a", send("  ", vec![])).is_err());
        assert!(queue.apply("a", send("x", vec![String::new()])).is_err());
        assert!(queue.apply("a", send(&"x".repeat(65536), vec![])).is_err());
        assert_eq!(queue, QueueState::new("a"));
        queue.apply("a", send("", vec!["file".into()])).unwrap();
        let first = queue.clone();
        let item_id = queue.items()[0].id.clone();
        let edit = |item_id| QueueCommand::Edit {
            item_id,
            text: "".into(),
            attachments: vec![],
        };
        assert!(queue.apply("edit", edit(item_id.clone())).is_err());
        assert!(
            queue
                .apply(
                    "cancel",
                    QueueCommand::CancelEdit {
                        item_id: item_id.clone()
                    }
                )
                .is_err()
        );
        assert_eq!(queue, first);
        queue.apply("hold", QueueCommand::Hold { item_id }).unwrap();
        let held = queue.clone();
        assert!(
            queue
                .apply("edit", edit(queue.items()[0].id.clone()))
                .is_err()
        );
        assert_eq!(queue, held);
    }

    #[test]
    fn sequence_exhaustion_never_wraps_or_consumes_pending_message() {
        let mut queue = QueueState::new("a");
        queue.apply("a", send("a", vec![])).unwrap();
        queue.serial = u64::MAX;
        let saved = queue.clone();
        assert!(queue.release().is_err());
        assert_eq!(queue, saved);
    }

    #[test]
    fn answered_notice_requires_pristine_route_and_preserves_dedupe() {
        let ids = BTreeSet::from(["one".into()]);
        let mut q = QueueState::new("parent");
        q.apply("routed:one", send("completion", vec![])).unwrap();
        let unchanged = |mut copy: QueueState| {
            let saved = copy.clone();
            copy.retire_notices(&ids, &ids);
            assert_eq!(copy, saved);
        };
        q.retire_notices(&ids, &BTreeSet::new());
        assert_eq!(q.pending.len(), 1);
        let mut missing = q.clone();
        missing.requests.clear();
        unchanged(missing);
        let mut held = q.clone();
        held.apply(
            "hold",
            QueueCommand::Hold {
                item_id: "one@1".into(),
            },
        )
        .unwrap();
        unchanged(held);
        let mut stopped = q.clone();
        stopped
            .apply("stop", QueueCommand::Stop { turn_id: None })
            .unwrap();
        unchanged(stopped);
        let mut claimed = q.clone();
        let Some(QueueEffect::Start { turn_id, .. }) = claimed.release().unwrap() else {
            panic!()
        };
        unchanged(claimed.clone());
        claimed
            .observe(
                &turn_id,
                TurnEvent::NotSubmitted {
                    reason: "unavailable".into(),
                },
            )
            .unwrap();
        claimed.apply("resume", QueueCommand::Resume).unwrap();
        unchanged(claimed);
        q.retire_notices(&ids, &ids);
        assert!(q.pending.is_empty());
        q.apply("routed:one", send("completion", vec![])).unwrap();
        assert!(q.pending.is_empty());
        assert!(q.apply("new", send("completion", vec![])).is_err());
    }
}
