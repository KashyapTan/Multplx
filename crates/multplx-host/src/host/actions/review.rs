//! A correction never silently satisfies an older review dependency.
//! Offer a scoped compare-and-set only for a still untouched review.
use super::*;
use crate::coordinator::same_assignment;

struct Repair {
    index: usize,
    binding: String,
    text: String,
    action: Action,
}

impl State {
    fn review_correction<'a>(
        &'a self,
        actor: &Target,
        review: &Target,
        implementation: &Target,
    ) -> Result<(u64, &'a str), String> {
        for target in [review, implementation] {
            self.tree.quiescent(target)?;
            if self.tree.parent(target)? != Some(actor)
                || self.timing.active(target)
                || !self.chats.get(&target.conversation_id).is_some_and(|chat| {
                    chat.agent.target == *target
                        && !chat.agent.archived
                        && chat.no_execution_effects()
                        && chat.recovery.is_empty()
                })
            {
                return Err("Both assignments must be settled direct children.".into());
            }
        }
        let brief = self.tree.item(review)?.ok_or("Missing review brief")?;
        let source = self
            .tree
            .item(implementation)?
            .ok_or("Missing implementation brief")?;
        let [old] = self.tree.pinned_dependencies(review)? else {
            return Err("Expected a single review prerequisite.".into());
        };
        let previous = Target {
            revision: old.revision,
            ..implementation.clone()
        };
        if brief.role != "reviewer"
            || source.role != "implementer"
            || brief.project_id.is_none()
            || brief.project_id != source.project_id
            || !same_assignment(old, &previous)
            || old.revision >= implementation.revision
            || !self
                .tree
                .facts()
                .any(|w| w.envelope.kind == "failed" && same_assignment(&w.origin, old))
        {
            return Err("Expected a correction of this review's failed implementation.".into());
        }

        let chat = &self.chats[&review.conversation_id];
        let id = format!("brief-{}", review.conversation_id);
        // Release is durably recorded before checkout preparation. An empty
        // allocation alone cannot rule out a crash during Git acquisition.
        if self.tree.state(review)? != "blocked"
            || !self.tree.assignments().any(|(slot, _)| {
                same_assignment(slot, review) && slot.execution_id == review.execution_id
            })
            || review.session_id.is_some()
            || !chat.routed.contains(&id)
            || !chat.queue.original_brief(&id, &brief.text)
            || !self.projects.unallocated(review)?
            || self.attachments.has_drafts(review)?
        {
            return Err("Only an untouched, unstarted review can change its prerequisite.".into());
        }

        self.idle(implementation)?;
        let evidence = self
            .tree
            .completion(implementation)?
            .filter(|id| self.tree.verified(implementation, id))
            .ok_or("Waiting for verified implementation completion.")?;
        Ok((old.revision, evidence))
    }

    fn review_repairs(&self, actor: &Target, snapshot: &Snapshot) -> Result<Vec<Repair>, String> {
        let mut repairs = vec![];
        let children: BTreeMap<_, _> = tools::outcome_targets(snapshot, actor)?
            .into_iter()
            .filter(|(_, target)| *target != actor)
            .map(|(i, target)| (&target.conversation_id, (i, target)))
            .collect();
        for &(index, review) in children.values() {
            let Ok([old]) = self.tree.pinned_dependencies(review) else {
                continue;
            };
            let Some(&(_, implementation)) = children.get(&old.conversation_id) else {
                continue;
            };
            if old.revision >= implementation.revision {
                continue;
            }
            let Ok((revision, id)) = self.review_correction(actor, review, implementation) else {
                continue;
            };
            let paused = self.chats[&review.conversation_id].queue.paused();
            let digest = tools::digest(&(
                "review/v1",
                actor,
                review,
                implementation,
                revision,
                id,
                paused,
            ));
            let prefix = tools::REPAIR_PREFIX;
            let binding = format!("{prefix}{}", &digest[..64 - prefix.len()]);
            let text = format!(
                "Keep the original review brief and pause. Update its prerequisite from revision {revision} to verified revision {} of {} with evidence {id}.",
                implementation.revision, implementation.task_id
            );
            repairs.push(Repair {
                index,
                binding,
                text,
                action: Action::RepinReview {
                    review: review.clone(),
                    implementation: Box::new(implementation.clone()),
                    expected_old_revision: revision,
                    evidence_id: id.into(),
                },
            });
        }
        Ok(repairs)
    }

    pub(super) fn resolve_review_repair(
        &self,
        actor: &Target,
        snapshot: &Snapshot,
        binding: &str,
        text: &str,
    ) -> Result<Action, String> {
        self.review_repairs(actor, snapshot)?
            .into_iter()
            .find(|repair| repair.binding == binding && repair.text == text)
            .map(|repair| repair.action)
            .ok_or_else(|| "Review repair changed. Inspect again.".into())
    }

    pub(super) fn add_review_repairs(
        &self,
        actor: &Target,
        snapshot: &Snapshot,
        view: &mut Value,
    ) -> Result<(), String> {
        for Repair {
            index,
            binding,
            text,
            ..
        } in self.review_repairs(actor, snapshot)?
        {
            view["agents"][index]["review_repair"] = json!({
                "instruction":"If the original review still applies, call mx_revise with these exact arguments. The brief and any pause are preserved.",
                "arguments":{"binding":binding,"text":text}
            });
            if view.to_string().len() > tools::MAX_INSPECT_BYTES {
                if let Some(row) = view["agents"][index].as_object_mut() {
                    row.remove("review_repair");
                }
                break;
            }
        }
        Ok(())
    }

    pub(super) fn repin_review(
        &mut self,
        actor: &Target,
        review: &Target,
        implementation: &Target,
        expected_old_revision: u64,
        evidence_id: &str,
    ) -> Result<Value, String> {
        if self.review_correction(actor, review, implementation)?
            != (expected_old_revision, evidence_id)
        {
            return Err("Review prerequisite or evidence changed. Inspect again.".into());
        }
        let priority = self
            .tree
            .task(review)?
            .ok_or("Missing review task")?
            .schedule
            .priority;
        // Host::call commits the staged schedule and its receipt together only
        // after rechecking the complete proof chain, including checkout HEAD.
        self.tree
            .schedule(review, priority, std::slice::from_ref(implementation))?;
        self.ledger
            .verify_dependencies(&self.tree, &self.projects, review)?;
        let paused = self.chats[&review.conversation_id].queue.paused();
        Ok(json!({
            "status":"saved","paused":paused,"evidence_id":evidence_id,
            "previous_revision":expected_old_revision,"revision":implementation.revision,
            "message": if paused {"Review remains paused. Ask the user to choose Resume queue in the review conversation."}
                       else {"Review prerequisite updated. Await ordinary admission and review completion."}
        }))
    }
}
