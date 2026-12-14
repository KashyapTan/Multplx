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
        if state
            .upgrades
            .verify(&self.runtime, &self.registry, &state.inventory())
        {
            for chat in state.chats.values_mut() {
                let provider = &chat.agent.provider;
                if state.upgrades.blocked(provider).is_some()
                    && self.store.state().upgrades.blocked(provider).is_none()
                    && chat.queue.active().is_none()
                {
                    chat.queue.recover();
                }
            }
            self.store.commit(state)?;
        }
        Ok(())
    }
}
