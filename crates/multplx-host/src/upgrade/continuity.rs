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
            "Claude cannot verify the saved session without starting a turn. Restore the original installation. Messages remain paused."
        }
        "cursor" => {
            "Cursor needs the same verified release and saved checkpoint settings. Restore the original installation. Messages remain paused."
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

pub(super) fn supported(id: &str, old: Option<&Installation>, new: Option<&Installation>) -> bool {
    let Some((a, b)) = old.zip(new) else {
        return false;
    };
    if a.origin != b.origin || !can_reimport(id, a) || !can_reimport(id, b) {
        return false;
    }
    // Only Codex can inspect every saved thread across releases without
    // starting a turn. A Cursor checkpoint also binds its exact package.
    let identical = a.version == b.version && a.sha256 == b.sha256;
    match id {
        "codex" => identical || version::compare(id, &a.version, &b.version).is_lt(),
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
}

impl Recovery {
    pub fn target(&self) -> &Target {
        &self.targets[self.verified.len()]
    }
    pub fn execution(&self) -> Target {
        let mut t = self.target().clone();
        t.execution_id = format!("check-{}-{}", digest(&self.request), self.verified.len());
        t
    }
}

impl Upgrades {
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
        let Some(r) = &self.last_recovery else {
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
            || !supported(id, c.active.as_ref(), c.observed.as_ref())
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
    pub(crate) fn fail_recovery(&mut self, error: String) {
        if let Some(r) = &mut self.recovery {
            r.failure.get_or_insert(error);
        }
        self.fence_recovery();
    }
    pub(crate) fn verified_exit(&mut self, exit: ExitProof) -> Result<bool, String> {
        if self.bundle_block().is_some() {
            return Err(UNVERIFIED.into());
        }
        let r = self.recovery.as_mut().ok_or(STALE)?;
        if !r.ready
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
        self.last_recovery = self.recovery.take();
        Ok(true)
    }
}
