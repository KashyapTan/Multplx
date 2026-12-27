//! Matching provider families still require full session inspection.
use super::*;
use crate::{
    owner::{ExitProof, ProcessProof},
    protocol::Target,
    providers::version,
};

pub(super) fn unsupported(provider: &str) -> &'static str {
    match provider {
        "claude" => {
            "Claude needs the original profile and a compatible release. Restore the CLI or choose New provider session in the affected chat. Messages remain paused."
        }
        "cursor" => {
            "Cursor needs a verified release and saved checkpoint settings. Restore the original CLI or choose New provider session in the affected chat. Messages remain paused."
        }
        _ => CONTINUITY,
    }
}

// The package registry separately stages, revalidates and rejects a different
// native package before publication. A no-op import never opens a session.
pub(super) fn can_reimport(id: &str, old: &Installation) -> bool {
    matches!(
        (id, old.origin.as_str(), old.protocol.as_str()),
        (
            "claude",
            "anthropic-native" | "controlled-peer",
            "stream-json"
        ) | ("cursor", "cursor-agent" | "controlled-peer", "acp-v1")
            | (
                "codex",
                "openai-github" | "controlled-peer",
                "app-server-v2"
            )
    ) && version::supported(id, &old.version)
        && old.sha256.len() == 64
        && old.sha256.bytes().all(|b| b.is_ascii_hexdigit())
}

#[cfg(test)]
pub(super) fn supported(id: &str, old: Option<&Installation>, new: Option<&Installation>) -> bool {
    supported_profile(id, old, new, false)
}

pub(super) fn supported_profile(
    id: &str,
    old: Option<&Installation>,
    new: Option<&Installation>,
    native: bool,
) -> bool {
    let Some((a, b)) = old.zip(new) else {
        return false;
    };
    if a.origin != b.origin || !can_reimport(id, a) || !can_reimport(id, b) {
        return false;
    }
    // Native sessions must also revalidate their profile pin and account
    // at the host before verification. Keep private checkpoint limits.
    let identical = a.version == b.version && a.sha256 == b.sha256;
    match id {
        _ if native || id == "codex" => {
            identical || version::compare(id, &a.version, &b.version).is_lt()
        }
        "cursor" => identical,
        _ => false,
    }
}

/// Journal before launch. A lost result stays fenced even when the registry
/// points back at the previous executable.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub(crate) struct Recovery {
    pub request: String,
    pub provider: String,
    pub candidate: Installation,
    pub binding: String,
    pub targets: Vec<Target>,
    pub verified: Vec<ExitProof>,
    pub proof: Option<ProcessProof>,
    pub ready: bool,
    pub failure: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preflight: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retryable: Option<String>,
}

/// Only an explicit second recovery may use this receipt. The candidate
/// already ran, so no automatic rollback or profile replacement is safe.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
pub(super) struct PolicyRetry {
    candidate: Installation,
    binding: String,
    exit: ExitProof,
    pub(super) reason: String,
}

impl PolicyRetry {
    fn binding(agents: &[Agent]) -> String {
        // A clean restart rotates the writer lease. can_upgrade rechecks
        // that lease, workspace, private account, prior exits and policy.
        let mut saved: Vec<_> = affected("codex", agents).cloned().collect();
        for agent in &mut saved {
            agent.target.owner_id.clear();
            agent.target.epoch = 0;
        }
        digest(saved)
    }

    pub(super) fn matches(&self, c: &Component, agents: &[Agent]) -> bool {
        c.observed.as_ref() == Some(&self.candidate)
            && self.binding == Self::binding(agents)
            && self.exit.process.executable == self.candidate.resolved
            && !self.exit.process.launch_id.is_empty()
            && self.exit.output_closed
            && !self.exit.escalated
            && self.exit.code == Some(0)
            && self.exit.signal.is_none()
    }
}

impl Recovery {
    pub fn target(&self) -> &Target {
        &self.targets[self.verified.len()]
    }
    fn matches_target(&self, target: &Target) -> bool {
        let original = self.target();
        let mut expected = target.clone();
        if original.epoch < target.epoch {
            expected.epoch = original.epoch;
            expected.owner_id.clone_from(&original.owner_id);
        }
        original == &expected
    }

    pub fn execution(&self) -> Target {
        let mut t = self.target().clone();
        t.execution_id = format!("check-{}-{}", digest(&self.request), self.verified.len());
        t
    }
}

impl Upgrades {
    // Keep the last verified session exit across failures before submission.
    // Do not rewind the visible execution ID and make old requests current.
    pub(crate) fn session_execution<'a>(&'a self, t: &'a Target) -> &'a str {
        let id = t
            .execution_id
            .strip_prefix("ended:")
            .unwrap_or(&t.execution_id);
        self.saved_executions
            .get(&t.conversation_id)
            .filter(|(current, _)| current == id)
            .map_or(id, |(_, previous)| previous.as_str())
    }

    pub(crate) fn preserve_session(&mut self, previous: &Target, current: &str) {
        if previous.session_id.is_some() {
            let verified = self.session_execution(previous).to_owned();
            self.saved_executions.insert(
                previous.conversation_id.clone(),
                (current.to_owned(), verified),
            );
        }
    }

    pub(crate) fn submitted(&mut self, cid: &str) {
        self.saved_executions.remove(cid);
    }

    // A failed verification is specific to one saved thread. An incompatible
    // installation instead blocks every saved thread for the provider.
    pub(crate) fn session_unavailable(&self, provider: &str, target: &Target) -> bool {
        if target.session_id.is_none() || self.bundle_block().is_some() {
            return false;
        }
        if let Some(r) = self.recovery.as_ref().filter(|r| r.provider == provider) {
            return r.failure.is_some() && r.proof.is_some() && r.matches_target(target);
        }
        self.components.get(provider).is_some_and(|c| {
            c.phase == Phase::Blocked
                && c.observed.is_some()
                && c.active != c.observed
                && c.started.is_none()
                && !c.resume
        })
    }

    // An explicit replacement can isolate a failed no-turn probe only
    // after proving that the exact guard, child and groups are gone.
    // The candidate might have changed the profile. Never roll it back.
    pub(crate) fn isolate_check(&mut self, provider: &str, t: &Target) -> Result<(), String> {
        let Some(r) = self.recovery.as_ref().filter(|r| r.provider == provider) else {
            return Ok(());
        };
        let proof = r
            .proof
            .as_ref()
            .ok_or("The previous verification has no process receipt. Keep the session on hold.")?;
        if !r.matches_target(t)
            || r.failure.is_none()
            || proof.executable != r.candidate.resolved
            || self
                .components
                .get(provider)
                .and_then(|c| c.observed.as_ref())
                != Some(&r.candidate)
        {
            return Err("Resolve the interrupted check in its original conversation first.".into());
        }
        proof.verify_absent()?;
        let c = self.components.get_mut(provider).ok_or(STALE)?;
        c.started = Some(r.candidate.clone());
        c.policy_retry = None;
        self.recovery = None;
        Ok(())
    }

    // Explicit migration first verifies the CLI account against the former
    // profile. It cannot authorize a downgrade or an incompatible candidate.
    pub(crate) fn provider_change(&self, provider: &str) -> bool {
        self.bundle_block().is_none()
            && self.recovery.is_none()
            && self.components.get(provider).is_some_and(|c| {
                c.pending()
                    && c.policy_retry.is_none()
                    && c.active != c.observed
                    && (c.started.is_none() || c.started == c.observed)
                    && supported_profile(provider, c.active.as_ref(), c.observed.as_ref(), true)
            })
    }

    pub(crate) fn pin_migration(&mut self, provider: &str) -> Result<(), String> {
        if !self.provider_change(provider) {
            return Err(STALE.into());
        }
        let component = self.components.get_mut(provider).ok_or(STALE)?;
        component.started.clone_from(&component.observed);
        Ok(())
    }

    pub(crate) fn accepts_digest(&self, provider: &str, digest: &str) -> bool {
        self.components.get(provider).is_some_and(|c| {
            c.active.as_ref().is_some_and(|p| p.sha256 == digest)
                || c.started
                    .as_ref()
                    .is_some_and(|p| p.sha256 == digest && Some(p) == c.observed.as_ref())
        })
    }

    pub(crate) fn requires_resume(&self, provider: &str) -> bool {
        self.components.get(provider).is_some_and(|c| c.resume)
    }
    pub(crate) fn prior_installation(&self, provider: &str) -> Option<&Installation> {
        self.components.get(provider)?.active.as_ref()
    }
    // A thread can skip several ordinary turns between upgrades. Its last
    // turn still has an exit receipt for the older binary. The completed
    // inspection is additional proof for this exact thread on the current
    // installation, never a substitute for the original turn's exit.
    pub(crate) fn inspected_on_current(&self, provider: &str, target: &Target) -> bool {
        let Some(r) = self
            .last_recovery
            .as_ref()
            .filter(|r| r.provider == provider)
            .or_else(|| self.prior_checks.get(provider))
        else {
            return false;
        };
        r.provider == provider
            && self.prior_installation(provider) == Some(&r.candidate)
            && r.failure.is_none()
            && r.verified.len() == r.targets.len()
            && r.targets.iter().zip(&r.verified).any(|(saved, exit)| {
                // The host separately checks the live lease after restart.
                if saved.conversation_id != target.conversation_id
                    || saved.epoch > target.epoch
                    || (saved.epoch == target.epoch && saved.owner_id != target.owner_id)
                {
                    return false;
                }
                let mut expected = target.clone();
                expected.owner_id.clone_from(&saved.owner_id);
                expected.epoch = saved.epoch;
                if self.session_execution(&expected) == self.session_execution(saved) {
                    expected.execution_id.clone_from(&saved.execution_id);
                }
                *saved == expected
                    && exit.process.executable == r.candidate.resolved
                    && !exit.process.launch_id.is_empty()
                    && exit.output_closed
                    && matches!(
                        (exit.code, exit.signal),
                        (Some(0..=255), None) | (None, Some(1..))
                    )
            })
    }
    pub(crate) fn reserve(
        &mut self,
        id: &str,
        expected: &str,
        agents: &[Agent],
        request: &str,
    ) -> Result<(), String> {
        self.check(id, expected, agents)?;
        let c = &self.components[id];
        if self.recovery.is_some()
            || !c.resume
            || (id == "cursor" && !self.cursor_proven(agents))
            || !matches!(c.phase, Phase::Changed | Phase::Deferred)
            || !supported_profile(id, c.active.as_ref(), c.observed.as_ref(), c.native)
        {
            return Err(STALE.into());
        }
        let targets: Vec<_> = affected(id, agents)
            .filter(|a| a.target.session_id.is_some())
            .map(|a| a.target.clone())
            .collect();
        if targets.is_empty() {
            return Err(STALE.into());
        }
        self.recovery = Some(Recovery {
            request: request.into(),
            provider: id.into(),
            candidate: c.observed.clone().ok_or(UNVERIFIED)?,
            binding: c.binding.clone(),
            targets,
            verified: Vec::new(),
            proof: None,
            ready: false,
            failure: None,
            preflight: None,
            retryable: None,
        });
        self.fence_recovery();
        Ok(())
    }
    pub(super) fn fence_recovery(&mut self) {
        let Some(r) = &mut self.recovery else {
            return;
        };
        let c = self
            .components
            .get_mut(&r.provider)
            .expect("reserved provider");
        if c.observed.as_ref() != Some(&r.candidate) || c.binding != r.binding {
            r.failure.get_or_insert("The installation, owner or saved work changed during verification. Keep the previous generation and reconcile the saved session.".into());
        }
        c.phase = Phase::Blocked;
        c.reason =
            Some(r.failure.clone().unwrap_or_else(|| {
                "Verifying saved conversations. Messages remain paused.".into()
            }));
    }
    // A known local launch failure, or an adapter-reported blocker followed
    // by its own clean exit, permits an explicit fresh check. No lost reply,
    // mismatched handshake or generic transport error takes this path.
    pub(crate) fn defer_check(&mut self, exit: Option<&ExitProof>, reason: &str) -> bool {
        let Some(r) = self.recovery.as_ref() else {
            return false;
        };
        let proven = match exit {
            None => r.proof.is_none() && r.retryable.is_none(),
            Some(exit) => {
                r.retryable.as_deref() == Some(reason)
                    && r.proof.as_ref() == Some(&exit.process)
                    && exit.process.executable == r.candidate.resolved
                    && !exit.process.launch_id.is_empty()
                    && exit.output_closed
                    && !exit.escalated
                    && exit.code == Some(0)
                    && exit.signal.is_none()
            }
        };
        if !proven
            || self.bundle_block().is_some()
            || r.ready
            || r.preflight.is_some()
            || r.failure.is_some()
        {
            return false;
        }
        let Some(c) = self.components.get_mut(&r.provider) else {
            return false;
        };
        if !c.resume
            || c.observed.as_ref() != Some(&r.candidate)
            || c.binding != r.binding
            || c.policy_retry.is_some()
        {
            return false;
        }
        if exit.is_some() || !r.verified.is_empty() {
            c.started = Some(r.candidate.clone());
        }
        c.phase = Phase::Deferred;
        c.reason = Some(format!(
            "{reason} Review the issue and choose Recover to retry. Messages stay paused."
        ));
        self.recovery = None;
        true
    }

    pub(crate) fn fail_recovery(&mut self, error: String) {
        if let Some(r) = &mut self.recovery {
            r.failure.get_or_insert(error);
        }
        self.fence_recovery();
    }
    pub(crate) fn retry_pending(&self) -> bool {
        self.components
            .get("codex")
            .is_some_and(|c| c.policy_retry.is_some())
    }

    pub(crate) fn preflight_exit(&mut self, exit: ExitProof, agents: &[Agent]) -> Option<String> {
        let r = self.recovery.as_ref()?;
        if self.bundle_block().is_some()
            || r.provider != "codex"
            || r.failure.is_some()
            || r.ready
            || !r.verified.is_empty()
            || r.proof.as_ref() != Some(&exit.process)
            || self.retry_pending()
        {
            return None;
        }
        let retry = PolicyRetry {
            candidate: r.candidate.clone(),
            binding: PolicyRetry::binding(agents),
            exit,
            reason: format!(
                "{} Resolve the policy issue before retrying recovery once. Messages stay paused.",
                r.preflight.as_ref()?
            ),
        };
        let c = self.components.get_mut("codex")?;
        if c.binding != binding("codex", agents) || !c.resume || !retry.matches(c, agents) {
            return None;
        }
        let reason = retry.reason.clone();
        c.policy_retry = Some(retry);
        c.phase = Phase::Deferred;
        c.reason = Some(reason.clone());
        self.recovery = None;
        Some(reason)
    }
    pub(crate) fn verified_exit(&mut self, exit: ExitProof) -> Result<bool, String> {
        if self.bundle_block().is_some() {
            return Err(UNVERIFIED.into());
        }
        let r = self.recovery.as_mut().ok_or(STALE)?;
        if !r.ready
            || r.retryable.is_some()
            || r.failure.is_some()
            || r.proof.as_ref() != Some(&exit.process)
            || !exit.output_closed
            || !matches!(
                (exit.code, exit.signal),
                (Some(0..=255), None) | (None, Some(1..))
            )
        {
            return Err(
                "Session continuity or exact exit could not be verified. No message was sent."
                    .into(),
            );
        }
        r.verified.push(exit);
        r.proof = None;
        r.ready = false;
        if r.verified.len() != r.targets.len() {
            return Ok(false);
        }
        let record = self.components.get_mut(&r.provider).ok_or(STALE)?;
        record.activate();
        if let Some(previous) = self.last_recovery.take()
            && previous.provider != r.provider
        {
            self.prior_checks
                .insert(previous.provider.clone(), previous);
        }
        self.prior_checks.remove(&r.provider);
        self.last_recovery = self.recovery.take();
        Ok(true)
    }
}
