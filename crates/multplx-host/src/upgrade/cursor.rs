//! Recover a moved copy of the *same* private Cursor release. The selected
//! preferences describe the next turn and cannot prove the settings of the
//! checkpoint. Capture the effective launch inputs only after a verified Ready.
use super::*;
use crate::{projects::Checkout, protocol::Target, providers::Config};
use std::{os::unix::fs::MetadataExt, path::Path};

const STALE_PROFILE: &str = "Cursor’s saved profile, workspace or permissions could not be verified. Restore the previous installation. Messages remain paused.";

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct CursorProfile {
    scope: String,
    assignment: String,
    effort: Option<String>,
    model: String,
}

fn directory(path: &Path) -> Option<String> {
    let metadata = path.symlink_metadata().ok()?;
    (metadata.is_dir() && path.canonicalize().ok()? == path && path.to_str().is_some())
        .then(|| digest((path, metadata.dev(), metadata.ino())))
}

fn assignment(t: &Target, session: &str, model: &str) -> String {
    // Writer leases rotate on relaunch and are verified separately by the
    // host. A new attempt, execution or session requires its own Ready.
    digest((
        &t.home_id,
        &t.conversation_id,
        &t.task_id,
        &t.attempt_id,
        t.revision,
        t.generation,
        t.execution_id
            .strip_prefix("ended:")
            .unwrap_or(&t.execution_id),
        session,
        model,
    ))
}

impl CursorProfile {
    pub(crate) fn capture(config: &Config, checkout: Option<&Checkout>) -> Option<Self> {
        if config.provider != "cursor"
            || !crate::providers::version::supported("cursor", &config.version)
            || config.probe
        {
            return None;
        }
        let account = config.account.as_deref()?;
        if account.is_empty() || account.starts_with("cli:") {
            return None;
        }
        let scope = digest((
            &config.sha256,
            account,
            &config.role,
            config.writable,
            directory(&config.home)?,
            directory(&config.cwd)?,
            checkout.map(|c| (&c.lease, &c.project_id)),
        ));
        Some(Self {
            // Preserve all legacy checkpoint hashes exactly.
            scope: if config.full_access {
                digest(("full_access", scope))
            } else {
                scope
            },
            assignment: String::new(),
            effort: config.effort.clone(),
            model: config.model.clone()?,
        })
    }

    fn matches(&self, agent: &Agent) -> bool {
        let t = &agent.target;
        t.session_id
            .as_deref()
            .zip(agent.actual_model.as_deref())
            .is_some_and(|(session, model)| self.assignment == assignment(t, session, model))
    }

    pub(crate) fn accepts_launch(&self, model: &str, choices: &[String]) -> bool {
        self.model != model || self.accepts(choices)
    }

    pub(crate) fn accepts(&self, choices: &[String]) -> bool {
        self.effort
            .as_ref()
            .map_or_else(|| choices.is_empty(), |e| choices.contains(e))
    }
}

impl Upgrades {
    pub(crate) fn cursor_ready(
        &mut self,
        profile: Option<CursorProfile>,
        t: &Target,
        session: &str,
        model: &str,
        choices: &[String],
    ) {
        self.cursor_profiles.remove(&t.conversation_id);
        if let Some(mut saved) = profile.filter(|p| p.model == model && p.accepts(choices)) {
            saved.assignment = assignment(t, session, model);
            self.cursor_profiles
                .insert(t.conversation_id.clone(), saved);
        }
    }

    pub(super) fn cursor_proven(&self, agents: &[Agent]) -> bool {
        affected("cursor", agents)
            .filter(|a| a.target.session_id.is_some())
            .all(|agent| {
                self.cursor_profiles
                    .get(&agent.target.conversation_id)
                    .is_some_and(|p| p.matches(agent))
            })
    }

    pub(crate) fn verify_cursor(
        &self,
        agent: &Agent,
        config: &mut Config,
        checkout: Option<&Checkout>,
    ) -> Result<CursorProfile, String> {
        let saved = self
            .cursor_profiles
            .get(&agent.target.conversation_id)
            .filter(|p| p.matches(agent))
            .ok_or(STALE_PROFILE)?;
        if !self
            .prior_installation("cursor")
            .is_some_and(|prior| prior.version == config.version && prior.sha256 == config.sha256)
            || config.resume != agent.target.session_id
            || config.model != agent.actual_model
            || config.apply_preferences
            || !config.tools.is_empty()
            || !config.mcp_servers.is_empty()
            || CursorProfile::capture(config, checkout).is_none_or(|p| p.scope != saved.scope)
        {
            return Err(STALE_PROFILE.into());
        }
        config.effort = saved.effort.clone();
        Ok(saved.clone())
    }
}
