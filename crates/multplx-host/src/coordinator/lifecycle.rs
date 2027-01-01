use super::*;
use crate::queue::Message;
use channel::message;
use multplx_domain::lifecycle::subagent_model::OwnershipTransfer;

const REVISED: &str = "Revised assignment ";

pub(super) fn report_notice(
    actor: &Target,
    id: &str,
    kind: &str,
    text: &str,
    evidence_id: Option<&str>,
) -> Message {
    let reference = evidence_id.map_or_else(String::new, |e| format!(" Evidence {e}."));
    message(
        key("notice", &[&actor.home_id, id]),
        format!(
            "Task {} in {} reported {kind}.{reference} Inspect current evidence before acting.\n{text}",
            actor.task_id, actor.conversation_id
        ),
    )
}

fn decline_id(target: &Target) -> String {
    key(
        "decline",
        &[&target.attempt_id, &target.revision.to_string()],
    )
}

impl Wake {
    pub(crate) fn declined_by_user(&self) -> bool {
        self.envelope.kind == "final-disposition"
            && self.envelope.artifact.is_none()
            && self.envelope.correlation_id == decline_id(&self.origin)
    }
}

impl Tree {
    pub fn children(&self, target: &Target) -> Result<Vec<Target>> {
        self.node(target)?;
        Ok(self
            .nodes
            .values()
            .filter(|n| n.parent.as_ref() == Some(&target.conversation_id))
            .map(|n| n.target.clone())
            .collect())
    }

    pub fn completion(&self, target: &Target) -> Result<Option<&str>> {
        Ok(match &self.node(target)?.phase {
            Phase::Done(id) | Phase::Delivered(id) => Some(id),
            _ => None,
        })
    }

    pub fn delivered(&self, target: &Target) -> Result<bool> {
        Ok(matches!(self.node(target)?.phase, Phase::Delivered(_)))
    }

    pub fn state(&self, target: &Target) -> Result<&'static str> {
        let node = self.node(target)?;
        Ok(match node.phase {
            Phase::Open
                if node.inbox.waiting_for_human(target)
                    || !node.dependencies.iter().all(|d| self.current_completion(d)) =>
            {
                "blocked"
            }
            Phase::Open => "idle",
            Phase::Done(_) | Phase::Delivered(_) => "completed",
            Phase::Failed => "failed",
            Phase::Cancelled => "cancelled",
            Phase::Retired => "retired",
        })
    }

    /// New work needs a live reporting chain. Never apply this gate to
    /// settlement, which must remain possible after an ancestor fails.
    pub(crate) fn check_reporting_route(
        &self,
        target: &Target,
        archived: impl Fn(&Target) -> bool,
    ) -> Result<()> {
        let mut next = self.node(target)?.parent.as_ref();
        for _ in 0..self.nodes.len() {
            let Some(id) = next else { return Ok(()) };
            let node = self
                .nodes
                .get(id)
                .ok_or("Missing coordinator. Review the assignment in Tasks.")?;
            if node.phase != Phase::Open {
                return Err("A coordinator has closed. Review any finished result or cancel outstanding work in Tasks. Ask the orchestrator for a new assignment.".into());
            }
            if archived(&node.target) {
                return Err(
                    "Restore the archived coordinator in Tasks before sending more work.".into(),
                );
            }
            next = node.parent.as_ref();
        }
        Err("The reporting route is invalid. Review the assignment in Tasks.".into())
    }

    fn children_settled(&self, target: &Target) -> Result<()> {
        for child in self.children(target)? {
            let node = self.node(&child)?;
            if node.admitted
                || !matches!(
                    node.phase,
                    Phase::Delivered(_) | Phase::Cancelled | Phase::Retired
                )
            {
                return Err(format!("unsettled child {}", child.conversation_id));
            }
        }
        Ok(())
    }

    fn verify_parent(&self, parent: &Target, child: &Target) -> Result<()> {
        self.open(parent)?;
        if self.parent(child)? != Some(parent) {
            return Err("only the current parent may act".into());
        }
        Ok(())
    }

    /// Only accept evidence from the trusted ledger. Historical entries remain
    /// readable by their original binding after an assignment is superseded.
    pub fn record(&mut self, actor: &Target, evidence: Evidence) -> Result<()> {
        self.open(actor)?;
        if !evidence.verified || evidence.target.as_ref() != Some(actor) {
            return Err("evidence requires verified current binding".into());
        }
        if let Some(previous) = self.artifacts.get(&evidence.id) {
            if previous == &evidence {
                return Ok(());
            }
            return Err("conflicting evidence id".into());
        }
        self.relay(
            actor,
            &evidence.id,
            "evidence",
            &evidence.summary,
            Some(&evidence.id),
            Disposition::Handled,
        )?;
        self.artifact_order.push(evidence.id.clone());
        self.artifacts.insert(evidence.id.clone(), evidence);
        Ok(())
    }

    pub fn evidence(&self) -> Vec<Evidence> {
        self.evidence_rows().cloned().collect()
    }

    pub(crate) fn evidence_rows(&self) -> impl Iterator<Item = &Evidence> {
        self.artifact_order.iter().map(|id| &self.artifacts[id])
    }

    fn verify_artifact(&self, actor: &Target, id: &str) -> Result<()> {
        let evidence = self.artifacts.get(id).ok_or("missing verified evidence")?;
        if !evidence.verified
            || !evidence
                .target
                .as_ref()
                .is_some_and(|t| same_assignment(t, actor))
        {
            return Err("unverified or historical evidence".into());
        }
        Ok(())
    }

    /// The host's service timer path alone may call this after revalidating
    /// the arm and recording the timing artifact.
    pub fn finish_hold(
        &mut self,
        actor: &Target,
        id: &str,
        text: &str,
        evidence_id: &str,
    ) -> Result<Option<Message>> {
        if self.item(actor)?.is_none_or(|a| a.hold_seconds == 0) {
            return Err("no accepted hold".into());
        }
        self.report_event(actor, id, "done", text, Some(evidence_id), true)
    }

    pub fn report(
        &mut self,
        actor: &Target,
        id: &str,
        status: &str,
        text: &str,
        evidence_id: Option<&str>,
    ) -> Result<Option<Message>> {
        if status == "done" && self.item(actor)?.is_some_and(|a| a.hold_seconds > 0) {
            return Err("only verified timer expiry may complete a hold".into());
        }
        self.report_event(actor, id, status, text, evidence_id, true)
    }

    /// A user already accepted this reply. Record it on the parent channel
    /// without starting another paid turn to ask for a second acceptance.
    pub(crate) fn accept_reply(&mut self, actor: &Target, id: &str, evidence: &str) -> Result<()> {
        self.report_event(
            actor,
            id,
            "done",
            "User accepted the final reply as the report.",
            Some(evidence),
            false,
        )?;
        Ok(())
    }

    fn report_event(
        &mut self,
        actor: &Target,
        id: &str,
        status: &str,
        text: &str,
        evidence_id: Option<&str>,
        notify: bool,
    ) -> Result<Option<Message>> {
        let node = self.open(actor)?;
        self.parent(actor)?
            .ok_or("main is the delivery destination")?;
        let kind = match status {
            "progress" | "working" => "working",
            "blocked" => "blocked",
            "failed" => "failed",
            "done" => "done",
            _ => return Err("invalid report status".into()),
        };
        if let Some(evidence) = evidence_id {
            self.verify_artifact(actor, evidence)?;
        }
        let phase = match kind {
            "done" => {
                if !node.dependencies.iter().all(|d| self.current_completion(d)) {
                    return Err("waiting for current dependency evidence".into());
                }
                self.children_settled(actor)?;
                if node.inbox.pending(actor) {
                    return Err("outstanding question or reply".into());
                }
                Phase::Done(evidence_id.ok_or("done requires verified evidence")?.into())
            }
            "failed" => Phase::Failed,
            _ => Phase::Open,
        };
        let notice =
            (notify && kind != "working" && self.check_reporting_route(actor, |_| false).is_ok())
                .then(|| report_notice(actor, id, kind, text, evidence_id));
        let disposition = notice.as_ref().map_or(Disposition::Handled, |m| {
            Disposition::FollowUp(m.id.clone())
        });
        if !self.relay(actor, id, kind, text, evidence_id, disposition)? {
            return Ok(None);
        }
        self.edit(actor).phase = phase;
        Ok(notice)
    }

    /// Parent validation and delivery are distinct from a worker's done
    /// report. Recheck the ledger's current checkout/artifact before calling.
    pub fn deliver(&mut self, parent: &Target, child: &Target, id: &str, text: &str) -> Result<()> {
        self.verify_parent(parent, child)?;
        self.commit_delivery(child, id, text)
    }

    /// Host only, after explicit user review and current ledger validation.
    /// Record the same durable receipt even when a coordinator can no longer
    /// act. This never authenticates a parent, reopens it or schedules work.
    pub(crate) fn accept_user_result(&mut self, child: &Target, id: &str) -> Result<()> {
        self.parent(child)?
            .ok_or("Only child assignments have results to deliver.")?;
        self.commit_delivery(child, id, "User reviewed and accepted this result.")
    }

    fn commit_delivery(&mut self, child: &Target, id: &str, text: &str) -> Result<()> {
        self.children_settled(child)?;
        let node = self.node(child)?;
        let Phase::Done(evidence) = &node.phase else {
            return Err("waiting for a current completion".into());
        };
        if node.admitted {
            return Err("child still owns a reservation".into());
        }
        self.verify_artifact(child, evidence)?;
        let evidence = evidence.clone();
        self.relay(
            child,
            id,
            "final-disposition",
            text,
            Some(&evidence),
            Disposition::Handled,
        )?;
        self.edit(child).phase = Phase::Delivered(evidence);
        Ok(())
    }

    pub(crate) fn check_cancel(&self, target: &Target) -> Result<()> {
        let node = self.node(target)?;
        if node.parent.is_none() || !matches!(node.phase, Phase::Open | Phase::Failed) {
            return Err("Only open or failed assignments can be cancelled.".into());
        }
        self.children_settled(target)
            .map_err(|_| "Settle child assignments before cancelling.".into())
    }

    pub fn cancel(&mut self, target: &Target) -> Result<()> {
        self.check_cancel(target)?;
        let id = key(
            "cancel",
            &[&target.attempt_id, &target.revision.to_string()],
        );
        self.commit_cancel(target, &id, "Cancellation accepted")
    }

    // A closed coordinator cannot revise or decline a child's report.
    // Only the user can decline it in this case. Keep the original fact and
    // artifact, with a separate disposition that never counts as delivery.
    pub(crate) fn check_decline(&self, target: &Target) -> Result<()> {
        if !matches!(self.node(target)?.phase, Phase::Done(_))
            || self.check_reporting_route(target, |_| false).is_ok()
        {
            return Err(
                "Only an unaccepted report with a closed coordinator can be declined.".into(),
            );
        }
        self.quiescent(target)
    }

    pub(crate) fn decline(&mut self, target: &Target) -> Result<()> {
        self.check_decline(target)?;
        self.commit_cancel(
            target,
            &decline_id(target),
            "User cancelled without accepting the report.",
        )
    }

    fn commit_cancel(&mut self, target: &Target, id: &str, reason: &str) -> Result<()> {
        self.relay(
            target,
            id,
            "final-disposition",
            reason,
            None,
            Disposition::Handled,
        )?;
        self.edit(target).phase = Phase::Cancelled;
        Ok(())
    }

    /// Check queues, retained checkouts and external ownership separately in
    /// the host before revoking the durable assignment.
    pub(crate) fn check_retire(&self, target: &Target) -> Result<()> {
        let node = self.node(target)?;
        if node.parent.is_none() {
            return Err("The main conversation cannot be retired.".into());
        }
        if node.live_inbox().is_some_and(|inbox| inbox.pending(target)) {
            return Err("Resolve the outstanding question and its reply in Inbox first.".into());
        }
        self.quiescent(target)?;
        match node.phase {
            Phase::Open => {
                return Err("This assignment is open. Complete or cancel it first.".into());
            }
            Phase::Done(_) => {
                return Err("This result awaits delivery. Review and deliver it first.".into());
            }
            Phase::Retired => return Err("This assignment is already retired.".into()),
            Phase::Delivered(_) | Phase::Cancelled | Phase::Failed => {}
        }
        if matches!(node.phase, Phase::Delivered(_))
            && self
                .parent(target)?
                .is_some_and(|parent| self.completion(parent).is_ok_and(|id| id.is_some()))
        {
            return Err("The coordinator result includes this child. Resolve or retire the coordinator first.".into());
        }
        if self.has_dependents(target) {
            return Err(
                "Another assignment depends on this result. Resolve or retire it first.".into(),
            );
        }
        Ok(())
    }

    pub(crate) fn check_archive(&self, target: &Target) -> Result<()> {
        let node = self.node(target)?;
        if node.live_inbox().is_some_and(|inbox| inbox.pending(target)) {
            return Err("Resolve the question and its reply in Inbox before archiving.".into());
        }
        if matches!(node.phase, Phase::Done(_)) {
            return Err("Review and deliver this result before archiving.".into());
        }
        if matches!(node.phase, Phase::Open)
            && !node
                .dependencies
                .iter()
                .all(|dep| self.current_completion(dep))
        {
            return Err("Resolve the pending prerequisites before archiving.".into());
        }
        if self.nodes.values().any(|other| {
            !matches!(
                other.phase,
                Phase::Delivered(_) | Phase::Cancelled | Phase::Retired
            ) && other
                .dependencies
                .iter()
                .any(|edge| same_assignment(edge, target))
        }) {
            return Err("Resolve assignments that depend on this work before archiving.".into());
        }
        self.quiescent(target)
    }

    pub(crate) fn has_dependents(&self, target: &Target) -> bool {
        self.nodes.values().any(|other| {
            !matches!(other.phase, Phase::Cancelled | Phase::Retired)
                && other
                    .dependencies
                    .iter()
                    .any(|edge| same_assignment(edge, target))
        })
    }

    pub fn retire(&mut self, target: &Target) -> Result<()> {
        self.check_retire(target)?;
        self.relay(
            target,
            &key("retire", &[&target.attempt_id]),
            "final-disposition",
            "Retired",
            None,
            Disposition::Handled,
        )?;
        self.edit(target).phase = Phase::Retired;
        Ok(())
    }

    pub fn follow_up(&mut self, target: &Target, id: &str, text: &str) -> Result<Target> {
        if !matches!(
            self.node(target)?.phase,
            Phase::Done(_) | Phase::Delivered(_) | Phase::Failed
        ) {
            return Err("explicit follow-up requires a finished assignment".into());
        }
        self.change(target, id, text, true)
    }

    pub fn revise(
        &mut self,
        parent: &Target,
        child: &Target,
        id: &str,
        text: &str,
    ) -> Result<Target> {
        self.verify_parent(parent, child)?;
        if !matches!(
            self.node(child)?.phase,
            Phase::Open | Phase::Done(_) | Phase::Failed
        ) {
            return Err("closed job requires explicit user follow-up".into());
        }
        self.change(child, id, text, false)
    }

    /// change() records the exact parent action in the accepted revision,
    /// including in existing homes. Never infer it from matching prose.
    pub(crate) fn parent_revision_input(&self, target: &Target) -> Result<Option<&str>> {
        let Some(a) = &self.node(target)?.assignment else {
            return Ok(None);
        };
        Ok(a.task
            .briefs
            .last()
            .filter(|b| b.revision == target.revision && b.scope == a.item.text)
            .and_then(|b| b.reason.strip_prefix(REVISED)))
    }

    fn change(&mut self, target: &Target, id: &str, text: &str, follow_up: bool) -> Result<Target> {
        check_text(text)?;
        check_id(id)?;
        self.check_reporting_route(target, |_| false)?;
        self.children_settled(target)?;
        if self.node(target)?.admitted {
            return Err("assignment has an outstanding execution".into());
        }
        let node = self.edit(target);
        let a = node.assignment.as_mut().ok_or("cannot revise main")?;
        let reason = if follow_up {
            "User follow-up "
        } else {
            REVISED
        };
        a.task.revise_assignment(
            target.revision,
            a.task.role,
            text.into(),
            vec![],
            vec![],
            format!("{reason}{id}"),
        )?;
        node.target.revision += 1;
        if let Some(domain) = &mut a.task.domain {
            domain.scope_revision = node.target.revision;
            domain.scope = text.into();
        }
        a.item.text = text.into();
        a.item.hold_seconds = 0;
        node.phase = Phase::Open;
        Ok(node.target.clone())
    }

    pub(crate) fn can_isolate_interrupt(&self, target: &Target, check_saved_answers: bool) -> bool {
        self.node(target).is_ok_and(|node| {
            node.admitted
                && matches!(node.phase, Phase::Open | Phase::Failed)
                // The caller must also prove every saved answer against its
                // never-released queue item and decision receipt.
                && (check_saved_answers || !node.inbox.pending(target))
                && !node.inbox.has_wait(target)
        })
    }

    /// The host has verified the previous lifetime and isolated local effects.
    /// A replacement attempt keeps old correlations historical. Retiring
    /// only the execution preserves the assignment and its untouched inbox.
    pub(crate) fn recover_orphan(
        &mut self,
        target: &Target,
        replace_attempt: bool,
    ) -> Result<Target> {
        let node = self.node(target)?;
        let cancelled = node.phase == Phase::Cancelled;
        if !node.admitted || !matches!(node.phase, Phase::Open | Phase::Failed | Phase::Cancelled) {
            return Err("Resolve the assignment's terminal disposition first.".into());
        }
        let execution = key(
            "recovered",
            &[&target.home_id, &target.owner_id, &target.execution_id],
        );
        let node = self.edit(target);
        // A confirmed cancellation ends this assignment. Fence the old
        // execution without creating a successor attempt or reopening it.
        if replace_attempt && !cancelled {
            if let Some(a) = &mut node.assignment {
                a.task.replace_attempt(&target.attempt_id, true)?;
                let attempt = a.task.attempt.as_ref().ok_or("No successor attempt.")?;
                node.target.attempt_id.clone_from(&attempt.id);
                node.target.generation = attempt.generation;
                if let Some(domain) = &mut a.task.domain {
                    domain.assignment_generation = attempt.generation;
                }
            } else {
                node.target.attempt_id = key("main", &[&execution]);
                node.target.generation = target
                    .generation
                    .checked_add(1)
                    .ok_or("Generation exhausted.")?;
            }
        } else if let Some(a) = &mut node.assignment {
            a.task.runtime.session_id = None;
        }
        node.admitted = false;
        node.target.execution_id = execution;
        node.target.session_id = None;
        node.target.turn_id = None;
        if !cancelled {
            node.phase = Phase::Open;
        }
        Ok(node.target.clone())
    }

    /// Requires prior host reconciliation of provider effects and worktree
    /// leases. No ordinary timeout, terminal event or steering action calls
    /// this. A transfer retains the task authority and fences the prior route.
    pub fn replace(
        &mut self,
        target: &Target,
        new_parent: &Target,
        id: &str,
        isolated: bool,
    ) -> Result<Target> {
        check_id(id)?;
        if !self.same_authority(target, new_parent) {
            return Err("Choose a parent under the same top-level conversation.".into());
        }
        let old_parent = self.parent(target)?.ok_or("cannot replace main")?.clone();
        let node = self.node(target)?;
        let parent = self.open(new_parent)?;
        self.check_reporting_route(new_parent, |_| false)?;
        parent.accepts(self.item(target)?.expect("child"))?;
        if !isolated
            || node.admitted
            || node.inbox.pending(target)
            || !matches!(node.phase, Phase::Failed | Phase::Open)
        {
            return Err("reconcile assignment before replacement".into());
        }
        self.children_settled(target)?;
        let mut route = Some(new_parent);
        while let Some(ancestor) = route {
            if ancestor == target {
                return Err("parent cycle".into());
            }
            route = self.parent(ancestor)?;
        }
        let node = self.edit(target);
        let a = node.assignment.as_mut().expect("child");
        a.task.replace_attempt(&target.attempt_id, true)?;
        let attempt = a.task.attempt.as_ref().expect("replacement attempt");
        if old_parent != *new_parent {
            a.task.transfers.push(OwnershipTransfer {
                transfer_id: id.into(),
                from_coordinator: old_parent.conversation_id,
                to_coordinator: new_parent.conversation_id.clone(),
                expected_generation: target.generation,
                accepted_generation: Some(attempt.generation),
                reason: "explicit ownership transfer".into(),
            });
            a.task.parent_id = Some(new_parent.conversation_id.clone());
            a.task.parent_home = Some(new_parent.lease_id().to_owned());
            node.parent.clone_from(&a.task.parent_id);
        }
        if let Some(domain) = &mut a.task.domain {
            domain.assignment_generation = attempt.generation;
        }
        node.target.attempt_id.clone_from(&attempt.id);
        node.target.generation = attempt.generation;
        node.target.session_id = None;
        node.target.turn_id = None;
        node.target.execution_id = key("pending", &[&attempt.id]);
        node.phase = Phase::Open;
        Ok(node.target.clone())
    }
}
