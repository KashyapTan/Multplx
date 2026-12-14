//! Runtime identity is separate from provider authentication. A changed
//! installation fences starts, while exact stops and inspection stay available.
use super::*;
impl State {
    pub(super) fn inventory(&self) -> Vec<Agent> {
        self.chats
            .values()
            .map(|chat| {
                let mut agent = chat.project(self);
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
        let changed = state
            .upgrades
            .verify(&self.runtime, &self.registry, &state.inventory());
        let mut paused = false;
        for chat in state.chats.values_mut() {
            if state.upgrades.hold_required(&chat.agent.provider)
                && chat.queue.active().is_none()
                && !chat.queue.paused()
                && !chat.queue.items().is_empty()
            {
                chat.queue.recover();
                paused = true;
            }
        }
        if paused {
            state
                .upgrades
                .verify(&self.runtime, &self.registry, &state.inventory());
        }
        if changed || paused {
            self.store.commit(state)?;
        }
        Ok(())
    }
}
