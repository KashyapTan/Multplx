use super::*;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Scheduler {
    capacity: usize,
    worker_reserve: usize,
    provider_limits: BTreeMap<String, usize>,
    project_limits: BTreeMap<String, usize>,
    dispatches: u64,
}

impl Scheduler {
    pub(super) fn sequence(&self) -> u64 {
        self.dispatches
    }

    pub(super) fn new(capacity: usize, worker_reserve: usize) -> Self {
        Self {
            capacity: capacity.min(50),
            worker_reserve: worker_reserve.min(capacity.min(50).saturating_sub(1)),
            provider_limits: BTreeMap::new(),
            project_limits: BTreeMap::new(),
            dispatches: 0,
        }
    }
}

impl Node {
    fn coordinator(&self) -> bool {
        self.assignment
            .as_ref()
            .is_none_or(|a| a.task.role == AssignmentRole::SubOrchestrator)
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

    fn can_run(&self, node: &Node) -> bool {
        if node.admitted
            || node.phase != Phase::Open
            || node.inbox.waiting_for_human(&node.target)
            || !node.dependencies.iter().all(|d| self.current_completion(d))
        {
            return false;
        }
        let mut running = 0;
        let mut coordinators = 0;
        let mut same_provider = 0;
        let mut same_project = 0;
        for other in self.nodes.values().filter(|n| n.admitted) {
            running += 1;
            if other.coordinator() {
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
        if running >= limits.capacity
            || (node.coordinator() && coordinators >= limits.capacity - limits.worker_reserve)
        {
            return false;
        }
        if let Some(assignment) = &node.assignment {
            let item = &assignment.item;
            if limits
                .provider_limits
                .get(&item.provider)
                .is_some_and(|v| same_provider >= *v)
                || item
                    .project_id
                    .as_ref()
                    .and_then(|p| limits.project_limits.get(p))
                    .is_some_and(|v| same_project >= *v)
            {
                return false;
            }
        }
        true
    }

    /// Rotate eligible parent homes first. Age priority by dispatch count so
    /// repeated high priority work cannot starve a waiting sibling.
    pub fn next(&self, ready: &[Target], now_ms: u64) -> Option<Target> {
        ready
            .iter()
            .filter_map(|t| self.node(t).ok())
            .filter(|n| self.can_run(n))
            .min_by_key(|node| {
                let group = node.parent.as_ref().unwrap_or(&self.root);
                let priority = node
                    .assignment
                    .as_ref()
                    .map_or(0, |a| a.task.schedule.priority);
                (
                    self.nodes[group].last_slot,
                    i128::from(node.last_run) - i128::from(priority),
                    node.accepted_ms.min(now_ms),
                    &node.target.conversation_id,
                )
            })
            .map(|n| n.target.clone())
    }

    pub fn admit(&mut self, target: &Target, now_ms: u64) -> Result<bool> {
        if !self.can_run(self.node(target)?) {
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
        let group = node.parent.clone().unwrap_or_else(|| self.root.clone());
        self.nodes.get_mut(&group).expect("known home").last_slot = seq;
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

    pub(super) fn current_completion(&self, original: &Target) -> bool {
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
