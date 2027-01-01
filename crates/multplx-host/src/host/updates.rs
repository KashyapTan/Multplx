//! Runtime identity is separate from provider authentication. A changed
//! installation fences starts, while exact stops and inspection stay available.
mod continuity;
use super::*;
impl State {
    // A held queue can safely survive a provider check, but a runnable
    // queue must be settled or explicitly paused before automatic work.
    pub(in crate::host) fn require_update_idle(&self, provider: &str) -> Result<(), Fault> {
        if !self.pending_quits.is_empty() || self.operations.values().any(|op| !op.completed) {
            return Err("Wait for setup or shutdown to finish.".to_owned().into());
        }
        for chat in self.chats.values().filter(|c| c.agent.provider == provider) {
            let target = &chat.agent.target;
            if !chat.no_execution_effects()
                || chat.awaiting_model.is_some()
                || self.timing.active(target)
                || chat.queue.ready()
            {
                return Err(
                    "Resolve active work or pending decisions before checking the provider."
                        .to_owned()
                        .into(),
                );
            }
            self.tree.update_ready(target)?;
        }
        Ok(())
    }

    fn verify_upgrades(&mut self, host: &Host) -> bool {
        let agents = self.inventory();
        self.upgrades
            .verify_profiles(&host.runtime, &host.registry, &agents, |id| {
                self.providers.get(id).is_some_and(|a| {
                    !a.verification_required
                        && a.matches_source(id)
                        && a.source() == AuthSource::Cli
                })
            })
    }

    pub(super) fn inventory(&self) -> Vec<Agent> {
        self.chats
            .values()
            .map(|chat| {
                let mut agent = chat.project_work(self);
                // Quarantined historical messages remain visible in the app.
                // Only unresolved current effects participate in this drain.
                if !chat.has_pending_effects() {
                    agent.messages.retain(|m| m.status != "uncertain");
                }
                if chat.queue.active().is_none() && !self.timing.active(&agent.target) {
                    agent.state = chat.queue.state().into();
                }
                agent
            })
            .collect()
    }
}
impl Host {
    pub(super) fn recheck(&mut self) -> Result<(), Fault> {
        self.store.verify()?;
        let mut state = self.store.state().clone();
        let detached = self.detach_stale_sides(&mut state)?;
        let changed = state.verify_upgrades(self);
        let mut paused = false;
        for chat in state.chats.values_mut() {
            if state.upgrades.hold_required(&chat.agent.provider)
                && chat.queue.active().is_none()
                && !chat.queue.paused()
                && !chat.queue.items().is_empty()
            {
                chat.queue.hold_for_upgrade();
                paused = true;
            }
        }
        if paused {
            state.verify_upgrades(self);
        }
        if changed || paused || detached {
            self.store.commit(state)?;
        }
        Ok(())
    }
}

impl Host {
    /// This check runs on the same owner as publication of the quit intent.
    /// No call into the provider, allocation or timer scheduler can interleave.
    pub(super) fn require_drain(&self, cursor: u64, for_update: bool) -> Result<(), Fault> {
        if cursor != self.store.cursor() {
            return Err(Fault(
                "stale_target",
                "Work changed. Review the latest activity before quitting.".into(),
            ));
        }
        if !for_update {
            return Ok(());
        }
        let state = self.store.state();
        if !state.upgrades.bundle_current() {
            return Err("Recheck the running app and helper before updating."
                .to_owned()
                .into());
        }
        self.require_update_drain()
    }

    pub(super) fn require_update_drain(&self) -> Result<(), Fault> {
        let state = self.store.state();
        if self.quitting
            || !self.runs.is_empty()
            || !self.deferred.is_empty()
            || !self.readers.is_empty()
            || !state.pending_quits.is_empty()
            || state.operations.values().any(|op| !op.completed)
        {
            return Err("Wait for setup, recovery and active operations to finish."
                .to_owned()
                .into());
        }
        for chat in state.chats.values() {
            let target = &chat.agent.target;
            state.idle(target)?;
            state.tree.update_ready(target)?;
            if target.turn_id.is_some()
                || chat.awaiting_model.is_some()
                || chat.has_pending_effects()
            {
                return Err("Resolve uncertain turn activity before updating."
                    .to_owned()
                    .into());
            }
        }
        Ok(())
    }
}
