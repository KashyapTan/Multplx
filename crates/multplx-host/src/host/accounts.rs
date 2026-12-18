//! A queue belongs to the account that accepted its work, even before the
//! first provider handshake. Offline work requires a reviewed account at Resume.
use super::*;
use setup::Account;

pub(super) const VERIFY: &str = "Verify the original account and profile before continuing, or disconnect it from this workspace.";
const CONNECT: &str = "Connect a verified provider before resuming saved work.";
const REVIEW: &str = "Review the connected account before resuming saved work.";
const ORIGINAL: &str = "Reconnect the original provider account to resume saved work.";
const DENIED: &str = "This account has no available usage. Check usage before continuing.";

impl Account {
    // The Cursor adapter's account digest already covers the private
    // profile, user and team. Also bind the exact verified package.
    fn cursor_plan(&self) -> Option<String> {
        use sha2::{Digest, Sha256};
        let id = self.identity.strip_prefix("cursor-")?;
        if self.source() != AuthSource::Private
            || self.digest.is_empty()
            || id.len() != 64
            || !id.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return None;
        }
        let mut h = Sha256::new();
        h.update(b"cursor-private-plan-v1\0");
        h.update(id.as_bytes());
        h.update(self.digest.as_bytes());
        Some(format!("{:x}", h.finalize()))
    }

    pub(super) fn set_plan(&mut self, approved: bool) -> Result<(), Fault> {
        self.plan_approval = if approved {
            Some(self.cursor_plan().ok_or_else(|| {
                Fault(
                    "stale_target",
                    "Verify your Cursor sign-in before enabling this plan.".into(),
                )
            })?)
        } else {
            None
        };
        Ok(())
    }

    pub(super) fn plan_allowed(&self, provider: &str) -> bool {
        provider != "cursor"
            || self.plan_approval.is_some() && self.plan_approval == self.cursor_plan()
    }

    pub(super) fn source(&self) -> AuthSource {
        if self.cli_profile.is_some() || self.identity.starts_with("cli:") {
            AuthSource::Cli
        } else {
            AuthSource::Private
        }
    }

    pub(super) fn matches_source(&self, provider: &str) -> bool {
        match self.source() {
            AuthSource::Private => !self.identity.is_empty(),
            AuthSource::Cli => {
                Registry::supports_cli_login(provider)
                    && self.cli_profile.is_some()
                    && self.identity.starts_with("cli:")
            }
        }
    }

    pub(super) fn fence_identity(
        &mut self,
        provider: &str,
        event: &crate::providers::Observation,
    ) -> bool {
        use crate::providers::{Error, Event, Observation};
        if !(provider == "claude" || provider == "codex" && self.source() == AuthSource::Cli) {
            return false;
        }
        let invalid = match event {
            // A turn blocked for unknown allowance (including an unavailable
            // quota RPC) is not evidence that the account changed.
            Observation::Failure(
                Error::Auth | Error::Billing | Error::ClaudePlan | Error::CodexWorkspace,
            )
            | Observation::Event(
                Event::Blocked(Error::Auth | Error::ClaudePlan) | Event::SignedOut,
            ) => true,
            Observation::Event(Event::Account(id)) => id != &self.identity,
            _ => false,
        };
        if invalid {
            self.verification_required = true;
            self.usage = None;
        }
        invalid
    }

    pub(super) fn check_usage(&self) -> Result<(), &'static str> {
        if usage::current(self.usage.as_ref()).and_then(|u| u.allowed) == Some(false) {
            return Err(DENIED);
        }
        Ok(())
    }
}

impl State {
    pub(super) fn verified_account(&self, provider: &str) -> Option<&Account> {
        self.providers.get(provider).filter(|a| {
            !a.verification_required && a.matches_source(provider) && !a.digest.is_empty()
        })
    }

    /// No permission to run follows from a local edit. In particular, editing
    /// while signed out must neither erase the old pin nor adopt a new one.
    pub(super) fn check_intake(&mut self, cid: &str, command: &Command) -> Result<(), Fault> {
        let chat = &self.chats[cid];
        let current = self.verified_account(&chat.agent.provider);
        if matches!(command, Command::Send { .. } | Command::Resume { .. }) {
            self.require_plan(&chat.agent.provider)
                .map_err(|reason| Fault("blocked", reason.into()))?;
        }
        match command {
            Command::Edit { .. } if chat.queue.paused() || chat.account.is_none() => return Ok(()),
            Command::Resume { account, .. } => {
                if let Some(expected) = account
                    && current.map(|a| &a.identity) != Some(expected)
                {
                    return Err(Fault("stale_target", REVIEW.into()));
                }
                if chat.account.is_none() {
                    if chat.queue.items().is_empty() {
                        return Ok(());
                    }
                    if current.is_none() {
                        return Err(Fault("blocked", CONNECT.into()));
                    }
                    if account.is_none() {
                        return Err(Fault("blocked", REVIEW.into()));
                    }
                }
            }
            Command::Send { .. } if chat.account.is_none() => {
                // An additional send never confirms older unbound inputs.
                if current.is_none() {
                    return Ok(());
                }
                if !chat.queue.items().is_empty() {
                    return Err(Fault("blocked", REVIEW.into()));
                }
            }
            Command::Send { .. } | Command::Edit { .. } => {}
            _ => return Ok(()),
        }
        let account = current.ok_or_else(|| Fault("blocked", CONNECT.into()))?;
        if chat
            .account
            .as_ref()
            .is_some_and(|id| id != &account.identity)
        {
            return Err(Fault("stale_target", ORIGINAL.into()));
        }
        account
            .check_usage()
            .map_err(|e| Fault("blocked", e.into()))?;
        if chat.account.is_none() {
            let identity = account.identity.clone();
            self.chats.get_mut(cid).unwrap().account = Some(identity);
        }
        Ok(())
    }
}

impl Chat {
    fn bound_account<'a>(&self, state: &'a State) -> Result<&'a Account, &'static str> {
        let current = state
            .verified_account(&self.agent.provider)
            .ok_or(CONNECT)?;
        match &self.account {
            None => return Err(REVIEW),
            Some(id) if id != &current.identity => return Err(ORIGINAL),
            _ => {}
        }
        Ok(current)
    }

    pub(super) fn launch_account<'a>(&self, state: &'a State) -> Result<&'a Account, &'static str> {
        if self.awaiting_model.is_some() {
            return Err("Choose a model in Inbox before starting this assignment.");
        }
        let current = self.bound_account(state)?;
        state.require_plan(&self.agent.provider)?;
        current.check_usage()?;
        Ok(current)
    }

    fn pending_account_issue(&self, state: &State) -> Option<&'static str> {
        if self.queue.active().is_some()
            || !self.queue.has_pending()
            || state.timing.active(&self.agent.target)
        {
            return None;
        }
        self.launch_account(state).err()
    }

    /// The dependency list contains only open tasks. Share the same account
    /// review gate as the snapshot without copying the queue or transcript.
    pub(super) fn projected_open_queue_paused(&self, state: &State) -> bool {
        self.queue.paused() || self.pending_account_issue(state) == Some(REVIEW)
    }

    pub(super) fn project_account(&self, state: &State, agent: &mut Agent) {
        // An unanswered question can exist while the queue is empty.
        agent.question_account_matches = Some(self.bound_account(state).is_ok());
        if matches!(agent.state.as_str(), "cancelled" | "retired") {
            return;
        }
        if let Some(reason) = self.pending_account_issue(state) {
            if reason == REVIEW {
                // Legacy and offline queues can be locally ready without an
                // account. Only explicit Resume can authorize their release.
                agent.paused = true;
                agent.state = "interrupted".into();
            }
            if reason != CONNECT || agent.paused {
                agent.reason = Some(reason.into());
            }
        }
    }
}

#[cfg(test)]
mod tests;
