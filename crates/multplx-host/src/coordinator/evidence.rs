//! Revision-bound evidence inside the host's atomic state transaction.
//!
//! The store commits the artifact, Tree transition and any notification
//! together. A wire Evidence is a projection only. Never accept it as proof
//! or read a path supplied by a model. Re-resolve projects at each gate.

mod reports;

use super::{Result, Tree, check_id, same_assignment};
use crate::projects::{Checkout, Projects, review::ReviewPin};
use crate::protocol::{Evidence, Target};
use multplx_domain::lifecycle::{
    delivery_evidence::{
        CheckOutcome, DeliveryCheck, DeliveryEvidence, DeliveryOutcome, EvidenceRequest,
    },
    subagent_model::{ArtifactKind, TaskRecord},
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Ledger {
    records: BTreeMap<String, Record>,
    current: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    user_acceptances: BTreeMap<String, AcceptedResult>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
enum AcceptedResult {
    Report,
    Reply,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Submission {
    pub summary: String,
    /// Inline result, stored as inert text, including any source references.
    pub artifact: Option<String>,
    pub commit: Option<String>,
    pub checks: Vec<String>,
    pub limitations: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Revision {
    path: PathBuf,
    lease: String,
    project_id: String,
    branch: String,
    base: String,
    head: String,
}

impl From<Checkout> for Revision {
    fn from(c: Checkout) -> Self {
        Self {
            path: c.path,
            lease: c.lease,
            project_id: c.project_id,
            branch: c.branch,
            base: c.base,
            head: c.head,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Binding {
    brief_digest: String,
    checkout: Option<Revision>,
    /// Pin result IDs as well as the assignment. A revised descendant cannot
    /// silently substitute a result that the parent never inspected.
    results: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Record {
    id: String,
    target: Target,
    binding: Binding,
    service: bool,
    submission: Submission,
    implementation: Option<DeliveryEvidence>,
    digest: String,
}

fn digest(value: &impl Serialize) -> Result<String> {
    let bytes = serde_json::to_vec(value).map_err(|e| e.to_string())?;
    Ok(format!("{:x}", Sha256::digest(bytes)))
}

impl Record {
    fn checksum(&self) -> Result<String> {
        digest(&(
            &self.id,
            &self.target,
            &self.binding,
            self.service,
            &self.submission,
            &self.implementation,
        ))
    }

    fn check(&self, id: &str) -> Result<()> {
        if self.id != id || self.checksum()? != self.digest {
            return Err("the retained evidence is damaged".into());
        }
        Ok(())
    }

    fn projection(&self) -> Evidence {
        Evidence {
            id: self.id.clone(),
            target: Some(self.target.clone()),
            summary: self.submission.summary.clone(),
            verified: true,
            path: None,
        }
    }
}

fn text(value: &str, max: usize) -> Result<()> {
    if value.trim().is_empty()
        || value.len() > max
        || value
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\t' | '\r'))
    {
        return Err("missing or invalid evidence text".into());
    }
    Ok(())
}

impl Submission {
    // HEAD alone cannot reveal files added after a result, including
    // a follow-up reusing an earlier commit. Check any pending claim
    // through parent delivery, preserving already accepted history.
    fn verify_pending_checkout(&self, binding: &Binding) -> Result<()> {
        if self.commit.is_some()
            && let Some(checkout) = &binding.checkout
        {
            if checkout.head == checkout.base
                && self
                    .summary
                    .strip_prefix("[no-change]")
                    .is_none_or(|reason| reason.trim().is_empty())
            {
                return Err("This worktree is still at its starting commit. If changes were required, verify and commit them here or report blocked. If no change was needed, explain why in no_change_reason or begin the summary with [no-change] and the reason.".into());
            }
            if checkout.head != checkout.base && self.summary.starts_with("[no-change]") {
                return Err("The assigned branch has commits beyond its base. Review the diff and report the actual implementation.".into());
            }
            crate::projects::review::check_sources(&checkout.path)?;
        }
        Ok(())
    }

    fn validate(
        &self,
        task: &TaskRecord,
        checkout: Option<&Revision>,
    ) -> Result<Vec<DeliveryCheck>> {
        text(&self.summary, 1024)?;
        if let Some(artifact) = &self.artifact {
            text(artifact, 65_536)?;
        }
        if !self.limitations.is_empty() {
            text(&self.limitations, 4096)?;
        }
        if task.artifact == ArtifactKind::Implementation {
            let checkout = checkout.ok_or("implementation needs a verified worktree")?;
            if self.commit.as_ref() != Some(&checkout.head) {
                return Err("The commit must match the full current HEAD of the assigned worktree. Return to the starting directory and verify the branch, diff and checks there. If your work is elsewhere, preserve both checkouts and report blocked to your parent with mx_report_status. Never substitute an unrelated HEAD.".into());
            }
            if self.checks.is_empty() {
                return Err("record checks and outcomes, including unrun checks".into());
            }
        } else if self.artifact.is_none() || self.commit.is_some() {
            return Err(
                "supply the report text as an artifact without an implementation commit".into(),
            );
        }
        if self.checks.len() > 32 {
            return Err("too many checks".into());
        }
        self.checks
            .iter()
            .enumerate()
            .map(|(index, check)| {
                text(check, 2048)?;
                let (prefix, summary) = check.split_once(':').ok_or("check outcome missing")?;
                let outcome = match prefix {
                    "passed" => CheckOutcome::Passed,
                    "failed" => CheckOutcome::Failed,
                    "not-run" | "skipped" => CheckOutcome::NotRun,
                    "unknown" => CheckOutcome::Unknown,
                    _ => return Err("unsupported check outcome".into()),
                };
                if summary.trim().is_empty() || summary.contains(['\r', '\n']) {
                    return Err("supply a single-line command and result for each check".into());
                }
                Ok(DeliveryCheck {
                    name: format!("Check {}", index + 1),
                    outcome,
                    summary: summary.trim().into(),
                    artifact: None,
                })
            })
            .collect()
    }

    fn delivery(
        &self,
        task: &TaskRecord,
        id: &str,
        actor: &Target,
        checks: Vec<DeliveryCheck>,
    ) -> Result<Option<DeliveryEvidence>> {
        let Some(commit) = &self.commit else {
            return Ok(None);
        };
        // Apply the existing domain owner to a projection of the accepted
        // task. The immutable result belongs in the host ledger, never a
        // second legacy .meta writer. No publication or merge input exists.
        let request = EvidenceRequest {
            evidence_id: id.into(),
            attempt_id: actor.attempt_id.clone(),
            attempt_generation: actor.generation,
            brief_revision: actor.revision,
            commit: commit.clone(),
            checks,
            review: None,
            limitations: self
                .limitations
                .lines()
                .filter(|s| !s.trim().is_empty())
                .map(str::to_owned)
                .collect(),
            pr_url: None,
            outcome: DeliveryOutcome::EvidenceUpdated,
            observed_at: OffsetDateTime::now_utc()
                .format(&Rfc3339)
                .map_err(|e| e.to_string())?,
            mark_current: true,
            expected_current_commit: task.delivery.current_commit.clone(),
        };
        task.clone().apply_delivery_evidence(&request).map(Some)
    }
}

impl Ledger {
    /// Passive display only. Retained evidence does not prove completion.
    pub(crate) fn recorded_by_assignment(&self, target: &Target) -> bool {
        self.current
            .get(&target.conversation_id)
            .and_then(|id| self.records.get(id))
            .is_some_and(|record| !record.service && same_assignment(&record.target, target))
    }

    pub(crate) fn service_authored(&self, id: &str) -> bool {
        self.records.get(id).is_some_and(|record| record.service)
    }

    /// Called only for a provider tool from the authenticated active turn.
    pub fn record(
        &mut self,
        tree: &Tree,
        projects: &Projects,
        actor: &Target,
        id: &str,
        submission: Submission,
    ) -> Result<Evidence> {
        if actor.session_id.is_none() || actor.turn_id.is_none() {
            return Err("worker evidence requires an active turn".into());
        }
        self.insert(tree, projects, actor, id, submission, false)
    }

    /// Attribute acceptance by the exact proof, independent of user-visible
    /// report text and later follow-ups in the same conversation.
    pub(crate) fn record_user_acceptance(&mut self, id: String, from_reply: bool) {
        let source = if from_reply {
            AcceptedResult::Reply
        } else {
            AcceptedResult::Report
        };
        self.user_acceptances.insert(id, source);
    }

    pub(crate) fn accepted_by_user(&self, id: &str) -> bool {
        self.user_acceptances.contains_key(id)
    }

    pub(crate) fn user_reply(&self, id: &str) -> bool {
        matches!(self.user_acceptances.get(id), Some(AcceptedResult::Reply))
    }

    /// Only a direct human action or its bound approval may accept a settled
    /// text reply. Preserve its provenance and the usual ledger bindings.
    pub(crate) fn accept_reply(
        &mut self,
        tree: &Tree,
        projects: &Projects,
        actor: &Target,
        id: &str,
        reply: String,
    ) -> Result<Evidence> {
        if actor.turn_id.is_some() || self.recorded_by_assignment(actor) {
            return Err("Review the existing result before completing.".into());
        }
        self.insert(
            tree,
            projects,
            actor,
            id,
            Submission {
                summary: "User accepted the final reply as the report.".into(),
                artifact: Some(reply),
                commit: None,
                checks: vec![],
                limitations:
                    "Acceptance covers the reply only. No implementation or checks were verified."
                        .into(),
            },
            false,
        )
    }

    /// Only the host timing owner calls this after it verifies the arm and
    /// deadline. Expiry can occur after the worker has ended its turn.
    pub fn record_hold(
        &mut self,
        tree: &Tree,
        projects: &Projects,
        actor: &Target,
        id: &str,
        summary: &str,
        artifact: &str,
    ) -> Result<Evidence> {
        let submission = Submission {
            summary: summary.into(),
            artifact: Some(artifact.into()),
            commit: None,
            checks: vec![],
            limitations: String::new(),
        };
        self.insert(tree, projects, actor, id, submission, true)
    }

    fn insert(
        &mut self,
        tree: &Tree,
        projects: &Projects,
        actor: &Target,
        id: &str,
        submission: Submission,
        service: bool,
    ) -> Result<Evidence> {
        check_id(id)?;
        tree.open(actor)?;
        let task = tree
            .task(actor)?
            .ok_or("evidence needs an accepted assignment")?;
        let item = tree.item(actor)?.ok_or("missing brief")?;
        if (item.hold_seconds > 0) != service {
            return Err("timed work needs the matching service completion".into());
        }
        let id = digest(&(&actor.home_id, id, service))?;
        let (binding, linked) = self.binding(tree, projects, actor)?;
        self.verify_all(tree, projects, linked)?;
        let checks = submission.validate(task, binding.checkout.as_ref())?;
        submission.verify_pending_checkout(&binding)?;
        if let Some(previous) = self.records.get(&id) {
            previous.check(&id)?;
            if previous.target != *actor
                || previous.binding != binding
                || previous.submission != submission
                || self.current.get(&actor.conversation_id) != Some(&id)
            {
                return Err("evidence request changed or superseded".into());
            }
            return Ok(previous.projection());
        }
        let implementation = submission.delivery(task, &id, actor, checks)?;
        let mut record = Record {
            id: id.clone(),
            target: actor.clone(),
            binding,
            service,
            submission,
            implementation,
            digest: String::new(),
        };
        record.digest = record.checksum()?;
        let projection = record.projection();
        self.current
            .insert(actor.conversation_id.clone(), id.clone());
        self.records.insert(id, record);
        Ok(projection)
    }

    fn binding(
        &self,
        tree: &Tree,
        projects: &Projects,
        actor: &Target,
    ) -> Result<(Binding, Vec<Target>)> {
        let item = tree.item(actor)?.ok_or("missing evidence assignment")?;
        let task = tree.task(actor)?.ok_or("missing task metadata")?;
        let checkout = projects.checkout(actor)?;
        if item.role == "reviewer" && !tree.delivered(actor)? {
            let pin = self.review_pin(tree, actor)?;
            projects.check_review(actor, pin.as_ref(), checkout.as_ref())?;
        }
        let checkout = checkout.map(Revision::from);
        if item.project_id.as_ref() != checkout.as_ref().map(|c| &c.project_id) {
            return Err("checkout does not match the accepted project".into());
        }
        let mut linked = tree.dependencies(actor)?;
        for child in tree.children(actor)? {
            if matches!(tree.state(&child)?, "cancelled" | "retired") {
                continue;
            }
            if !tree.delivered(&child)? {
                return Err("validate and deliver each child's result first".into());
            }
            linked.push(child);
        }
        let mut results = BTreeMap::new();
        for target in &linked {
            let id = tree
                .completion(target)?
                .ok_or("linked assignment has no completion")?;
            results.insert(target.conversation_id.clone(), id.to_owned());
        }
        Ok((
            Binding {
                brief_digest: digest(&(item, &task.schedule.decisions))?,
                checkout,
                results,
            },
            linked,
        ))
    }

    fn verified(
        &self,
        tree: &Tree,
        projects: &Projects,
        target: &Target,
        id: &str,
        report: bool,
    ) -> Result<Vec<Target>> {
        let node = tree.node(target)?;
        let record = self.records.get(id).ok_or("missing retained artifact")?;
        record.check(id)?;
        if self
            .current
            .get(&target.conversation_id)
            .map(String::as_str)
            != Some(id)
            || tree.artifacts.get(id) != Some(&record.projection())
            || !same_assignment(&record.target, target)
            || (report && (record.service || record.target != *target))
        {
            return Err("stale, revoked or mismatched evidence".into());
        }
        if !report && node.admitted {
            return Err("await verified execution settlement".into());
        }
        if node.inbox.pending(target) {
            return Err("resolve the current decision and its reply first".into());
        }
        let (binding, linked) = self.binding(tree, projects, target)?;
        if binding != record.binding {
            return Err("accepted brief, worktree HEAD or linked results changed".into());
        }
        if !tree.delivered(target)? {
            record.submission.verify_pending_checkout(&binding)?;
        }
        Ok(linked)
    }

    /// Called just before accepting a worker's done report. The report must
    /// originate from the exact execution and turn that recorded the result.
    pub fn verify_report(
        &self,
        tree: &Tree,
        projects: &Projects,
        actor: &Target,
        evidence_id: &str,
    ) -> Result<()> {
        tree.open(actor)?;
        let linked = self.verified(tree, projects, actor, evidence_id, true)?;
        self.verify_all(tree, projects, linked)
    }

    /// The completion survives verified turn end and owner rotation. Require
    /// the exact current target at the gate, then compare the immutable task,
    /// attempt, generation and brief against the original reporting turn.
    pub fn verify_completion(
        &self,
        tree: &Tree,
        projects: &Projects,
        child: &Target,
    ) -> Result<()> {
        self.verify_all(tree, projects, vec![child.clone()])
    }

    /// Only a direct, same-project implementation edge can supply a Git
    /// snapshot. Callers verify the full dependency graph at each gate.
    pub(crate) fn review_pin(&self, tree: &Tree, reviewer: &Target) -> Result<Option<ReviewPin>> {
        Ok(self.review_source(tree, reviewer)?.map(|(pin, _)| pin))
    }

    /// Rebuild private dependency context for every launch and resume. Keep
    /// reported text out of the saved worktree pin and sibling read tools.
    pub(crate) fn dependency_instructions(
        &self,
        tree: &Tree,
        projects: &Projects,
        target: &Target,
        checkout: Option<&Checkout>,
    ) -> Result<String> {
        let dependencies = tree.dependencies(target)?;
        if dependencies.is_empty() {
            return Ok(String::new());
        }
        // Verify the graph once for both projections. A pinned review may
        // also need reports from separate direct prerequisites.
        self.verify_all(tree, projects, dependencies.clone())?;
        let mut instructions = String::new();
        if let Some((pin, submission)) = self.review_source(tree, target)? {
            projects.check_review(target, Some(&pin), checkout)?;
            instructions = pin.instructions(
                checkout.ok_or("Review requires a verified checkout.")?,
                &submission.checks,
                &submission.limitations,
            )?;
        }
        instructions.push_str(&self.report_instructions(tree, target, &dependencies)?);
        Ok(instructions)
    }

    fn review_source(
        &self,
        tree: &Tree,
        reviewer: &Target,
    ) -> Result<Option<(ReviewPin, &Submission)>> {
        let Some(item) = tree.item(reviewer)?.filter(|i| i.role == "reviewer") else {
            return Ok(None);
        };
        let mut pin = None;
        for source in tree.dependencies(reviewer)? {
            let Some(implementation) = tree.item(&source)?.filter(|i| i.role == "implementer")
            else {
                continue;
            };
            if pin.is_some() {
                return Err(
                    "Assign one reviewer per implementation result. No changes were combined."
                        .into(),
                );
            }
            if tree.parent(&source)? != tree.parent(reviewer)?
                || item.project_id.is_none()
                || item.project_id != implementation.project_id
            {
                return Err(
                    "The review requires a direct implementation from the same project and parent."
                        .into(),
                );
            }
            let id = tree
                .completion(&source)?
                .ok_or("Await the verified implementation result.")?;
            let record = self
                .records
                .get(id)
                .ok_or("Missing implementation evidence.")?;
            record.check(id)?;
            let checkout = record
                .binding
                .checkout
                .as_ref()
                .ok_or("Missing implementation checkout.")?;
            if !same_assignment(&source, &record.target)
                || !tree.verified(&source, id)
                || self
                    .current
                    .get(&source.conversation_id)
                    .map(String::as_str)
                    != Some(id)
                || item.project_id.as_ref() != Some(&checkout.project_id)
                || record.submission.commit.as_ref() != Some(&checkout.head)
            {
                return Err("The implementation result is stale. Inspect the current assignment before reviewing.".into());
            }
            let task = tree.task(&source)?.ok_or("Missing implementation task.")?;
            let checks = record.submission.validate(task, Some(checkout))?;
            if record.implementation.as_ref().is_none_or(|delivery| {
                delivery.evidence_id != id
                    || delivery.commit != checkout.head
                    || delivery.checks != checks
            }) {
                return Err("Inconsistent implementation evidence.".into());
            }
            pin = Some((
                ReviewPin {
                    project: checkout.project_id.clone(),
                    base: checkout.base.clone(),
                    commit: checkout.head.clone(),
                    evidence: id.to_owned(),
                },
                &record.submission,
            ));
        }
        Ok(pin)
    }

    pub fn verify_dependencies(
        &self,
        tree: &Tree,
        projects: &Projects,
        target: &Target,
    ) -> Result<()> {
        self.verify_all(tree, projects, tree.dependencies(target)?)
    }

    fn verify_all(&self, tree: &Tree, projects: &Projects, mut pending: Vec<Target>) -> Result<()> {
        // Iterative traversal also handles deep trees and shared prerequisites.
        let mut visited = BTreeSet::new();
        while let Some(target) = pending.pop() {
            if visited.insert(target.conversation_id.clone()) {
                let id = tree
                    .completion(&target)?
                    .ok_or("assignment has no current completion")?;
                pending.extend(self.verified(tree, projects, &target, id, false)?);
            }
        }
        Ok(())
    }

    /// The caller authenticates the current chat. A prior revision is readable
    /// history in that chat, never proof for a new revision.
    pub fn read(&self, target: &Target, evidence_id: &str) -> Result<String> {
        let record = self
            .records
            .get(evidence_id)
            .filter(|r| {
                r.target.home_id == target.home_id
                    && r.target.task_id == target.task_id
                    && r.target.conversation_id == target.conversation_id
            })
            .ok_or("no such artifact for this conversation")?;
        record.check(evidence_id)?;
        let submitted = &record.submission;
        let mut result = submitted.summary.clone();
        if let Some(checkout) = &record.binding.checkout {
            result.push_str(&format!(
                "\n\n{}\nBranch {}\nBase {}\nCommit {}",
                checkout.path.display(),
                checkout.branch,
                checkout.base,
                checkout.head
            ));
        }
        if !submitted.checks.is_empty() {
            result.push_str("\n\nReported checks\n");
            result.push_str(&submitted.checks.join("\n"));
        }
        if !submitted.limitations.is_empty() {
            result.push_str("\n\nLimitations\n");
            result.push_str(&submitted.limitations);
        }
        if let Some(artifact) = &submitted.artifact {
            result.push_str("\n\n");
            result.push_str(artifact);
        }
        Ok(result)
    }
}
