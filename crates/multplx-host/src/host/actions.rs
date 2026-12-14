//! Provider-issued actions run under the assignment that owns the private
//! execution. The model can choose an action, never its own authority.
use super::*;
use crate::{
    coordinator::evidence::Submission,
    tools::{self, Action},
};
use serde_json::{Value, json};

impl State {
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
        let mut items = items.to_owned();
        for item in &mut items {
            if item.provider.is_empty() || item.model.is_empty() {
                let defaults = settings::selection(home, &item.role, &item.provider)?;
                item.provider = defaults.provider;
                if item.model.is_empty() {
                    item.model = defaults.model.ok_or("Choose a supported model first.")?;
                }
            }
        }
        let targets = self.tree.batch(parent, id, &items, now())?;
        for (target, item) in targets.iter().zip(items) {
            self.projects.bind(home, target, &item)?;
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
                usage: None,
                paused: false,
                archived: false,
                history_truncated: false,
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
                    account: None,
                    exits: Default::default(),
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
        self.check_space()?;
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
        match action {
            Action::Cancel { target } => {
                self.tree.cancel(&target)?;
                self.timing.cancel(&target);
                self.chat(&target)?
                    .apply(
                        id,
                        &Command::Stop {
                            target: target.clone(),
                        },
                    )
                    .map_err(|e| e.1)?;
            }
            Action::ReadEvidence {
                target,
                evidence_id,
            } => return Ok(json!({"artifact": self.ledger.read(&target,&evidence_id)?})),
            Action::Inspect(value) => return Ok(value),
            Action::Batch(items) => {
                let targets = self.batch(home, actor, id, &items)?;
                return Ok(json!({"tasks":targets.iter().map(|t|&t.task_id).collect::<Vec<_>>()}));
            }
            Action::ScheduleBatch { items, schedule } => {
                let targets = self.batch(home, actor, id, &items)?;
                for (target, plan) in targets.iter().zip(schedule) {
                    let dependencies: Vec<_> = plan
                        .prerequisites
                        .into_iter()
                        .map(|n| targets[n].clone())
                        .collect();
                    self.tree.schedule(target, plan.priority, &dependencies)?;
                }
                return Ok(json!({"tasks":targets.iter().map(|t|&t.task_id).collect::<Vec<_>>()}));
            }
            Action::Send { target, text } => self.route(
                &target,
                queue::Message {
                    id: id.into(),
                    text,
                    attachments: vec![],
                },
            )?,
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
            Action::Ask { text } => {
                let q = self.tree.ask(actor, id, &text)?;
                return Ok(json!({"question_id":q.id,"status":q.status}));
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
                        return Err("Resolve pending messages before reporting done.".into());
                    }
                    self.ledger.verify_report(
                        &self.tree,
                        &self.projects,
                        actor,
                        evidence_id.as_deref().ok_or("Evidence required")?,
                    )?;
                }
                let message =
                    self.tree
                        .report(actor, id, &status, &text, evidence_id.as_deref())?;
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
        }
        let invocation = tools::dispatch(&snapshot, actor, call, name, args.clone())?;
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
