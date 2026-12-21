use super::*;
use crate::protocol::{AdmissionGate, MAX_ACTIVE_TURNS, MIN_ACTIVE_TURNS};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Scheduler {
    capacity: usize,
    worker_reserve: usize,
    provider_limits: BTreeMap<String, usize>,
    project_limits: BTreeMap<String, usize>,
    dispatches: u64,
}

impl Scheduler {
    /// The main conversation owns one slot even while its queue is empty.
    /// With only one slot all roles must be able to use it in turn.
    fn background_slots(&self) -> usize {
        self.capacity.saturating_sub(1).max(1)
    }

    /// Preserve worker headroom without eliminating the scoped coordinators
    /// that can enqueue the workers. A lone background slot rotates by home.
    fn coordinator_slots(&self) -> usize {
        self.background_slots()
            .saturating_sub(self.worker_reserve)
            .max(1)
    }

    pub(super) fn sequence(&self) -> u64 {
        self.dispatches
    }

    pub(super) fn new(capacity: usize, worker_reserve: usize) -> Self {
        Self {
            capacity: capacity.min(usize::from(MAX_ACTIVE_TURNS)),
            worker_reserve,
            provider_limits: BTreeMap::new(),
            project_limits: BTreeMap::new(),
            dispatches: 0,
        }
    }
}

impl Node {
    fn scoped_coordinator(&self) -> bool {
        self.assignment
            .as_ref()
            .is_some_and(|a| a.task.role == AssignmentRole::SubOrchestrator)
    }
}

impl Tree {
    /// Shared budgets count uncertain submissions across the whole tree.
    /// Provider and project budgets apply to delegated work.
    pub fn set_provider_limit(&mut self, provider: &str, limit: usize) {
        self.scheduler
            .provider_limits
            .insert(provider.into(), limit);
    }

    pub fn set_project_limit(&mut self, project: &str, limit: usize) {
        self.scheduler.project_limits.insert(project.into(), limit);
    }

    pub fn active(&self) -> usize {
        self.nodes.values().filter(|n| n.admitted).count()
    }

    pub fn concurrency(&self) -> usize {
        self.scheduler.capacity
    }

    /// Resize the existing admission pool in place. A lower cap drains
    /// naturally, including reservations retained for uncertain launches.
    pub fn set_concurrency(&mut self, limit: u16) -> Result<()> {
        if !(MIN_ACTIVE_TURNS..=MAX_ACTIVE_TURNS).contains(&limit) {
            return Err(format!(
                "Choose between {MIN_ACTIVE_TURNS} and {MAX_ACTIVE_TURNS} active turns."
            ));
        }
        self.scheduler.capacity = usize::from(limit);
        Ok(())
    }

    pub(crate) fn waiting_reason(&self, target: &Target) -> Option<&'static str> {
        self.node(target).ok().and_then(|node| self.blocker(node))
    }

    fn blocker(&self, node: &Node) -> Option<&'static str> {
        Some(match self.gate(node) {
            AdmissionGate::Execution => "Waiting for the current execution to settle.",
            AdmissionGate::Closed => "This assignment is closed.",
            AdmissionGate::Decision => "Waiting for a decision on this assignment.",
            AdmissionGate::Dependencies => "Waiting for verified prerequisite results.",
            AdmissionGate::Capacity => {
                "Waiting for an active turn slot. Unconfirmed stops still count."
            }
            AdmissionGate::BackgroundCapacity => {
                "Waiting for an active turn slot. One slot is reserved for main Chat."
            }
            AdmissionGate::CoordinatorCapacity => {
                "Waiting for a coordinator slot. Capacity is reserved for workers."
            }
            AdmissionGate::ProviderCapacity => "Waiting for provider capacity.",
            AdmissionGate::ProjectCapacity => "Waiting for project capacity.",
            AdmissionGate::None => return None,
        })
    }

    pub(crate) fn admission_gate(&self, target: &Target) -> Result<AdmissionGate> {
        Ok(self.gate(self.node(target)?))
    }

    fn gate(&self, node: &Node) -> AdmissionGate {
        if node.admitted {
            return AdmissionGate::Execution;
        }
        if node.phase != Phase::Open || self.check_reporting_route(&node.target, |_| false).is_err()
        {
            return AdmissionGate::Closed;
        }
        if node.inbox.waiting_for_human(&node.target) {
            return AdmissionGate::Decision;
        }
        if !node.dependencies.iter().all(|d| self.current_completion(d)) {
            return AdmissionGate::Dependencies;
        }
        let mut running = 0;
        let mut background = 0;
        let mut coordinators = 0;
        let mut same_provider = 0;
        let mut same_project = 0;
        for other in self.nodes.values().filter(|n| n.admitted) {
            running += 1;
            if other.parent.is_some() {
                background += 1;
            }
            if other.scoped_coordinator() {
                coordinators += 1;
            }
            if let (Some(a), Some(b)) = (&other.assignment, &node.assignment) {
                if a.item.provider == b.item.provider {
                    same_provider += 1;
                }
                if a.item.project_id == b.item.project_id {
                    same_project += 1;
                }
            }
        }
        let limits = &self.scheduler;
        if running >= limits.capacity {
            return AdmissionGate::Capacity;
        }
        if node.parent.is_some() && background >= limits.background_slots() {
            return AdmissionGate::BackgroundCapacity;
        }
        if node.scoped_coordinator() && coordinators >= limits.coordinator_slots() {
            return AdmissionGate::CoordinatorCapacity;
        }
        if let Some(assignment) = &node.assignment {
            let item = &assignment.item;
            if limits
                .provider_limits
                .get(&item.provider)
                .is_some_and(|v| same_provider >= *v)
            {
                return AdmissionGate::ProviderCapacity;
            }
            if item
                .project_id
                .as_ref()
                .and_then(|p| limits.project_limits.get(p))
                .is_some_and(|v| same_project >= *v)
            {
                return AdmissionGate::ProjectCapacity;
            }
        }
        AdmissionGate::None
    }

    /// Rotate eligible parent homes first. Age priority by dispatch count so
    /// repeated high priority work cannot starve a waiting sibling.
    pub fn next(&self, ready: &[Target], now_ms: u64) -> Option<Target> {
        // Give a waiting primary the next available slot, but never two
        // consecutive admissions while any eligible descendant is waiting.
        let last_primary = self.scheduler.dispatches > 0
            && self.nodes[&self.root].last_run == self.scheduler.dispatches;
        ready
            .iter()
            .filter_map(|t| self.node(t).ok())
            .filter(|n| self.blocker(n).is_none())
            .min_by_key(|node| {
                let group = node.parent.as_ref().unwrap_or(&self.root);
                let priority = node
                    .assignment
                    .as_ref()
                    .map_or(0, |a| a.task.schedule.priority);
                (
                    node.parent.is_none() == last_primary,
                    self.nodes[group].last_slot,
                    i128::from(node.last_run) - i128::from(priority),
                    node.accepted_ms.min(now_ms),
                    &node.target.conversation_id,
                )
            })
            .map(|n| n.target.clone())
    }

    pub fn admit(&mut self, target: &Target, now_ms: u64) -> Result<bool> {
        if self.blocker(self.node(target)?).is_some() {
            return Ok(false);
        }
        self.scheduler.dispatches = self
            .scheduler
            .dispatches
            .checked_add(1)
            .ok_or("dispatch counter exhausted")?;
        let seq = self.scheduler.dispatches;
        let node = self.edit(target);
        node.admitted = true;
        node.last_run = seq;
        node.accepted_ms = now_ms;
        // A primary turn does not spend its direct workers' rotation.
        if let Some(group) = node.parent.clone() {
            self.nodes.get_mut(&group).expect("known home").last_slot = seq;
        }
        Ok(true)
    }

    /// Only the host may call this after non-submission or exact termination
    /// proof. Starting, timeout, loss of owner and cancellation all retain it.
    pub fn release(&mut self, target: &Target) -> Result<()> {
        if !self.node(target)?.admitted {
            return Err("no active reservation".into());
        }
        self.edit(target).admitted = false;
        Ok(())
    }

    /// Pin exact prerequisites. A new attempt or revision does not satisfy
    /// the old edge. Configure before starting the dependent.
    pub fn schedule(
        &mut self,
        target: &Target,
        priority: i32,
        dependencies: &[Target],
    ) -> Result<()> {
        let node = self.open(target)?;
        if node.admitted || node.assignment.is_none() {
            return Err("schedule changes require an idle assignment".into());
        }
        let mut edges = BTreeSet::new();
        for dep in dependencies {
            let prerequisite = self.node(dep)?;
            if prerequisite.assignment.is_none() || !edges.insert(dep.conversation_id.clone()) {
                return Err("invalid or repeated dependency".into());
            }
        }
        let mut children: BTreeMap<&String, Vec<&String>> = BTreeMap::new();
        for node in self.nodes.values() {
            if let Some(parent) = &node.parent {
                children
                    .entry(parent)
                    .or_default()
                    .push(&node.target.conversation_id);
            }
        }
        let mut pending: Vec<_> = edges.iter().collect();
        let mut visited = BTreeSet::new();
        while let Some(id) = pending.pop() {
            if id == &target.conversation_id {
                return Err("dependency cycle".into());
            }
            if visited.insert(id) {
                pending.extend(children.get(id).into_iter().flatten().copied());
                pending.extend(
                    self.nodes[id]
                        .dependencies
                        .iter()
                        .map(|dep| &dep.conversation_id),
                );
            }
        }
        let node = self.edit(target);
        node.dependencies = dependencies.to_vec();
        let facts = &mut node
            .assignment
            .as_mut()
            .expect("child assignment")
            .task
            .schedule;
        facts.priority = priority.clamp(-32, 32);
        facts.dependencies = edges.into_iter().collect();
        Ok(())
    }

    pub(crate) fn current_completion(&self, original: &Target) -> bool {
        let Some(node) = self.nodes.get(&original.conversation_id) else {
            return false;
        };
        same_assignment(original, &node.target)
            && !node.admitted
            && self
                .completion(&node.target)
                .ok()
                .flatten()
                .and_then(|id| self.artifacts.get(id))
                .is_some_and(|e| e.verified)
    }

    /// Recheck retained evidence (including checkout HEAD) at dispatch via
    /// the ledger. Revocation is permanent for this evidence ID.
    pub fn revoke(&mut self, target: &Target, evidence_id: &str) -> Result<()> {
        self.node(target)?;
        let evidence = self
            .artifacts
            .get_mut(evidence_id)
            .ok_or("unknown evidence")?;
        if !evidence
            .target
            .as_ref()
            .is_some_and(|t| same_assignment(t, target))
        {
            return Err("other assignment evidence".into());
        }
        evidence.verified = false;
        Ok(())
    }
}

impl Tree {
    pub fn dependencies(&self, target: &Target) -> Result<Vec<Target>> {
        self.node(target)?
            .dependencies
            .iter()
            .map(|dep| {
                let current = &self.nodes[&dep.conversation_id].target;
                if !same_assignment(dep, current) {
                    return Err("superseded dependency".into());
                }
                Ok(current.clone())
            })
            .collect()
    }
}
