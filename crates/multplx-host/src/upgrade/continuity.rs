//! Qualified release pairs still require full session inspection.
use super::*;
use crate::{
    owner::{ExitProof, ProcessProof},
    protocol::Target,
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
    match (
        id,
        old.version.as_str(),
        old.origin.as_str(),
        old.protocol.as_str(),
    ) {
        ("claude", "2.1.332", "anthropic-native" | "controlled-peer", "stream-json")
        | ("cursor", cursor::VERSION, "cursor-agent" | "controlled-peer", "acp-v1") => {
            old.sha256.len() == 64 && old.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        }
        ("codex", ..) => supported(id, Some(old), Some(old)),
        _ => false,
    }
}

pub(super) fn supported(id: &str, old: Option<&Installation>, new: Option<&Installation>) -> bool {
    let Some((a, b)) = old.zip(new) else {
        return false;
    };
    if id == "cursor" {
        return can_reimport(id, a)
            && a.origin == b.origin
            && a.protocol == b.protocol
            && a.version == b.version
            && a.sha256 == b.sha256;
    }
    id == "codex"
        && a.origin == b.origin
        && matches!(a.origin.as_str(), "openai-github" | "controlled-peer")
        && a.protocol == "app-server-v2"
        && a.protocol == b.protocol
        && (matches!(
            (a.version.as_str(), b.version.as_str()),
            ("0.174.0", "0.177.4")
        ) || (a.version == b.version
            && a.sha256 == b.sha256
            && matches!(a.version.as_str(), "0.174.0" | "0.177.4")))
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
