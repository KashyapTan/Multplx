//! Only the authenticated native command can consume a live action claim.
//! The usual bounded reader delivers a single reply without a polling loop.
use super::{Fault, Host, PrivateHttpsExecute, Reply, Request, Target};
use crate::widgets::private_feed::Status;
use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

const DEADLINE: Duration = Duration::from_secs(9);

impl Host {
    pub(super) fn execute_private_https(
        &mut self,
        req: &Request,
        target: &Target,
        request: &PrivateHttpsExecute,
        viewer: Option<&str>,
    ) -> Result<Reply, Fault> {
        if !target.is_main() || request.validate().is_err() {
            return Err(Fault("invalid_request", "Invalid private action.".into()));
        }

        // The owner rechecks the actor, permissions, target and authenticated
        // viewer. Admission failure after consumption cannot replay a claim.
        let (live, succeeded) = self.take_secret_execution(
            target,
            &request.id,
            &request.actor,
            &request.claim_id,
            viewer,
        )?;
        let unavailable = || reply(req.id.clone(), Status::Unavailable);
        let Ok(class) = self.admit_inspection(&req.id, &req.command) else {
            return Ok(unavailable());
        };

        let id = req.id.clone();
        let action = request.clone();
        let started = Instant::now();
        self.launch_inspection(&req.id, target, class, false, move || {
            let status = perform(&live, &succeeded, started, |cancelled| {
                action.execute(cancelled)
            });
            Ok(reply(id, status))
        })
        .or_else(|_| Ok(unavailable()))
    }
}

fn perform(
    live: &AtomicBool,
    succeeded: &AtomicBool,
    started: Instant,
    execute: impl FnOnce(&dyn Fn() -> bool) -> Status,
) -> Status {
    let cancelled = || !live.load(Ordering::Acquire) || started.elapsed() >= DEADLINE;
    if cancelled() {
        return Status::Unavailable;
    }
    let status = execute(&cancelled);
    if cancelled() {
        return Status::Unavailable;
    }
    // The native finish step must also possess the live, matching claim.
    // A caller's report alone cannot attest to successful execution.
    if status == Status::Succeeded {
        succeeded.store(true, Ordering::Release);
    }
    status
}

fn reply(id: String, status: Status) -> Reply {
    let status = match status {
        Status::Succeeded => "succeeded",
        Status::Failed => "failed",
        Status::Unavailable => "unavailable",
    };
    Reply::Settings {
        id,
        value: serde_json::json!({"status":status}),
    }
}

#[cfg(test)]
mod tests;
