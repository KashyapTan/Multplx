//! Optional, read-only detail on an explicit mx_inspect call. Never project
//! transcript rows, prompt content, provider IDs, or UI reading state.
use super::*;
use serde_json::{Value, json};
use std::collections::BTreeSet;

const LIMIT: usize = 32;

#[derive(Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Observation {
    TurnInterruptedCauseUnknown,
    TurnInterruptedByConfirmedCommandDenial,
    TurnFailed,
    TurnNotSubmitted,
    PermissionPending,
    PermissionUncertain,
    PermissionClosed,
    ApprovalChosenExecutionUnverified { closed: bool },
    DeclineChosen { closed: bool },
}

impl State {
    pub(in crate::host) fn add_recent_outcomes(
        &self,
        actor: &Target,
        snapshot: &Snapshot,
        view: &mut Value,
    ) -> Result<(), String> {
        let subjects: BTreeMap<_, _> = crate::tools::outcome_targets(snapshot, actor)?
            .into_iter()
            .filter(|(_, t)| {
                self.same_session(actor, t)
                    && self.bound(t) == Some(*t)
                    && (*t == actor || self.tree.parent(t).ok().flatten() == Some(actor))
            })
            .map(|(index, target)| (target.conversation_id.as_str(), (index, target)))
            .collect();
        let subject = |origin: &Target| {
            subjects
                .get(origin.conversation_id.as_str())
                .filter(|(_, current)| same_assignment(current, origin))
                .copied()
        };

        // Keep ordinary successful turns and progress traffic out of this
        // window. Use observation time, with an internal key only as tie-break.
        let mut events = BTreeMap::new();
        let mut truncated = false;
        for (id, turn) in &self.history.turns {
            let Some((index, _)) = subject(&turn.origin) else {
                continue;
            };
            let event = match turn.stage {
                Stage::Settled(Some(Outcome::Interrupted)) if turn.denied => {
                    Observation::TurnInterruptedByConfirmedCommandDenial
                }
                Stage::Settled(Some(Outcome::Interrupted)) => {
                    Observation::TurnInterruptedCauseUnknown
                }
                Stage::Settled(Some(Outcome::Failed)) => Observation::TurnFailed,
                Stage::Settled(None) => Observation::TurnNotSubmitted,
                _ => continue,
            };
            events.insert((turn.observed_ns, id), (index, &turn.origin, event));
            if events.len() > LIMIT {
                events.pop_first();
                truncated = true;
            }
        }
        for (id, prompt) in &self.history.permissions {
            let Some((index, _)) = subject(&prompt.origin) else {
                continue;
            };
            let closed = prompt.resolved_ms.is_some();
            let (stamp, event) = match prompt.choice {
                Some((
                    PermissionChoice::Approved | PermissionChoice::Once | PermissionChoice::Session,
                    at,
                )) => (
                    at,
                    Observation::ApprovalChosenExecutionUnverified { closed },
                ),
                Some((PermissionChoice::Denied, at)) => (at, Observation::DeclineChosen { closed }),
                None => {
                    // Legacy prompts with no observation time have no place
                    // in an ordered history. Closed includes expiry.
                    let Some(at) = prompt.requested_ns else {
                        continue;
                    };
                    let pending = self.chats[&prompt.origin.conversation_id]
                        .permissions
                        .iter()
                        .any(|q| {
                            q.target == prompt.origin && q.id == prompt.id && self.actionable(q)
                        });
                    (
                        at,
                        if closed {
                            Observation::PermissionClosed
                        } else if pending {
                            Observation::PermissionPending
                        } else {
                            Observation::PermissionUncertain
                        },
                    )
                }
            };
            events.insert((stamp, id), (index, &prompt.origin, event));
            if events.len() > LIMIT {
                events.pop_first();
                truncated = true;
            }
        }
        // Turn groups are local to this response. An approval is a human
        // choice, never a receipt that the approved operation ran.
        let mut groups = BTreeMap::new();
        let mut previous = None;
        let mut rows = Vec::new();
        for ((stamp, _), (index, origin, event)) in events.into_iter().rev() {
            let next = groups.len();
            let group = groups.entry((index, &origin.execution_id)).or_insert(next);
            rows.push(json!({"agent_index":index,"turn_group":group,
                "same_time_as_previous":previous == Some(stamp),"event":event}));
            previous = Some(stamp);
        }

        // One latest record per current assignment. Evidence can be recorded
        // even when a pending follow-up prevents a Done proposal settling.
        let mut seen = BTreeSet::new();
        let mut results = Vec::new();
        for proof in snapshot.evidence.iter().rev() {
            let Some((index, current)) = proof.target.as_ref().and_then(subject) else {
                continue;
            };
            if !seen.insert(index)
                || !proof.verified
                || !self.tree.verified(current, &proof.id)
                || proof.id.len() != 64
                || !proof.id.bytes().all(|b| b.is_ascii_hexdigit())
            {
                continue;
            }
            if results.len() == LIMIT {
                truncated = true;
                break;
            }
            let status = if self.tree.completion(current)? != Some(&proof.id) {
                "recorded_without_confirmed_completion"
            } else if self.tree.delivered(current)? {
                "delivered"
            } else {
                "done_awaiting_delivery"
            };
            results.push(json!({"agent_index":index,"evidence_id":proof.id,"status":status}));
        }
        if !rows.is_empty() || !results.is_empty() {
            view["recent_outcomes"] = json!({
                "exceptions_and_permissions_newest_first":rows,
                "latest_evidence_newest_first":results,
                "truncated":truncated
            });
            // Never displace existing inspection data or fail a previously valid call.
            if view.to_string().len() > crate::tools::MAX_INSPECT_BYTES
                && let Some(object) = view.as_object_mut()
            {
                object.remove("recent_outcomes");
                return Ok(());
            }
        }
        // A settled reply that the user could explicitly accept is still
        // missing a report. Restrict this hint to routed work for the direct
        // parent. Never return the text or convert it to evidence.
        let mut unreported = Vec::new();
        let mut more = false;
        for agent in &snapshot.agents {
            let Some((index, current)) = subject(&agent.target) else {
                continue;
            };
            if current == actor
                || agent.state != "idle"
                || agent.completion_blocker.is_some()
                || agent.pending_application_approval != Some(false)
                || !matches!(self.tree.completion(current), Ok(None))
                || !self.history.completed_turn(current)
            {
                continue;
            }
            let Some(chat) = self.chats.get(&current.conversation_id) else {
                continue;
            };
            let input = chat
                .agent
                .messages
                .iter()
                .rev()
                .find(|m| m.role == "user" || chat.routed.contains(&m.id));
            if input.is_some_and(|m| chat.routed.contains(&m.id) && !m.id.starts_with("peer-in-")) {
                if unreported.len() == LIMIT {
                    more = true;
                    break;
                }
                unreported.push(index);
            }
        }
        if !unreported.is_empty() {
            view["unreported_replies"] = json!({
                "agent_indices":unreported, "truncated":more,
                "guidance":"These turns ended with a private reply and no completion report. The assignments remain open. If a report is needed and you have not asked yet, use mx_send once to request verified results and status through the child's reporting tools. Never poll or infer success."
            });
            if view.to_string().len() > crate::tools::MAX_INSPECT_BYTES
                && let Some(object) = view.as_object_mut()
            {
                object.remove("unreported_replies");
            }
        }
        Ok(())
    }
}
