//! Resolve immutable subjects and authors separately from current routing.
use super::*;

impl State {
    fn final_message_id(&self, origin: &Target, evidence_id: &str) -> Option<String> {
        if self.ledger.service_authored(evidence_id) || !self.history.completed_turn(origin) {
            return None;
        }
        // Chat::append namespaces assistant rows by execution, including
        // streamed updates. Never jump to a later reply in the same chat.
        let messages = &self.chats.get(&origin.conversation_id)?.agent.messages;
        let row = messages.iter().rev().find(|m| {
            m.role == "assistant"
                && m.id
                    .strip_prefix(&origin.execution_id)
                    .is_some_and(|suffix| suffix.starts_with(':'))
        })?;
        if row.status != "completed"
            || (row.text.trim().is_empty() && row.images.is_empty())
            || messages.iter().filter(|m| m.id == row.id).nth(1).is_some()
        {
            return None;
        }
        Some(row.id.clone())
    }

    pub(super) fn project_entry(&self, entry: Entry<'_>, questions: &[Question]) -> InboxEvent {
        let origin = entry.origin();
        let bound = self.bound(origin);
        let marker = self.history.markers.get(&entry.id);
        let mut row = InboxEvent {
            id: entry.id,
            origin: origin.clone(),
            target: bound.cloned(),
            category: entry.category,
            kind: entry.kind.into(),
            status: if bound.is_some() {
                "recorded"
            } else {
                "historical"
            }
            .into(),
            text: String::new(),
            timestamp_ms: entry.stamp_ns.and_then(timestamp_ms),
            actor: "host".into(),
            actor_id: None,
            parent_id: None,
            correlation_id: None,
            question_id: None,
            answer: None,
            final_message_id: None,
            evidence_id: None,
            verified: false,
            delivered: false,
            read: marker.is_some(),
            acknowledged: marker == Some(&EventMarker::Acknowledged),
            application_action: None,
            permission_audit: None,
            accepted_by_user: false,
        };
        match entry.source {
            Source::Application(review) => review.project(self, &mut row),
            Source::Turn(t) => {
                row.parent_id.clone_from(&t.parent);
                let (status, text) = match t.stage {
                    Stage::Started => ("started", "Provider confirmed turn start"),
                    Stage::Settled(None) => ("not_submitted", "Turn ended before submission"),
                    Stage::Settled(Some(Outcome::Completed)) => ("completed", "Turn completed"),
                    Stage::Settled(Some(Outcome::Failed)) => ("failed", "Turn failed"),
                    Stage::Settled(Some(Outcome::Interrupted)) if t.denied => (
                        "interrupted",
                        "Command denied. Codex ended the turn without running it.",
                    ),
                    Stage::Settled(Some(Outcome::Interrupted)) => {
                        ("interrupted", "Turn interrupted")
                    }
                };
                row.status = status.into();
                row.text = text.into();
            }
            Source::Assignment(t) => {
                if let Some(chat) = self.chats.get(&t.conversation_id)
                    && let Ok(Some(task)) = self.tree.task(&chat.agent.target)
                {
                    row.parent_id = task
                        .transfers
                        .first()
                        .map(|x| x.from_coordinator.clone())
                        .or_else(|| chat.agent.parent_id.clone());
                    if let Some(brief) = task.briefs.first() {
                        row.text.clone_from(&brief.scope);
                    }
                }
            }
            Source::Permission(p) | Source::Choice(p, _) => {
                row.parent_id.clone_from(&p.parent);
                row.question_id = Some(p.id.clone());
                row.correlation_id = Some(permission_id(origin, &p.id));
                row.target = bound.filter(|t| *t == origin).cloned();
                row.permission_audit = Some(PermissionAudit {
                    reason: p.reason,
                    choice: p.choice.map(|(choice, _)| choice),
                    decided_at_ms: p.choice.map(|(_, ns)| ns / 1_000_000),
                    closed_at_ms: p.resolved_ms,
                });
                if let Source::Choice(_, choice) = entry.source {
                    row.target = None;
                    row.actor = "human".into();
                    // Resolution also covers expiry. Describe the human choice
                    // and the request lifecycle without claiming execution.
                    let decision = match choice {
                        PermissionChoice::Approved => "Chose to approve the request.",
                        PermissionChoice::Denied => "Chose to decline the request.",
                        PermissionChoice::Once => "Chose to allow this tool once.",
                        PermissionChoice::Session => {
                            "Chose to allow this tool for the Codex session."
                        }
                    };
                    let status = if p.resolved_ms.is_some() {
                        "It is now closed."
                    } else {
                        "Awaiting confirmation."
                    };
                    row.text = format!("{decision} {status}");
                } else {
                    row.actor = "provider".into();
                    row.text.clone_from(&p.text);
                    let live = questions
                        .iter()
                        .find(|q| q.kind == "permission" && q.id == p.id && q.target == *origin);
                    row.status = if p.resolved_ms.is_some() {
                        "resolved"
                    } else if let Some(q) = live
                        && (q.status != "pending" || self.actionable(q))
                    {
                        &q.status
                    } else {
                        "uncertain"
                    }
                    .into();
                    if row.status != "pending" {
                        row.target = None;
                    }
                }
            }
            Source::Fact(f) => {
                let e = &f.envelope;
                row.parent_id.clone_from(&e.parent_id);
                row.correlation_id = Some(e.correlation_id.clone());
                row.text.clone_from(&e.summary);
                match entry.kind {
                    "question" => {
                        row.question_id = row.correlation_id.clone();
                        row.answer = self.tree.saved_answer(f).map(str::to_owned);
                        let q = questions.iter().find(|q| {
                            q.kind == "question"
                                && q.id == e.correlation_id
                                && same_assignment(&q.target, origin)
                        });
                        row.status = match q {
                            Some(q) if q.status != "pending" || self.actionable(q) => &q.status,
                            _ => "superseded",
                        }
                        .into();
                        if row.status == "unavailable" {
                            row.target = None;
                            if let Some(q) = q
                                && let Err(reason) = self.check_reporting_route(&q.target)
                            {
                                row.text.push_str("\n\n");
                                row.text.push_str(&reason);
                            }
                        }
                    }
                    "decision" => row.question_id.clone_from(&e.artifact),
                    "reply" => {
                        row.question_id = self
                            .tree
                            .facts()
                            .find(|v| {
                                v.envelope.kind == "human-decision"
                                    && v.envelope.correlation_id == e.correlation_id
                                    && same_assignment(&v.origin, origin)
                            })
                            .and_then(|v| v.envelope.artifact.clone());
                    }
                    _ => row.evidence_id.clone_from(&e.artifact),
                }
                if let Some(id) = &row.evidence_id {
                    row.verified = self.tree.verified(origin, id);
                    row.accepted_by_user = self.accepted_by_user(id);
                    row.delivered = entry.kind == "delivery"
                        || self.tree.facts().any(|fact| {
                            fact.envelope.kind == "final-disposition"
                                && fact.envelope.artifact.as_ref() == Some(id)
                                && same_assignment(&fact.origin, origin)
                        });
                }
                if entry.kind == "result" {
                    row.final_message_id = row
                        .evidence_id
                        .as_deref()
                        .and_then(|id| self.final_message_id(origin, id));
                    row.status = if bound.is_none() {
                        "superseded"
                    } else if !row.verified {
                        "revoked"
                    } else if row.delivered {
                        "delivered"
                    } else {
                        "verified"
                    }
                    .into();
                } else if bound.is_some() && row.category == EventCategory::Update {
                    row.status = "reported".into();
                }
                // The envelope sender is the task subject for both human
                // answers and parent validation. It is not a general author.
                match entry.kind {
                    "decision" => row.actor = "human".into(),
                    "delivery" if row.accepted_by_user => row.actor = "human".into(),
                    "delivery" => {
                        row.actor = "agent".into();
                        row.actor_id.clone_from(&e.parent_id);
                    }
                    "cancellation" if f.declined_by_user() => row.actor = "human".into(),
                    "cancellation" | "retirement" | "note" => {}
                    "blocked" | "failed" => match self.history.reporter(f) {
                        Some(Reporter::Host) => {}
                        Some(Reporter::Agent) => {
                            row.actor = "agent".into();
                            row.actor_id = Some(origin.conversation_id.clone());
                        }
                        None => row.actor = "unknown".into(),
                    },
                    "evidence" | "result"
                        if row
                            .evidence_id
                            .as_ref()
                            .is_some_and(|id| self.ledger.user_reply(id)) =>
                    {
                        row.actor = "human".into();
                    }
                    "evidence" | "result"
                        if row
                            .evidence_id
                            .as_ref()
                            .is_some_and(|id| self.ledger.service_authored(id)) => {}
                    _ => {
                        row.actor = "agent".into();
                        row.actor_id = Some(origin.conversation_id.clone());
                    }
                }
            }
        }
        row
    }
}
