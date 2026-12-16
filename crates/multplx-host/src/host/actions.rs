//! Provider-issued actions run under the assignment that owns the private
//! execution. The model can choose an action, never its own authority.
mod review;

use super::*;
use crate::{
    coordinator::evidence::Submission,
    tools::{self, Action},
};
use serde_json::{Value, json};

/// A successful report tool call saves a proposal. The assignment remains
/// open and cannot satisfy dependencies until its verified turn has ended.
#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Completion {
    id: String,
    text: String,
    evidence: String,
}

// A child may not have started yet. An empty question list at dispatch
// does not transfer a delegated clarification back to the caller.
fn delegated(targets: &[Target]) -> Value {
    json!({
        "tasks":targets.iter().map(|t|&t.task_id).collect::<Vec<_>>(),
        "clarifications":"If you assigned a child to ask an Inbox question, let that child ask once and handle the answer. Do not open a second question. Wait for its report."
    })
}

impl Chat {
    pub(super) fn no_execution_effects(&self) -> bool {
        self.queue.active().is_none()
            && self.execution.is_none()
            && self.agent.target.turn_id.is_none()
            && self.permissions.is_empty()
            && !self.has_pending_effects()
    }

    pub(super) fn retain_cancelled_routes(&mut self) {
        for message in self.queue.take_unsent_routes(&self.routed) {
            self.agent.messages.push(Message {
                timestamp_ms: Some(now()),
                actual_model: None,
                id: message.id,
                role: "system".into(),
                text: message.text,
                status: "cancelled".into(),
                attachments: message.attachments,
            });
        }
    }
}

impl State {
    pub(super) fn settle_completion(
        &mut self,
        actor: &Target,
        report: Completion,
        completed: bool,
    ) -> Result<(), String> {
        if matches!(self.tree.state(actor)?, "cancelled" | "retired") {
            return Ok(());
        }
        // New input can arrive after the tool receipt. Leave the assignment
        // open so the queued turn can account for the changed scope.
        if !self.chats[&actor.conversation_id].queue.items().is_empty() {
            return Ok(());
        }
        let valid = completed
            && self
                .ledger
                .verify_report(&self.tree, &self.projects, actor, &report.evidence)
                .is_ok();
        let message = if valid {
            self.tree.report(
                actor,
                &report.id,
                "done",
                &report.text,
                Some(&report.evidence),
            )?
        } else {
            self.history
                .issue(actor, &report.id, events::Reporter::Host);
            self.tree.report(
                actor,
                &report.id,
                "blocked",
                "The turn ended without a verified result. Review the saved work before continuing.",
                None,
            )?
        };
        self.relay(actor, message)
    }

    pub(super) fn chat(&mut self, target: &Target) -> Result<&mut Chat, String> {
        self.chats
            .get_mut(&target.conversation_id)
            .filter(|c| c.agent.target == *target)
            .ok_or_else(|| "Assignment changed".into())
    }

    pub(super) fn idle(&self, target: &Target) -> Result<(), String> {
        let c = self
            .chats
            .get(&target.conversation_id)
            .filter(|c| c.agent.target == *target)
            .ok_or("Assignment changed")?;
        if c.queue.active().is_some()
            || !c.queue.items().is_empty()
            || self.timing.active(target)
            || c.execution.is_some()
            || !c.permissions.is_empty()
        {
            return Err("Finish outstanding work before changing this assignment.".into());
        }
        Ok(())
    }

    pub(super) fn cleanup(&self, target: &Target) -> Result<String, String> {
        self.idle(target)?;
        self.projects.cleanup(target)
    }

    pub(super) fn check_space(&self) -> Result<(), String> {
        let mut used = 0;
        for c in self.chats.values() {
            let mut agent = c.project(self);
            agent.messages.clear();
            used += serde_json::to_vec(&agent).map_err(|e| e.to_string())?.len();
        }
        if used > MAX_FRAME_BYTES * 2 / 3 {
            return Err(
                "Pending conversations are full. Keep this draft until the queue drains.".into(),
            );
        }
        Ok(())
    }

    pub(super) fn batch(
        &mut self,
        home: &Path,
        parent: &Target,
        id: &str,
        items: &[BatchItem],
    ) -> Result<Vec<Target>, String> {
        let source = self
            .chats
            .get(&parent.conversation_id)
            .filter(|c| c.agent.target == *parent)
            .ok_or("Parent assignment changed.")?;
        self.require_plan(&source.agent.provider)?;
        let parent_account = self.verified_account(&source.agent.provider);
        if source.account.is_some()
            && source.account.as_ref() != parent_account.map(|a| &a.identity)
        {
            return Err("The parent provider account changed. Reconnect before delegating.".into());
        }
        let mut items = items.to_owned();
        let defaults = items
            .iter()
            .any(|item| item.provider.is_empty() || item.model.is_empty())
            .then(|| settings::defaults(home))
            .transpose()?;
        let mut accounts = Vec::with_capacity(items.len());
        for item in &mut items {
            if let Some(defaults) = &defaults {
                let choice = settings::assignment(
                    defaults,
                    &item.role,
                    &item.provider,
                    &item.model,
                    &source.agent.provider,
                );
                item.provider = choice.provider;
                item.model = choice.model.unwrap_or_default();
            }
            // Bind independently of how the model was selected, including
            // explicit choices and saved role preferences.
            self.require_plan(&item.provider)?;
            let account = self.verified_account(&item.provider);
            if let Some(account) = account {
                account.check_usage()?;
            }
            if item.model.is_empty() {
                item.model = account
                    .ok_or("Connect the selected provider to use its default model.")?
                    .models
                    .first()
                    .filter(|model| !model.is_empty())
                    .ok_or("Choose a verified model for the selected provider.")?
                    .clone();
            }
            accounts.push(account.map(|a| a.identity.clone()));
        }
        // A fresh main conversation can launch its first batch from the UI.
        // Its eventual routed reports must stay with that same account.
        if source.account.is_none()
            && source.queue.items().is_empty()
            && let Some(account) = parent_account
        {
            let identity = account.identity.clone();
            self.chat(parent)?.account = Some(identity);
        }
        let targets = self.tree.batch(parent, id, &items, now())?;
        self.projects.bind_batch(home, &targets, &items)?;
        for ((target, item), account) in targets.iter().zip(items).zip(accounts) {
            let cid = &target.conversation_id;
            let agent = Agent {
                target: target.clone(),
                name: item.name,
                role: item.role,
                provider: item.provider,
                state: "idle".into(),
                queue: vec![],
                messages: vec![],
                reason: None,
                parent_id: Some(parent.conversation_id.clone()),
                project_id: item.project_id,
                requested_model: Some(item.model),
                actual_model: None,
                preferences: None,
                usage: None,
                paused: false,
                archived: false,
                history_truncated: false,
                has_pending_effects: None,
            };
            if self.chats.contains_key(cid) {
                return Err("Conversation already exists.".into());
            }
            self.chats.insert(
                cid.clone(),
                Chat {
                    agent,
                    queue: QueueState::new(cid),
                    execution: None,
                    permissions: vec![],
                    routed: Default::default(),
                    account,
                    exits: Default::default(),
                    recovery: vec![],
                },
            );
            self.route(
                target,
                queue::Message {
                    id: format!("brief-{cid}"),
                    text: item.text,
                    attachments: vec![],
                },
            )?;
        }
        // Both publication paths check the final projection immediately
        // before acceptance, including any scheduling changes after this batch.
        Ok(targets)
    }

    pub(super) fn route(&mut self, target: &Target, message: queue::Message) -> Result<(), String> {
        if matches!(
            self.tree.state(target)?,
            "completed" | "failed" | "retired" | "cancelled"
        ) {
            return Err("This assignment is closed. Retain the outcome for review.".into());
        }
        let id = format!("routed:{}", message.id);
        self.chat(target)?.routed.insert(message.id.clone());
        self.chat(target)?.queue.apply(
            &id,
            QueueCommand::Send {
                message,
                mode: BusyMode::Queue,
                expected_turn: target.turn_id.clone(),
            },
        )?;
        Ok(())
    }

    /// Both app and parent cancellations run on a staged state. Never strand
    /// a user draft on a closed assignment or turn an uncertain start into an
    /// unsent message. A live turn remains reserved until verified exit.
    pub(super) fn cancel(
        &mut self,
        target: &Target,
        id: &str,
    ) -> Result<Option<QueueEffect>, String> {
        let chat = self.chat(target)?;
        if !chat.permissions.is_empty() {
            return Err("Resolve the live permission before cancelling.".into());
        }
        let interruptible = chat.queue.state() == "busy"
            && target.turn_id.is_some()
            && chat
                .execution
                .as_ref()
                .is_some_and(|run| run.submitted && run.lost.is_none() && run.failure.is_none());
        if !interruptible && !chat.no_execution_effects() {
            return Err("Stop the turn and verify its exit or reconcile the previous execution before cancelling.".into());
        }
        chat.retain_cancelled_routes();
        if !chat.queue.items().is_empty() {
            return Err("Send or delete queued drafts before cancelling this assignment.".into());
        }
        self.tree.cancel(target)?;
        self.timing.cancel(target);
        self.chat(target)?
            .apply(
                id,
                &Command::Stop {
                    target: target.clone(),
                },
            )
            .map_err(|e| e.1)
    }

    fn relay(&mut self, actor: &Target, message: Option<queue::Message>) -> Result<(), String> {
        if let Some(message) = message {
            let parent = self
                .tree
                .parent(actor)?
                .ok_or("Parent route missing")?
                .clone();
            self.route(&parent, message)?;
        }
        Ok(())
    }

    fn perform(
        &mut self,
        home: &Path,
        actor: &Target,
        id: &str,
        action: Action,
    ) -> Result<Value, String> {
        if self.chats[&actor.conversation_id]
            .execution
            .as_ref()
            .is_some_and(|run| run.completion.is_some())
        {
            return Err("Completion is already saved. End this turn.".into());
        }
        // An agent cannot opt a human into a billed plan through another
        // recipient. Existing reports still route durably during disconnect,
        // with launch_account fencing dispatch until explicitly reauthorized.
        if let Action::Send { target, .. }
        | Action::Revise { target, .. }
        | Action::RepinReview { review: target, .. } = &action
        {
            let chat = self
                .chats
                .get(&target.conversation_id)
                .ok_or("Assignment changed")?;
            self.require_plan(&chat.agent.provider)?;
        }
        match action {
            Action::Cancel { target } => {
                self.cancel(&target, id)?;
            }
            Action::ReadEvidence {
                target,
                evidence_id,
            } => return Ok(json!({"artifact": self.ledger.read(&target,&evidence_id)?})),
            Action::Inspect(value) => return Ok(value),
            Action::Batch(items) => {
                let targets = self.batch(home, actor, id, &items)?;
                return Ok(delegated(&targets));
            }
            Action::ScheduleBatch { items, schedule } => {
                let targets = self.batch(home, actor, id, &items)?;
                for (target, plan) in targets.iter().zip(schedule) {
                    let mut dependencies: Vec<_> = plan
                        .prerequisites
                        .into_iter()
                        .map(|n| targets[n].clone())
                        .collect();
                    if let Some(source) = plan.review_source {
                        if self.tree.parent(&source)? != Some(actor)
                            || !self.tree.delivered(&source)?
                        {
                            return Err("Inspect and accept this direct implementation result before assigning a later review.".into());
                        }
                        self.ledger
                            .verify_completion(&self.tree, &self.projects, &source)?;
                        dependencies.push(source);
                    }
                    self.tree.schedule(target, plan.priority, &dependencies)?;
                }
                return Ok(delegated(&targets));
            }
            Action::Send { target, text } => self.route(
                &target,
                queue::Message {
                    id: id.into(),
                    text,
                    attachments: vec![],
                },
            )?,
            Action::RepinReview {
                review,
                implementation,
                expected_old_revision,
                evidence_id,
            } => {
                return self.repin_review(
                    actor,
                    &review,
                    &implementation,
                    expected_old_revision,
                    &evidence_id,
                );
            }
            Action::Revise { target, text } => {
                self.idle(&target)?;
                let new = self.tree.revise(actor, &target, id, &text)?;
                self.chat(&target)?.agent.target = new.clone();
                self.route(
                    &new,
                    queue::Message {
                        id: id.into(),
                        text,
                        attachments: vec![],
                    },
                )?;
            }
            Action::Cleanup { target } => return Ok(json!({"message":self.cleanup(&target)?})),
            Action::Deliver { target, text } => {
                self.ledger
                    .verify_completion(&self.tree, &self.projects, &target)?;
                self.tree.deliver(actor, &target, id, &text)?;
            }
            Action::Ask { text, choices } => {
                let q = self.tree.ask_with_choices(actor, id, &text, choices)?;
                return Ok(json!({"question_id":q.id,"status":q.status,"answer_route":"self"}));
            }
            Action::Reply {
                answer_message_id,
                text,
            } => self.tree.reply(actor, &answer_message_id, &text)?,
            Action::Report {
                status,
                text,
                evidence_id,
            } => {
                if status == "failed" {
                    self.timing.cancel(actor);
                }
                if status == "done" {
                    if !self.chats[&actor.conversation_id].queue.items().is_empty() {
                        return Err("New input is queued for a later turn. Finish handling the current input and end this turn for delivery. Ordinary messages need no mx_reply. Once all input is handled, verify the current assignment and record fresh evidence before reporting done.".into());
                    }
                    let evidence = evidence_id.ok_or("Evidence required")?;
                    self.ledger
                        .verify_report(&self.tree, &self.projects, actor, &evidence)?;
                    // Exercise the same owner gates now to give an actionable
                    // response, without publishing an early parent notice.
                    self.tree
                        .clone()
                        .report(actor, id, "done", &text, Some(&evidence))?;
                    let run = self
                        .chat(actor)?
                        .execution
                        .as_mut()
                        .ok_or("Missing active execution.")?;
                    run.completion = Some(Completion {
                        id: id.into(),
                        text,
                        evidence,
                    });
                    return Ok(
                        json!({"status":"saved","message":"End this turn now. Completion and parent delivery await verified settlement. If new input arrives before settlement, handle it in order and verify the result again before reporting done with fresh evidence."}),
                    );
                }
                let message =
                    self.tree
                        .report(actor, id, &status, &text, evidence_id.as_deref())?;
                if matches!(status.as_str(), "blocked" | "failed") {
                    self.history.issue(actor, id, events::Reporter::Agent);
                }
                self.relay(actor, message)?;
            }
            Action::Wait {
                trigger,
                deadline_ms,
            } => return Ok(json!({"ready": self.tree.wait(actor,id,&trigger,deadline_ms)?})),
            Action::StartHold => {
                if self.tree.state(actor)? != "idle" {
                    return Err("Assignment no longer open.".into());
                }
                self.timing
                    .arm(actor, self.tree.item(actor)?.ok_or("No assignment")?, id)?;
                return Ok(
                    json!({"message":"Runtime timer armed. End this turn now. The service reports completion."}),
                );
            }
            Action::Record {
                summary,
                artifact,
                commit,
                checks,
                limitations,
            } => {
                let evidence = self.ledger.record(
                    &self.tree,
                    &self.projects,
                    actor,
                    id,
                    Submission {
                        summary,
                        artifact,
                        commit,
                        checks,
                        limitations,
                    },
                )?;
                let result = json!({"evidence_id":evidence.id});
                self.tree.record(actor, evidence)?;
                return Ok(result);
            }
        }
        Ok(json!({"status":"saved"}))
    }

    fn complete_hold(&mut self, cid: &str) -> Result<(), String> {
        let actor = self
            .chats
            .get(cid)
            .ok_or("Unknown timer owner")?
            .agent
            .target
            .clone();
        let done = self.timing.complete(&actor)?;
        let message = if done.interrupted {
            self.history.issue(&actor, &done.id, events::Reporter::Host);
            self.tree
                .report(&actor, &done.id, "failed", &done.summary, None)?
        } else {
            let evidence = self.ledger.record_hold(
                &self.tree,
                &self.projects,
                &actor,
                &done.id,
                &done.summary,
                &done.artifact,
            )?;
            let eid = evidence.id.clone();
            self.tree.record(&actor, evidence)?;
            self.tree
                .finish_hold(&actor, &done.id, &done.summary, &eid)?
        };
        if let Some(message) = message {
            let parent = self.tree.parent(&actor)?.ok_or("Missing parent")?.clone();
            self.route(&parent, message)?;
            self.timing.parent_received(&actor, &done.id, &parent);
        }
        Ok(())
    }
}

impl Host {
    pub(super) fn call(
        &mut self,
        actor: &Target,
        call: &str,
        name: &str,
        args: Value,
    ) -> Result<Value, Fault> {
        self.store.verify()?;
        self.store.state().check(actor)?;
        if self.quitting
            || actor.turn_id.is_none()
            || self.store.state().chats[&actor.conversation_id]
                .queue
                .state()
                != "busy"
        {
            return Err("This execution no longer accepts actions."
                .to_owned()
                .into());
        }
        let id = tools::request_id(actor, call);
        let key = format!("tool:{id}");
        let intent = (name, &args);
        if let Some(saved) = self.store.lookup(&key, &intent)? {
            return serde_json::from_str(&saved.message)
                .map_err(|_| Fault("storage", "Invalid saved result".into()));
        }
        let mut snapshot = self.snapshot();
        for provider in &mut snapshot.providers {
            provider.login_url = None;
            provider.account = None;
            provider.account_display = None;
            provider.usage = None;
        }
        let mut invocation = tools::dispatch_with_repair(
            &snapshot,
            actor,
            call,
            name,
            args.clone(),
            |binding, text| {
                self.store
                    .state()
                    .resolve_review_repair(actor, &snapshot, binding, text)
            },
        )?;
        if let Action::Inspect(view) = &mut invocation.action {
            self.store
                .state()
                .add_review_repairs(actor, &snapshot, view)?;
            self.store
                .state()
                .add_recent_outcomes(actor, &snapshot, view)?;
        }
        if matches!(
            &invocation.action,
            Action::Batch(_)
                | Action::ScheduleBatch { .. }
                | Action::Send { .. }
                | Action::Revise { .. }
                | Action::RepinReview { .. }
        ) {
            self.refresh_plan()?;
        }
        let mut state = self.store.state().clone();
        let cancel = match &invocation.action {
            Action::Cancel { target } if target.turn_id.is_some() => Some(target.clone()),
            _ => None,
        };
        if actor.conversation_id != MAIN {
            state.tree.startup(
                actor,
                &format!("ack-{}", actor.execution_id),
                "acknowledged",
                "Authenticated action received",
            )?;
        }
        let value = state.perform(&self.home, actor, &invocation.id, invocation.action)?;
        state.check_space()?;
        self.store
            .accept(&key, &intent, state, "saved", &value.to_string())?;
        self.schedule = true;
        if let Some(child) = cancel {
            self.submit(&child, Control::Interrupt)?;
        }
        Ok(value)
    }

    pub(super) fn timers(&mut self) -> Result<(), Fault> {
        if self.last_tick.elapsed() < Duration::from_millis(250) {
            return Ok(());
        }
        self.last_tick = Instant::now();
        let mut state = self.store.state().clone();
        let changed = state.timing.tick();
        let due = state.tree.due(now());
        if changed || !due.is_empty() {
            for (actor, message) in due {
                state.route(&actor, message)?;
            }
            self.store.commit(state)?;
            self.schedule = true;
        }
        for cid in self.store.state().timing.pending() {
            let mut state = self.store.state().clone();
            if let Err(reason) = state.complete_hold(&cid) {
                self.diagnostics.insert(cid, reason);
                continue;
            }
            self.store.commit(state)?;
            self.schedule = true;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assignment() -> BatchItem {
        BatchItem {
            id: "child".into(),
            name: "Child".into(),
            role: "researcher".into(),
            provider: String::new(),
            model: String::new(),
            project_id: None,
            hold_seconds: 0,
            text: "Research the dates".into(),
        }
    }

    #[test]
    fn omitted_model_requires_a_verified_matching_account_and_uses_provider_default() {
        let dir = tempfile::tempdir().unwrap();
        let host = Host::open(&dir.path().join("Workspace")).unwrap();
        let mut state = host.store.state().clone();
        let parent = state.chats[MAIN].agent.target.clone();
        let item = assignment();
        assert!(
            state
                .batch(&host.home, &parent, "a", std::slice::from_ref(&item))
                .is_err()
        );
        state.providers.insert(
            "codex".into(),
            setup::Account {
                identity: "current".into(),
                digest: "build".into(),
                models: vec!["default-model".into(), "another-model".into()],
                ..Default::default()
            },
        );
        state.chat(&parent).unwrap().account = Some("other".into());
        assert!(
            state
                .batch(&host.home, &parent, "a", std::slice::from_ref(&item))
                .is_err()
        );
        assert_eq!(state.chats.len(), 1);
        let chat = state.chat(&parent).unwrap();
        chat.account = Some("current".into());
        chat.agent.requested_model = Some("another-model".into());
        let child = state
            .batch(&host.home, &parent, "a", &[item])
            .unwrap()
            .remove(0);
        let chat = &state.chats[&child.conversation_id];
        assert_eq!(chat.account.as_deref(), Some("current"));
        assert_eq!(chat.agent.requested_model.as_deref(), Some("default-model"));
        assert_eq!(chat.agent.provider, "codex");
    }

    #[test]
    fn saved_done_cannot_be_delivered_early_or_survive_a_failed_turn() {
        let dir = tempfile::tempdir().unwrap();
        let host = Host::open(&dir.path().join("Workspace")).unwrap();
        let mut state = host.store.state().clone();
        let parent = state.chats[MAIN].agent.target.clone();
        let item = BatchItem {
            provider: "codex".into(),
            model: "fixture".into(),
            ..assignment()
        };
        let mut child = state
            .batch(&host.home, &parent, "a", &[item])
            .unwrap()
            .remove(0);
        assert!(state.tree.admit(&child, now()).unwrap());
        let chat = state.chat(&child).unwrap();
        let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
            panic!()
        };
        chat.queue
            .observe(
                &turn_id,
                TurnEvent::Started {
                    provider_turn_id: "turn-1".into(),
                },
            )
            .unwrap();
        child.turn_id = Some("turn-1".into());
        child.session_id = Some("session-1".into());
        chat.agent.target = child.clone();
        chat.execution = Some(provider::Dispatch::default());
        state.tree.update_target(&child).unwrap();
        let receipt = state
            .perform(
                &host.home,
                &child,
                "report",
                Action::Record {
                    summary: "Results".into(),
                    artifact: Some("The dates.".into()),
                    commit: None,
                    checks: vec![],
                    limitations: String::new(),
                },
            )
            .unwrap();
        let done = Action::Report {
            status: "done".into(),
            text: "Complete".into(),
            evidence_id: Some(receipt["evidence_id"].as_str().unwrap().into()),
        };
        assert_eq!(
            state.perform(&host.home, &child, "done", done).unwrap()["status"],
            "saved"
        );
        assert!(
            state
                .perform(
                    &host.home,
                    &child,
                    "again",
                    Action::Ask {
                        text: "Another?".into(),
                        choices: vec![]
                    }
                )
                .is_err()
        );
        assert!(state.chats[MAIN].queue.items().is_empty());
        assert_eq!(state.tree.completion(&child).unwrap(), None);
        assert!(
            state
                .perform(
                    &host.home,
                    &parent,
                    "too-soon",
                    Action::Deliver {
                        target: child.clone(),
                        text: "Accept".into()
                    }
                )
                .is_err()
        );
        let mut restored: State =
            serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
        let pending = restored
            .chat(&child)
            .unwrap()
            .execution
            .as_mut()
            .unwrap()
            .completion
            .take()
            .unwrap();
        let mut cancelled = restored.clone();
        cancelled.tree.cancel(&child).unwrap();
        cancelled
            .settle_completion(&child, pending.clone(), true)
            .unwrap();
        assert_eq!(cancelled.tree.state(&child).unwrap(), "cancelled");
        assert!(cancelled.chats[MAIN].queue.items().is_empty());
        let mut changed = restored.clone();
        changed
            .route(
                &child,
                queue::Message {
                    id: "new".into(),
                    text: "More scope".into(),
                    attachments: vec![],
                },
            )
            .unwrap();
        changed
            .settle_completion(&child, pending.clone(), true)
            .unwrap();
        assert_eq!(changed.tree.completion(&child).unwrap(), None);
        assert!(changed.chats[MAIN].queue.items().is_empty());
        restored.settle_completion(&child, pending, false).unwrap();
        assert_eq!(restored.tree.completion(&child).unwrap(), None);
        assert!(
            restored.chats[MAIN].queue.items()[0]
                .text
                .contains("blocked")
        );
    }
}

#[cfg(test)]
#[path = "actions/tests.rs"]
mod dispatch_tests;
