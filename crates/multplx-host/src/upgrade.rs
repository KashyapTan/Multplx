//! Version and ownership fences for the private host. The host stores these
//! records alongside its queues and effect reservations under the writer lease.
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Both names matter. A changed symlink and a replacement at the same path
/// are separate ways of invalidating an execution's launch identity.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Installation {
    pub path: PathBuf,
    pub resolved: PathBuf,
    pub version: String,
    pub origin: String,
    pub sha256: String,
    pub protocol: String,
}

mod continuity;
mod cursor;
pub(crate) mod homebrew;
mod runtime;
use crate::{
    protocol::{Agent, UpdateAction},
    providers::Registry,
};
use continuity::Recovery;
pub(crate) use cursor::CursorProfile;
pub use runtime::Runtime;
use rustix::process::{Pid, test_kill_process};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

const PROVIDERS: [&str; 3] = ["codex", "claude", "cursor"];
const BUNDLE: [&str; 2] = ["app", "runtime"];
const STALE: &str = "The installation or its work changed. Check again before continuing.";
const BUSY: &str =
    "Wait for active work, approvals and uncertain effects to settle. Then check again.";
const CONTINUITY: &str = "This version pair cannot verify the saved session, history and permissions. Messages are held. Restore the verified installation and check again.";
const UNVERIFIED: &str = "Installation missing or changed. Recheck the app and helper, or select the installed CLI again in provider settings.";
const OWNER: &str = "The prior owner has not been proven gone. Finish quitting it and check again.";
const LINEAGE: &str =
    "The app or helper belongs to another distribution. Reopen the original installation channel.";
const PROTOCOL: &str =
    "The app uses a different host protocol or storage format. Open a compatible release.";
const BUILD_ORDER: &str = "The app is older or changed without a higher build number. Restore the original or a newer verified build.";

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Upgrades {
    components: BTreeMap<String, Component>,
    owner_pid: Option<u32>,
    #[serde(default)]
    pub(crate) recovery: Option<Recovery>,
    #[serde(default)]
    last_recovery: Option<Recovery>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    cursor_profiles: BTreeMap<String, CursorProfile>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    saved_executions: BTreeMap<String, (String, String)>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    prior_checks: BTreeMap<String, Recovery>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Component {
    active: Option<Installation>,
    observed: Option<Installation>,
    previous: Option<Installation>,
    generation: u64,
    phase: Phase,
    reason: Option<String>,
    binding: String,
    #[serde(default)]
    resume: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    native: bool,
    // A transient busy/absent observation must not undo an explicit defer.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    user_deferred: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    policy_retry: Option<continuity::PolicyRetry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    started: Option<Installation>,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Phase {
    #[default]
    Missing,
    Current,
    Changed,
    Blocked,
    Deferred,
}

fn affected<'a>(component: &'a str, agents: &'a [Agent]) -> impl Iterator<Item = &'a Agent> {
    agents
        .iter()
        .filter(move |a| BUNDLE.contains(&component) || a.provider == component)
}

fn drain(component: &str, agents: &[Agent]) -> Result<(), String> {
    if affected(component, agents).any(|a| {
        a.target.turn_id.is_some()
            || !matches!(
                a.state.as_str(),
                "idle" | "completed" | "cancelled" | "interrupted" | "failed" | "unavailable"
            )
            || a.messages.iter().any(|m| m.status == "uncertain")
    }) {
        return Err(BUSY.into());
    }
    Ok(())
}

fn paused(id: &str, agents: &[Agent]) -> bool {
    affected(id, agents).all(|a| a.queue.is_empty() || a.paused)
}

fn digest(data: impl Serialize) -> String {
    format!(
        "{:x}",
        Sha256::digest(serde_json::to_vec(&data).expect("serializable upgrade identity"))
    )
}

fn binding(id: &str, agents: &[Agent]) -> String {
    digest(affected(id, agents).collect::<Vec<_>>())
}

fn prior_gone(pid: u32) -> bool {
    // Absence only. A live or reused PID never confers authority to signal.
    i32::try_from(pid)
        .ok()
        .and_then(Pid::from_raw)
        .is_some_and(|p| test_kill_process(p) == Err(rustix::io::Errno::SRCH))
}

fn build(identity: &Installation) -> Option<u64> {
    identity
        .version
        .rsplit_once(" (")?
        .1
        .strip_suffix(')')?
        .parse()
        .ok()
}

// Runtime::observe verifies the current manifest, hashes and exact paths as
// one image after bridge validation. Paths identify that launch, not a
// distribution lineage. A Cellar upgrade rotates both canonical locations.
fn compatible(old: &Installation, new: &Installation) -> Result<(), &'static str> {
    if old == new {
        return Ok(());
    }
    if old.origin != new.origin || old.origin == "unbundled" {
        return Err(LINEAGE);
    }
    if old.protocol != new.protocol {
        return Err(PROTOCOL);
    }
    match (build(old), build(new)) {
        (Some(a), Some(b))
            if b > a || (b == a && old.version == new.version && old.sha256 == new.sha256) =>
        {
            Ok(())
        }
        _ => Err(BUILD_ORDER),
    }
}

impl Component {
    fn pending(&self) -> bool {
        matches!(
            self.phase,
            Phase::Changed | Phase::Blocked | Phase::Deferred
        )
    }
    fn expected(&self) -> String {
        digest(self)
    }
    fn activate(&mut self) {
        if self.active != self.observed {
            self.previous = self.active.take();
        }
        self.active = self.observed.clone();
        self.phase = Phase::Current;
        self.user_deferred = false;
        self.resume = false;
        self.policy_retry = None;
        self.started = None;
        self.binding.clear();
        self.reason = None;
    }
    fn observe(
        &mut self,
        id: &str,
        seen: Option<Installation>,
        agents: &[Agent],
        fault: Option<&str>,
        paired: bool,
    ) {
        if PROVIDERS.contains(&id) && self.phase == Phase::Deferred && self.policy_retry.is_none() {
            self.user_deferred = true;
        }
        let changed = self.observed != seen;
        if changed {
            self.generation = self.generation.saturating_add(1);
            self.observed = seen;
        }
        if self.active.is_none() && self.observed.is_none() && fault.is_none() && !paired {
            self.phase = Phase::Missing;
            self.reason = Some("No verified installation selected.".into());
            return;
        }
        // First verified installation has no earlier execution to adopt.
        if !paired
            && !self.pending()
            && fault.is_none()
            && (self.active == self.observed
                || (self.active.is_none()
                    && !affected(id, agents).any(|a| a.target.session_id.is_some())))
        {
            self.activate();
            return;
        }
        self.binding = binding(id, agents);
        let saved = PROVIDERS.contains(&id)
            && self.active != self.observed
            && affected(id, agents).any(|a| a.target.session_id.is_some());
        self.resume = saved
            && continuity::supported_profile(
                id,
                self.active.as_ref(),
                self.observed.as_ref(),
                self.native,
            );
        let issue = if self.observed.is_none() {
            Some(UNVERIFIED)
        } else if self.started.is_some() && self.started != self.observed {
            Some(
                "Restore the CLI used for the interrupted check. It may already have updated the profile.",
            )
        } else if fault.is_some() {
            fault
        } else if drain(id, agents).is_err() || !paused(id, agents) {
            Some(BUSY)
        } else if saved && !self.resume {
            Some(continuity::unsupported(id))
        } else {
            None
        };
        if let Some(retry) = &self.policy_retry {
            // A started candidate cannot be rolled back, even if it failed
            // before the first thread read. Never silently retarget a retry.
            if issue.is_none() && self.resume && retry.matches(self, agents) {
                self.phase = Phase::Deferred;
                self.reason = Some(retry.reason.clone());
            } else {
                self.phase = Phase::Blocked;
                self.reason = Some(issue.unwrap_or(STALE).into());
            }
        } else if let Some(reason) = issue {
            self.phase = Phase::Blocked;
            self.reason = Some(reason.into());
        } else if changed || self.phase != Phase::Deferred {
            self.phase = Phase::Changed;
            self.reason = Some(if self.resume && id == "cursor" {
                "Recover verifies each saved Cursor checkpoint without sending a prompt. Messages stay paused."
            } else if self.resume && id == "claude" {
                "Recover checks each saved Claude session without sending a prompt. Messages stay paused."
            } else if self.resume {
                "Recover checks each saved Codex thread without sending a prompt. Messages stay paused."
            } else if BUNDLE.contains(&id) {
                "Review the app in Updates & recovery and choose Recover to confirm this installation. Messages stay paused."
            } else {
                "Review the verified installation before reconnecting. Saved messages stay paused."
            }.into());
        }
    }
    fn can_rollback(&self, id: &str) -> bool {
        PROVIDERS.contains(&id)
            && self.pending()
            && self.policy_retry.is_none()
            && self.started.is_none()
            && self
                .active
                .as_ref()
                .zip(self.observed.as_ref())
                .is_some_and(|(old, new)| {
                    old != new
                        && (!self.native || (old.path != new.path && old.resolved != new.resolved))
                })
            && (self.phase != Phase::Blocked
                || self.reason.as_deref() == Some(continuity::unsupported(id)))
    }
}

impl Upgrades {
    /// Only a verified application and its exact current helper can
    /// authorize an idle handoff for installation replacement.
    pub fn bundle_current(&self) -> bool {
        BUNDLE.iter().all(|id| {
            self.components.get(*id).is_some_and(|record| {
                record.phase == Phase::Current
                    && record.active.is_some()
                    && record.active == record.observed
            })
        })
    }

    /// Run under the current store lease. Persist a changed checkpoint before
    /// dispatch. This method never starts, resumes, interrupts or loads a chat.
    pub fn verify(&mut self, runtime: &Runtime, registry: &Registry, agents: &[Agent]) -> bool {
        let image = runtime.observe();
        self.inspect(image, |id| registry.installation(id), agents)
    }

    fn inspect(
        &mut self,
        image: Option<(Option<Installation>, Installation)>,
        get: impl Fn(&str) -> Option<Installation>,
        agents: &[Agent],
    ) -> bool {
        self.inspect_profiles(image, get, agents, |_| false)
    }

    pub(crate) fn verify_profiles(
        &mut self,
        runtime: &Runtime,
        registry: &Registry,
        agents: &[Agent],
        native: impl Fn(&str) -> bool,
    ) -> bool {
        self.inspect_profiles(
            runtime.observe(),
            |id| registry.installation(id),
            agents,
            native,
        )
    }

    fn inspect_profiles(
        &mut self,
        image: Option<(Option<Installation>, Installation)>,
        get: impl Fn(&str) -> Option<Installation>,
        agents: &[Agent],
        native: impl Fn(&str) -> bool,
    ) -> bool {
        let before = self.clone();
        let (app, host) = image.map(|(a, h)| (a, Some(h))).unwrap_or_default();
        let bundle = [("app", app), ("runtime", host)];
        let was_app = self
            .components
            .get("app")
            .is_some_and(|m| m.active.is_some());
        let switched = bundle.iter().any(|(id, seen)| {
            self.components.get(*id).is_some_and(|m| {
                m.pending()
                    || m.active
                        .as_ref()
                        .is_some_and(|old| Some(old) != seen.as_ref())
            })
        });
        let mut fault = None;
        if switched {
            if self.owner_pid.is_none_or(|pid| !prior_gone(pid)) {
                fault = Some(OWNER);
            } else if !was_app {
                fault = Some(LINEAGE);
            } else {
                fault = bundle.iter().find_map(|(id, seen)| {
                    let Some((old, new)) = self
                        .components
                        .get(*id)
                        .and_then(|c| c.active.as_ref())
                        .zip(seen.as_ref())
                    else {
                        return Some(UNVERIFIED);
                    };
                    compatible(old, new).err()
                });
            }
        }
        let invalid = bundle[1].1.is_none();
        for (id, seen) in bundle {
            let paired = switched && (id == "runtime" || was_app);
            let problem = if invalid && id == "runtime" {
                Some(UNVERIFIED)
            } else if paired {
                fault
            } else {
                None
            };
            self.components
                .entry(id.into())
                .or_default()
                .observe(id, seen, agents, problem, paired);
        }
        if !switched && !invalid {
            self.owner_pid = Some(std::process::id());
        }
        for id in PROVIDERS {
            let c = self.components.entry(id.into()).or_default();
            c.native = native(id);
            c.observe(id, get(id), agents, None, false);
            if id == "cursor" && c.resume && !self.cursor_proven(agents) {
                let c = self.components.get_mut(id).expect("observed component");
                c.resume = false;
                if c.phase != Phase::Blocked {
                    c.phase = Phase::Blocked;
                    c.reason = Some(continuity::unsupported(id).into());
                }
            }
        }
        self.fence_recovery();
        *self != before
    }

    fn bundle_block(&self) -> Option<String> {
        for id in BUNDLE {
            let Some(record) = self.components.get(id) else {
                return Some(UNVERIFIED.into());
            };
            if record.pending() || (id == "runtime" && record.phase != Phase::Current) {
                return Some(record.reason.clone().unwrap_or_else(|| UNVERIFIED.into()));
            }
        }
        None
    }

    /// Also check after terminal events. A turn in progress when the
    /// installation changed may have settled since the first observation.
    pub fn hold_required(&self, provider: &str) -> bool {
        self.bundle_block().is_some()
            || self
                .components
                .get(provider)
                .is_some_and(Component::pending)
    }

    pub fn blocked(&self, provider: &str) -> Option<String> {
        self.bundle_block()
            .or_else(|| match self.components.get(provider) {
                Some(c) if PROVIDERS.contains(&provider) && c.phase == Phase::Current => None,
                Some(c) => Some(c.reason.clone().unwrap_or_else(|| UNVERIFIED.into())),
                None => Some(UNVERIFIED.into()),
            })
    }

    /// Project only the first outstanding installation fence. The review
    /// token is the same generation and work binding checked by apply().
    pub(crate) fn installation_hold(
        &self,
        provider: &str,
    ) -> Option<(&'static str, Option<String>)> {
        if self.bundle_block().is_some() {
            return Some(if BUNDLE.iter().all(|id| self.recoverable(id)) {
                ("workspace_changed", Some(self.expected("app")))
            } else {
                ("workspace_unverified", None)
            });
        }
        let component = self.components.get(provider)?;
        if component.phase == Phase::Current {
            return None;
        }
        if self
            .recovery
            .as_ref()
            .is_some_and(|check| check.provider == provider)
        {
            return Some(("recovery_running", None));
        }
        Some(if self.recoverable(provider) {
            ("installation_changed", Some(self.expected(provider)))
        } else {
            ("installation_unverified", None)
        })
    }

    /// Projection only. The host repeats all admission checks and looks up
    /// the live receipt again before executing the selected step.
    pub(crate) fn automatic_step(
        &self,
        id: &str,
        digest: &str,
        refresh: bool,
        installed: bool,
    ) -> Option<&'static str> {
        let c = self.components.get(id)?;
        let active = c.active.as_ref()?;
        if !PROVIDERS.contains(&id)
            || self.bundle_block().is_some()
            || self.recovery.is_some()
            || c.phase == Phase::Deferred
            || c.user_deferred
            || c.started.is_some()
            || c.policy_retry.is_some()
        {
            return None;
        }
        // A redirected alias can be detected between snapshots, before
        // observe() has changed the persisted component from Current.
        if !installed {
            return (active.sha256 == digest
                && (c.phase == Phase::Current || c.observed.is_none()))
            .then_some("adopt");
        }
        let observed = c.observed.as_ref()?;
        match c.phase {
            Phase::Changed
                if active.sha256 == digest && Registry::successor(id, active, observed) =>
            {
                Some("recover")
            }
            Phase::Current
                if active == observed
                    && (refresh && active.sha256 == digest
                        || c.previous.as_ref().is_some_and(|p| {
                            p.sha256 == digest
                                && p.sha256 != active.sha256
                                && Registry::successor(id, p, active)
                        })) =>
            {
                Some("verify")
            }
            _ => None,
        }
    }

    fn recoverable(&self, id: &str) -> bool {
        self.components
            .get(id)
            .is_some_and(|component| matches!(component.phase, Phase::Changed | Phase::Deferred))
    }

    pub fn can_adopt(&self, provider: &str, agents: &[Agent]) -> Result<(), String> {
        if !PROVIDERS.contains(&provider) {
            return Err(STALE.into());
        }
        if let Some(reason) = self.bundle_block() {
            return Err(reason);
        }
        // A moved or removed executable must be selectable again. Never
        // overwrite a staged candidate or a started verification.
        if self
            .recovery
            .as_ref()
            .is_some_and(|r| r.provider == provider)
            || self.components.get(provider).is_none_or(|c| {
                c.pending()
                    && (c.observed.is_some() || c.policy_retry.is_some() || c.started.is_some())
            })
        {
            return Err(STALE.into());
        }
        if affected(provider, agents).any(|a| a.target.session_id.is_some())
            && self
                .prior_installation(provider)
                .is_none_or(|old| !continuity::can_reimport(provider, old))
        {
            return Err(continuity::unsupported(provider).into());
        }
        drain(provider, agents)
    }

    /// A successful explicit selection with no connected account or work
    /// can proceed directly to its first handshake. An out-of-band change
    /// or a deferred, interrupted or blocked update still requires review.
    pub(crate) fn confirm_unused_selection(&mut self, id: &str, agents: &[Agent]) {
        if PROVIDERS.contains(&id)
            && self
                .components
                .get(id)
                .is_some_and(|c| c.phase == Phase::Changed && !c.resume)
            && !affected(id, agents).any(|a| a.target.session_id.is_some() || !a.queue.is_empty())
            && self.check(id, &self.expected(id), agents).is_ok()
        {
            self.components
                .get_mut(id)
                .expect("checked provider")
                .activate();
        }
    }

    fn expected(&self, id: &str) -> String {
        if BUNDLE.contains(&id) {
            digest(BUNDLE.map(|key| self.components.get(key)))
        } else {
            self.components[id].expected()
        }
    }

    pub fn status(&self) -> Value {
        let rows = self
            .components
            .iter()
            .map(|(id, c)| {
                let available = !PROVIDERS.contains(&id.as_str()) || self.bundle_block().is_none();
                let candidate = c
                    .observed
                    .as_ref()
                    .filter(|a| Some(*a) != c.active.as_ref());
                json!({
                    "component": id,
                    "expected": self.expected(id),
                    "version": c.active.as_ref().map(|a| &a.version),
                    "candidate": candidate.map(|a| &a.version),
                    "state": c.phase,
                    "reason": c.reason,
                    "can_recover": available && self.recoverable(id),
                    "can_defer": available && c.phase == Phase::Changed,
                    "can_rollback": available && c.can_rollback(id)
                })
            })
            .collect::<Vec<_>>();
        json!({"components":rows})
    }

    fn check(&self, id: &str, expected: &str, agents: &[Agent]) -> Result<(), String> {
        let Some(c) = self.components.get(id) else {
            return Err(STALE.into());
        };
        if !c.pending() || self.expected(id) != expected || c.binding != binding(id, agents) {
            return Err(STALE.into());
        }
        if !BUNDLE.contains(&id)
            && let Some(reason) = self.bundle_block()
        {
            return Err(reason);
        }
        if !paused(id, agents) {
            return Err(BUSY.into());
        }
        drain(id, agents)
    }

    pub fn apply(&mut self, action: &UpdateAction, agents: &[Agent]) -> Result<String, String> {
        let (id, expected, defer) = match action {
            UpdateAction::Recheck => {
                return Ok("Checked the active installations. Saved work is unchanged.".into());
            }
            UpdateAction::Defer {
                component,
                expected,
            } => (component, expected, true),
            UpdateAction::Recover {
                component,
                expected,
                ..
            } => (component, expected, false),
            _ => return Err(STALE.into()),
        };
        self.check(id, expected, agents)?;
        if !defer && self.requires_resume(id) {
            return Err(CONTINUITY.into());
        }
        let bundle = BUNDLE.contains(&id.as_str());
        let keys = if bundle {
            BUNDLE.to_vec()
        } else {
            vec![id.as_str()]
        };
        for key in &keys {
            let c = &self.components[*key];
            if !matches!(c.phase, Phase::Changed | Phase::Deferred)
                || c.binding != binding(key, agents)
            {
                return Err(c.reason.clone().unwrap_or_else(|| STALE.into()));
            }
        }
        if bundle && self.owner_pid.is_none_or(|p| !prior_gone(p)) {
            return Err(OWNER.into());
        }
        for key in keys {
            let c = self.components.get_mut(key).expect("checked component");
            if defer {
                c.phase = Phase::Deferred;
                c.user_deferred = !bundle;
                c.reason = Some("Update deferred. Messages remain paused.".into());
            } else {
                c.activate();
            }
        }
        if !defer && bundle {
            self.owner_pid = Some(std::process::id());
        }
        Ok(if defer {
            "Update deferred."
        } else {
            "Installation confirmed. Check the connection before resuming saved work."
        }
        .into())
    }

    /// Rollback only while the candidate is fenced and unused. Once a build
    /// can have changed its profile there is no safe automatic downgrade.
    pub fn rollback(
        &mut self,
        registry: &Registry,
        provider: &str,
        expected: &str,
        agents: &[Agent],
    ) -> Result<String, String> {
        self.check(provider, expected, agents)?;
        let record = &self.components[provider];
        if !record.can_rollback(provider) {
            return Err(STALE.into());
        }
        let (Some(from), Some(to)) = (&record.observed, &record.active) else {
            return Err(STALE.into());
        };
        registry
            .rollback(provider, from, to)
            .map_err(|_| STALE.to_owned())?;
        if registry.installation(provider).as_ref() != Some(to) {
            return Err(UNVERIFIED.into());
        }
        let c = self.components.get_mut(provider).expect("checked provider");
        c.observed = c.active.clone();
        c.activate();
        Ok("Previous installation restored. Check the connection before resuming.".into())
    }
}

#[cfg(test)]
mod tests;
