//! Per-home durable relays. Since all homes share the same root commit, the
//! immutable fact, all hop receipts and each mechanical disposition are saved
//! atomically. The inbox cursor belongs to a home and cannot acknowledge any
//! other home. Judgment is linked to a single staged queue message.
use super::*;
use crate::{protocol::Question, queue::Message};
use multplx_domain::lifecycle::subagent_model::{
    Acknowledgement, HumanDecision, MessageEnvelope, SCHEMA_VERSION,
};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Wake {
    pub origin: Target,
    pub envelope: MessageEnvelope,
    pub hops: Vec<Receipt>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Receipt {
    pub home: String,
    pub cursor: u64,
    pub epoch: u64,
    pub disposition: Disposition,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum Disposition {
    Handled,
    FollowUp(String),
    Waiting(String),
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub(super) struct Inbox {
    received: Vec<String>,
    questions: BTreeMap<String, Decision>,
    waits: BTreeMap<String, Wait>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Decision {
    original: Target,
    question: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    choices: Vec<String>,
    answer: Option<Answer>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Answer {
    request: String,
    message: String,
    text: String,
    submitted: bool,
    reply: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Wait {
    target: Target,
    trigger: String,
    deadline: Option<u64>,
    resolved: bool,
    notify: bool,
}

impl Inbox {
    pub(super) fn waiting_for_human(&self, target: &Target) -> bool {
        self.questions
            .values()
            .any(|q| same_assignment(target, &q.original) && q.answer.is_none())
    }

    pub(super) fn pending(&self, target: &Target) -> bool {
        self.questions.values().any(|q| {
            same_assignment(target, &q.original)
                && q.answer.as_ref().is_none_or(|a| a.reply.is_none())
        })
    }

    pub(super) fn has_wait(&self, target: &Target) -> bool {
        self.waits
            .values()
            .any(|w| same_assignment(target, &w.target) && (!w.resolved || w.notify))
    }

    pub(super) fn digest(&self, target: &Target) -> String {
        let pending: Vec<_> = self
            .questions
            .iter()
            .filter(|(_, q)| same_assignment(target, &q.original))
            .filter_map(|(id, q)| {
                q.answer
                    .as_ref()
                    .filter(|a| a.reply.is_none())
                    .map(|a| format!("Question {id} awaits a reply to {}.", a.message))
            })
            .take(32)
            .collect();
        pending.join("\n")
    }
}

impl Node {
    // Cancellation supersedes the inbox, including waits that can no longer
    // fire. Keep the facts intact, even for records saved by earlier hosts.
    // Provider reservations and unfinished children are independent fences.
    pub(super) fn live_inbox(&self) -> Option<&Inbox> {
        (!matches!(self.phase, Phase::Cancelled | Phase::Retired)).then_some(&self.inbox)
    }
}

pub(super) fn message(id: String, text: String) -> Message {
    Message {
        id,
        text,
        attachments: vec![],
    }
}

fn decision_message(question: &str, correlation: &str, text: &str) -> Message {
    message(
        correlation.into(),
        format!("Decision for {question}. Reply using correlation {correlation}.\n{text}"),
    )
}

fn handoff_notice(recipient: &Target, id: &str, text: &str) -> Message {
    message(
        key("handoff-notice", &[id, recipient.lease_id()]),
        text.into(),
    )
}

impl Tree {
    /// No action is still owned by this assignment or an unfinished child.
    /// Check the caller's current authority before disclosing readiness.
    pub fn quiescent(&self, target: &Target) -> Result<()> {
        self.check_quiescence(target, |_, wait| !wait.resolved)
    }

    /// An update preserves the assignment and its inbox. A subscription
    /// with no deadline needs a future event before it can schedule work.
    /// As in due(), only open assignments can run a notification or timer.
    pub(crate) fn update_ready(&self, target: &Target) -> Result<()> {
        self.check_quiescence(target, |node, wait| {
            node.phase == Phase::Open && (wait.notify || !wait.resolved && wait.deadline.is_some())
        })
    }

    fn check_quiescence(
        &self,
        target: &Target,
        blocks_wait: impl Fn(&Node, &Wait) -> bool,
    ) -> Result<()> {
        let node = self.node(target)?;
        if node.admitted
            || node.live_inbox().is_some_and(|inbox| {
                inbox.pending(target)
                    || inbox.waits.values().any(|wait| {
                        same_assignment(&wait.target, target) && blocks_wait(node, wait)
                    })
            })
        {
            return Err("An execution, answer or scheduled action remains pending.".into());
        }
        for child in self.children(target)? {
            let child = self.node(&child)?;
            if child.admitted
                || !matches!(
                    child.phase,
                    Phase::Delivered(_) | Phase::Cancelled | Phase::Retired
                )
            {
                return Err("A child assignment still needs its parent's attention.".into());
            }
        }
        Ok(())
    }

    /// Route an authenticated local event using the stored chain. The caller
    /// may specify the operation ID but never the recipient or the route.
    pub(super) fn relay(
        &mut self,
        actor: &Target,
        id: &str,
        kind: &str,
        text: &str,
        artifact: Option<&str>,
        disposition: Disposition,
    ) -> Result<bool> {
        check_text(text)?;
        check_id(id)?;
        let source = self.node(actor)?;
        let event_id = key("fact", &[actor.lease_id(), kind, id]);
        if let Some(prior) = self.events.get(&event_id) {
            if !same_assignment(&prior.origin, actor)
                || prior.envelope.summary != text
                || prior.envelope.artifact.as_deref() != artifact
            {
                return Err("conflicting event id".into());
            }
            return Ok(false);
        }
        let parent = source.parent.as_ref().map(|p| &self.nodes[p].target);
        let task = source.assignment.as_ref().map(|a| &a.task);
        let recipient = parent.unwrap_or(actor);
        let envelope = MessageEnvelope {
            schema_version: SCHEMA_VERSION,
            message_id: event_id.clone(),
            task_id: actor.task_id.clone(),
            task_home: task.and_then(|t| t.owner_home.clone()),
            parent_home: parent.map(|p| p.lease_id().to_owned()),
            attempt: task.and_then(|t| t.attempt.clone()),
            parent_id: source.parent.clone(),
            sender: actor.conversation_id.clone(),
            recipient: recipient.conversation_id.clone(),
            brief_revision: Some(actor.revision),
            kind: kind.into(),
            correlation_id: id.to_string(),
            created_at: OffsetDateTime::now_utc()
                .format(&Rfc3339)
                .map_err(|e| e.to_string())?,
            summary: text.into(),
            artifact: artifact.map(String::from),
            acknowledgement: Acknowledgement::Acknowledged,
            automatic_wake: Some(matches!(disposition, Disposition::FollowUp(_))),
        };
        if let Some(task) = task {
            envelope.validate_current(task, &actor.conversation_id, &recipient.conversation_id)?;
        }
        if serde_json::to_vec(&envelope)
            .map_err(|e| e.to_string())?
            .len()
            > MAX_RECORD
        {
            return Err("event exceeds 64 KiB".into());
        }
        let mut hops = vec![];
        let mut next = Some(recipient.conversation_id.clone());
        while let Some(address) = next {
            let node = self
                .nodes
                .get_mut(&address)
                .expect("validated parent route");
            node.inbox.received.push(event_id.clone());
            for w in node.inbox.waits.values_mut() {
                if !w.resolved && w.trigger == id && same_assignment(&w.target, &node.target) {
                    w.resolved = true;
                    // A direct parent report already has a linked queue item.
                    // All other explicit waits need one durable continuation.
                    w.notify = !hops.is_empty() || !matches!(disposition, Disposition::FollowUp(_));
                }
            }
            hops.push(Receipt {
                home: node.target.lease_id().to_owned(),
                cursor: node.inbox.received.len() as u64,
                epoch: node.target.epoch,
                disposition: if hops.is_empty() {
                    disposition.clone()
                } else {
                    Disposition::Handled
                },
            });
            next = node.parent.clone();
        }
        self.events.insert(
            event_id,
            Wake {
                origin: actor.clone(),
                envelope,
                hops,
            },
        );
        Ok(true)
    }

    /// One immutable task note, with an actual queue receipt at both
    /// destinations. The caller must stage all returned messages atomically.
    pub(crate) fn handoff_notices(
        &mut self,
        actor: &Target,
        request: &str,
        text: &str,
    ) -> Result<Vec<(Target, Message)>> {
        let parent = self
            .parent(actor)?
            .ok_or("Missing handoff parent.")?
            .clone();
        let root = self
            .authority_root(&actor.conversation_id)
            .ok_or("Missing handoff root.")?;
        let root = self.nodes[root].target.clone();
        let id = key("handoff", &[actor.lease_id(), request]);
        let direct = handoff_notice(&parent, &id, text);
        if !self.relay(
            actor,
            &id,
            "task-note",
            text,
            None,
            Disposition::FollowUp(direct.id.clone()),
        )? {
            return Ok(vec![]);
        }
        let mut messages = vec![(parent.clone(), direct)];
        if root != parent {
            let top = handoff_notice(&root, &id, text);
            let event = key("fact", &[actor.lease_id(), "task-note", &id]);
            let hop = self
                .events
                .get_mut(&event)
                .and_then(|fact| fact.hops.last_mut())
                .filter(|hop| hop.home == root.lease_id())
                .ok_or("Missing root handoff receipt.")?;
            hop.disposition = Disposition::FollowUp(top.id.clone());
            messages.push((root, top));
        }
        Ok(messages)
    }

    /// Project just the recorded human response. Leave the provider's delivery
    /// envelope and any unrelated or edited queue item untouched.
    pub(crate) fn queued_answer<'a>(
        &'a self,
        target: &Target,
        id: &str,
        text: &str,
    ) -> Option<&'a str> {
        if !id.starts_with("answer-") {
            return None;
        }
        self.node(target)
            .ok()?
            .inbox
            .questions
            .iter()
            .find_map(|(question, decision)| {
                let answer = decision.answer.as_ref()?;
                (answer.message == id
                    && same_assignment(&decision.original, target)
                    && decision_message(question, id, &answer.text).text == text)
                    .then_some(answer.text.as_str())
            })
    }

    /// Keep an unsent answer only on the same assignment, with an exact
    /// queued copy and its original decision. No submitted answer is replayed.
    fn verify_saved_answers(
        &self,
        target: &Target,
        pending: &mut BTreeMap<&str, &Message>,
    ) -> bool {
        let Ok(node) = self.node(target) else {
            return false;
        };
        for (id, decision) in &node.inbox.questions {
            if !same_assignment(&decision.original, target) {
                continue;
            }
            let Some(answer) = &decision.answer else {
                return false;
            };
            if answer.reply.is_some() {
                continue;
            }
            let correlation = key("answer", &[target.lease_id(), id, &answer.request]);
            let event = key("fact", &[target.lease_id(), "human-decision", &correlation]);
            let Some(wake) = self.events.get(&event) else {
                return false;
            };
            if answer.submitted
                || answer.message != correlation
                || wake.origin.owner_id != target.owner_id
                || wake.origin.epoch != target.epoch
                || !same_assignment(&wake.origin, target)
                || wake.envelope.acknowledgement != Acknowledgement::Acknowledged
                || wake.envelope.message_id != event
                || self.decision_links(wake).is_none_or(|links| {
                    links.question.id != *id || links.submitted || links.reply.is_some()
                })
                || pending.remove(correlation.as_str())
                    != Some(&decision_message(id, &correlation, &answer.text))
            {
                return false;
            }
        }
        true
    }

    /// Recovery may keep never-sent notifications on this exact assignment.
    pub(crate) fn verified_notices(
        &self,
        target: &Target,
        mut pending: BTreeMap<&str, &Message>,
    ) -> bool {
        if !self.verify_saved_answers(target, &mut pending) {
            return false;
        }
        if pending.is_empty() {
            return true;
        }
        let Ok(node) = self.open(target) else {
            return false;
        };
        for (index, key_id) in node.inbox.received.iter().enumerate().rev() {
            if pending.is_empty() {
                break;
            }
            let Some(fact) = self.events.get(key_id) else {
                continue;
            };
            let Some(hop) = fact.hops.iter().find(|h| h.home == target.lease_id()) else {
                continue;
            };
            let Disposition::FollowUp(id) = &hop.disposition else {
                continue;
            };
            let Some(saved) = pending.remove(id.as_str()) else {
                continue;
            };
            let actor = &fact.origin;
            let event = &fact.envelope;
            let Some(sender) = self.nodes.get(&actor.conversation_id) else {
                return false;
            };
            let (Some(task), Some(parent)) = (&sender.assignment, &sender.parent) else {
                return false;
            };
            let direct = *parent == target.conversation_id;
            if hop.cursor != index as u64 + 1
                || hop.epoch != target.epoch
                || !same_assignment(actor, &sender.target)
                || event.automatic_wake != Some(true)
                || event.acknowledgement != Acknowledgement::Acknowledged
                || event.message_id != *key_id
                || event.message_id
                    != key(
                        "fact",
                        &[actor.lease_id(), &event.kind, &event.correlation_id],
                    )
                || event
                    .validate_current(&task.task, &actor.conversation_id, parent)
                    .is_err()
                || !self.same_authority(actor, target)
            {
                return false;
            }
            let expected = match event.kind.as_str() {
                "done" | "blocked" | "failed" if direct => lifecycle::report_notice(
                    actor,
                    &event.correlation_id,
                    &event.kind,
                    &event.summary,
                    event.artifact.as_deref(),
                ),
                "task-note" if direct || target.is_main() || target.is_worker_thread() => {
                    handoff_notice(target, &event.correlation_id, &event.summary)
                }
                _ => return false,
            };
            if *saved != expected {
                return false;
            }
        }
        pending.is_empty()
    }

    /// Select direct done notices for exact results delivered and answered
    /// in this turn. Never mutate Inbox history or consume an explicit wait.
    pub(crate) fn answered_notices(
        &self,
        parent: &Target,
        answered: &BTreeMap<String, Target>,
    ) -> BTreeSet<String> {
        let Ok(node) = self.open(parent) else {
            return BTreeSet::new();
        };
        self.events
            .values()
            .filter_map(|fact| {
                let event = &fact.envelope;
                let evidence = event.artifact.as_ref()?;
                let child = answered.get(evidence)?;
                let receipt = fact.hops.first()?;
                let Disposition::FollowUp(id) = &receipt.disposition else {
                    return None;
                };
                let task = self.task(child).ok()??;
                if event.kind != "done"
                    || event.automatic_wake != Some(true)
                    || event.message_id
                        != key("fact", &[child.lease_id(), "done", &event.correlation_id])
                    || !same_assignment(child, &fact.origin)
                    || self.parent(child).ok()? != Some(parent)
                    || !self.delivered(child).ok()?
                    || self.completion(child).ok()?? != evidence
                    || !self.verified(child, evidence)
                    || event
                        .validate_current(task, &child.conversation_id, &parent.conversation_id)
                        .is_err()
                    || receipt.home != parent.lease_id()
                    || node
                        .inbox
                        .received
                        .get(receipt.cursor.checked_sub(1)? as usize)?
                        != &event.message_id
                    || *id != key("notice", &[child.lease_id(), &event.correlation_id])
                    || node.inbox.waits.values().any(|w| {
                        same_assignment(&w.target, parent) && w.trigger == event.correlation_id
                    })
                {
                    return None;
                }
                Some(id.clone())
            })
            .collect()
    }

    /// Home-local page only. A read cannot consume or settle a wake.
    pub fn inbox(&self, actor: &Target, cursor: u64) -> Result<Vec<&Wake>> {
        let inbox = &self.node(actor)?.inbox;
        Ok(inbox
            .received
            .iter()
            .skip(cursor as usize)
            .take(32)
            .map(|id| &self.events[id])
            .collect())
    }

    pub fn startup(&mut self, target: &Target, id: &str, phase: &str, text: &str) -> Result<()> {
        if !matches!(
            phase,
            "starting" | "started" | "acknowledged" | "blocked" | "failed" | "uncertain"
        ) {
            return Err("unknown startup observation".into());
        }
        self.relay(
            target,
            id,
            "task-note",
            &format!("{phase} · {text}"),
            None,
            Disposition::Handled,
        )?;
        Ok(())
    }

    pub fn ask(&mut self, actor: &Target, id: &str, text: &str) -> Result<Question> {
        self.ask_with_choices(actor, id, text, vec![])
    }

    pub(crate) fn ask_with_choices(
        &mut self,
        actor: &Target,
        id: &str,
        text: &str,
        choices: Vec<String>,
    ) -> Result<Question> {
        let node = self.open(actor)?;
        Question::validate_choices(&choices)?;
        // The relay checks source and text. Choices are also part of this
        // immutable question even when the rest of the request is identical.
        if node
            .inbox
            .questions
            .get(id)
            .is_some_and(|q| q.choices != choices)
        {
            return Err("conflicting question choices".into());
        }
        if node.inbox.questions.len() >= MAX_OPEN && !node.inbox.questions.contains_key(id) {
            return Err("decision backlog full".into());
        }
        if self.relay(
            actor,
            id,
            "question",
            text,
            None,
            Disposition::Waiting(id.into()),
        )? {
            let node = self.edit(actor);
            if let Some(a) = &mut node.assignment {
                a.task.schedule.decisions.push(HumanDecision {
                    id: id.into(),
                    task_id: actor.task_id.clone(),
                    brief_revision: actor.revision,
                    workflow_revision: None,
                    attempt: a.task.attempt.clone(),
                    question: text.into(),
                    answer: None,
                });
            }
            node.inbox.questions.insert(
                id.into(),
                Decision {
                    original: actor.clone(),
                    question: text.into(),
                    choices,
                    answer: None,
                },
            );
        }
        Ok(self.question(&self.nodes[&actor.conversation_id], id))
    }

    fn question(&self, node: &Node, id: &str) -> Question {
        let q = &node.inbox.questions[id];
        let live = node.live_inbox().is_some() && same_assignment(&q.original, &node.target);
        let status = match &q.answer {
            Some(a) if a.reply.is_some() => "answered",
            _ if !live => "superseded",
            Some(a) if a.submitted => "sent",
            Some(_) => "saved",
            None if self.check_reporting_route(&node.target, |_| false).is_err() => "unavailable",
            None => "pending",
        };
        Question {
            id: id.to_string(),
            target: if live {
                node.target.clone()
            } else {
                q.original.clone()
            },
            text: q.question.clone(),
            choices: q.choices.clone(),
            kind: "question".into(),
            status: status.into(),
        }
    }

    /// History needs counts, never copies of a hidden question's text or
    /// choices. The host also checks the reporting route for each origin.
    pub(crate) fn unanswered(&self, cid: &str) -> usize {
        let Some(node) = self
            .nodes
            .get(cid)
            .filter(|node| node.live_inbox().is_some())
        else {
            return 0;
        };
        node.inbox
            .questions
            .values()
            .filter(|q| q.answer.is_none() && same_assignment(&q.original, &node.target))
            .count()
    }

    pub fn questions(&self) -> Vec<Question> {
        self.questions_matching(|_| true)
    }

    pub(crate) fn questions_matching(&self, includes: impl Fn(&Target) -> bool) -> Vec<Question> {
        self.nodes
            .values()
            .filter(|node| !node.inbox.questions.is_empty() && includes(&node.target))
            .flat_map(|node| {
                node.inbox
                    .questions
                    .keys()
                    .map(move |id| self.question(node, id))
            })
            .collect()
    }

    pub fn answer(
        &mut self,
        target: &Target,
        request_id: &str,
        question_id: &str,
        text: &str,
    ) -> Result<Message> {
        check_id(request_id)?;
        check_text(text)?;
        let node = self.open(target)?;
        let decision = node
            .inbox
            .questions
            .get(question_id)
            .ok_or("unknown question")?;
        if !same_assignment(&decision.original, target) {
            return Err("obsolete question".into());
        }
        if let Some(answer) = &decision.answer
            && (answer.request != request_id || answer.text != text)
        {
            return Err("decision already accepted".into());
        }
        let correlation = key("answer", &[target.lease_id(), question_id, request_id]);
        let result = decision_message(question_id, &correlation, text);
        if decision.answer.is_some() {
            return Ok(result);
        }
        self.check_reporting_route(target, |_| false)?;
        let node = self.edit(target);
        // A child's question is relayed to its parent. The direct answer
        // itself is the child's single continuation, including after handoff.
        for wait in node.inbox.waits.values_mut() {
            if !wait.resolved
                && wait.trigger == question_id
                && same_assignment(&wait.target, target)
            {
                wait.resolved = true;
            }
        }
        if let Some(a) = &mut node.assignment {
            a.task
                .answer_decision(question_id, target.revision, None, text.into())?;
        }
        node.inbox
            .questions
            .get_mut(question_id)
            .expect("known decision")
            .answer = Some(Answer {
            request: request_id.into(),
            message: correlation.clone(),
            text: text.into(),
            submitted: false,
            reply: None,
        });
        self.relay(
            target,
            &correlation,
            "human-decision",
            text,
            Some(question_id),
            Disposition::Waiting(correlation.clone()),
        )?;
        Ok(result)
    }

    /// A reply can precede the receipt. Do not demote it back to sent.
    pub fn submitted(&mut self, target: &Target, message_id: &str) -> Result<()> {
        self.node(target)?;
        if let Some(answer) = self.answer_mut(target, message_id) {
            answer.submitted = true;
        }
        Ok(())
    }

    fn answer_mut(&mut self, target: &Target, message_id: &str) -> Option<&mut Answer> {
        self.edit(target)
            .inbox
            .questions
            .values_mut()
            .filter(|q| same_assignment(target, &q.original))
            .filter_map(|q| q.answer.as_mut())
            .find(|a| a.message == message_id)
    }

    pub fn reply(&mut self, actor: &Target, answer_message_id: &str, text: &str) -> Result<()> {
        self.open(actor)?;
        check_text(text)?;
        let answer = self
            .answer_mut(actor, answer_message_id)
            .ok_or("unknown reply correlation")?;
        if answer
            .reply
            .as_ref()
            .is_some_and(|previous| previous != text)
        {
            return Err("conflicting reply".into());
        }
        answer.reply = Some(text.into());
        self.relay(
            actor,
            answer_message_id,
            "resolved",
            text,
            None,
            Disposition::Handled,
        )?;
        Ok(())
    }

    /// The triggering fact may have arrived before the wait registration.
    pub fn wait(
        &mut self,
        actor: &Target,
        id: &str,
        trigger: &str,
        deadline_ms: Option<u64>,
    ) -> Result<bool> {
        check_id(id)?;
        check_id(trigger)?;
        let inbox = &self.open(actor)?.inbox;
        if let Some(previous) = inbox.waits.get(id) {
            if previous.trigger != trigger
                || previous.deadline != deadline_ms
                || !same_assignment(&previous.target, actor)
            {
                return Err("conflicting wait".into());
            }
            return Ok(previous.resolved);
        }
        if inbox.waits.values().filter(|w| !w.resolved).count() >= MAX_OPEN {
            return Err("wait backlog full".into());
        }
        let resolved = inbox
            .questions
            .get(trigger)
            .is_some_and(|q| same_assignment(&q.original, actor) && q.answer.is_some())
            || inbox
                .received
                .iter()
                .any(|event| self.events[event].envelope.correlation_id == trigger);
        self.edit(actor).inbox.waits.insert(
            id.into(),
            Wait {
                target: actor.clone(),
                trigger: trigger.into(),
                deadline: deadline_ms,
                resolved,
                notify: false,
            },
        );
        Ok(resolved)
    }

    /// The host enqueues these follow-ups inside the transaction, never as
    /// an interrupt. Closed assignments have no timer-driven contact.
    pub fn due(&mut self, now_ms: u64) -> Vec<(Target, Message)> {
        let mut due = vec![];
        for node in self.nodes.values_mut().filter(|n| n.phase == Phase::Open) {
            for (id, wait) in &mut node.inbox.waits {
                let expired = !wait.resolved && wait.deadline.is_some_and(|v| v <= now_ms);
                if (wait.notify || expired) && same_assignment(&wait.target, &node.target) {
                    let cause = if expired {
                        "is due"
                    } else {
                        "has been triggered"
                    };
                    wait.resolved = true;
                    wait.notify = false;
                    due.push((
                        node.target.clone(),
                        message(
                            key("deadline", &[node.target.lease_id(), id]),
                            format!(
                                "The wait for {} {cause}. Inspect current evidence.",
                                wait.trigger
                            ),
                        ),
                    ));
                    if due.len() == 32 {
                        return due;
                    }
                }
            }
        }
        due
    }
}

pub(crate) struct DecisionLinks<'a> {
    pub question: Question,
    pub asked: &'a Wake,
    pub submitted: bool,
    pub reply: Option<&'a Wake>,
}

impl Tree {
    /// Only ordinary questions have a durable answer. Match the immutable
    /// origin, even after the current owner or assignment has changed.
    pub(crate) fn saved_answer(&self, asked: &Wake) -> Option<&str> {
        let node = self.nodes.get(&asked.origin.conversation_id)?;
        let record = node.inbox.questions.get(&asked.envelope.correlation_id)?;
        if asked.envelope.kind != "question"
            || asked.origin != record.original
            || asked.envelope.summary != record.question
        {
            return None;
        }
        Some(&record.answer.as_ref()?.text)
    }

    /// Look up the original immutable relay keys, including on a historical
    /// revision. A question ID alone is only unique within its task home.
    pub(crate) fn decision_links(&self, decision: &Wake) -> Option<DecisionLinks<'_>> {
        let origin = &decision.origin;
        let node = self.nodes.get(&origin.conversation_id)?;
        let id = decision.envelope.artifact.as_deref()?;
        let record = node.inbox.questions.get(id)?;
        let answer = record.answer.as_ref()?;
        let fact = |kind: &str, correlation: &str| {
            self.events
                .get(&key("fact", &[origin.lease_id(), kind, correlation]))
                .filter(|w| {
                    same_assignment(&w.origin, origin)
                        && w.envelope.kind == kind
                        && w.envelope.correlation_id == correlation
                })
        };
        let asked = fact("question", id)?;
        if asked.origin != record.original
            || asked.envelope.summary != record.question
            || fact("human-decision", &answer.message)?.envelope.message_id
                != decision.envelope.message_id
            || decision.envelope.summary != answer.text
        {
            return None;
        }
        let reply = fact("resolved", &answer.message);
        if reply.map(|w| &w.envelope.summary) != answer.reply.as_ref() {
            return None;
        }
        Some(DecisionLinks {
            question: self.question(node, id),
            asked,
            submitted: answer.submitted,
            reply,
        })
    }
}
