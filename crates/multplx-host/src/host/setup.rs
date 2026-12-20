//! Sign-in URLs are ephemeral and never part of an accepted receipt.
use super::*;
use crate::{
    owner::ProcessProof,
    providers::{Event, Observation},
};
use std::thread;

#[derive(Default, Clone, Serialize, Deserialize)]
pub(super) struct Account {
    pub identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub connection_id: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub personal_instructions_approved: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub manual_approvals_unavailable: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub codex_hooks_approved: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub codex_workspace_approved: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub verification_required: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cli_profile: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plan_approval: Option<String>,
    #[serde(default)]
    pub display: Option<String>,
    #[serde(default)]
    pub usage: Option<AccountUsage>,
    pub digest: String,
    pub models: Vec<String>,
    pub efforts: BTreeMap<String, Vec<String>>,
}
#[derive(Default, Clone, Serialize, Deserialize)]
pub(super) struct Operation {
    provider: String,
    proof: Option<ProcessProof>,
    // A no-op or rejected import can restore the exact verified binding.
    // An interrupted import still requires a fresh connection.
    #[serde(skip)]
    previous: Option<Box<(Account, crate::upgrade::Installation)>>,
    // Only a live, explicit selection can finish first-time setup without
    // a separate recovery action. Never infer consent after an interruption.
    #[serde(skip)]
    unused_adoption: bool,
    #[serde(skip)]
    private_claude_first_use: bool,
    pub(super) completed: bool,
    pub(super) failed: Option<String>,
}
#[derive(Default)]
pub(super) struct Probe {
    id: String,
    login_url: Option<String>,
    account: Account,
    completed: bool,
    cancel_id: Option<String>,
    cancel_confirmed: bool,
    login_allowed: bool,
    login_requested: bool,
    logout: bool,
    usage_only: bool,
    verify: bool,
}

impl Run {
    fn pending_connect(&self, provider: &str, id: &str) -> bool {
        self.provider == provider
            && self
                .probe
                .as_ref()
                .is_some_and(|p| !p.logout && !p.usage_only && p.id == id && p.cancel_id.is_none())
    }
}

pub(super) struct Finished {
    id: String,
    result: Result<(), String>,
}

impl State {
    fn provider_unused(&self, provider: &str) -> bool {
        self.chats
            .values()
            .filter(|c| c.agent.provider == provider)
            .all(|c| {
                c.agent.target.session_id.is_none()
                    && c.no_execution_effects()
                    && !self.timing.active(&c.agent.target)
                    && !c.queue.has_pending()
                    && c.awaiting_model.is_none()
            })
    }
}

fn adoption_error(
    provider: &str,
    expected: Option<&str>,
    error: crate::providers::Error,
) -> String {
    use crate::providers::{Error, version};
    let name = match provider {
        "codex" => "Codex",
        "claude" => "Claude Code",
        "cursor" => "Cursor Agent",
        _ => "Provider",
    };
    let selection = match expected.filter(|v| version::supported(provider, v)) {
        Some(v) => format!("{name} {v}"),
        None => name.to_owned(),
    };
    let reason = match error {
        Error::Resume => {
            "A replacement cannot verify the saved sessions. Keep the current installation."
        }
        Error::Stale => "The selected installation changed during verification. Select it again.",
        Error::Unsupported => {
            "The package or version is unsupported. Choose a compatible installation."
        }
        Error::InvalidConfig => {
            "Multplx could not verify the package or its private copy. Check the installation."
        }
        Error::Policy => {
            "Saved sessions or pending work prevent a downgrade. Keep the current version or choose a newer one."
        }
        Error::Protocol => {
            "The signed command reported a different product or version. Choose its original installation."
        }
        Error::Transport if provider == "cursor" => {
            "Multplx could not retrieve the matching package from Cursor for verification. Check your connection or try a different installation."
        }
        Error::Transport => {
            "Package verification could not finish. Check the installation and try again."
        }
        _ => return format!("Could not import {selection}. {error}"),
    };
    format!("Could not import {selection}. {reason}")
}

fn sign_in_error(provider: &str, source: AuthSource, error: crate::providers::Error) -> String {
    use crate::providers::Error;
    match (provider, source, error) {
        ("codex", AuthSource::Cli, Error::Auth) => {
            "Codex could not verify the ChatGPT account and workspace. Run codex login for your default profile, then retry. Use the original account and workspace for saved work."
        }
        ("claude", AuthSource::Cli, Error::Auth) => {
            "Claude Code could not verify the original account and organization. Run claude auth login for your default profile, then retry. You can also use a separate sign-in for new work."
        }
        ("claude", AuthSource::Private, Error::Auth) => {
            "Claude Code could not verify this workspace’s login. Retry with the original Claude account and organization."
        }
        ("cursor", AuthSource::Private, Error::Auth) => {
            "Cursor could not verify the account and team. Check your connection and choose Continue with Cursor again. Use the original account for saved work."
        }
        _ => return error.to_string(),
    }.into()
}

impl Host {
    fn unused_claude(&self, state: &State) -> bool {
        !state.providers.contains_key("claude")
            && state.provider_unused("claude")
            && !state
                .chats
                .values()
                .any(|c| c.agent.provider == "claude" && c.account.is_some())
            && state.upgrades.blocked("claude").is_none()
            && self.require_idle(state, "claude", false).is_ok()
    }

    fn can_retry_private_login(&self, state: &State) -> bool {
        state.claude_retry_digest.as_ref().is_some_and(|digest| {
            self.unused_claude(state)
                && self.registry.digest("claude").as_ref().ok() == Some(digest)
        })
    }

    pub(super) fn provider_info(&self) -> Vec<ProviderInfo> {
        let mut info = self.registry.info();
        for p in &mut info {
            if let Some(probe) = self
                .runs
                .values()
                .filter(|r| r.provider == p.id)
                .find_map(|r| r.probe.as_ref().filter(|p| !p.usage_only))
            {
                p.state = if probe.logout {
                    "disconnecting"
                } else {
                    "connecting"
                }
                .into();
                p.connect_id = (!probe.logout).then(|| probe.id.clone());
                p.auth_source = Some(probe.account.source());
                if probe.account.source() == AuthSource::Private {
                    p.login_url = probe.login_url.clone();
                }
                p.reason = None;
            } else if let Some(account) = self
                .store
                .state()
                .providers
                .get(&p.id)
                .filter(|a| a.verification_required)
            {
                // Retain only the information needed to review the binding
                // and disconnect it locally. Never project stale capabilities.
                p.state = "verification_required".into();
                p.auth_source = Some(account.source());
                p.account = Some(account.identity.clone());
                p.account_display = account.display.clone();
                p.reason = Some(match (p.id.as_str(), account.source()) {
                    ("codex", AuthSource::Cli) => "Verify the original ChatGPT account and workspace. If the CLI login expired, run codex login and verify again.",
                    ("claude", AuthSource::Cli) => "Verify the original Claude account and organization. If the CLI login expired, run claude auth login and verify again.",
                    ("claude", AuthSource::Private) => "Verify the original Claude account and organization. If the workspace login expired, disconnect and sign in again with that account.",
                    ("cursor", AuthSource::Private) => "Verify the original Cursor account and team. If the workspace login expired, disconnect and choose Continue with Cursor again.",
                    _ => accounts::VERIFY,
                }.into());
            } else if let Some(error) = self.diagnostics.get(&p.id) {
                p.state = "failed".into();
                p.can_retry_private_login =
                    p.id == "claude" && self.can_retry_private_login(self.store.state());
                p.reason = Some(error.clone());
            } else if let Some(account) = self.store.state().verified_account(&p.id)
                && self.registry.digest(&p.id).ok().as_ref() == Some(&account.digest)
            {
                p.auth_source = Some(account.source());
                p.personal_instructions_approved =
                    p.id == "codex" && account.personal_instructions_approved;
                p.manual_approvals_unavailable =
                    p.id == "codex" && account.manual_approvals_unavailable;
                p.requires_plan_consent = p.id == "cursor";
                p.plan_approved = p.requires_plan_consent && account.plan_allowed(&p.id);
                p.state = "connected".into();
                p.models = account.models.clone();
                p.efforts = account.efforts.clone();
                p.account = Some(account.identity.clone());
                p.account_display = account.display.clone();
                p.usage = usage::current(account.usage.as_ref());
                p.reason = None;
            }
        }
        info
    }

    pub(super) fn recover_receipt(&self, req: &Request, prior: Receipt) -> Result<Reply, Fault> {
        let id = req.id.clone();
        if let Some(operation) = self.store.state().operations.get(&id) {
            if let Some(reason) = &operation.failed {
                return Err(Fault("invalid_state", reason.clone()));
            }
            if !operation.completed && !matches!(req.command, Command::Connect { .. }) {
                return Ok(Reply::Receipt {
                    id,
                    cursor: prior.cursor,
                    status: "pending".into(),
                    message: "Verification pending".into(),
                    attachment_id: None,
                });
            }
        }
        let mut reply = receipt(id, prior);
        if matches!(
            req.command,
            Command::Quit { .. } | Command::QuitConfirmed { .. } | Command::QuitForUpdate { .. }
        ) && (self.store.state().pending_quits.contains(&req.id)
            || self.store.state().chats.values().any(|c| {
                c.recovery
                    .iter()
                    .any(|r| r.interrupted_quits.contains(&req.id))
            }))
            && let Reply::Receipt {
                status, message, ..
            } = &mut reply
        {
            *status = "uncertain".into();
            *message = "Stop requested. Some work still needs reconciliation.".into();
        }
        if let Reply::Receipt { attachment_id, .. } = &mut reply
            && matches!(req.command, Command::AddAttachment { .. })
        {
            *attachment_id = self.store.state().attachments.receipt(&req.id);
        }
        Ok(reply)
    }

    pub(super) fn require_idle(
        &self,
        state: &State,
        provider: &str,
        refresh: bool,
    ) -> Result<(), Fault> {
        if state
            .operations
            .values()
            .any(|op| op.provider == provider && !op.completed)
            || !refresh
                && (self.runs.values().any(|r| r.provider == provider)
                    || state
                        .chats
                        .values()
                        .any(|c| c.agent.provider == provider && c.execution.is_some()))
        {
            return Err("Stop or reconcile this provider before changing setup."
                .to_owned()
                .into());
        }
        Ok(())
    }

    fn hold_queues(state: &mut State, provider: &str) {
        for chat in state
            .chats
            .values_mut()
            .filter(|c| c.agent.provider == provider && !c.queue.items().is_empty())
        {
            chat.queue.recover();
        }
    }

    // This mutation is available only on the app pipe for the current
    // main owner. Provider tools cannot approve plan usage or replay work.
    pub(super) fn set_plan_approval(
        &self,
        state: &mut State,
        provider: &str,
        identity: &str,
        source: AuthSource,
        approved: bool,
    ) -> Result<(), Fault> {
        self.require_idle(state, provider, false)?;
        let Some(account) = state.providers.get_mut(provider) else {
            return Err(Fault(
                "stale_target",
                "Review the connected Cursor account.".into(),
            ));
        };
        if provider != "cursor"
            || source != AuthSource::Private
            || account.verification_required
            || account.source() != source
            || account.identity != identity
            || approved
                && (self.registry.digest(provider).ok().as_ref() != Some(&account.digest)
                    || state.upgrades.blocked(provider).is_some()
                    || account.models.is_empty())
        {
            return Err(Fault(
                "stale_target",
                "Review the connected Cursor account.".into(),
            ));
        }
        account.set_plan(approved)?;
        // Approval grants future use, never submission of a saved draft.
        Self::hold_queues(state, provider);
        Ok(())
    }

    // A borrowed account has no app-owned logout lifecycle. No launch,
    // authentication request, profile changes or thread reassignments.
    pub(super) fn disconnect(
        &self,
        state: &mut State,
        provider: &str,
        account: &str,
    ) -> Result<(), Fault> {
        self.require_idle(state, provider, false)?;
        if !state.providers.get(provider).is_some_and(|a| {
            (a.source() == AuthSource::Cli || matches!(provider, "claude" | "cursor"))
                && a.identity == account
        }) {
            return Err(Fault(
                "stale_target",
                "Review the account before disconnecting.".into(),
            ));
        }
        Self::hold_queues(state, provider);
        state.providers.remove(provider);
        Ok(())
    }

    pub(super) fn stage_setup(&self, state: &mut State, req: &Request) -> Result<(), Fault> {
        let mut operation = Operation::default();
        match &req.command {
            Command::VerifyAccount {
                provider, account, ..
            } => {
                self.require_idle(state, provider, false)?;
                if !state.providers.get(provider).is_some_and(|a| {
                    a.verification_required
                        && a.identity == *account
                        && a.matches_source(provider)
                        && self.registry.digest(provider).ok().as_ref() == Some(&a.digest)
                }) || state.upgrades.blocked(provider).is_some()
                {
                    return Err(Fault("stale_target", accounts::VERIFY.into()));
                }
                Self::hold_queues(state, provider);
                operation.provider = provider.clone();
            }
            Command::AdoptProvider { provider, .. }
            | Command::Connect { provider, .. }
            | Command::SignOut { provider, .. }
            | Command::RefreshUsage { provider, .. } => {
                let refresh = matches!(req.command, Command::RefreshUsage { .. });
                self.require_idle(state, provider, refresh)?;
                if let Command::Connect {
                    auth_source,
                    retry_private_login,
                    ..
                } = &req.command
                {
                    operation.private_claude_first_use = provider == "claude"
                        && *auth_source == Some(AuthSource::Private)
                        && self.unused_claude(state);
                    if *retry_private_login
                        && !(operation.private_claude_first_use
                            && self.can_retry_private_login(state))
                    {
                        return Err(Fault(
                            "stale_target",
                            "Check the private Claude account again before changing it.".into(),
                        ));
                    }
                }
                if provider == "claude" {
                    // Consume the offer on any accepted setup attempt, before
                    // launching a child. Cancellation cannot replay a login.
                    state.claude_retry_digest = None;
                }
                // Disconnecting only removes the live binding. The private
                // recovery probe can never inspect a borrowed CLI session.
                if matches!(req.command, Command::AdoptProvider { .. })
                    && provider == "codex"
                    && state.chats.values().any(|chat| {
                        chat.agent.provider == *provider
                            && chat.agent.target.session_id.is_some()
                            && chat
                                .account
                                .as_deref()
                                .is_some_and(|a| a.starts_with("cli:"))
                    })
                {
                    return Err(Fault(
                        "blocked",
                        "Saved Codex CLI sessions need the original Multplx copy and CLI profile. You can update the external CLI separately. Disconnecting cannot replace the Multplx copy.".into(),
                    ));
                }
                if state
                    .providers
                    .get(provider)
                    .is_some_and(|a| a.verification_required)
                {
                    return Err(Fault("blocked", accounts::VERIFY.into()));
                }
                let current = state.providers.get(provider).map(Account::source);
                if !refresh && current == Some(AuthSource::Cli) {
                    return Err("Disconnect the CLI account in this workspace first."
                        .to_owned()
                        .into());
                }
                if let Command::Connect {
                    auth_source: Some(AuthSource::Cli),
                    ..
                } = &req.command
                {
                    if !Registry::supports_cli_login(provider) {
                        return Err(Fault(
                            "unsupported",
                            if provider == "cursor" {
                                "Cursor Agent can clear saved CLI credentials at startup. Choose Continue with Cursor to reuse this workspace’s sign-in or sign in through your browser."
                            } else {
                                "Using a CLI login is unavailable for this provider."
                            }.into(),
                        ));
                    }
                    if current.is_some() {
                        return Err("A private sign-in is already connected.".to_owned().into());
                    }
                }
                if let Command::SignOut { account, .. } | Command::RefreshUsage { account, .. } =
                    &req.command
                {
                    if provider != "codex"
                        || !state.verified_account(provider).is_some_and(|a| {
                            a.identity == *account
                                && self.registry.digest(provider).ok().as_ref() == Some(&a.digest)
                        })
                    {
                        return Err(Fault(
                            "stale_target",
                            "Account changed. Review the connected account and try again.".into(),
                        ));
                    }
                    if !refresh {
                        Self::hold_queues(state, provider);
                    }
                }
                if matches!(
                    req.command,
                    Command::Connect { .. }
                        | Command::SignOut { .. }
                        | Command::RefreshUsage { .. }
                ) {
                    if let Some(reason) = state.upgrades.blocked(provider) {
                        return Err(reason.into());
                    }
                    self.registry.digest(provider).map_err(|e| e.to_string())?;
                }
                if matches!(req.command, Command::AdoptProvider { .. }) {
                    state.upgrades.can_adopt(provider, &state.inventory())?;
                    self.can_upgrade(state, provider)?;
                    operation.unused_adoption =
                        current.is_none() && state.provider_unused(provider);
                    if let Some(account) = state.verified_account(provider)
                        && let Some(installation) = self.registry.installation(provider)
                        && account.digest == installation.sha256
                    {
                        operation.previous = Some(Box::new((account.clone(), installation)));
                    }
                }
                operation.provider = provider.clone();
                if refresh {
                    // A failed refresh must not continue advertising an old allowance.
                    if let Some(account) = state.providers.get_mut(provider) {
                        account.usage = None;
                    }
                } else {
                    if provider == "codex" {
                        state.hooks_upgrade = state
                            .verified_account(provider)
                            .filter(|a| {
                                matches!(req.command, Command::AdoptProvider { .. })
                                    && a.cli_profile.is_none()
                                    && a.codex_hooks_approved
                            })
                            .map(|a| (a.identity.clone(), a.digest.clone()));
                        state.guidance_upgrade = state
                            .verified_account(provider)
                            .filter(|a| {
                                matches!(req.command, Command::AdoptProvider { .. })
                                    && a.cli_profile.is_none()
                                    && a.personal_instructions_approved
                            })
                            .map(|a| (a.identity.clone(), a.digest.clone()));
                    }
                    state.providers.remove(provider);
                }
            }
            Command::CancelLogin {
                provider,
                connect_id,
                ..
            } => {
                if !self
                    .runs
                    .values()
                    .any(|r| r.pending_connect(provider, connect_id))
                    || state
                        .operations
                        .get(connect_id)
                        .is_none_or(|op| op.completed || op.failed.is_some())
                {
                    return Err("This sign-in request is no longer active."
                        .to_owned()
                        .into());
                }
                operation.provider = provider.clone();
            }
            Command::Settings {
                action:
                    SettingsAction::SetMcpEnabled { name, .. } | SettingsAction::RemoveMcp { name, .. },
                ..
            } => state.check_mcp_change(name)?,
            Command::Settings {
                action: SettingsAction::ImportLegacy { .. } | SettingsAction::RollbackLegacy { .. },
                ..
            } if !self.deferred.is_empty() => {
                return Err(Fault(
                    "busy",
                    "Another setup operation is still running.".into(),
                ));
            }
            Command::Settings { .. } => {}
            _ => return Err("Unknown setup action.".to_owned().into()),
        }
        state.operations.insert(req.id.clone(), operation);
        Ok(())
    }

    pub(super) fn begin_setup(&mut self, req: &Request) -> Result<(), Fault> {
        self.store.verify()?;
        let id = req.id.clone();
        let result = match &req.command {
            Command::AdoptProvider {
                provider,
                path,
                expected_version,
                ..
            } => {
                let state = self.store.state();
                let allow_replacement = provider == "codex"
                    || !state.chats.values().any(|chat| {
                        chat.agent.provider == *provider && chat.agent.target.session_id.is_some()
                    });
                let allow_downgrade = state.provider_unused(provider);
                let expected = expected_version.clone();
                let provider = provider.clone();
                let path = PathBuf::from(path);
                let registry = self.registry.clone();
                let tx = self.updates.clone();
                thread::spawn(move || {
                    let result = registry
                        .adopt_checked(
                            &provider,
                            &path,
                            expected.as_deref(),
                            allow_replacement,
                            allow_downgrade,
                        )
                        .map_err(|e| adoption_error(&provider, expected.as_deref(), e));
                    let _ = tx.send(Update::Setup(Finished { id, result }));
                });
                return Ok(());
            }
            Command::Connect {
                target, provider, ..
            }
            | Command::SignOut {
                target, provider, ..
            }
            | Command::VerifyAccount {
                target, provider, ..
            }
            | Command::RefreshUsage {
                target, provider, ..
            } => {
                self.diagnostics.remove(provider);
                let target = Target {
                    turn_id: None,
                    session_id: None,
                    execution_id: format!("probe-{}", self.store.cursor()),
                    ..target.clone()
                };
                self.start_probe(target, provider, req)
            }
            Command::CancelLogin {
                provider,
                connect_id,
                ..
            } => {
                // The same serialized handler validated this exact probe before
                // committing the cancellation. Never retarget a replacement.
                let run = self
                    .runs
                    .values_mut()
                    .find(|r| r.pending_connect(provider, connect_id))
                    .ok_or("The sign-in request has ended.".to_owned())?;
                let probe = run.probe.as_mut().unwrap();
                probe.cancel_id = Some(id);
                probe.login_url = None;
                if probe.login_requested
                    && run
                        .execution
                        .send(&run.target, Control::CancelLogin)
                        .is_ok()
                {
                    return Ok(());
                }
                // Before login, or if completion raced the cancel control, close
                // the local probe. A pending launch is stopped on Launched.
                if self.store.state().operations[connect_id].proof.is_some() {
                    let _ = run.execution.send(&run.target, Control::Shutdown);
                }
                return Ok(());
            }
            Command::Settings { action, .. } => {
                if matches!(
                    action,
                    SettingsAction::LibraryApply { .. } | SettingsAction::LibraryRemove { .. }
                ) {
                    self.interrupt_library_io(action);
                }
                let prepared = inspection::Settings::capture(self);
                if matches!(
                    action,
                    SettingsAction::ImportLegacy { .. } | SettingsAction::RollbackLegacy { .. }
                ) {
                    let action = action.clone();
                    let updates = self.updates.clone();
                    thread::spawn(move || {
                        let result = prepared.execute(&action, &id).map(|_| ());
                        let _ = updates.send(Update::Setup(Finished { id, result }));
                    });
                    return Ok(());
                }
                let result = prepared.execute(action, &id).map(|_| ());
                if result.is_ok()
                    && matches!(
                        action,
                        SettingsAction::LibraryApply { .. }
                            | SettingsAction::LibraryRemove { .. }
                            | SettingsAction::SetSkill { .. }
                            | SettingsAction::EditSkill { .. }
                            | SettingsAction::RemoveSkill { .. }
                    )
                {
                    for chat in self.store.state().chats.values() {
                        if let Some(access) =
                            chat.execution.as_ref().and_then(|d| d.library.as_ref())
                        {
                            access.bundles.revoke(action);
                        }
                    }
                }
                result
            }
            _ => return Err("Unexpected action".to_owned().into()),
        };
        if result.is_ok()
            && matches!(
                req.command,
                Command::Connect { .. }
                    | Command::SignOut { .. }
                    | Command::VerifyAccount { .. }
                    | Command::RefreshUsage { .. }
            )
        {
            return Ok(());
        }
        self.setup_done(Finished { id, result })
    }

    pub(super) fn bind_cli(
        &mut self,
        config: &mut crate::providers::Config,
        profile: &str,
    ) -> Result<(), String> {
        use crate::providers::Error;
        if let Err(error) = self.registry.use_cli_profile(config, Some(profile)) {
            if matches!(
                error,
                Error::Auth
                    | Error::Policy
                    | Error::Stale
                    | Error::CodexPreference(_)
                    | Error::CodexMcpIsolation
                    | Error::CodexSkillIsolation
                    | Error::CodexNotify
                    | Error::CodexApps
                    | Error::CodexHooksDirectory
                    | Error::CodexHooks
                    | Error::CodexManagedProfile
                    | Error::CodexLoginPolicy
                    | Error::ClaudePolicy
            ) {
                let mut next = self.store.state().clone();
                if let Some(account) = next.providers.get_mut(&config.provider)
                    && account.cli_profile.as_deref() == Some(profile)
                    && Some(&account.identity) == config.account.as_ref()
                {
                    account.verification_required = true;
                    account.usage = None;
                    self.store.commit(next).map_err(|e| e.to_string())?;
                }
            }
            return Err(error.to_string());
        }
        Ok(())
    }

    fn start_probe(&mut self, target: Target, provider: &str, req: &Request) -> Result<(), String> {
        let cwd = self.scratch(&target)?;
        let mut config = self
            .registry
            .prepare(&target, provider, "orchestrator", "", &cwd, None, false)
            .map_err(|e| e.to_string())?;
        config.probe = true;
        config.logout = matches!(req.command, Command::SignOut { .. });
        config.usage_only = matches!(req.command, Command::RefreshUsage { .. });
        let verify = matches!(req.command, Command::VerifyAccount { .. });
        if provider == "codex" {
            if let Command::Connect {
                approve_codex_workspace,
                approve_codex_hooks,
                inherit_personal_instructions,
                ..
            } = &req.command
            {
                config.codex_workspace_approved = *approve_codex_workspace;
                config.codex_hooks_approved = *approve_codex_hooks;
                config.personal_instructions_approved = *inherit_personal_instructions;
            } else if let Some(account) = self.store.state().providers.get(provider) {
                config.codex_workspace_approved = account.codex_workspace_approved;
                config.codex_hooks_approved = account.codex_hooks_approved;
                config.personal_instructions_approved = account.personal_instructions_approved;
            }
        }
        config.account = match &req.command {
            Command::VerifyAccount { account, .. } => Some(account.clone()),
            Command::SignOut { account, .. } | Command::RefreshUsage { account, .. } => {
                Some(account.clone())
            }
            _ => None,
        };
        if matches!(
            req.command,
            Command::Connect {
                auth_source: Some(AuthSource::Cli),
                ..
            }
        ) {
            self.registry
                .use_cli_profile(&mut config, None)
                .map_err(|e| match e {
                    crate::providers::Error::Auth if provider == "codex" => "Codex could not find your default profile. Run codex login or use a separate sign-in.".to_owned(),
                    crate::providers::Error::Auth if provider == "claude" => "Claude Code could not find your default profile. Run claude auth login or use a separate sign-in.".to_owned(),
                    crate::providers::Error::Policy if provider == "claude" => "Check that your default Claude profile and its settings and history belong to you, are not redirected and cannot be edited by other users. You can also use a separate sign-in.".to_owned(),
                    crate::providers::Error::Auth => "No compatible CLI profile was found. Check your CLI sign-in or choose a separate sign-in.".to_owned(),
                    crate::providers::Error::Policy => "This CLI profile has incompatible settings or permissions. Choose a separate sign-in.".to_owned(),
                    _ => e.to_string(),
                })?;
            // A reconnect may verify the original account. It must never
            // transfer existing sessions to a new user or workspace.
            for chat in self
                .store
                .state()
                .chats
                .values()
                .filter(|c| c.agent.provider == provider)
            {
                if let Some(id) = chat.account.as_ref().filter(|a| a.starts_with("cli:"))
                    && config
                        .account
                        .replace(id.clone())
                        .is_some_and(|old| old != *id)
                {
                    return Err("Saved CLI sessions belong to different accounts.".into());
                }
            }
        } else if (config.usage_only || verify)
            && let Some(profile) = self.store.state().providers[provider].cli_profile.clone()
        {
            self.bind_cli(&mut config, &profile)?;
        }
        // A native vendor's own browser may open only for an explicit
        // private sign-in. Legacy Codex requests retain their old behavior.
        config.private_login = matches!(provider, "claude" | "cursor")
            && Registry::supports_private_login(provider)
            && matches!(
                req.command,
                Command::Connect {
                    auth_source: Some(AuthSource::Private),
                    ..
                }
            );
        config.retry_private_login = matches!(
            req.command,
            Command::Connect {
                retry_private_login: true,
                ..
            }
        );
        let probe = Probe {
            login_allowed: config.private_login
                || provider == "codex"
                    && matches!(
                        req.command,
                        Command::Connect {
                            auth_source: None | Some(AuthSource::Private),
                            ..
                        }
                    ),
            logout: config.logout,
            usage_only: config.usage_only,
            verify,
            id: req.id.clone(),
            account: Account {
                connection_id: if provider == "codex"
                    && matches!(req.command, Command::Connect { .. })
                {
                    Some(req.id.clone())
                } else {
                    self.store
                        .state()
                        .providers
                        .get(provider)
                        .and_then(|a| a.connection_id.clone())
                },
                personal_instructions_approved: config.personal_instructions_approved,
                codex_hooks_approved: config.codex_hooks_approved,
                codex_workspace_approved: config.codex_workspace_approved,
                digest: config.sha256.clone(),
                cli_profile: config
                    .existing_codex
                    .clone()
                    .or(config.existing_native.clone()),
                ..Default::default()
            },
            ..Default::default()
        };
        self.launch(target, config, None, Some(probe))
    }

    pub(super) fn setup_done(&mut self, done: Finished) -> Result<(), Fault> {
        let mut next = self.store.state().clone();
        let op = next
            .operations
            .get_mut(&done.id)
            .ok_or("Unknown setup request".to_owned())?;
        op.failed = done.result.err();
        op.completed = true;
        if let Some(previous) = op.previous.take()
            && self.registry.installation(&op.provider).as_ref() == Some(&previous.1)
        {
            next.providers.insert(op.provider.clone(), previous.0);
        }
        if !op.provider.is_empty() && !next.providers.contains_key(&op.provider) {
            self.diagnostics.remove(&op.provider);
            if let Some(message) = op.failed.clone() {
                self.diagnostics.insert(op.provider.clone(), message);
            }
        }
        let confirmed = (op.unused_adoption && op.failed.is_none()).then(|| op.provider.clone());
        if let Some(provider) = confirmed
            && !next.providers.contains_key(&provider)
            && next.provider_unused(&provider)
        {
            let agents = next.inventory();
            next.upgrades.verify(&self.runtime, &self.registry, &agents);
            next.upgrades.confirm_unused_selection(&provider, &agents);
        }
        self.store.commit(next)?;
        self.recheck()?;
        self.schedule = true;
        Ok(())
    }

    pub(super) fn probe_event(&mut self, key: &str, event: Observation) -> Result<(), Fault> {
        let mut next = self.store.state().clone();
        let run = self.runs.get_mut(key).unwrap();
        let probe = run.probe.as_mut().unwrap();
        let provider = run.provider.clone();
        if probe.usage_only
            && let Some(account) = next.providers.get_mut(&provider)
        {
            account.fence_identity(&provider, &event);
        }
        let op = next
            .operations
            .get_mut(&probe.id)
            .ok_or("Missing setup receipt".to_owned())?;
        let mut remove = false;
        let mut control = None;
        let mut cancel_verified = false;
        let mut uncertain = false;
        if matches!(
            event,
            Observation::Failure(crate::providers::Error::ClaudePlan)
        ) && op.private_claude_first_use
            && op.failed.is_none()
            && op.proof.is_none()
            && probe.login_allowed
            && probe.cancel_id.is_none()
            && probe.account.source() == AuthSource::Private
            && !self.quitting
        {
            next.claude_retry_digest = Some(probe.account.digest.clone());
        }
        match event {
            // The vendor may use a short-lived process to open its browser
            // before launching the account probe. Never let a replacement
            // process overwrite evidence for an unverified child.
            Observation::Authenticating(_) | Observation::Launched(_) if op.proof.is_some() => {
                op.failed = Some("The previous provider process could not be verified.".into());
                uncertain = true;
                control = Some(Control::Shutdown);
            }
            Observation::Authenticating(proof) => {
                op.proof = Some(proof);
                if !probe.login_allowed
                    || !probe.login_requested
                    || probe.account.source() != AuthSource::Private
                {
                    op.failed = Some("Unexpected provider sign-in.".into());
                    control = Some(Control::Shutdown);
                }
            }
            Observation::AuthExited(exit) => {
                if op.proof.as_ref() == Some(&exit.process) && exit.output_closed {
                    op.proof = None;
                } else {
                    op.failed = Some("The sign-in process exit could not be verified.".into());
                    uncertain = true;
                }
            }
            Observation::Launched(proof) => {
                op.proof = Some(proof);
                // During drain the host already sent Shutdown to this execution.
                if !self.quitting {
                    control = Some(if probe.cancel_id.is_some() {
                        Control::Shutdown
                    } else {
                        Control::Open
                    });
                }
            }
            Observation::Event(Event::Account(identity)) => probe.account.identity = identity,
            Observation::Event(sample @ Event::AccountUsage { .. }) if !probe.logout => {
                match usage::sample(&probe.account.identity, &sample) {
                    Ok(sample) => probe.account.usage = Some(sample),
                    Err(reason) if probe.usage_only => op.failed = Some(reason),
                    Err(_) => {}
                }
            }
            Observation::Event(Event::AutomaticApproval)
                if provider == "codex" && !probe.logout =>
            {
                probe.account.manual_approvals_unavailable = true;
            }
            Observation::Event(Event::AccountDisplay(display)) if !probe.logout => {
                probe.account.display = Some(display)
            }
            Observation::Event(Event::LoggedOut) if probe.logout => probe.completed = true,
            Observation::Event(Event::Models(models)) => probe.account.models = models,
            Observation::Event(Event::Efforts { model, efforts }) => {
                probe.account.efforts.insert(model, efforts);
            }
            Observation::Event(Event::SignedOut) if probe.cancel_id.is_some() || self.quitting => {
                control = Some(Control::Shutdown);
            }
            Observation::Event(Event::SignedOut | Event::LoginUrl(_))
                if !probe.login_allowed
                    || (provider != "codex"
                        && matches!(event, Observation::Event(Event::LoginUrl(_)))) =>
            {
                op.failed = Some(sign_in_error(
                    &provider,
                    probe.account.source(),
                    crate::providers::Error::Auth,
                ));
                control = Some(Control::Shutdown);
            }
            Observation::Event(Event::SignedOut)
                if !self.quitting
                    && !probe.logout
                    && !probe.usage_only
                    && !probe.login_requested
                    && probe.cancel_id.is_none() =>
            {
                probe.login_requested = true;
                control = Some(Control::Login);
            }
            Observation::LoginCancelled if probe.cancel_id.is_some() => {
                probe.cancel_confirmed = true;
            }
            Observation::Event(Event::LoginUrl(url)) => {
                if probe.cancel_id.is_none() {
                    probe.login_url = Some(url);
                }
            }
            Observation::Event(Event::Probed) if !probe.logout => probe.completed = true,
            Observation::Event(Event::Blocked(e)) | Observation::Failure(e) => {
                uncertain = e == crate::providers::Error::Uncertain;
                op.failed = Some(sign_in_error(&provider, probe.account.source(), e));
                remove = op.proof.is_none();
            }
            Observation::Exited(exit) => {
                let verified = op.failed.is_none()
                    && op.proof.as_ref() == Some(&exit.process)
                    && exit.output_closed;
                cancel_verified = verified && (!probe.login_requested || probe.cancel_confirmed);
                if verified
                    && probe.completed
                    && probe.cancel_id.is_none()
                    && (probe.logout
                        || probe.usage_only
                        || (probe.account.matches_source(&provider)
                            && !probe.account.models.is_empty()))
                {
                    if probe.usage_only {
                        if let Some(account) = next.providers.get_mut(&provider)
                            && account.identity == probe.account.identity
                            && account.digest == probe.account.digest
                            && account.cli_profile == probe.account.cli_profile
                            && let Some(sample) = usage::current(probe.account.usage.as_ref())
                            && account
                                .usage
                                .as_ref()
                                .is_none_or(|old| old.observed_at_ms <= sample.observed_at_ms)
                        {
                            account.usage = Some(sample);
                        } else {
                            op.failed = Some(
                                "Usage did not match the current account or observation time."
                                    .into(),
                            );
                        }
                    } else if probe.verify
                        && !next.providers.get(&provider).is_some_and(|a| {
                            a.verification_required
                                && a.identity == probe.account.identity
                                && a.digest == probe.account.digest
                                && a.cli_profile == probe.account.cli_profile
                        })
                    {
                        op.failed = Some(accounts::VERIFY.into());
                    } else if !probe.logout {
                        next.providers
                            .insert(provider.clone(), probe.account.clone());
                    }
                } else {
                    op.failed.get_or_insert_with(|| {
                        "Provider setup was cancelled or could not be verified.".into()
                    });
                }
                remove = true;
            }
            _ => return Ok(()),
        }
        if remove {
            op.completed = true;
            if let Some(error) = &op.failed
                && !probe.usage_only
                && probe.cancel_id.is_none()
            {
                self.diagnostics.insert(provider.clone(), error.clone());
            }
        }
        if let Some(id) = &probe.cancel_id
            && (remove || uncertain)
        {
            // A failed guard stop has no following Exited observation. Report
            // uncertainty while the original operation retains its ownership.
            let cancel = next
                .operations
                .get_mut(id)
                .ok_or("Missing cancellation receipt".to_owned())?;
            cancel.completed = true;
            if !cancel_verified {
                let message =
                    "Sign-in cancellation could not be verified. Check the account again.";
                self.diagnostics.insert(provider, message.to_owned());
                cancel.failed = Some(message.to_owned());
            }
        }
        self.store.commit(next)?;
        if let Some(control) = control {
            run.execution
                .send(&run.target, control)
                .map_err(|e| e.to_string())?;
        }
        if remove {
            self.runs.remove(key);
            self.schedule = true;
        }
        Ok(())
    }
}
