//! One live execution, one private transport. Persistent identities describe
//! ownership but cannot recreate a grant to an inherited pipe after restart.

use crate::protocol::Target;
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use thiserror::Error;

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Lifetime {
    pub pid: u32,
    pub birth: String,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Launch {
    pub token: String,
    pub guard: Lifetime,
    pub child: Lifetime,
}

/// Derived inside the owning handler from the verified home lease, reservation
/// and private handshake. No provider credential belongs in this record.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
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
    Steer,
    Attach,
    /// Interrupt just the bound turn. This does not stop any other execution.
    Interrupt,
    /// Final execution shutdown. Revokes grants even when confirmation is lost.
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
        let l = &self.launch;
        self.target.validate().is_ok()
            && self.target.session_id.is_some()
            && [
                &self.root_id,
                &self.home_lease,
                &l.token,
                &l.guard.birth,
                &l.child.birth,
                &self.provider,
                &self.account,
            ]
            .into_iter()
            .chain(self.worktree_lease.iter())
            .all(|value| !value.trim().is_empty())
            && self.assignment_generation != 0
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
        if !current.complete() {
            return Err(Denied::Unverified);
        }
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
            Action::Interrupt | Action::Steer if ticket.0.target.turn_id.is_none() => {
                Err(Denied::Idle)
            }
            Action::Cleanup | Action::Retire | Action::Replace => Err(Denied::Retained),
            Action::Stop => {
                self.fence();
                Ok(execute(&mut self.capability))
            }
            Action::Send
            | Action::Steer
            | Action::Attach
            | Action::Interrupt
            | Action::Observe
            | Action::Respond => Ok(execute(&mut self.capability)),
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
        if current.target.turn_id == next {
            return Ok(ticket.clone());
        }
        if current.target.turn_id.is_some() && next.is_some() {
            return Err(Denied::Busy);
        }
        let mut updated = current.clone();
        updated.target.turn_id = next;
        if !updated.complete() {
            return Err(Denied::Unverified);
        }
        let binding = Arc::new(updated);
        self.binding = Some(Arc::clone(&binding));
        Ok(Ticket(binding))
    }

    /// Revoke without signaling, dropping the transport or releasing a lease.
    pub fn fence(&mut self) {
        self.binding = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn current() -> ExecutionBinding {
        serde_json::from_value(serde_json::json!({
            "target":{
                "home_id":"home","owner_id":"owner","epoch":1,"conversation_id":"chat",
                "task_id":"task","attempt_id":"attempt","generation":1,"revision":1,
                "execution_id":"execution","session_id":"session"
            },
            "root_id":"root","assignment_generation":1,"home_lease":"lease",
            "launch":{"token":"launch","guard":{"pid":12,"birth":"guard"},
                    "child":{"pid":13,"birth":"child"}},
            "provider":"controlled","account":"test"
        }))
        .unwrap()
    }

    #[test]
    fn unverifiable_facts_do_not_issue_grants() {
        let mut binding = current();
        binding.target.session_id = None;
        let pending = Custody::bind(binding.clone(), ());
        assert!(matches!(
            pending.ticket(&binding.target),
            Err(Denied::Unverified)
        ));
        let mut missing = current();
        missing.home_lease.clear();
        assert!(!missing.complete());
        let mut duplicate = current();
        duplicate.launch.child.pid = duplicate.launch.guard.pid;
        assert!(!duplicate.complete());
        let mut legacy = current();
        legacy.target.generation = 0;
        assert!(!legacy.complete());
        let mut unknown = current();
        unknown.worktree_lease = Some("  ".into());
        assert!(!unknown.complete());
    }

    #[test]
    fn a_return_to_idle_does_not_restore_an_old_ticket() {
        let mut binding = current();
        let mut custody = Custody::bind(binding.clone(), ());
        let idle = custody.ticket(&binding.target).unwrap();
        assert_eq!(
            custody.dispatch(&idle, Some(&binding), Action::Interrupt, |_| ()),
            Err(Denied::Idle)
        );
        assert_eq!(
            custody.dispatch(&idle, Some(&binding), Action::Steer, |_| ()),
            Err(Denied::Idle)
        );
        assert!(matches!(
            custody.observe_turn(&idle, &binding, Some("".into())),
            Err(Denied::Unverified)
        ));
        let active = custody
            .observe_turn(&idle, &binding, Some("one".into()))
            .unwrap();
        binding.target.turn_id = Some("one".into());
        assert_eq!(
            custody.dispatch(&active, Some(&binding), Action::Send, |_| ()),
            Err(Denied::Busy)
        );
        assert_eq!(
            custody.dispatch(&active, Some(&binding), Action::Steer, |_| ()),
            Ok(())
        );
        assert!(matches!(
            custody.observe_turn(&active, &binding, Some("two".into())),
            Err(Denied::Busy)
        ));
        let repeated = custody
            .observe_turn(&active, &binding, Some("one".into()))
            .unwrap();
        let next = custody.observe_turn(&repeated, &binding, None).unwrap();
        binding.target.turn_id = None;
        for old in [idle, active] {
            assert_eq!(
                custody.dispatch(&old, Some(&binding), Action::Steer, |_| ()),
                Err(Denied::Changed)
            );
            assert_eq!(
                custody.dispatch(&old, Some(&binding), Action::Send, |_| ()),
                Err(Denied::Changed)
            );
        }
        assert_eq!(
            custody.dispatch(&next, Some(&binding), Action::Send, |_| ()),
            Ok(())
        );
    }

    #[test]
    fn missing_proof_and_revocation_never_release_or_retarget() {
        let binding = current();
        let resource = Arc::new(());
        let mut custody = Custody::bind(binding.clone(), Arc::clone(&resource));
        let ticket = custody.ticket(&binding.target).unwrap();
        assert_eq!(
            custody.dispatch(&ticket, None, Action::Attach, |_| ()),
            Err(Denied::Unverified)
        );
        for action in [Action::Cleanup, Action::Retire, Action::Replace] {
            assert_eq!(
                custody.dispatch(&ticket, Some(&binding), action, |_| ()),
                Err(Denied::Retained)
            );
        }
        custody.fence();
        assert!(matches!(
            custody.ticket(&binding.target),
            Err(Denied::Unverified)
        ));
        assert_eq!(
            custody.dispatch(&ticket, Some(&binding), Action::Stop, |_| ()),
            Err(Denied::Unverified)
        );
        assert_eq!(Arc::strong_count(&resource), 2);
    }

    #[test]
    fn missing_shutdown_confirmation_fences_even_an_exact_old_request() {
        let binding = current();
        let resource = Arc::new(());
        let mut custody = Custody::bind(binding.clone(), Arc::clone(&resource));
        let ticket = custody.ticket(&binding.target).unwrap();
        let result = custody.dispatch(&ticket, Some(&binding), Action::Stop, |_| {
            Err::<(), _>("exit unconfirmed")
        });
        assert_eq!(result, Ok(Err("exit unconfirmed")));
        assert_eq!(Arc::strong_count(&resource), 2);
        assert!(matches!(
            custody.ticket(&binding.target),
            Err(Denied::Unverified)
        ));
        for action in [Action::Send, Action::Stop, Action::Retire, Action::Replace] {
            assert_eq!(
                custody.dispatch(&ticket, Some(&binding), action, |_| ()),
                Err(Denied::Unverified)
            );
        }
    }
}
