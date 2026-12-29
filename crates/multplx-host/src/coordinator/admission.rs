use super::*;
use crate::protocol::{AdmissionGate, MIN_ACTIVE_TURNS};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Scheduler {
    capacity: usize,
    worker_reserve: usize,
    provider_limits: BTreeMap<String, usize>,
    project_limits: BTreeMap<String, usize>,
    dispatches: u64,
}

impl Scheduler {
    /// Preserve worker headroom without eliminating the scoped coordinators
    /// that can enqueue the workers. A lone background slot rotates by home.
    fn coordinator_slots(&self) -> usize {
        self.capacity.saturating_sub(self.worker_reserve).max(1)
    }

    pub(super) fn sequence(&self) -> u64 {
        self.dispatches
    }

    pub(super) fn new(capacity: usize, worker_reserve: usize) -> Self {
        Self {
            capacity,
            worker_reserve,
            provider_limits: BTreeMap::new(),
            project_limits: BTreeMap::new(),
            dispatches: 0,
        }
    }
}

impl Node {
    fn background(&self) -> bool {
        self.assignment.is_some() || self.worker_session.is_some()
    }

    fn scoped_coordinator(&self) -> bool {
        self.assignment
            .as_ref()
            .is_some_and(|a| a.task.role == AssignmentRole::SubOrchestrator)
    }
}

/// Count worker and delegated coordinator reservations once per scheduling
/// decision, including unconfirmed stops in any workspace session.
#[derive(Default)]
struct Reservations<'a> {
    background: usize,
    coordinators: usize,
    providers: BTreeMap<&'a str, usize>,
    projects: BTreeMap<&'a str, usize>,
    last_primary: bool,
}

impl Tree {
    fn reservations(&self) -> Reservations<'_> {
        let mut counts = Reservations::default();
        for node in self.nodes.values() {
            if !node.background() {
                counts.last_primary |=
                    node.last_run > 0 && node.last_run == self.scheduler.dispatches;
                continue;
            }
            if !node.admitted {
                continue;
            }
            counts.background += 1;
            let Some(assignment) = &node.assignment else {
                continue;
            };
            counts.coordinators += usize::from(node.scoped_coordinator());
            let item = &assignment.item;
            if self.scheduler.provider_limits.contains_key(&item.provider) {
                *counts.providers.entry(&item.provider).or_default() += 1;
            }
            if let Some(project) = &item.project_id
                && self.scheduler.project_limits.contains_key(project)
            {
                *counts.projects.entry(project).or_default() += 1;
            }
        }
        counts
    }

    pub fn active_background(&self) -> usize {
        self.nodes
            .values()
            .filter(|n| n.admitted && n.background())
            .count()
    }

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
    pub fn set_concurrency(&mut self, limit: usize) -> Result<()> {
        if limit < MIN_ACTIVE_TURNS {
            return Err("Enter a positive whole number of concurrent agents.".into());
        }
        self.scheduler.capacity = limit;
        Ok(())
    }

    pub(crate) fn waiting_reason(&self, target: &Target) -> Option<&'static str> {
        self.node(target).ok().and_then(|node| self.blocker(node))
    }

    fn blocker(&self, node: &Node) -> Option<&'static str> {
        Some(match self.gate(node, &self.reservations()) {
            AdmissionGate::Execution => "Waiting for the current execution to settle.",
            AdmissionGate::Closed => "This assignment is closed.",
            AdmissionGate::Decision => "Waiting for a decision on this assignment.",
            AdmissionGate::Dependencies => "Waiting for verified prerequisite results.",
            AdmissionGate::Capacity | AdmissionGate::BackgroundCapacity => {
                "Waiting for a background agent slot. Unconfirmed stops still count."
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
        Ok(self.gate(self.node(target)?, &self.reservations()))
    }

    fn gate(&self, node: &Node, counts: &Reservations<'_>) -> AdmissionGate {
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
        if !node
            .dependencies
            .iter()
            .all(|d| self.same_authority(&node.target, d) && self.current_completion(d))
        {
            return AdmissionGate::Dependencies;
        }
        // Direct workers share the user's concurrency budget. Additional
        // provider/project limits are scoped to delegated assignments.
        let limits = &self.scheduler;
        if node.background() && counts.background >= limits.capacity {
            return AdmissionGate::BackgroundCapacity;
        }
        let Some(assignment) = &node.assignment else {
            return AdmissionGate::None;
        };
        if node.scoped_coordinator() && counts.coordinators >= limits.coordinator_slots() {
            return AdmissionGate::CoordinatorCapacity;
        }
        let item = &assignment.item;
        if let Some(limit) = limits.provider_limits.get(&item.provider)
            && counts.providers.get(item.provider.as_str()).unwrap_or(&0) >= limit
        {
            return AdmissionGate::ProviderCapacity;
        }
        if let Some(project) = &item.project_id
            && let Some(limit) = limits.project_limits.get(project)
            && counts.projects.get(project.as_str()).unwrap_or(&0) >= limit
        {
            return AdmissionGate::ProjectCapacity;
        }
        AdmissionGate::None
    }

    /// Rotate eligible parent homes first. Age priority by dispatch count so
    /// repeated high priority work cannot starve a waiting sibling.
    pub fn next(&self, ready: &[Target], now_ms: u64) -> Option<Target> {
        // Give a waiting primary the next available slot, but never two
        // consecutive admissions while any eligible descendant is waiting.
        let counts = self.reservations();
        ready
            .iter()
            .filter_map(|t| self.node(t).ok())
            .filter(|n| self.gate(n, &counts) == AdmissionGate::None)
            .min_by_key(|node| {
                let group = node.parent.as_ref().unwrap_or(&node.target.conversation_id);
                let priority = node
                    .assignment
                    .as_ref()
                    .map_or(0, |a| a.task.schedule.priority);
                (
                    node.background() != counts.last_primary,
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
        if node.worker_session.is_some() {
            node.last_slot = seq;
        }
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
            if prerequisite.assignment.is_none()
                || !self.same_authority(target, dep)
                || !edges.insert(dep.conversation_id.clone())
            {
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
                if !self.same_authority(target, current) || !same_assignment(dep, current) {
                    return Err("superseded dependency".into());
                }
                Ok(current.clone())
            })
            .collect()
    }
}
