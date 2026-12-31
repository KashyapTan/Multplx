//! One dedicated execution per saved thread. Opening the existing adapter
//! performs the ID-only inspection and resume. There is no Start control on
//! this path. A missing callback never authorizes a replacement or retry.
use super::*;
use crate::providers::{Error, Event, Execution, Observation};
#[cfg(test)]
mod update_readiness;
use std::collections::BTreeSet;

const PROFILE: &str = "Verify the original CLI profile and account before recovering. If you cannot restore the session, choose New provider session where available.";
const UNSAFE: &str =
    "Check the saved account, workspace and prior execution exit before recovering this provider.";
const DISCONNECTED: &str = "The saved thread or its exit could not be verified. Messages are paused. Reconcile the interrupted recovery before continuing.";

impl State {
    // A second replacement can arrive before the prior checkpoint's catalog.
    // Reuse its exact, exited thread proof only for another no-turn check.
    fn checkpoint_account(&self, provider: &str, target: &Target) -> Option<&setup::Account> {
        self.verified_account(provider).or_else(|| {
            self.sync_account(provider).filter(|a| {
                a.catalog_refresh_required
                    && self
                        .upgrades
                        .prior_installation(provider)
                        .is_some_and(|p| p.sha256 == a.digest)
                    && self.upgrades.inspected_on_current(provider, target)
            })
        })
    }
}

impl Host {
    pub(in crate::host) fn validate_session_recovery(
        &self,
        provider: &str,
    ) -> Result<String, Fault> {
        let state = self.store.state();
        if self.runs.values().any(|run| run.provider == provider) {
            return Err("Wait for the active provider process to finish."
                .to_owned()
                .into());
        }
        if let Some(reason) = state.upgrades.blocked(provider) {
            return Err(reason.into());
        }
        if state.chats.values().any(|chat| {
            chat.agent.provider == provider
                && chat.agent.target.session_id.is_some()
                && !chat
                    .account
                    .as_deref()
                    .is_some_and(|id| id.starts_with("cli:"))
        }) {
            return Err(PROFILE.to_owned().into());
        }
        self.can_upgrade(state, provider)?;
        let count = state
            .chats
            .values()
            .filter(|chat| {
                chat.agent.provider == provider && chat.agent.target.session_id.is_some()
            })
            .count();
        Ok(if count == 0 {
            "No saved sessions to check.".into()
        } else {
            format!(
                "Checked local ownership, workspaces and exits for {count} saved session(s). No provider session was opened."
            )
        })
    }

    fn bind_upgrade_profile(
        &self,
        state: &State,
        original: &Target,
        config: &mut crate::providers::Config,
    ) -> Result<(), Fault> {
        if !config
            .account
            .as_deref()
            .is_some_and(|a| a.starts_with("cli:"))
        {
            return Err(PROFILE.to_owned().into());
        }
        let account = state
            .checkpoint_account(&config.provider, original)
            .filter(|a| {
                Some(&a.identity) == config.account.as_ref()
                    && state.upgrades.accepts_digest(&config.provider, &a.digest)
            })
            .ok_or(PROFILE.to_owned())?;
        let pin = account.cli_profile.as_deref().ok_or(PROFILE.to_owned())?;
        config.codex_hooks_approved |= account.codex_hooks_approved;
        config.codex_workspace_approved = account.codex_workspace_approved;
        config.personal_instructions_approved = account.personal_instructions_approved;
        self.registry
            .use_cli_profile(config, Some(pin))
            .map_err(|e| Fault("blocked", e.to_string()))?;
        self.check_workspace_identity(config)?;
        Ok(())
    }

    pub(in crate::host) fn can_upgrade(&self, state: &State, provider: &str) -> Result<(), Fault> {
        self.store.verify()?;
        if self.quitting || !state.pending_quits.is_empty() {
            return Err(UNSAFE.to_owned().into());
        }
        let mut sessions = BTreeSet::new();
        let mut identity = None;
        for chat in state
            .chats
            .values()
            .filter(|c| c.agent.provider == provider)
        {
            let t = &chat.agent.target;
            if chat.execution.is_some()
                || chat.queue.active().is_some()
                || !chat.permissions.is_empty()
                || state.timing.active(t)
                || t.turn_id.is_some()
                || chat.has_pending_effects()
            {
                return Err(UNSAFE.to_owned().into());
            }
            let Some(session) = &t.session_id else {
                continue;
            };
            state.tree.update_ready(t)?;
            let prior = state
                .upgrades
                .prior_installation(provider)
                .ok_or(UNSAFE.to_owned())?;
            let lease = self
                .store
                .home_lease(t.lease_id())
                .ok_or(UNSAFE.to_owned())?;
            let account = chat.account.as_ref().ok_or(UNSAFE.to_owned())?;
            let execution = state.upgrades.session_execution(t);
            let native = account.starts_with("cli:");
            if native
                && !state.checkpoint_account(provider, t).is_some_and(|a| {
                    a.identity == *account
                        && state.upgrades.accepts_digest(provider, &a.digest)
                        && a.cli_profile.is_some()
                })
            {
                return Err(PROFILE.to_owned().into());
            }
            let exit = chat.exits.get(execution).ok_or(UNSAFE.to_owned())?;
            if t.owner_id != lease.owner_id
                || t.epoch != lease.epoch
                || t.generation != lease.home.generation
                || account.is_empty()
                || identity
                    .replace(account)
                    .is_some_and(|prev| prev != account)
                || session.is_empty()
                || !sessions.insert(session)
                || !exit.output_closed
                || (exit.process.executable != prior.resolved
                    && !state.upgrades.inspected_on_current(provider, t))
                || exit.process.launch_id.is_empty()
                || !matches!(
                    (exit.code, exit.signal),
                    (Some(0..=255), None) | (None, Some(1..))
                )
                || chat
                    .agent
                    .actual_model
                    .as_ref()
                    .is_none_or(String::is_empty)
            {
                return Err(UNSAFE.to_owned().into());
            }
            let (cwd, checkout) = self.saved_workspace(state, t)?;
            // Re-selection is local. If the previous executable disappeared,
            // revalidate the selected candidate before reserving recovery.
            if self.registry.installation(provider).is_none() {
                if state.upgrades.requires_resume(provider) {
                    return Err("Select the replacement CLI in provider settings."
                        .to_owned()
                        .into());
                }
                continue;
            }
            // A private profile can be migrated through an explicit
            // matching-account connection. Never launch it for a check.
            if state.upgrades.requires_resume(provider) {
                if !native {
                    return Err(PROFILE.to_owned().into());
                }
                let agent = &chat.agent;
                let mut config = self
                    .registry
                    .prepare(
                        t,
                        provider,
                        &agent.role,
                        "",
                        &cwd,
                        agent.actual_model.as_deref(),
                        chat.workspace_edit() && checkout.is_some(),
                    )
                    .map_err(|e| e.to_string())?;
                config.full_access = chat.permission() == FileAccess::FullAccess;
                config.account = chat.account.clone();
                config.verify_checkpoint = true;
                self.bind_upgrade_profile(state, t, &mut config)?;
                if provider == "cursor" {
                    state
                        .upgrades
                        .verify_cursor(agent, &mut config, checkout.as_ref())?;
                }
            }
        }
        Ok(())
    }

    pub(in crate::host) fn saved_workspace(
        &self,
        state: &State,
        t: &Target,
    ) -> Result<(PathBuf, Option<crate::projects::Checkout>), Fault> {
        let workspace = state.workspace_target(t)?;
        let checkout = state.projects.checkout(workspace)?;
        state.chats[&t.conversation_id].check_project(checkout.as_ref())?;
        let path = checkout
            .as_ref()
            .map(|c| c.path.clone())
            .unwrap_or_else(|| self.scratch_path(workspace));
        // No allocation or recreation on a recovery path.
        if !path.is_dir() || path.canonicalize().ok().as_ref() != Some(&path) {
            return Err(UNSAFE.to_owned().into());
        }
        Ok((path, checkout))
    }

    pub(in crate::host) fn start_upgrade(
        &mut self,
        req: &Request,
        mut state: State,
        provider: &str,
        expected: &str,
        approve_codex_hooks: bool,
    ) -> Result<Reply, Fault> {
        if self.runs.values().any(|r| r.provider == provider)
            || !self.deferred.is_empty()
            || state.operations.values().any(|op| !op.completed)
        {
            return Err(UNSAFE.to_owned().into());
        }
        self.can_upgrade(&state, provider)?;
        if provider == "codex" {
            // can_upgrade establishes a single account across all
            // saved threads. Bind this recovery notice to that owner and
            // prior package only, before journaling or launching anything.
            let account = state
                .chats
                .values()
                .find(|chat| {
                    chat.agent.provider == provider && chat.agent.target.session_id.is_some()
                })
                .and_then(|chat| chat.account.clone())
                .ok_or(UNSAFE.to_owned())?;
            let prior = state
                .upgrades
                .prior_installation(provider)
                .ok_or(UNSAFE.to_owned())?;
            let binding = (account, prior.sha256.clone());
            let automatic = matches!(&req.command, Command::SyncProvider { .. });
            if let Command::SyncProvider {
                provider: selected,
                account,
                ..
            } = &req.command
            {
                // Never turn a sync into approval. Profile setup and the
                // provider's own hooks/list check still run on every launch.
                if selected != provider || account != &binding.0 || approve_codex_hooks {
                    return Err(PROFILE.to_owned().into());
                }
                state.require_update_idle(provider)?;
            }
            if !approve_codex_hooks && state.upgrades.retry_pending() {
                return Err("Review managed Codex hooks again before retrying recovery."
                    .to_owned()
                    .into());
            }
            if !automatic {
                if !approve_codex_hooks && state.hooks_upgrade.as_ref() != Some(&binding) {
                    return Err("Review managed Codex hooks before recovering saved conversations. You can still roll back.".to_owned().into());
                }
                state.hooks_upgrade = Some(binding);
            }
        }
        state
            .upgrades
            .reserve(provider, expected, &state.inventory(), &req.id)?;
        let mut operation = setup::Operation::default();
        operation.automatic = matches!(req.command, Command::SyncProvider { .. });
        state.operations.insert(req.id.clone(), operation);
        let receipt = self.store.accept(
            &format!("app:{}", req.id),
            req,
            state,
            "saved",
            "Saved sessions verified. Review the queue before resuming.",
        )?;
        if let Err(error) = self.launch_upgrade() {
            self.upgrade_failure(error.1, true)?;
        } else {
            self.deferred.insert(req.id.clone(), req.clone());
        }
        self.recover_receipt(req, receipt)
    }

    fn fail_upgrade(&mut self, message: String) -> Result<(), Fault> {
        self.upgrade_failure(message, false)
    }

    fn upgrade_failure(&mut self, message: String, before_launch: bool) -> Result<(), Fault> {
        let mut next = self.store.state().clone();
        let r = next.upgrades.recovery.as_ref().ok_or(UNSAFE.to_owned())?;
        let op = next
            .operations
            .get_mut(&r.request)
            .ok_or(UNSAFE.to_owned())?;
        op.failed = Some(message.clone());
        op.completed = true;
        if !before_launch || !next.upgrades.defer_check(None, &message) {
            next.upgrades.fail_recovery(message);
        }
        self.store.commit(next)?;
        Ok(())
    }

    fn launch_upgrade(&mut self) -> Result<(), Fault> {
        self.recheck()?;
        let state = self.store.state();
        let r = state.upgrades.recovery.as_ref().ok_or(UNSAFE.to_owned())?;
        if r.failure.is_some()
            || self.registry.installation(&r.provider).as_ref() != Some(&r.candidate)
        {
            return Err(UNSAFE.to_owned().into());
        }
        self.can_upgrade(state, &r.provider)?;
        let original = r.target();
        state.check(original)?;
        let target = r.execution();
        let chat = &state.chats[&target.conversation_id];
        let agent = &chat.agent;
        let lease = self
            .store
            .home_lease(target.lease_id())
            .ok_or(UNSAFE.to_owned())?;
        let (cwd, checkout) = self.saved_workspace(state, original)?;
        let writable = chat.workspace_edit() && checkout.is_some();
        let mut config = self
            .registry
            .prepare(
                &target,
                &r.provider,
                &agent.role,
                "",
                &cwd,
                agent.actual_model.as_deref(),
                writable,
            )
            .map_err(|e| e.to_string())?;
        if config.sha256 != r.candidate.sha256
            || config.version != r.candidate.version
            || config.executable != r.candidate.resolved
            || config.resume.is_none()
            || config.resume != target.session_id
        {
            return Err(UNSAFE.to_owned().into());
        }
        config.full_access = chat.permission() == FileAccess::FullAccess;
        config.account = chat.account.clone();
        config.verify_checkpoint = true;
        // Preserve consent only for the saved account being verified.
        let consent = |(identity, digest): &(String, String)| {
            Some(identity) == chat.account.as_ref()
                && state
                    .upgrades
                    .prior_installation("codex")
                    .is_some_and(|prior| prior.sha256 == *digest)
        };
        config.codex_hooks_approved =
            config.provider == "codex" && state.hooks_upgrade.as_ref().is_some_and(consent);
        config.personal_instructions_approved =
            config.provider == "codex" && state.guidance_upgrade.as_ref().is_some_and(consent);
        if config.provider == "codex"
            && let Some(checkout) = &checkout
        {
            config.git_scope =
                Some(crate::providers::policy::GitScope::new(checkout).map_err(|e| e.to_string())?);
        }
        self.bind_upgrade_profile(state, original, &mut config)?;
        servers::prepare(&self.home, &mut config, servers::Purpose::Verification)?;
        let cursor_profile = if r.provider == "cursor" {
            Some(
                state
                    .upgrades
                    .verify_cursor(agent, &mut config, checkout.as_ref())?,
            )
        } else {
            None
        };
        let id = target.execution_id.clone();
        if self.runs.contains_key(&id) {
            return Err(UNSAFE.to_owned().into());
        }
        let git = checkout
            .as_ref()
            .filter(|_| writable)
            .and_then(|c| c.git_identity.clone());
        let key = id.clone();
        let tx = self.updates.clone();
        self.store.verify()?;
        let started = Instant::now();
        let execution = Execution::launch_as(
            config,
            target.clone(),
            self.store.lease().root_id.clone(),
            lease.token.clone(),
            checkout.map(|c| c.lease),
            git,
            move |event| tx.send(Update::Observed(key.clone(), event)).is_ok(),
        )
        .map_err(|e| e.to_string())?;
        self.runs.insert(
            id,
            Run {
                markdown: Default::default(),
                prompt_suggestions: false,
                thread_title: false,
                suggestion_cancelled: true,
                started,
                target,
                provider: r.provider.clone(),
                execution,
                probe: None,
                seen_account: None,
                cursor_profile,
            },
        );
        Ok(())
    }

    pub(in crate::host) fn upgrade_run(&self, id: &str) -> bool {
        self.store
            .state()
            .upgrades
            .recovery
            .as_ref()
            .is_some_and(|r| r.execution().execution_id == id)
    }

    pub(in crate::host) fn upgrade_event(
        &mut self,
        id: &str,
        observation: Observation,
    ) -> Result<(), Fault> {
        self.recheck()?;
        let mut next = self.store.state().clone();
        let Some(run) = self.runs.get_mut(id) else {
            return Ok(());
        };
        let r = next.upgrades.recovery.as_mut().ok_or(UNSAFE.to_owned())?;
        if let Observation::Failure(error) | Observation::Event(Event::Blocked(error)) =
            &observation
        {
            self.last_failure.insert(
                run.provider.clone(),
                diagnostics::Failure::recovery(error).measured("session_check", run.started),
            );
        }
        let request = r.request.clone();
        let chat = &next.chats[&r.target().conversation_id];
        let mut fault = None;
        let mut control = None;
        if self.quitting
            || r.failure.is_some()
            || ((r.preflight.is_some() || r.retryable.is_some())
                && !matches!(observation, Observation::Exited(_)))
            || run.target != r.execution()
            || &chat.agent.target != r.target()
            || self.registry.installation(&r.provider).as_ref() != Some(&r.candidate)
        {
            fault = Some(DISCONNECTED.to_owned());
        } else {
            match observation {
                Observation::Launched(proof)
                    if r.proof.is_none() && proof.executable == r.candidate.resolved =>
                {
                    r.proof = Some(proof);
                    control = Some(Control::Open);
                }
                Observation::Event(Event::Account(account))
                    if chat.account.as_ref() == Some(&account) =>
                {
                    run.seen_account = Some(account);
                }
                Observation::Event(Event::AccountUsage { account, .. })
                    if chat.account.as_ref() == Some(&account) =>
                {
                    return Ok(());
                }
                Observation::Event(Event::Account(_))
                | Observation::Event(Event::AccountUsage { .. })
                | Observation::Event(Event::SignedOut) => {
                    fault = Some(PROFILE.into());
                }
                Observation::Event(Event::AutomaticApproval) if r.provider == "codex" => {
                    if let Some(account) = next.providers.get_mut(&r.provider) {
                        account.manual_approvals_unavailable = true;
                    }
                }
                Observation::Event(Event::Efforts { model, efforts })
                    if chat.agent.actual_model.as_ref() == Some(&model)
                        && run
                            .cursor_profile
                            .as_ref()
                            .is_some_and(|p| !p.accepts(&efforts)) =>
                {
                    fault = Some(DISCONNECTED.to_owned());
                }
                Observation::Event(
                    Event::Models(_)
                    | Event::ModelLabels(_)
                    | Event::Controls { .. }
                    | Event::LegacyAccount(_)
                    | Event::McpStatus(_)
                    | Event::AccountDisplay(_)
                    | Event::NativePreview(_)
                    | Event::NativeInventory(_)
                    | Event::Efforts { .. }
                    | Event::Progress(_)
                    | Event::Usage { .. },
                ) => return Ok(()),
                Observation::Event(Event::Ready { session, model })
                    if !r.ready
                        && r.proof.is_some()
                        && run.seen_account.is_some()
                        && run.seen_account == chat.account
                        && Some(&session) == chat.agent.target.session_id.as_ref()
                        && Some(&model) == chat.agent.actual_model.as_ref() =>
                {
                    r.ready = true;
                    control = Some(Control::Shutdown);
                }
                // These typed failures originate exclusively from Codex
                // configuration or hook admission before account/thread RPCs.
                // The driver closes stdin and reports its own exit next.
                Observation::Failure(
                    e @ (Error::CodexPermissionHook
                    | Error::CodexHookConsent
                    | Error::CodexLoginPolicy
                    | Error::CodexLocalPolicy),
                ) if r.provider == "codex"
                    && r.verified.is_empty()
                    && !r.ready
                    && r.proof.is_some()
                    && run.seen_account.is_none() =>
                {
                    r.preflight = Some(e.to_string());
                }
                Observation::Failure(
                    e @ (Error::Environment
                    | Error::Certificate
                    | Error::Proxy
                    | Error::Outage
                    | Error::AccountMetadata
                    | Error::InvalidAuth
                    | Error::Auth
                    | Error::AccountChanged
                    | Error::Quota),
                )
                | Observation::Event(Event::Blocked(
                    e @ (Error::Quota | Error::InvalidAuth | Error::Auth | Error::AccountChanged),
                )) if !r.ready && r.proof.is_some() => {
                    r.retryable = Some(e.to_string());
                }
                Observation::Exited(exit) => {
                    self.runs.remove(id);
                    let provider = r.provider.clone();
                    let preflight = r.preflight.clone();
                    let retryable = r.retryable.clone();
                    if self.can_upgrade(&next, &provider).is_err() {
                        return self.fail_upgrade(UNSAFE.into());
                    }
                    if let Some(reason) = retryable {
                        if !next.upgrades.defer_check(Some(&exit), &reason) {
                            return self.fail_upgrade(format!("{reason} {DISCONNECTED}"));
                        }
                        let op = next.operations.get_mut(&request).ok_or(UNSAFE.to_owned())?;
                        op.failed = Some(reason);
                        op.completed = true;
                        self.store.commit(next)?;
                        return Ok(());
                    }
                    if let Some(failure) = preflight {
                        let Some(message) = next.upgrades.preflight_exit(exit, &next.inventory())
                        else {
                            return self.fail_upgrade(format!("{failure} {DISCONNECTED}"));
                        };
                        next.hooks_upgrade = None;
                        let op = next.operations.get_mut(&request).ok_or(UNSAFE.to_owned())?;
                        op.failed = Some(message);
                        op.completed = true;
                        self.store.commit(next)?;
                        return Ok(());
                    }
                    let done = match next.upgrades.verified_exit(exit) {
                        Ok(done) => done,
                        Err(error) => return self.fail_upgrade(error),
                    };
                    if done {
                        // Every native checkpoint produced the exact account,
                        // session and model after revalidating its profile.
                        if provider == "codex" {
                            next.guidance_upgrade = None;
                            next.hooks_upgrade = None;
                        }
                        if let Some(account) = next.providers.get_mut(&provider)
                            && account.cli_profile.is_some()
                        {
                            let active = next
                                .upgrades
                                .prior_installation(&provider)
                                .ok_or(UNSAFE.to_owned())?;
                            if account.digest != active.sha256 {
                                account.model_labels.clear();
                                account.model_labels_checked = false;
                                account.catalog_refresh_required |=
                                    next.operations.get(&request).is_some_and(|op| op.automatic);
                                account.digest.clone_from(&active.sha256);
                            }
                            account.verified_at_ms = Some(now());
                        } else {
                            return self.fail_upgrade(PROFILE.into());
                        }
                        next.operations
                            .get_mut(&request)
                            .ok_or(UNSAFE.to_owned())?
                            .completed = true;
                    }
                    self.store.commit(next)?;
                    if !done && let Err(error) = self.launch_upgrade() {
                        self.upgrade_failure(error.1, true)?;
                    }
                    return Ok(());
                }
                Observation::Failure(e) | Observation::Event(Event::Blocked(e)) => {
                    fault = Some(format!(
                        "{}. No message was sent. If the session is unavailable, choose New provider session where offered.",
                        e.to_string().trim_end_matches('.')
                    ))
                }
                _ => fault = Some(DISCONNECTED.to_owned()),
            }
        }
        if let Some(message) = fault {
            let _ = run.execution.send(&run.target, Control::Shutdown);
            self.runs.remove(id);
            return self.fail_upgrade(message);
        }
        self.store.commit(next)?;
        if let Some(control) = control {
            self.store.verify()?;
            if run.execution.send(&run.target, control).is_err() {
                self.runs.remove(id);
                return self.fail_upgrade(DISCONNECTED.into());
            }
        }
        Ok(())
    }
}
