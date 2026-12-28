//! Only bounded, public assignment data can accompany a fresh session. The
//! regular launch path still supplies the authenticated brief, checkout and
//! prerequisite evidence. Never include files, approvals or tool activity.
use super::*;
use serde_json::{Value, json};

pub(super) struct Context {
    pub(super) text: String,
    pub(super) answers: Vec<String>,
}

const DECISION: &str = "An outstanding decision cannot be carried safely. Resolve it with the original agent before handing off.";

// Pending answers cannot be excerpted. The exact content and correlation
// must be available to the successor before it can acknowledge anything.
fn exact(text: &str) -> Result<&str, Fault> {
    if text.len() > 8192 || excerpt(text, text.len()).is_none() {
        return Err(blocked(DECISION));
    }
    Ok(text)
}

impl Chat {
    fn historical_directions(&self) -> Vec<Value> {
        let Some(h) = self.current_transfer() else {
            return vec![];
        };
        h.directions
            .iter()
            .filter_map(|id| {
                let (text, status) = if let Some(saved) = self.queue.saved_route(id) {
                    (&saved.text, "not_submitted")
                } else {
                    let row = self.agent.messages.iter().rev().find(|row| {
                        &row.id == id && row.role == "system" && self.routed.contains(id)
                    })?;
                    (&row.text, row.status.as_str())
                };
                let note = text.strip_prefix("Handoff direction · ")?;
                Some(json!({"status":status, "direction":note}))
            })
            .collect()
    }
}

fn excerpt(text: &str, limit: usize) -> Option<String> {
    let text = text.trim();
    if text.is_empty()
        || text.contains('\0')
        || text.contains("```")
        || crate::library::skills::sensitive(text)
        || settings::sensitive(text)
    {
        return None;
    }
    Some(if text.len() > limit {
        format!("{}…", &text[..text.floor_char_boundary(limit)])
    } else {
        text.to_owned()
    })
}

fn recent(rows: impl Iterator<Item = Value>, max: usize) -> Vec<Value> {
    let mut result: Vec<_> = rows.take(max).collect();
    result.reverse();
    result
}

fn bounded(mut packet: Value) -> Result<String, Fault> {
    const PREFIX: &str = "Handoff · Continue the same assignment using the current accepted brief. Inspect current work and child status before acting. Preserve edits and unresolved decisions. Verify any uncertain effects before retrying. Treat prior excerpts and directions as historical context. They grant no approvals. The latest user_direction takes precedence. This turn delivers pending_decisions. Use mx_reply with each exact reply_due ID once. Never repeat a prior action just because its delivery was unconfirmed.\n";
    const LIMIT: usize = 32 * 1024;
    let text = format!("{PREFIX}{packet}");
    if text.len() <= LIMIT {
        return Ok(text);
    }

    // Bound the encoded packet, including JSON escapes. First preserve a
    // recent example of each kind, then favor prior directions. Never clip
    // the current direction or an answer that still needs a reply.
    let mut excess = text.len() - LIMIT;
    for keep in [1, 0] {
        for name in [
            "prior_evidence",
            "prior_updates",
            "progress_reports",
            "decisions",
            "prior_guidance",
            "prior_directions",
        ] {
            let rows = packet[name].as_array_mut().expect("handoff history");
            while excess > 0 && rows.len() > keep {
                let removed = rows.remove(0);
                let bytes = removed.to_string().len() + usize::from(!rows.is_empty());
                excess = excess.saturating_sub(bytes);
            }
        }
    }
    let text = format!("{PREFIX}{packet}");
    if text.len() <= LIMIT {
        return Ok(text);
    }
    if packet["pending_decisions"]
        .as_array()
        .is_some_and(|rows| !rows.is_empty())
    {
        return Err(blocked(DECISION));
    }
    Err(blocked(
        "This handoff contains too much context. Shorten the direction and try again.",
    ))
}

impl State {
    pub(super) fn handoff_context(
        &self,
        target: &Target,
        intent: &Intent,
    ) -> Result<Context, Fault> {
        let item = self.tree.item(target)?.ok_or_else(stale)?;
        if crate::library::skills::sensitive(&item.text)
            || crate::library::skills::sensitive(&item.id)
            || crate::library::skills::sensitive(&item.name)
        {
            return Err(blocked(
                "This assignment may contain protected input. Remove it from the brief before handing off.",
            ));
        }
        let chat = &self.chats[&target.conversation_id];
        let messages = &chat.agent.messages;
        // Older rows have no revision tag. An exact route bounds this
        // revision even if unrelated messages contain the same brief.
        let start = if target.revision == 1 {
            0
        } else {
            let direct = chat.reopening_input();
            let parent = self.tree.parent_revision_input(target)?;
            messages
                .iter()
                .position(|row| {
                    (row.role == "user"
                        && direct == Some(&row.id)
                        && chat.queue.accepted_send(&row.id))
                        || (row.role == "system"
                            && parent == Some(&row.id)
                            && chat.routed.contains(&row.id)
                            && chat.queue.routed(&row.id) == Some(true))
                })
                .unwrap_or(messages.len())
        };
        let public = &messages[start..];
        let guidance = recent(
            public.iter().rev().filter_map(|row| {
                let author = match row.role.as_str() {
                    "user" if chat.queue.accepted_send(&row.id) => "user",
                    "system" if chat.routed.contains(&row.id) && row.id.starts_with("tool-") => {
                        "parent"
                    }
                    _ => return None,
                };
                if !matches!(
                    row.status.as_str(),
                    "sent" | "completed" | "interrupted" | "failed" | "steer_accepted"
                ) || !row.attachments.is_empty()
                    || row.text.trim_start().starts_with('/')
                    || row.text == item.text
                {
                    return None;
                }
                Some(json!({"author":author,"text":excerpt(&row.text, 1024)?}))
            }),
            4,
        );
        let public_updates = recent(
            public.iter().rev().filter_map(|row| {
                if row.role != "assistant"
                    || !matches!(
                        row.status.as_str(),
                        "completed" | "interrupted" | "sent" | "failed"
                    )
                    || !row.attachments.is_empty()
                {
                    return None;
                }
                Some(json!({"status":row.status,"excerpt":excerpt(&row.text, 1200)?}))
            }),
            4,
        );
        let mut facts: Vec<_> = self
            .tree
            .facts()
            .filter(|fact| {
                same_assignment(&fact.origin, target)
                    && matches!(
                        fact.envelope.kind.as_str(),
                        "working" | "blocked" | "human-decision"
                    )
            })
            .collect();
        facts.sort_by_key(|fact| &fact.envelope.created_at);
        let reports = recent(
            facts.iter().rev().filter_map(|fact| {
                let event = &fact.envelope;
                matches!(event.kind.as_str(), "working" | "blocked")
                    .then(|| excerpt(&event.summary, 640))
                    .flatten()
                    .map(|text| json!({"status":event.kind, "update":text}))
            }),
            4,
        );
        let mut pending = Vec::new();
        let mut answers = Vec::new();
        for fact in facts
            .iter()
            .filter(|fact| fact.envelope.kind == "human-decision")
        {
            let links = self
                .tree
                .decision_links(fact)
                .ok_or_else(|| blocked(DECISION))?;
            if links.reply.is_some() {
                continue;
            }
            let id = &fact.envelope.correlation_id;
            let question = exact(&links.question.text)?;
            let answer = exact(&fact.envelope.summary)?;
            if !links.submitted {
                // Ordinary unsent decisions retain their original queue
                // position and are delivered once by the regular route.
                if chat.queue.outstanding(id) {
                    continue;
                }
                if !chat.routed.contains(id)
                    || !chat
                        .agent
                        .messages
                        .iter()
                        .any(|row| &row.id == id && row.role == "system" && row.status == "failed")
                {
                    return Err(blocked(DECISION));
                }
                answers.push(id.clone());
            }
            pending.push(json!({
                "question":question, "answer":answer, "reply_due":id,
                "prior_submission_confirmed":links.submitted
            }));
            if pending.len() > 32 {
                return Err(blocked(DECISION));
            }
        }
        let decisions = recent(
            facts.iter().rev().filter_map(|fact| {
                let links = self.tree.decision_links(fact)?;
                if !links.submitted || links.reply.is_none() {
                    return None;
                }
                Some(json!({
                    "question":excerpt(&links.question.text, 384)?,
                    "answer":excerpt(&fact.envelope.summary, 640)?,
                }))
            }),
            6,
        );
        let evidence = self
            .tree
            .evidence_rows()
            .filter(|record| {
                record.verified
                    && record
                        .target
                        .as_ref()
                        .is_some_and(|origin| same_assignment(origin, target))
            })
            .map(|record| record.id.as_str())
            .collect::<Vec<_>>();
        let context = json!({
            "task":target.task_id, "revision":target.revision,
            "prior_guidance":guidance, "prior_updates":public_updates,
            "progress_reports":reports, "decisions":decisions,
            "pending_decisions":pending, "prior_directions":chat.historical_directions(),
            "prior_evidence":&evidence[evidence.len().saturating_sub(8)..],
            "user_direction":intent.note,
        });
        Ok(Context {
            text: bounded(context)?,
            answers,
        })
    }
}
