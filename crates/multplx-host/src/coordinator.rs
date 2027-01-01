//! Assignment authority inside the serialized host transaction.
//!
//! The host stages this tree, its per-chat queues, artifact references and the
//! caller's receipt **together**. Discard that staged state on any error. Never
//! send a returned message directly to a provider. Enqueue it once, before the
//! same commit. External effects and provider observations are separate steps.
//! A provider turn ending releases a reservation only after owner verification.
//! It never constitutes a task result.

mod admission;
mod channel;
pub mod evidence;
mod lifecycle;
pub mod timing;

use crate::protocol::{BatchItem, Evidence, Target};
use admission::Scheduler;
use channel::Inbox;
pub use channel::{Disposition, Receipt, Wake};
use multplx_domain::lifecycle::subagent_model::{
    ArtifactKind, AssignmentRole, DomainBinding, TaskRecord,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

type Result<T> = std::result::Result<T, String>;
const MAX_RECORD: usize = 64 * 1024;
const MAX_OPEN: usize = 4096;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Tree {
    root: String,
    /// Additional roots in immutable creation order. Admission timestamps
    /// change on every turn and cannot be used as history cursors.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    session_order: Vec<String>,
    nodes: BTreeMap<String, Node>,
    batches: BTreeMap<String, Batch>,
    events: BTreeMap<String, Wake>,
    artifacts: BTreeMap<String, Evidence>,
    artifact_order: Vec<String>,
    scheduler: Scheduler,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Batch {
    intent: String,
    slots: Vec<Target>,
    accepted_ms: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Node {
    target: Target,
    parent: Option<String>,
    // A user-created worker belongs to the selected workspace session without
    // acquiring a reporting route, delegated assignment or its own session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    worker_session: Option<String>,
    assignment: Option<Assignment>,
    inbox: Inbox,
    dependencies: Vec<Target>,
    phase: Phase,
    admitted: bool,
    accepted_ms: u64,
    last_run: u64,
    last_slot: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Assignment {
    item: BatchItem,
    task: TaskRecord,
    /// Retain the root of authority even if the reporting parent changes.
    authority_home: String,
    batch: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
enum Phase {
    Open,
    Done(String),
    Delivered(String),
    Failed,
    Cancelled,
    Retired,
}

fn check_text(text: &str) -> Result<()> {
    if text.trim().is_empty() || text.len() > MAX_RECORD || text.contains('\0') {
        return Err("missing or oversized coordination text".into());
    }
    Ok(())
}

fn check_id(id: &str) -> Result<()> {
    if id.is_empty() || id.len() > 512 || id.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("invalid coordination identifier".into());
    }
    Ok(())
}

/// Hash length-delimited parts so arbitrary caller-local IDs cannot collide
/// by introducing a separator. These keys are identifiers, never capabilities.
pub(crate) fn key(prefix: &str, parts: &[&str]) -> String {
    let mut hash = Sha256::new();
    for part in parts {
        hash.update((part.len() as u64).to_be_bytes());
        hash.update(part.as_bytes());
    }
    format!("{prefix}-{:x}", hash.finalize())
}

pub(crate) fn same_assignment(a: &Target, b: &Target) -> bool {
    a.home_id == b.home_id
        && a.conversation_id == b.conversation_id
        && a.task_id == b.task_id
        && a.attempt_id == b.attempt_id
        && a.generation == b.generation
        && a.revision == b.revision
}

impl Node {
    fn new(
        target: Target,
        parent: Option<String>,
        assignment: Option<Assignment>,
        accepted_ms: u64,
    ) -> Self {
        Self {
            target,
            parent,
            worker_session: None,
            assignment,
            inbox: Inbox::default(),
            dependencies: vec![],
            phase: Phase::Open,
            admitted: false,
            accepted_ms,
            last_run: 0,
            last_slot: 0,
        }
    }

    fn accepts(&self, item: &BatchItem) -> Result<()> {
        if self.phase != Phase::Open {
            return Err("assignment closed".into());
        }
        if let Some(parent) = &self.assignment
            && item.project_id.is_some()
            && item.project_id != parent.item.project_id
        {
            return Err("project outside accepted parent scope".into());
        }
        Ok(())
    }
}

impl Tree {
    pub fn new(root: &Target, capacity: usize, reserve: usize) -> Self {
        let id = root.conversation_id.clone();
        Self {
            root: id.clone(),
            session_order: Vec::new(),
            nodes: BTreeMap::from([(id, Node::new(root.clone(), None, None, 0))]),
            batches: BTreeMap::new(),
            events: BTreeMap::new(),
            artifacts: BTreeMap::new(),
            artifact_order: vec![],
            scheduler: Scheduler::new(capacity, reserve),
        }
    }

    /// A session has its own top-level inbox, authority and children while
    /// sharing the workspace scheduler. No parent link connects sessions.
    pub(crate) fn add_session(&mut self, target: &Target, now_ms: u64) -> Result<()> {
        self.add_root(target, now_ms, true, None)
    }

    /// Own queue and reservation, no assignment, reporting route, workspace
    /// history entry or shared authority with the conversation being read.
    pub(crate) fn add_side_chat(&mut self, target: &Target, now_ms: u64) -> Result<()> {
        self.add_root(target, now_ms, false, None)
    }

    pub(crate) fn add_worker_thread(
        &mut self,
        target: &Target,
        session: &Target,
        now_ms: u64,
    ) -> Result<()> {
        if !self.node(session)?.target.is_main() {
            return Err("Choose the current workspace session.".into());
        }
        self.add_root(target, now_ms, false, Some(&session.conversation_id))
    }

    fn add_root(
        &mut self,
        target: &Target,
        now_ms: u64,
        workspace: bool,
        worker_session: Option<&str>,
    ) -> Result<()> {
        target.validate()?;
        let first = &self.nodes[&self.root].target;
        let valid_role = if workspace {
            target.is_main()
        } else if worker_session.is_some() {
            target.is_worker_thread()
        } else {
            target.is_side_chat()
        };
        if !valid_role
            || self.nodes.contains_key(&target.conversation_id)
            || target.home_id != first.home_id
            || target.owner_id != first.owner_id
            || target.epoch != first.epoch
            || target.turn_id.is_some()
            || target.session_id.is_some()
        {
            return Err("Invalid session root.".into());
        }
        if workspace {
            self.session_order.push(target.conversation_id.clone());
        }
        let mut node = Node::new(target.clone(), None, None, now_ms);
        node.worker_session = worker_session.map(str::to_owned);
        self.nodes.insert(target.conversation_id.clone(), node);
        Ok(())
    }

    pub(crate) fn session_roots(&self) -> impl Iterator<Item = &str> {
        self.session_order
            .iter()
            .rev()
            .map(String::as_str)
            .chain(std::iter::once(self.root.as_str()))
    }

    /// The assignment chain ends at the chat that initiated this work.
    /// An individual worker's session membership is never a reporting edge.
    pub(crate) fn authority_root(&self, cid: &str) -> Option<&str> {
        let mut node = self.nodes.get(cid)?;
        // Bound even a damaged cycle. Missing parents and mismatched root
        // identities must never grant control over a different branch.
        let root_lease = node
            .assignment
            .as_ref()
            .and_then(|a| a.task.root_id.as_deref());
        for _ in 0..self.nodes.len() {
            if let Some(parent) = &node.parent {
                let assignment = node.assignment.as_ref()?;
                if node.worker_session.is_some()
                    || node.target.is_worker_thread()
                    || assignment.task.parent_id.as_ref() != Some(parent)
                    || root_lease.is_none()
                    || assignment.task.root_id.as_deref() != root_lease
                {
                    return None;
                }
                node = self.nodes.get(parent)?;
                if assignment.task.parent_home.as_deref() != Some(node.target.lease_id()) {
                    return None;
                }
            } else {
                return (node.assignment.is_none()
                    && node.worker_session.is_some() == node.target.is_worker_thread()
                    && root_lease.is_none_or(|lease| lease == node.target.lease_id()))
                .then_some(&node.target.conversation_id);
            }
        }
        None
    }

    pub(crate) fn same_authority(&self, a: &Target, b: &Target) -> bool {
        self.authority_root(&a.conversation_id)
            .is_some_and(|id| self.authority_root(&b.conversation_id) == Some(id))
    }

    /// App projections and peer communication share the containing session.
    pub(crate) fn session_of(&self, cid: &str) -> Option<&str> {
        let root = self.authority_root(cid)?;
        let Some(session) = &self.nodes.get(root)?.worker_session else {
            return Some(root);
        };
        self.nodes.get(session)?.target.is_main().then_some(session)
    }

    pub(crate) fn same_session(&self, a: &Target, b: &Target) -> bool {
        self.session_of(&a.conversation_id)
            .is_some_and(|id| self.session_of(&b.conversation_id) == Some(id))
    }

    pub(crate) fn last_admission(&self, cid: &str) -> Option<u64> {
        Some(self.nodes.get(cid)?.accepted_ms)
    }

    fn node(&self, target: &Target) -> Result<&Node> {
        let node = self
            .nodes
            .get(&target.conversation_id)
            .ok_or("unknown conversation")?;
        if node.target != *target {
            return Err("stale assignment or execution".into());
        }
        Ok(node)
    }

    fn open(&self, target: &Target) -> Result<&Node> {
        let node = self.node(target)?;
        if node.phase != Phase::Open {
            return Err("assignment closed".into());
        }
        Ok(node)
    }

    fn edit(&mut self, target: &Target) -> &mut Node {
        self.nodes
            .get_mut(&target.conversation_id)
            .expect("validated conversation")
    }

    pub fn item(&self, target: &Target) -> Result<Option<&BatchItem>> {
        Ok(self.node(target)?.assignment.as_ref().map(|a| &a.item))
    }

    // The event feed reads the original fact, never its per-ancestor receipts.
    pub(crate) fn facts(&self) -> impl Iterator<Item = &Wake> {
        self.events.values()
    }

    pub(crate) fn fact(&self, id: &str) -> Option<&Wake> {
        self.events.get(id)
    }

    pub(crate) fn assignments(&self) -> impl Iterator<Item = (&Target, u64)> {
        self.batches
            .values()
            .flat_map(|b| b.slots.iter().map(|t| (t, b.accepted_ms)))
    }

    pub(crate) fn accepted_at(&self, target: &Target) -> Result<Option<u64>> {
        Ok(self
            .node(target)?
            .assignment
            .as_ref()
            .and_then(|a| self.batches.get(&a.batch))
            .map(|b| b.accepted_ms))
    }

    pub(crate) fn pinned_dependencies(&self, target: &Target) -> Result<&[Target]> {
        Ok(&self.node(target)?.dependencies)
    }

    pub(crate) fn verified(&self, origin: &Target, id: &str) -> bool {
        self.artifacts.get(id).is_some_and(|e| {
            e.verified
                && e.target
                    .as_ref()
                    .is_some_and(|t| same_assignment(t, origin))
        })
    }

    pub fn task(&self, target: &Target) -> Result<Option<&TaskRecord>> {
        Ok(self.node(target)?.assignment.as_ref().map(|a| &a.task))
    }

    pub fn parent(&self, target: &Target) -> Result<Option<&Target>> {
        self.node(target)?
            .parent
            .as_ref()
            .map(|p| {
                self.nodes
                    .get(p)
                    .map(|node| &node.target)
                    .ok_or_else(|| "Missing assignment parent.".into())
            })
            .transpose()
    }

    /// Trusted host-only synchronization after verifying provider custody or
    /// reacquiring the owner lease. No routing or task change is allowed here.
    pub fn update_target(&mut self, target: &Target) -> Result<()> {
        target.validate()?;
        let node = self
            .nodes
            .get_mut(&target.conversation_id)
            .ok_or("unknown conversation")?;
        let old = &node.target;
        if !same_assignment(old, target)
            || target.epoch < old.epoch
            || (target.epoch == old.epoch && old.owner_id != target.owner_id)
        {
            return Err("invalid owner or assignment transition".into());
        }
        if let Some(a) = &mut node.assignment {
            a.task.runtime.session_id.clone_from(&target.session_id);
        }
        node.target = target.clone();
        Ok(())
    }

    /// Resolve the native picker's unstarted placeholder once. The
    /// original task, accepted brief, project, edges and priority stay fixed.
    pub(crate) fn resolve_model(
        &mut self,
        target: &Target,
        provider: &str,
        model: &str,
    ) -> Result<()> {
        check_id(provider)?;
        check_id(model)?;
        let node = self.node(target)?;
        if node.admitted || node.phase != Phase::Open || target.session_id.is_some() {
            return Err("The assignment has changed.".into());
        }
        let assignment = self
            .edit(target)
            .assignment
            .as_mut()
            .ok_or("Missing task")?;
        if assignment.item.provider != "pending" || assignment.item.model != "pending" {
            return Err("The model is already assigned.".into());
        }
        assignment.item.provider = provider.to_owned();
        assignment.item.model = model.to_owned();
        assignment.task.runtime.provider = provider.to_owned();
        Ok(())
    }

    /// Moving an execution leaves assignment authority and every edge intact.
    /// A pending human decision continues to gate admission on the same node.
    pub(crate) fn check_handoff(&self, target: &Target, executing: bool) -> Result<&BatchItem> {
        let node = self.open(target)?;
        if node.admitted != executing {
            return Err("The execution reservation changed. Refresh this assignment.".into());
        }
        if !node.dependencies.iter().all(|d| self.current_completion(d)) {
            return Err("Wait for verified prerequisite results before handing off.".into());
        }
        self.item(target)?
            .ok_or_else(|| "Only delegated assignments can be handed off.".into())
    }

    pub(crate) fn handoff_model(
        &mut self,
        target: &Target,
        provider: &str,
        model: &str,
    ) -> Result<()> {
        check_id(provider)?;
        check_id(model)?;
        self.check_handoff(target, false)?;
        let assignment = self
            .edit(target)
            .assignment
            .as_mut()
            .ok_or("Missing assignment")?;
        assignment.item.provider = provider.into();
        assignment.item.model = model.into();
        assignment.task.runtime.provider = provider.into();
        Ok(())
    }

    pub fn brief(&self, target: &Target) -> Result<String> {
        let node = self.node(target)?;
        let pending = node
            .live_inbox()
            .map(|inbox| inbox.digest(target))
            .unwrap_or_default();
        if target.is_worker_thread() {
            return Ok(pending);
        }
        let Some(a) = &node.assignment else {
            return Ok(format!(
                "You are the main orchestrator. Respect the requested scope, delegate substantive work and deliver verified results to the user. Only humans merge.\n{pending}"
            ));
        };
        let role = match a.task.role {
            AssignmentRole::SubOrchestrator => {
                "Scoped coordinator. Delegate substantive work and return a coordination report."
            }
            AssignmentRole::Researcher if a.item.hold_seconds > 0 => {
                "Researcher. The runtime timer is the entire assignment. Its receipt is the completion report."
            }
            AssignmentRole::Researcher => {
                "Researcher. Return the requested text. Include sources and limitations for research."
            }
            AssignmentRole::Reviewer => {
                "Reviewer. Return a report with findings and supporting evidence."
            }
            AssignmentRole::Implementer => {
                "Implementer. Record the actual commit, checks, results, limitations and original artifacts."
            }
        };
        let project = a.item.project_id.as_deref().unwrap_or("none");
        let hold = if a.item.hold_seconds == 0 {
            String::new()
        } else {
            format!(
                "\nFor this {} second hold, call mx_start_hold once and end the turn. Do not wait separately. If the brief requires another result, report the conflict as blocked instead of starting the timer.",
                a.item.hold_seconds
            )
        };
        Ok(format!(
            "{role}\nTask {}. Attempt {}. Accepted revision {}. Project {project}. Parent {}.\nUse the authenticated reporting tools. Only humans merge. End work after delivery and await explicit direction.{hold}\n{pending}\n\n{}",
            target.task_id,
            target.attempt_id,
            target.revision,
            node.parent.as_deref().unwrap_or_default(),
            a.item.text
        ))
    }

    /// Generate the entire manifest first. No partially validated slot becomes
    /// visible. Project resolution and capability checks belong to the host
    /// transaction before publication. No provider action occurs here.
    pub fn batch(
        &mut self,
        parent: &Target,
        request_id: &str,
        items: &[BatchItem],
        now_ms: u64,
    ) -> Result<Vec<Target>> {
        parent.validate()?;
        if parent.is_side_chat() {
            return Err("Side chats cannot delegate.".into());
        }
        check_id(request_id)?;
        let owner = self.node(parent)?;
        let id = key("batch", &[parent.lease_id(), request_id]);
        let intent = key(
            "intent",
            &[
                &parent.attempt_id,
                &parent.revision.to_string(),
                &serde_json::to_string(items).map_err(|e| e.to_string())?,
            ],
        );
        if let Some(previous) = self.batches.get(&id) {
            if previous.intent != intent {
                return Err("batch request conflict".into());
            }
            return Ok(previous.slots.clone());
        }
        self.check_reporting_route(parent, |_| false)?;
        if items.is_empty()
            || items.len()
                + self
                    .nodes
                    .values()
                    .filter(|n| n.phase == Phase::Open)
                    .count()
                > MAX_OPEN
        {
            return Err("empty batch or admission backlog full".into());
        }
        let root = self
            .authority_root(&parent.conversation_id)
            .ok_or("Missing delegation root")?;
        let root_lease = self.nodes[root].target.lease_id();
        let mut names = BTreeSet::new();
        let mut pending = Vec::with_capacity(items.len());
        for (slot, item) in items.iter().enumerate() {
            owner.accepts(item)?;
            if item.id == "main" || !names.insert(&item.id) {
                return Err("reserved or duplicate task id in batch".into());
            }
            let (role, artifact) = validate_item(item)?;
            let child = key("chat", &[&id, &slot.to_string()]);
            if self.nodes.contains_key(&child) {
                return Err("conversation already assigned".into());
            }
            let mut task = TaskRecord::new(
                item.id.clone(),
                role,
                artifact,
                true,
                parent.conversation_id.clone(),
                root_lease.to_owned(),
                parent.lease_id().to_owned(),
            );
            // The private service resolves opaque home identities through the
            // store, never through paths inferred by the legacy CLI.
            task.owner_state = None;
            task.parent_state = None;
            task.runtime.provider.clone_from(&item.provider);
            task.briefs[0].scope.clone_from(&item.text);
            if role == AssignmentRole::SubOrchestrator {
                task.domain = Some(DomainBinding {
                    domain_id: key("domain", &[&child]),
                    coordinator_id: child.clone(),
                    scope_revision: 1,
                    assignment_generation: 1,
                    projects: item.project_id.iter().cloned().collect(),
                    idea_id: item.project_id.is_none().then(|| child.clone()),
                    scope: item.text.clone(),
                });
            }
            task.validate()?;
            let target = Target {
                home_id: key("home", &[&child]),
                owner_id: parent.owner_id.clone(),
                epoch: parent.epoch,
                conversation_id: child.clone(),
                task_id: item.id.clone(),
                attempt_id: task.attempt.as_ref().expect("new task attempt").id.clone(),
                generation: 1,
                revision: 1,
                execution_id: key("pending", &[&child]),
                session_id: None,
                turn_id: None,
            };
            let assignment = Assignment {
                item: item.clone(),
                task,
                authority_home: parent.lease_id().to_owned(),
                batch: id.clone(),
            };
            pending.push(Node::new(
                target,
                Some(parent.conversation_id.clone()),
                Some(assignment),
                now_ms,
            ));
        }
        let slots: Vec<_> = pending.iter().map(|n| n.target.clone()).collect();
        for mut node in pending {
            node.last_run = self.scheduler.sequence();
            node.last_slot = node.last_run;
            self.nodes.insert(node.target.conversation_id.clone(), node);
        }
        self.batches.insert(
            id,
            Batch {
                intent,
                slots: slots.clone(),
                accepted_ms: now_ms,
            },
        );
        Ok(slots)
    }
}

fn validate_item(item: &BatchItem) -> Result<(AssignmentRole, ArtifactKind)> {
    check_text(&item.name)?;
    check_text(&item.text)?;
    check_id(&item.provider)?;
    check_id(&item.model)?;
    if let Some(project) = &item.project_id {
        check_id(project)?;
    }
    if item.hold_seconds > 0 && (item.role != "researcher" || item.hold_seconds > 86400) {
        return Err("invalid researcher hold".into());
    }
    match item.role.as_str() {
        "researcher" => Ok((AssignmentRole::Researcher, ArtifactKind::Report)),
        "reviewer" => Ok((AssignmentRole::Reviewer, ArtifactKind::Report)),
        "coordinator" | "sub-orchestrator" => {
            Ok((AssignmentRole::SubOrchestrator, ArtifactKind::Coordination))
        }
        "implementer" if item.project_id.is_some() => {
            Ok((AssignmentRole::Implementer, ArtifactKind::Implementation))
        }
        _ => Err("invalid role or missing implementation project".into()),
    }
}
