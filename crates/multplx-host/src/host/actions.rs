//! Provider-issued actions run under the assignment that owns the private
//! execution. The model can choose an action, never its own authority.
mod images;
mod review;
pub(super) use images::OutputDirectory;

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
fn delegated(state: &State, targets: &[Target]) -> Value {
    json!({
        "tasks":targets.iter().map(|t|&t.task_id).collect::<Vec<_>>(),
        "awaiting_model":targets.iter().filter(|t|state.chats[&t.conversation_id].awaiting_model.is_some()).map(|t|&t.task_id).collect::<Vec<_>>(),
        "assigned":targets.iter().filter(|t|state.chats[&t.conversation_id].awaiting_model.is_none()).map(|t| {
            let child = &state.chats[&t.conversation_id];
            let mut row = json!({"task":t.task_id, "provider":child.agent.provider, "model":child.agent.requested_model, "effort":child.assigned_effort.as_ref().and_then(|a| a.effort.as_ref())});
            if let Some(choice) = &child.assigned_effort && !choice.options.is_empty() {
                row["options"] = json!(choice.options);
            }
            row
        }).collect::<Vec<_>>(),
        "clarifications":"If you assigned a child to ask an Inbox question, let that child ask once and handle the answer. Do not open a second question. Wait for its report."
    })
}

enum BatchSource<'a> {
    User,
    Agent(&'a [tools::Schedule]),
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
                images: vec![],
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
        self.check_activity(target, false)
    }

    pub(super) fn check_activity(
        &self,
        target: &Target,
        reducing_access: bool,
    ) -> Result<(), String> {
        let c = self
            .chats
            .get(&target.conversation_id)
            .filter(|c| c.agent.target == *target)
            .ok_or("Assignment changed")?;
        if c.queue.active().is_some()
            || (!c.queue.items().is_empty() && !(reducing_access && c.queue.state() == "failed"))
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

    pub(super) fn acknowledge_actor(&mut self, actor: &Target) -> Result<(), String> {
        if !actor.is_main() && !actor.is_side_chat() && !actor.is_worker_thread() {
            self.tree.startup(
                actor,
                &format!("ack-{}", actor.execution_id),
                "acknowledged",
                "Authenticated action received",
            )?;
        }
        Ok(())
    }

    pub(super) fn check_space(&self) -> Result<(), String> {
        self.check_space_for(self.selected_session())
    }

    pub(super) fn check_space_for(&self, cid: &str) -> Result<(), String> {
        // Retained queues and model pickers outside the acting session do not
        // consume this graph's frame budget or block background activity.
        let session = self.session_of(cid).ok_or("Missing session owner")?;
        let visible = |target: &Target| self.session_of(&target.conversation_id) == Some(session);
        let requests = self.model_requests_for(session);
        let mut used = serde_json::to_vec(&requests)
            .map_err(|e| e.to_string())?
            .len();
        for c in self.chats.values().filter(|c| visible(&c.agent.target)) {
            let mut agent = c.project(self);
            agent.messages.clear();
            self.project_references(c, &mut agent);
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
        self.create_batch(home, parent, id, items, BatchSource::User)
    }

    fn create_batch(
        &mut self,
        home: &Path,
        parent: &Target,
        id: &str,
        items: &[BatchItem],
        origin: BatchSource<'_>,
    ) -> Result<Vec<Target>, String> {
        use model_routes::Decision;
        if parent.is_side_chat() {
            return Err("Side Chat cannot delegate work.".into());
        }
        self.check_reporting_route(parent)?;
        let delegated = matches!(origin, BatchSource::Agent(_));
        let routes = match origin {
            BatchSource::Agent(schedule) => self.decide_routes(parent, id, items, schedule)?,
            BatchSource::User => items.iter().map(|_| (Decision::Role, None)).collect(),
        };
        let source = self
            .chats
            .get(&parent.conversation_id)
            .filter(|c| c.agent.target == *parent)
            .ok_or("Parent assignment changed.")?;
        if parent.is_worker_thread()
            && (!delegated
                || (!source.agent.messages.iter().any(|m| m.role == "user")
                    && !source
                        .queue
                        .active()
                        .is_some_and(|a| source.queue.accepted_send(&a.message.id)))
                || source.agent.role != "worker"
                || source.agent.parent_id.is_some()
                || items.iter().any(|item| {
                    item.project_id.is_some() && item.project_id != source.agent.project_id
                }))
        {
            return Err(
                "Use the individual thread's assigned project or delegate project-free work."
                    .into(),
            );
        }
        self.require_plan(&source.agent.provider)?;
        let parent_account = self.verified_account(&source.agent.provider);
        if source.account.is_some()
            && source.account.as_ref() != parent_account.map(|a| &a.identity)
        {
            return Err("The parent provider account changed. Reconnect before delegating.".into());
        }
        let default = self
            .default_permission
            .ok_or("Workspace permissions are unavailable.")?;
        let permission = if delegated {
            source.delegation_permission(default)
        } else {
            default
        };
        let mut items = items.to_owned();

        let defaults = (delegated
            || items
                .iter()
                .any(|item| item.provider.is_empty() || item.model.is_empty()))
        .then(|| settings::defaults(home))
        .transpose()?;
        let mut accounts = Vec::with_capacity(items.len());
        let independent = delegated && items.len() > 1;
        for (item, (decision, transfer)) in items.iter_mut().zip(routes) {
            let mut assigned = None;
            let mut suggested = None;
            let mut binding = None;
            match decision {
                Decision::Pending(pending) => {
                    item.provider = "pending".into();
                    item.model = "pending".into();
                    accounts.push((None, None, Some(pending), transfer));
                    continue;
                }
                Decision::Selected { option, effort } => {
                    let mut inherited = defaults
                        .as_ref()
                        .map(|d| settings::selected(d, &item.role, &option.provider))
                        .unwrap_or_default();
                    if inherited.model.as_ref() != Some(&option.model) {
                        inherited.options.clear();
                        inherited.effort = inherited.effort.filter(|e| option.efforts.contains(e));
                    }
                    binding = inherited.binding;
                    assigned = Some(AssignedEffort {
                        implicit_model: false,
                        effort: effort.or(inherited.effort),
                        options: inherited.options,
                    });
                    item.provider = option.provider;
                    item.model = option.model;
                }
                Decision::Role => {
                    if let Some(defaults) = &defaults {
                        // Tool arguments are never proof of a user's model override.
                        let choice = settings::assignment(
                            defaults,
                            &item.role,
                            if delegated { "" } else { &item.provider },
                            if delegated { "" } else { &item.model },
                            &source.agent.provider,
                        );
                        binding = choice.binding;
                        if delegated {
                            if !item.provider.is_empty() && item.provider != choice.provider {
                                return Err("The requested provider differs from the saved assignment route. Check delegation_defaults in mx_inspect and omit provider and model to use that route.".into());
                            }
                            if !item.model.is_empty() {
                                suggested = Some(std::mem::take(&mut item.model));
                            }
                        }
                        if delegated || item.model.is_empty() {
                            assigned = Some(AssignedEffort {
                                implicit_model: choice.model.is_none(),
                                effort: choice.effort,
                                options: choice.options,
                            });
                        }
                        item.provider = choice.provider;
                        item.model = choice.model.unwrap_or_default();
                    }
                }
            }
            // A stale role must not stall another provider. Keep this child
            // unstarted until the user explicitly selects a verified route.
            let account = match self.assignment_account(item, assigned.as_ref(), binding.as_deref())
            {
                Ok(account) => account,
                Err(reason) if independent => {
                    let pending = model_routes::Pending::unavailable(id, &item.provider, &reason);
                    item.provider = "pending".into();
                    item.model = "pending".into();
                    accounts.push((None, None, Some(pending), transfer));
                    continue;
                }
                Err(reason) => return Err(reason),
            };
            if suggested
                .as_ref()
                .is_some_and(|hint| !account.is_some_and(|a| a.models.contains(hint)))
            {
                return Err("Unverified model suggestion. Check delegation_defaults in mx_inspect and omit provider and model to use the saved role.".into());
            }
            accounts.push((
                account.map(|a| a.identity.clone()),
                assigned,
                None,
                transfer,
            ));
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
        for ((target, item), (account, assigned_effort, awaiting_model, mut routes)) in
            targets.iter().zip(items).zip(accounts)
        {
            let cid = &target.conversation_id;
            if let Some(grants) = &mut routes {
                grants.bind(target, &item.text);
            }
            let agent = Agent {
                side_source_unavailable: false,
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
                requested_model: awaiting_model.is_none().then_some(item.model),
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
            if self.chats.contains_key(cid) {
                return Err("Conversation already exists.".into());
            }
            self.chats.insert(
                cid.clone(),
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
                    assigned_permission: Some(permission),
                    initial_preference_revision: None,
                    legacy_model_only: false,
                    assigned_effort,
                    routes,
                    awaiting_model,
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
        if target.is_side_chat() {
            return Err("Side Chat cannot receive assignment messages.".into());
        }
        if matches!(
            self.tree.state(target)?,
            "completed" | "failed" | "retired" | "cancelled"
        ) {
            return Err("This assignment is closed. Retain the outcome for review.".into());
        }
        let id = format!("routed:{}", message.id);
        let chat = self.chat(target)?;
        chat.routed.insert(message.id.clone());
        chat.queue.apply(
            &id,
            QueueCommand::Send {
                message,
                mode: BusyMode::Queue,
                expected_turn: target.turn_id.clone(),
            },
        )?;
        // A workspace from an older version can still have an archived
        // coordinator with live descendants. Keep later reports until the
        // user explicitly restores the conversation and resumes its queue.
        if chat.agent.archived {
            chat.queue.hold_for_archive();
        }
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
        self.check_cancel(target)?;
        self.chat(target)?.retain_cancelled_routes();
        self.tree.cancel(target)?;
        self.chat(target)?.awaiting_model = None;
        self.timing.cancel(target);
        // A verified non-submission already paused the queue. A synthetic
        // Stop would erase the failure reason from its retained history.
        let chat = self.chat(target)?;
        if chat.queue.active().is_none() && chat.queue.paused() {
            return Ok(None);
        }
        chat.apply(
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
            self.check_reporting_route(target)?;
            if chat.awaiting_model.is_some() {
                return Err("The user is choosing a model for this assignment in Inbox.".into());
            }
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
            Action::Images(request) => return self.image_action(home, actor, request),
            Action::Application(_) => {
                return Err("Application operations require a live host.".into());
            }
            Action::Library(_) => return Err("Library operations require a live host.".into()),
            Action::Batch(items) => {
                let targets =
                    self.create_batch(home, actor, id, &items, BatchSource::Agent(&[]))?;
                return Ok(delegated(self, &targets));
            }
            Action::ScheduleBatch { items, schedule } => {
                let targets =
                    self.create_batch(home, actor, id, &items, BatchSource::Agent(&schedule))?;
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
                return Ok(delegated(self, &targets));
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
                if let Some(evidence) = self.tree.completion(&target)?.map(str::to_owned)
                    && !self.ledger.service_authored(&evidence)
                    && let Some(run) = &mut self.chat(actor)?.execution
                {
                    run.accepted.insert(evidence, target.clone());
                    if let Ok(images) = self.accepted_images(actor, &target)
                        && !images.is_empty()
                    {
                        return Ok(json!({
                            "status":"saved","image_count":images.len(),
                            "message":"List this turn's images, then show only the selected images for your recipient."
                        }));
                    }
                }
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
                if status == "failed" {
                    self.chat(actor)?.cancel_queued_peers();
                }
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
        self.chat(&actor)?.cancel_queued_peers();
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
    ) -> Result<Option<Value>, Fault> {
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
        let chat = &self.store.state().chats[&actor.conversation_id];
        // Resolve live reads before even looking up an assignment receipt.
        // A side conversation never sees the workspace snapshot or mutates it.
        if actor.is_side_chat() != (chat.agent.role == "side_chat")
            || actor.is_worker_thread() != (chat.agent.role == "worker")
        {
            return Err("Conversation role changed.".to_owned().into());
        }
        if actor.is_side_chat() {
            tools::validate_call(call, &args)?;
            let arguments = tools::side_reference(name, &args)?;
            return Ok(Some(self.store.state().read_reference(actor, &arguments)?));
        }
        let inventory = chat.tool_inventory();
        let id = chat.tool_receipt(call);
        let key = format!("tool:{id}");
        // A provider call ID is unique in its session. Never let an unrelated
        // mutation claim the receipt while its inspection is still running.
        if self.secrets.duplicate(actor, &key, call)? {
            return Ok(None);
        }
        let reader = application::reader_id(&key);
        if let Some(owner) = self.readers.get(&reader) {
            if owner == actor && self.application_reads.contains_key(&reader) {
                return Ok(None);
            }
            return Err(Fault(
                "busy",
                "The previous inspection is still closing.".into(),
            ));
        }
        let intent = (name, &args);
        // A widget marker reserves this call ID. Never serve the answer from
        // host history. Recheck live assignment and source access on replay.
        if let Some(saved) = self.store.lookup(&key, &intent)?
            && saved.status != "widget"
        {
            if name == "mx_application" {
                // Store::lookup already matched this exact operation and
                // payload. A peer receipt grants no settings authority.
                if saved.status == "peer" {
                    self.store.state().peer_actor(actor)?;
                } else {
                    self.authorize_application(actor, &args)?;
                }
            }
            // Generic receipt IDs span a whole provider session. A retry must
            // never return an earlier execution's image inventory or claim
            // that an old selection was displayed in a different turn.
            if let Some(origin) = saved.status.strip_prefix("images:") {
                inventory.check_image_route(name)?;
                self.store.state().image_run(actor)?;
                if origin != tools::digest(actor) {
                    return Err("That image request belongs to a previous turn."
                        .to_owned()
                        .into());
                }
            }
            if saved.status == "library" {
                return Err(Fault(
                    "duplicate",
                    "Already requested. Check any external effect before retrying.".into(),
                ));
            }
            return serde_json::from_str(&saved.message)
                .map(Some)
                .map_err(|_| Fault("storage", "Invalid saved result".into()));
        }
        let mut snapshot = self.snapshot_for(&actor.conversation_id);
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
            inventory,
            |binding, text| {
                self.store
                    .state()
                    .resolve_review_repair(actor, &snapshot, binding, text)
            },
        )?;
        if name == "mx_application" {
            // Reuse the closed application envelope on old and new provider
            // sessions. A live read never writes or replays a tool receipt.
            if let Action::Application(request) = &invocation.action {
                use crate::application::Request::{Inspect, Invoke};
                let state = self.store.state();
                match request.as_ref() {
                    Invoke {
                        operation,
                        arguments,
                    } if operation == "use_secret" => {
                        return self.request_secret(actor, key, call, arguments);
                    }
                    Inspect {
                        operation,
                        arguments,
                    }
                    | Invoke {
                        operation,
                        arguments,
                    } if operation.starts_with("widget_") => {
                        let write = matches!(request.as_ref(), Invoke { .. });
                        state.check_reporting_route(actor)?;
                        if !chat.active_guidance_target()
                            || chat.pending_handoff.is_some()
                            || chat.execution.as_ref().is_none_or(|run| {
                                run.compact || run.prelaunch || run.completion.is_some()
                            })
                            || !matches!(state.tree.state(actor)?, "idle" | "blocked")
                            || chat.active_peer().is_some()
                        {
                            return Err("Widget work needs a live assignment or user turn."
                                .to_owned()
                                .into());
                        }
                        if !write && operation == "widget_guide" {
                            return Ok(Some(crate::widgets::author::guide(arguments)?));
                        }
                        let session = state
                            .session_of(&actor.conversation_id)
                            .ok_or_else(|| "Missing workspace session.".to_owned())?;
                        // The workspace owns the source. Keep the original caller
                        // binding for retries and derive any project from its assignment.
                        let scope =
                            tools::digest(&("widget-scope/v1", session, &chat.agent.project_id));
                        let (registry, uploads) = self.widgets.author(&self.home)?;
                        let mut author = crate::widgets::author::Author {
                            registry,
                            uploads,
                            scope,
                            project_id: chat.agent.project_id.as_deref(),
                            agent: chat.tool_receipt("widget-agent/v1"),
                            turn: tools::digest(actor),
                        };
                        if !write {
                            return Ok(Some(author.inspect(operation, arguments)?));
                        }
                        if operation == "widget_chunk" {
                            return Ok(Some(author.invoke(operation, arguments)?));
                        }
                        let mut next = state.clone();
                        next.acknowledge_actor(actor)?;
                        next.check_space_for(&actor.conversation_id)?;
                        let result = author.invoke(operation, arguments)?;
                        // The registry committed both version and retry receipt.
                        // A failed marker write is safe to retry with request_id.
                        self.widgets.changed();
                        self.store.accept(&key, &intent, next, "widget", "null")?;
                        return Ok(Some(result));
                    }
                    Inspect {
                        operation,
                        arguments,
                    } if operation == "read_chat_reference" => {
                        return Ok(Some(state.read_reference(actor, arguments)?));
                    }
                    Inspect {
                        operation,
                        arguments,
                    } if operation == "list_peers" => {
                        return Ok(Some(state.list_peers(actor, arguments)?));
                    }
                    // Worker access grants preferences, never the agents inventory.
                    // Point the provider to its scoped reads instead of suggesting approval.
                    Inspect { operation, .. } if operation == "agents" && !actor.is_main() => {
                        return Err(Fault(
                            "invalid_state",
                            "This role cannot inspect the agents inventory. Use mx_inspect for your own work and direct child bindings. In mx_application, inspect list_peers to find teammates in this session. The list may be empty.".into(),
                        ));
                    }
                    Inspect {
                        operation,
                        arguments,
                    } if operation == "peer_status" => {
                        return Ok(Some(state.peer_status(actor, arguments)?));
                    }
                    Invoke {
                        operation,
                        arguments,
                    } if operation == "send_peer" => {
                        return self.send_peer(actor, &key, &intent, arguments).map(Some);
                    }
                    _ => {}
                }
            }
            self.authorize_application(actor, &args)?;
        }
        // A peer-only wake may answer its sender. It cannot use the new
        // child controls or a timer to start an unrelated chain of turns.
        if actor.is_worker_thread()
            && chat.active_peer().is_some()
            && matches!(
                invocation.action,
                Action::Batch(_)
                    | Action::ScheduleBatch { .. }
                    | Action::Wait { .. }
                    | Action::Revise { .. }
                    | Action::RepinReview { .. }
                    | Action::Send { .. }
                    | Action::Cancel { .. }
                    | Action::Deliver { .. }
            )
        {
            return Err("A peer message cannot start or direct delegated work."
                .to_owned()
                .into());
        }
        invocation.id = id;
        if matches!(invocation.action, Action::Report { .. }) && self.secrets.waiting(actor) {
            return Err(Fault(
                "busy",
                "Wait for the private action before reporting.".into(),
            ));
        }
        if matches!(invocation.action, Action::Report { .. }) && self.has_library_io(Some(actor)) {
            return Err(Fault(
                "busy",
                "Wait for the library operation to finish before reporting.".into(),
            ));
        }
        if let Action::Inspect(view) = &mut invocation.action {
            if let Some(routes) = self.store.state().task_routes(actor) {
                view["task_routes"] = routes;
            }
            let provider = &self.store.state().chats[&actor.conversation_id]
                .agent
                .provider;
            if let Ok(choices) = settings::defaults(&self.home) {
                view["delegation_defaults"] = settings::delegation_defaults(&choices, provider);
                if view.to_string().len() > tools::MAX_INSPECT_BYTES {
                    return Err("scoped context exceeds limit".to_owned().into());
                }
            }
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
        if let Action::Application(request) = &invocation.action
            && self.start_agent_read(actor, &key, call, &args, request)?
        {
            return Ok(None);
        }
        let mut state = self.store.state().clone();
        let cancel = match &invocation.action {
            Action::Cancel { target } if target.turn_id.is_some() => Some(target.clone()),
            _ => None,
        };
        state.acknowledge_actor(actor)?;
        if let Action::Library(action) = invocation.action {
            self.request_library(state, actor, call, &intent, action)?;
            return Ok(None);
        }
        let image_status = matches!(&invocation.action, Action::Images(_))
            .then(|| format!("images:{}", tools::digest(actor)));
        let value = if let Action::Application(request) = invocation.action {
            self.agent_application(&mut state, actor, &invocation.id, &request)?
        } else {
            let result = state.perform(&self.home, actor, &invocation.id, invocation.action);
            if image_status.is_some()
                && let Err(reason) = &result
            {
                self.note_invalid_image(actor, reason)?;
            }
            result?
        };
        state.check_space_for(&actor.conversation_id)?;
        self.store.accept(
            &key,
            &intent,
            state,
            image_status.as_deref().unwrap_or("saved"),
            &value.to_string(),
        )?;
        self.schedule = true;
        if let Some(child) = cancel {
            self.submit(&child, Control::Interrupt)?;
        }
        Ok(Some(value))
    }

    pub(super) fn timers(&mut self) -> Result<(), Fault> {
        if self.last_tick.elapsed() < Duration::from_millis(250) {
            return Ok(());
        }
        self.last_tick = Instant::now();
        self.reconcile_secrets()?;
        let mut state = self.store.state().clone();
        let changed = state.timing.tick() | state.recover_compactions()?;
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
