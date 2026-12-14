//! One live execution, one private transport. Persistent identities describe
//! ownership but cannot recreate a grant to an inherited pipe after restart.

use crate::protocol::Target;
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use thiserror::Error;

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Lifetime {
    pub pid: u32,
    pub birth: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct Launch {
    pub token: String,
    pub guard: Lifetime,
    pub child: Lifetime,
}

/// Derived inside the owning handler from the verified home lease, reservation
/// and private handshake. No provider credential belongs in this record.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub struct ExecutionBinding {
    pub target: Target,
    pub root_id: String,
    pub assignment_generation: u64,
    pub workflow_revision: Option<u64>,
    pub home_lease: String,
    /// None only for assignments without an allocated worktree.
    pub worktree_lease: Option<String>,
    pub launch: Launch,
    pub provider: String,
    pub account: String,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub enum Action {
    Send,
    Attach,
    Interrupt,
    Stop,
    Observe,
    Respond,
    Cleanup,
    Retire,
    Replace,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Error, Serialize, Deserialize)]
pub enum Denied {
    #[error("Execution changed. Reload this conversation.")]
    Changed,
    #[error("Connection unverified. Keep this execution in recovery.")]
    Unverified,
    #[error("A turn is already active in this conversation.")]
    Busy,
    #[error("The selected turn is no longer active.")]
    Idle,
    #[error("Retain ownership until exit and outstanding effects are reconciled.")]
    Retained,
}

impl ExecutionBinding {
    fn complete(&self) -> bool {
        let t = &self.target;
        let l = &self.launch;
        [
            &self.root_id,
            &t.home_id,
            &t.owner_id,
            &t.conversation_id,
            &t.task_id,
            &t.attempt_id,
            &t.execution_id,
            &self.home_lease,
            &l.token,
            &l.guard.birth,
            &l.child.birth,
            &self.provider,
            &self.account,
        ]
        .iter()
        .all(|value| !value.trim().is_empty())
            && t.session_id.as_ref().is_some_and(|s| !s.trim().is_empty())
            && t.turn_id.as_ref().is_none_or(|s| !s.trim().is_empty())
            && self
                .worktree_lease
                .as_ref()
                .is_none_or(|s| !s.trim().is_empty())
            && ![
                t.epoch,
                t.generation,
                t.revision,
                self.assignment_generation,
            ]
            .contains(&0)
            && self.workflow_revision != Some(0)
            && l.child.pid != 0
            && l.guard.pid != 0
            && l.child.pid != l.guard.pid
    }
}

/// The Arc allocation is the in-memory route incarnation. Holding a ticket
/// prevents its address from being reused even if the old custody is dropped.
#[derive(Clone)]
pub struct Ticket(Arc<ExecutionBinding>);

/// Owned by a single execution handler. A ticket has no independent effect
/// methods and does not retain the transport. Revoke and dispatch both need
/// exclusive access, so a ticket cannot race the actual use of the pipe.
pub struct Custody<C> {
    binding: Option<Arc<ExecutionBinding>>,
    capability: C,
}

impl<C> Custody<C> {
    pub fn bind(binding: ExecutionBinding, capability: C) -> Self {
        Self {
            binding: Some(Arc::new(binding)),
            capability,
        }
    }

    pub fn ticket(&self, target: &Target) -> Result<Ticket, Denied> {
        let binding = self.binding.as_ref().ok_or(Denied::Unverified)?;
        if &binding.target != target {
            return Err(Denied::Changed);
        }
        if !binding.complete() {
            return Err(Denied::Unverified);
        }
        Ok(Ticket(Arc::clone(binding)))
    }

    fn verify(&self, ticket: &Ticket, current: Option<&ExecutionBinding>) -> Result<(), Denied> {
        let binding = self.binding.as_ref().ok_or(Denied::Unverified)?;
        let current = current.ok_or(Denied::Unverified)?;
        if !Arc::ptr_eq(&ticket.0, binding) || binding.as_ref() != current {
            return Err(Denied::Changed);
        }
        Ok(())
    }

    /// Resolve current from the authority at dispatch, never from client input.
    /// The adapter uses only the borrowed capability for this bounded operation.
    /// Do not return a live handle or reacquire by path, address or PID.
    pub fn dispatch<R>(
        &mut self,
        ticket: &Ticket,
        current: Option<&ExecutionBinding>,
        action: Action,
        execute: impl FnOnce(&mut C) -> R,
    ) -> Result<R, Denied> {
        self.verify(ticket, current)?;
        match action {
            Action::Send if ticket.0.target.turn_id.is_some() => Err(Denied::Busy),
            Action::Interrupt if ticket.0.target.turn_id.is_none() => Err(Denied::Idle),
            Action::Cleanup | Action::Retire | Action::Replace => Err(Denied::Retained),
            _ => Ok(execute(&mut self.capability)),
        }
    }

    /// A confirmed change rotates grants even across idle -> busy -> idle.
    pub fn observe_turn(
        &mut self,
        ticket: &Ticket,
        current: &ExecutionBinding,
        next: Option<String>,
    ) -> Result<Ticket, Denied> {
        self.verify(ticket, Some(current))?;
        if next.as_ref().is_some_and(|s| s.trim().is_empty()) {
            return Err(Denied::Unverified);
        }
        if current.target.turn_id == next {
            return Ok(ticket.clone());
        }
        if current.target.turn_id.is_some() && next.is_some() {
            return Err(Denied::Busy);
        }
        let mut updated = current.clone();
        updated.target.turn_id = next;
        let binding = Arc::new(updated);
        self.binding = Some(Arc::clone(&binding));
        Ok(Ticket(binding))
    }

    /// Revoke without signaling, dropping the transport or releasing a lease.
    pub fn fence(&mut self) {
        self.binding = None;
    }
}
