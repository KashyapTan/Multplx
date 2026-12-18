//! One dedicated execution per saved thread. Opening the existing adapter
//! performs the ID-only inspection and resume. There is no Start control on
//! this path. A missing callback never authorizes a replacement or retry.
use super::*;
use crate::providers::{Error, Event, Execution, Observation};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

const UNSAFE: &str =
    "Check the saved account, workspace and prior execution exit before recovering this provider.";
const DISCONNECTED: &str = "The saved thread or its exit could not be verified. Messages are paused. Reconcile the interrupted recovery before continuing.";

impl Host {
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
            state.tree.quiescent(t)?;
            let prior = state
                .upgrades
                .prior_installation(provider)
                .ok_or(UNSAFE.to_owned())?;
            let lease = self.store.home_lease(&t.home_id).ok_or(UNSAFE.to_owned())?;
            let account = chat.account.as_ref().ok_or(UNSAFE.to_owned())?;
            let execution = t
                .execution_id
                .strip_prefix("ended:")
                .unwrap_or(&t.execution_id);
            let exit = chat.exits.get(execution).ok_or(UNSAFE.to_owned())?;
            if t.owner_id != lease.owner_id
                || t.epoch != lease.epoch
                || t.generation != lease.home.generation
                || account.is_empty()
                // Continuity opens the private profile. Never route a CLI
                // thread through it, including after local disconnect.
                || account.starts_with("cli:")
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
            if provider == "codex" {
                let mut config = self
                    .registry
                    .prepare(t, provider, &chat.agent.role, "", &cwd, None, false)
                    .map_err(|e| e.to_string())?;
                config.personal_instructions_approved =
                    state.verified_account(provider).is_some_and(|a| {
                        a.identity == *account
                            && a.digest == prior.sha256
                            && a.cli_profile.is_none()
                            && a.personal_instructions_approved
                    }) || state
                        .guidance_upgrade
                        .as_ref()
                        .is_some_and(|(id, digest)| id == account && digest == &prior.sha256);
                crate::providers::personal::check_private(&config).map_err(|e| e.to_string())?;
            }
            // Before journaling a recovery, prove every checkpoint can use
            // its original private scope. A failed preflight leaves rollback
            // available. Recheck again at launch and before each exit commit.
            if provider == "cursor" && state.upgrades.requires_resume(provider) {
                let active = state.verified_account(provider).ok_or(UNSAFE.to_owned())?;
                if active.identity != *account
                    || active.cli_profile.is_some()
                    || active.digest != prior.sha256
                {
                    return Err(UNSAFE.to_owned().into());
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
                state
                    .upgrades
                    .verify_cursor(agent, &mut config, checkout.as_ref())?;
            }
        }
        Ok(())
    }

    fn saved_workspace(
        &self,
        state: &State,
        t: &Target,
    ) -> Result<(PathBuf, Option<crate::projects::Checkout>), Fault> {
        let checkout = state.projects.checkout(t)?;
        state.chats[&t.conversation_id].check_project(checkout.as_ref())?;
        let path = checkout
            .as_ref()
            .map(|c| c.path.clone())
            .unwrap_or_else(|| {
                self.home
                    .join("artifacts/scratch")
                    .join(format!("{:x}", Sha256::digest(&t.home_id)))
            });
        // No allocation or recreation on a recovery path.
        if !path.is_dir() || path.canonicalize().ok().as_ref() != Some(&path) {
            return Err(UNSAFE.to_owned().into());
        }
        Ok((path, checkout))
    }

    pub(in crate::host) fn start_upgrade(
        &mut self,
        req: &Request,
        provider: &str,
        expected: &str,
        approve_codex_hooks: bool,
    ) -> Result<Reply, Fault> {
        let mut state = self.store.state().clone();
        if self.runs.values().any(|r| r.provider == provider)
            || !self.deferred.is_empty()
            || state.operations.values().any(|op| !op.completed)
        {
            return Err(UNSAFE.to_owned().into());
        }
        self.can_upgrade(&state, provider)?;
        if provider == "codex" {
            // can_upgrade establishes a single private account across all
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
            if !approve_codex_hooks && state.upgrades.retry_pending() {
                return Err("Review managed Codex hooks again before retrying recovery."
                    .to_owned()
                    .into());
            }
            if !approve_codex_hooks && state.hooks_upgrade.as_ref() != Some(&binding) {
                return Err("Review managed Codex hooks before recovering saved conversations. You can still roll back.".to_owned().into());
            }
            state.hooks_upgrade = Some(binding);
        }
        state
            .upgrades
            .reserve(provider, expected, &state.inventory(), &req.id)?;
        state
            .operations
            .insert(req.id.clone(), setup::Operation::default());
        let receipt = self.store.accept(
            &format!("app:{}", req.id),
            req,
            state,
            "saved",
            if provider == "cursor" {
                "Cursor checkpoints verified. Saved messages stay paused."
            } else {
                "Saved conversations verified. Reconnect before resuming paused messages."
            },
        )?;
        if let Err(error) = self.launch_upgrade() {
            self.fail_upgrade(error.1)?;
        } else {
            self.deferred.insert(req.id.clone(), req.clone());
        }
        self.recover_receipt(req, receipt)
    }

    fn fail_upgrade(&mut self, message: String) -> Result<(), Fault> {
        let mut next = self.store.state().clone();
        let r = next.upgrades.recovery.as_ref().ok_or(UNSAFE.to_owned())?;
        let op = next
            .operations
            .get_mut(&r.request)
            .ok_or(UNSAFE.to_owned())?;
        op.failed = Some(message.clone());
        op.completed = true;
        next.upgrades.fail_recovery(message);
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
            .home_lease(&target.home_id)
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
        // This recovery route is private-profile only. Preserve explicit
        // consent only for the saved account being verified.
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
        let request = r.request.clone();
        let chat = &next.chats[&r.target().conversation_id];
        let mut fault = None;
        let mut control = None;
        if self.quitting
            || r.failure.is_some()
            || (r.preflight.is_some() && !matches!(observation, Observation::Exited(_)))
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
                Observation::Event(Event::AccountUsage {
                    account,
                    allowed: Some(true),
                    ..
                }) if chat.account.as_ref() == Some(&account) => return Ok(()),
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
                Observation::Exited(exit) => {
                    self.runs.remove(id);
                    let provider = r.provider.clone();
                    let preflight = r.preflight.clone();
                    if self.can_upgrade(&next, &provider).is_err() {
                        return self.fail_upgrade(UNSAFE.into());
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
                        // Only a byte-identical Cursor package with a live,
                        // reverified account can retain its existing login.
                        if provider == "codex" {
                            next.guidance_upgrade = None;
                            next.hooks_upgrade = None;
                        }
                        if provider != "cursor" {
                            next.providers.remove(&provider);
                        }
                        next.operations
                            .get_mut(&request)
                            .ok_or(UNSAFE.to_owned())?
                            .completed = true;
                    }
                    self.store.commit(next)?;
                    if !done && let Err(error) = self.launch_upgrade() {
                        self.fail_upgrade(error.1)?;
                    }
                    return Ok(());
                }
                Observation::Failure(e) | Observation::Event(Event::Blocked(e)) => {
                    fault = Some(format!("{e}. {DISCONNECTED}"))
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
