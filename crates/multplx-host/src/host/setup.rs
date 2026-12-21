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
    // Used only during native account discovery and migration.
    #[serde(skip)]
    pub(super) legacy_identity: Option<String>,
    /// Proof for the requesting app that verification promoted an older
    /// CLI identifier. Never persisted or consulted as a login grant.
    #[serde(skip)]
    pub(super) verified_from: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verified_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub controls: BTreeMap<String, Vec<ModelControl>>,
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
    /// Display advice only for the current, confirmed credential rejection.
    #[serde(skip)]
    pub(super) login_rejected: bool,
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
    // Only a live, explicit selection can finish first-time setup without
    // a separate recovery action. Never infer consent after an interruption.
    #[serde(skip)]
    unused_adoption: bool,
    // Only a live, read-only catalog scan can overlap a turn. A restart
    // must reconcile outstanding probes before accepting more work.
    #[serde(skip)]
    discovery: bool,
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
    preview: bool,
    expected: Option<String>,
    migrate_from: Option<String>,
    previous_cli: Option<String>,
    reviewed: bool,
    discovery: bool,
    installed_only: bool,
    inventory: Option<Vec<NativeCapability>>,
    usage_only: bool,
    verify: bool,
}

impl Probe {
    pub(super) fn migration(&self, provider: &str) -> bool {
        self.preview || self.migrate_from.is_some() || self.verify && provider == "claude"
    }

    /// Called only after a matching process exit. Display text and plan
    /// labels never establish continuity with an old account.
    fn publish(
        &mut self,
        state: &mut State,
        provider: &str,
        previews: &mut BTreeMap<String, Account>,
    ) -> Result<(), String> {
        let candidate = &mut self.account;
        // The adapter derives this alias only when the authenticated Claude
        // user ID, prior email, organization and original profile agree.
        let prior = self
            .previous_cli
            .as_ref()
            .filter(|id| provider == "claude" && !self.usage_only && id.starts_with("cli:"));
        if candidate.source() != AuthSource::Cli
            || !candidate.matches_source(provider)
            || self
                .expected
                .as_ref()
                .is_some_and(|id| *id != candidate.identity && !(self.verify && Some(id) == prior))
        {
            return Err(accounts::VERIFY.into());
        }
        candidate.verified_at_ms = Some(now());
        if self.preview {
            previews.insert(provider.into(), candidate.clone());
            return Ok(());
        }
        if !self.usage_only && candidate.models.is_empty() {
            return Err("The CLI authenticated but returned no usable models. Review model access and retry.".into());
        }
        if !self.usage_only
            && !self.verify
            && !self.reviewed
            && state
                .chats
                .values()
                .filter(|chat| chat.agent.provider == provider)
                .filter_map(|chat| chat.account.as_ref())
                .any(|id| id.starts_with("cli:") && *id != candidate.identity && Some(id) != prior)
        {
            return Err("Saved CLI conversations belong to a different account. Verify the original account.".into());
        }
        if self.usage_only || self.verify {
            let active = state
                .providers
                .get_mut(provider)
                .filter(|a| {
                    (a.identity == candidate.identity
                        || self.verify
                            && Some(&a.identity) == prior
                            && self.expected.as_ref() == Some(&a.identity))
                        && a.cli_profile == candidate.cli_profile
                        && (!self.discovery || a.connection_id == candidate.connection_id)
                        && (self.verify || !a.verification_required && a.digest == candidate.digest)
                })
                .ok_or(accounts::VERIFY)?;
            if self.discovery && self.inventory.is_none() {
                return Err(
                    "The CLI did not return its integration catalog. Refresh tools to retry."
                        .into(),
                );
            }
            if let Some(sample) = usage::current(candidate.usage.as_ref()) {
                usage::merge(&mut active.usage, sample);
            } else if !self.discovery && active.check_usage().is_ok() {
                // Optional telemetry can be unavailable without affecting
                // authentication. Keep a still-current explicit denial.
                active.usage = None;
            }
            if self.usage_only {
                if let Some(entries) = self.inventory.take().filter(|_| self.discovery) {
                    super::native::record_probe(
                        &mut state.native,
                        provider,
                        active,
                        entries,
                        self.installed_only,
                    );
                }
                return Ok(());
            }
            candidate.verified_from =
                (active.identity != candidate.identity).then(|| active.identity.clone());
            candidate.usage.clone_from(&active.usage);
            candidate.plan_approval.clone_from(&active.plan_approval);
        } else if let Some(old) = &self.migrate_from {
            if candidate.legacy_identity.as_ref() != Some(old)
                || !state.private_binding(provider, old)
            {
                return Err(MIGRATION.into());
            }
        } else if state.providers.contains_key(provider) {
            return Err(accounts::VERIFY.into());
        }
        // Only exact aliases from this verified login may be advanced.
        // An explicit connection for new work never adopts other chats.
        for chat in state
            .chats
            .values_mut()
            .filter(|c| c.agent.provider == provider)
        {
            if chat
                .account
                .as_ref()
                .is_some_and(|id| Some(id) == prior || Some(id) == self.migrate_from.as_ref())
            {
                chat.account = Some(candidate.identity.clone());
            }
        }
        candidate.legacy_identity = None;
        state.providers.insert(provider.into(), candidate.clone());
        Ok(())
    }
}

impl Run {
    fn pending_connect(&self, provider: &str, id: &str) -> bool {
        self.provider == provider
            && self
                .probe
                .as_ref()
                .is_some_and(|p| !p.usage_only && p.id == id && p.cancel_id.is_none())
    }
}

pub(super) struct Finished {
    id: String,
    result: Result<(), String>,
}

impl State {
    fn private_binding(&self, provider: &str, id: &str) -> bool {
        if id.is_empty() || id.starts_with("cli:") {
            return false;
        }
        match self.providers.get(provider) {
            Some(a) => a.source() == AuthSource::Private && a.identity == id,
            None => self
                .chats
                .values()
                .any(|c| c.agent.provider == provider && c.account.as_deref() == Some(id)),
        }
    }

    // After a local disconnect the only authority for a prior private
    // identity is a saved conversation. Reveal it for an exact match only.
    fn detached_match(&self, provider: &str, preview: Option<&Account>) -> Option<Account> {
        if self.providers.contains_key(provider) {
            return None;
        }
        let identity = preview?.legacy_identity.as_ref()?;
        self.private_binding(provider, identity).then(|| Account {
            identity: identity.clone(),
            ..Default::default()
        })
    }

    pub(super) fn setup_pending(&self, provider: &str, for_turn: bool) -> bool {
        self.operations
            .values()
            .any(|op| op.provider == provider && !op.completed && !(for_turn && op.discovery))
    }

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
            "Multplx could not verify the installed command. Check the installation."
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

fn sign_in_error(provider: &str, error: crate::providers::Error) -> String {
    use crate::providers::Error;
    match (provider, error) {
        ("codex", Error::Auth | Error::InvalidAuth) => "Check the active Codex account and workspace. Run codex login if signed out, then verify the original account.",
        ("claude", Error::Auth | Error::InvalidAuth) => "Check the active Claude account and organization. Run claude auth login if signed out, then verify the original account.",
        ("cursor", Error::Auth | Error::InvalidAuth) => "Check Cursor Agent sign-in and verify the original account and team.",
        ("cursor", Error::AccountMetadata) => "Cursor could not retrieve account details. Check the network, proxy and organization certificates, then retry.",
        _ => return error.to_string(),
    }.into()
}

const MIGRATION: &str = "The CLI account or organization could not be matched to your previous sign-in. Check the original account and try again. Your saved conversations have not changed.";

impl Account {
    fn preview(&self, previous: Option<&Account>) -> ConnectionPreview {
        ConnectionPreview {
            account: self.identity.clone(),
            account_display: self.display.clone(),
            organization: self
                .usage
                .as_ref()
                .and_then(|u| u.details.organization.clone()),
            matches_legacy: previous
                .filter(|a| a.source() == AuthSource::Private)
                .map(|a| self.legacy_identity.as_ref() == Some(&a.identity)),
            verified_at_ms: self.verified_at_ms.unwrap_or_default(),
        }
    }
}

impl Host {
    pub(super) fn provider_info(&self) -> Vec<ProviderInfo> {
        let mut info = self.registry.info();
        let state = self.store.state();
        for p in &mut info {
            let detached = state.detached_match(&p.id, self.previews.get(&p.id));
            let saved = state.providers.get(&p.id).or(detached.as_ref());
            p.supports_private_login = false;
            p.execution_blocked = true;
            if let Some(probe) = self
                .runs
                .values()
                .filter(|r| r.provider == p.id)
                .find_map(|r| r.probe.as_ref().filter(|p| !p.usage_only))
            {
                p.state = "connecting".into();
                p.connect_id = Some(probe.id.clone());
                p.auth_source = Some(AuthSource::Cli);
                p.login_url = probe.login_url.clone();
                p.reason = None;
                continue;
            }
            if let Some(account) = saved {
                p.auth_source = Some(account.source());
                p.account = Some(account.identity.clone());
                p.account_display = account.display.clone();
                p.verified_at_ms = account.verified_at_ms;
            }
            let error = self.diagnostics.get(&p.id);
            if p.state != "installed" {
                if let Some(error) = error {
                    p.reason = Some(error.clone());
                }
                continue;
            }
            let digest = self.registry.digest(&p.id).ok();
            p.preview = self
                .previews
                .get(&p.id)
                .filter(|a| digest.as_ref() == Some(&a.digest))
                .map(|a| a.preview(saved));
            if self.signed_out.contains(&p.id) {
                p.state = "signed_out".into();
                p.reason =
                    Some("Sign in through the installed CLI, then verify the account.".into());
            } else if let Some(account) = saved.filter(|a| {
                a.source() == AuthSource::Private
                    || a.verification_required
                    || !a.matches_source(&p.id)
                    || digest.as_ref() != Some(&a.digest)
            }) {
                p.state = "verification_required".into();
                p.reason = Some(error.cloned().unwrap_or_else(|| {
                    if account.source() == AuthSource::Private {
                        if p.preview.as_ref().is_some_and(|v| v.matches_legacy == Some(false)) {
                            MIGRATION.into()
                        } else {
                            "Review your previous sign-in and the installed CLI account before moving saved work.".into()
                        }
                    } else {
                        state.upgrades.blocked(&p.id).unwrap_or_else(|| account.login_advice().unwrap_or(accounts::VERIFY).into())
                    }
                }));
            } else if let Some(account) = state.verified_account(&p.id) {
                p.personal_instructions_approved =
                    p.id == "codex" && account.personal_instructions_approved;
                p.manual_approvals_unavailable =
                    p.id == "codex" && account.manual_approvals_unavailable;
                p.requires_plan_consent = p.id == "cursor";
                p.plan_approved = p.requires_plan_consent && account.plan_allowed(&p.id);
                p.state = "connected".into();
                p.verified_from.clone_from(&account.verified_from);
                p.models = account.models.clone();
                p.efforts = account.efforts.clone();
                p.controls = account.controls.clone();
                p.usage = usage::current(account.usage.as_ref());
                p.reason = state.upgrades.blocked(&p.id).or_else(|| {
                    state
                        .require_plan(&p.id)
                        .and_then(|_| account.check_usage())
                        .err()
                        .map(str::to_owned)
                });
                p.execution_blocked = p.reason.is_some();
                p.reason = p.reason.take().or_else(|| error.cloned());
            } else if let Some(error) = error {
                p.state = "failed".into();
                p.reason = Some(error.clone());
            } else if p.preview.is_some() {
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
        if state.setup_pending(provider, false)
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
            chat.queue.hold_for_account();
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
            || source != AuthSource::Cli
            || account.verification_required
            || account.source() != source
            || account.identity != identity
            || approved
                && (self.registry.digest(provider).ok().as_ref() != Some(&account.digest)
                    || state.upgrades.blocked(provider).is_some()
                    || account.models.is_empty()
                    || !self.cursor_profile_matches(account))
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
        if !state
            .providers
            .get(provider)
            .is_some_and(|a| a.identity == account)
        {
            return Err(Fault(
                "stale_target",
                "Review the account before disconnecting.".into(),
            ));
        }
        Self::hold_queues(state, provider);
        state.providers.remove(provider);
        if provider == "cursor" {
            state.cancel_pending_workspace_approvals();
        }
        Ok(())
    }

    pub(super) fn stage_setup(&self, state: &mut State, req: &Request) -> Result<(), Fault> {
        let mut operation = Operation::default();
        match &req.command {
            Command::SignOut {
                provider, account, ..
            } => {
                if !state
                    .providers
                    .get(provider)
                    .is_some_and(|a| a.identity == *account)
                {
                    return Err(Fault("stale_target", accounts::VERIFY.into()));
                }
                return Err(Fault(
                    "unsupported",
                    "Disconnect this workspace to preserve your CLI login.".into(),
                ));
            }
            Command::VerifyAccount {
                provider, account, ..
            }
            | Command::RefreshUsage {
                provider, account, ..
            } => {
                let refresh = matches!(req.command, Command::RefreshUsage { .. });
                operation.discovery = matches!(
                    req.command,
                    Command::RefreshUsage {
                        discovery: true,
                        ..
                    }
                );
                self.require_idle(state, provider, refresh)?;
                if !state.providers.get(provider).is_some_and(|a| {
                    a.identity == *account
                        && a.source() == AuthSource::Cli
                        && a.matches_source(provider)
                        && (!refresh
                            || !a.verification_required
                                && self.registry.digest(provider).ok().as_ref() == Some(&a.digest))
                }) {
                    return Err(Fault("stale_target", accounts::VERIFY.into()));
                }
                if let Some(reason) = state.upgrades.blocked(provider) {
                    // A new Claude CLI can start reporting stable user IDs.
                    // Verify the account before attempting strict thread recovery.
                    if !refresh && provider == "claude" && state.upgrades.provider_change(provider)
                    {
                        state.upgrades.pin_migration(provider)?;
                    } else {
                        return Err(reason.into());
                    }
                }
                if !refresh
                    && let Some(saved) = state.providers.get_mut(provider)
                    && saved.verification_required
                {
                    saved.login_rejected = false;
                    Self::hold_queues(state, provider);
                }
                operation.provider = provider.clone();
            }
            Command::Connect {
                provider,
                auth_source,
                preview,
                expected_account,
                migrate_from,
                retry_private_login,
                ..
            } => {
                self.require_idle(state, provider, false)?;
                if *auth_source == Some(AuthSource::Private)
                    || *retry_private_login
                    || !Registry::supports_cli_login(provider)
                {
                    return Err(Fault(
                        "unsupported",
                        "Connect using the installed provider CLI.".into(),
                    ));
                }
                let detached = state.detached_match(provider, self.previews.get(provider));
                let saved = state.providers.get(provider).or(detached.as_ref());
                if saved.is_some_and(|a| a.source() == AuthSource::Cli) {
                    return Err(Fault("blocked", "Verify the connected CLI account or disconnect it before choosing another.".into()));
                }
                if !preview && saved.map(|a| &a.identity) != migrate_from.as_ref() {
                    return Err(Fault("stale_target", MIGRATION.into()));
                }
                let digest = self.registry.digest(provider).map_err(|e| e.to_string())?;
                if !preview
                    && let Some(seen) = self.previews.get(provider)
                    && (seen.digest != digest
                        || expected_account.as_ref() != Some(&seen.identity)
                        || migrate_from.is_some() && seen.legacy_identity != *migrate_from)
                {
                    return Err(Fault(
                        "stale_target",
                        "Review the detected CLI account again before connecting.".into(),
                    ));
                }
                if let Some(reason) = state.upgrades.blocked(provider) {
                    let retained_private = saved.is_some_and(|a| a.source() == AuthSource::Private)
                        || state.chats.values().any(|chat| {
                            chat.agent.provider == *provider
                                && chat
                                    .account
                                    .as_deref()
                                    .is_some_and(|id| !id.is_empty() && !id.starts_with("cli:"))
                        });
                    if retained_private
                        && (*preview || migrate_from.is_some())
                        && state.upgrades.provider_change(provider)
                    {
                        state.upgrades.pin_migration(provider)?;
                    } else {
                        return Err(reason.into());
                    }
                }
                if !preview {
                    Self::hold_queues(state, provider);
                }
                operation.provider = provider.clone();
            }
            Command::AdoptProvider { provider, .. } => {
                self.require_idle(state, provider, false)?;
                state.upgrades.can_adopt(provider, &state.inventory())?;
                self.can_upgrade(state, provider)?;
                // Keep the old binding, including its original digest, until
                // the upgrade or native migration verifies continuity.
                operation.unused_adoption = state.provider_unused(provider);
                operation.provider = provider.clone();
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
            Command::Settings {
                action: SettingsAction::SaveModels { defaults, expected },
                ..
            } => state.validate_defaults(defaults, expected)?,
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
                install_with_homebrew,
                ..
            } => {
                let state = self.store.state();
                let allow_replacement = provider == "codex"
                    || state.providers.contains_key(provider)
                    || !state.chats.values().any(|chat| {
                        chat.agent.provider == *provider && chat.agent.target.session_id.is_some()
                    });
                let install = *install_with_homebrew;
                self.previews.remove(provider);
                self.signed_out.remove(provider);
                let allow_downgrade = state.provider_unused(provider);
                let expected = expected_version.clone();
                let provider = provider.clone();
                let path = PathBuf::from(path);
                let registry = self.registry.clone();
                let tx = self.updates.clone();
                thread::spawn(move || {
                    let result = if install {
                        registry.install_with_homebrew(
                            &provider,
                            allow_replacement,
                            allow_downgrade,
                        )
                    } else {
                        registry.adopt_checked(
                            &provider,
                            &path,
                            expected.as_deref(),
                            allow_replacement,
                            allow_downgrade,
                        )
                    }
                    .map_err(|e| adoption_error(&provider, expected.as_deref(), e));
                    let _ = tx.send(Update::Setup(Finished { id, result }));
                });
                return Ok(());
            }
            Command::Connect {
                target, provider, ..
            }
            | Command::VerifyAccount {
                target, provider, ..
            }
            | Command::RefreshUsage {
                target, provider, ..
            } => {
                self.diagnostics.remove(provider);
                self.signed_out.remove(provider);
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
            Command::Settings {
                action:
                    SettingsAction::NativeApply {
                        project_id,
                        choices,
                    },
                ..
            } => self.native_apply(project_id.as_deref(), choices),
            Command::Settings { action, .. } => {
                let bound;
                let action = if let SettingsAction::SaveModels { defaults, expected } = action {
                    let defaults = match self.store.state().bound_defaults(defaults, expected) {
                        Ok(value) => value,
                        Err(error) => {
                            return self.setup_done(Finished {
                                id,
                                result: Err(error),
                            });
                        }
                    };
                    bound = SettingsAction::SaveModels {
                        defaults,
                        expected: expected.clone(),
                    };
                    &bound
                } else {
                    action
                };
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
            let failure = if config.probe {
                diagnostics::Failure::probe(&error, config.usage_only, config.discovery)
            } else {
                diagnostics::Failure::execution(&error)
            };
            self.last_failure.insert(config.provider.clone(), failure);
            if matches!(
                error,
                Error::Auth
                    | Error::InvalidAuth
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
                    account.hold_login(&crate::providers::Observation::Failure(error));
                    if config.provider == "cursor"
                        && matches!(error, Error::Auth | Error::InvalidAuth)
                    {
                        account.plan_approval = None;
                    }
                    self.store.commit(next).map_err(|e| e.to_string())?;
                }
            }
            return Err(error.to_string());
        }
        Ok(())
    }

    fn start_probe(&mut self, target: Target, provider: &str, req: &Request) -> Result<(), String> {
        let cwd = self.scratch(&target)?;
        let usage_only = matches!(req.command, Command::RefreshUsage { .. });
        let discovery = matches!(
            req.command,
            Command::RefreshUsage {
                discovery: true,
                ..
            }
        );
        let mut config = self
            .registry
            .prepare(&target, provider, "orchestrator", "", &cwd, None, false)
            .map_err(|error| {
                self.last_failure.insert(
                    provider.into(),
                    diagnostics::Failure::probe(&error, usage_only, discovery),
                );
                error.to_string()
            })?;
        config.probe = true;
        config.usage_only = usage_only;
        config.discovery = discovery;
        config.installed_only = matches!(
            req.command,
            Command::RefreshUsage {
                installed_only: true,
                ..
            }
        );
        let verify = matches!(req.command, Command::VerifyAccount { .. });
        let preview = matches!(req.command, Command::Connect { preview: true, .. });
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
        let mut migration = None;
        let mut host_pin = None;
        let mut reviewed = false;
        if let Command::Connect {
            expected_account,
            migrate_from,
            ..
        } = &req.command
        {
            migration.clone_from(migrate_from);
            config.account.clone_from(expected_account);
            config.native_login = !preview && expected_account.is_none();
            reviewed =
                !preview && expected_account.is_some() && self.previews.contains_key(provider);
            let prior = self.previews.remove(provider);
            let expected_pin = if preview {
                None
            } else {
                prior.as_ref().and_then(|p| p.cli_profile.as_deref())
            };
            if let Err(e) = self.registry.use_cli_profile(&mut config, expected_pin) {
                self.last_failure.insert(
                    provider.into(),
                    diagnostics::Failure::probe(&e, usage_only, discovery),
                );
                if preview && e == crate::providers::Error::Auth {
                    self.signed_out.insert(provider.into());
                }
                return Err(sign_in_error(provider, e));
            }
        } else {
            let saved = &self.store.state().providers[provider];
            config.account = Some(saved.identity.clone());
            let profile = saved.cli_profile.clone().ok_or(accounts::VERIFY)?;
            self.bind_cli(&mut config, &profile)?;
            // Only a no-login, non-inference verification may compare a new
            // canonical identifier against the old pin after SDK confirmation.
            if verify && provider == "claude" {
                host_pin = config.account.take();
            }
        }
        let probe = Probe {
            login_allowed: config.native_login,
            expected: host_pin.or(config.account.clone()),
            reviewed,
            preview,
            migrate_from: migration,
            usage_only: config.usage_only,
            discovery: config.discovery,
            installed_only: config.installed_only,
            verify,
            id: req.id.clone(),
            account: Account {
                connection_id: if verify || config.usage_only {
                    self.store.state().providers[provider].connection_id.clone()
                } else {
                    Some(req.id.clone())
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
        if !op.provider.is_empty() {
            self.diagnostics.remove(&op.provider);
            if let Some(message) = op.failed.clone() {
                self.diagnostics.insert(op.provider.clone(), message);
            }
        }
        let confirmed = (op.unused_adoption && op.failed.is_none()).then(|| op.provider.clone());
        if let Some(provider) = confirmed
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
        if (probe.usage_only || probe.verify)
            && let Some(account) = next.providers.get_mut(&provider)
        {
            if provider == "cursor" {
                account.invalidate_plan(&event, None)?;
            } else {
                account.fence_identity(&provider, &event);
            }
        }
        let mut op = next
            .operations
            .remove(&probe.id)
            .ok_or("Missing setup receipt".to_owned())?;
        let mut remove = false;
        let mut control = None;
        let mut cancel_verified = false;
        let mut uncertain = false;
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
                    || probe.account.source() != AuthSource::Cli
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
            Observation::Event(Event::Account(identity)) => {
                if !probe.account.identity.is_empty() && probe.account.identity != identity {
                    op.failed = Some(accounts::VERIFY.into());
                    control = Some(Control::Shutdown);
                }
                probe.account.identity = identity;
            }
            Observation::Event(Event::LegacyAccount(id)) => {
                let slot = if provider == "claude" && id.starts_with("cli:") {
                    &mut probe.previous_cli
                } else {
                    &mut probe.account.legacy_identity
                };
                if slot.replace(id).is_some() {
                    op.failed = Some(MIGRATION.into());
                    control = Some(Control::Shutdown);
                }
            }
            Observation::Event(Event::NativeInventory(entries)) if probe.discovery => {
                super::native::accumulate(&mut probe.inventory, entries);
            }
            Observation::Event(sample @ Event::AccountUsage { .. }) => {
                if let Ok(sample) = usage::sample(&probe.account.identity, &sample) {
                    usage::merge(&mut probe.account.usage, sample);
                }
            }
            Observation::Event(Event::AutomaticApproval) if provider == "codex" => {
                probe.account.manual_approvals_unavailable = true;
            }
            Observation::Event(Event::AccountDisplay(display)) => {
                probe.account.display = Some(display)
            }
            Observation::Event(Event::Controls { model, controls }) => {
                probe.account.controls.insert(model, controls);
            }
            Observation::Event(Event::Models(models)) => probe.account.models = models,
            Observation::Event(Event::Efforts { model, efforts }) => {
                probe.account.efforts.insert(model, efforts);
            }
            Observation::Event(Event::SignedOut) if probe.cancel_id.is_some() || self.quitting => {
                control = Some(Control::Shutdown);
            }
            Observation::Event(Event::SignedOut)
                if probe.login_allowed && !probe.login_requested =>
            {
                probe.login_requested = true;
                control = Some(Control::Login);
            }
            Observation::Event(Event::SignedOut) => {
                if probe.preview {
                    self.signed_out.insert(provider.clone());
                }
                op.failed = Some(sign_in_error(&provider, crate::providers::Error::Auth));
                control = Some(Control::Shutdown);
            }
            Observation::LoginCancelled if probe.cancel_id.is_some() => {
                probe.cancel_confirmed = true;
            }
            Observation::Event(Event::LoginUrl(url)) => {
                if !probe.login_requested || provider != "codex" {
                    op.failed = Some("Unexpected provider sign-in.".into());
                    control = Some(Control::Shutdown);
                } else if probe.cancel_id.is_none() {
                    probe.login_url = Some(url);
                }
            }
            Observation::Event(Event::Probed) => probe.completed = true,
            Observation::Event(Event::Blocked(e)) | Observation::Failure(e) => {
                uncertain = e == crate::providers::Error::Uncertain;
                self.last_failure.insert(
                    provider.clone(),
                    diagnostics::Failure::probe(&e, probe.usage_only, probe.discovery),
                );
                if probe.preview
                    && matches!(
                        e,
                        crate::providers::Error::Auth | crate::providers::Error::InvalidAuth
                    )
                {
                    self.signed_out.insert(provider.clone());
                }
                op.failed = Some(sign_in_error(&provider, e));
                remove = op.proof.is_none();
            }
            Observation::Exited(exit) => {
                let verified = op.failed.is_none()
                    && op.proof.as_ref() == Some(&exit.process)
                    && exit.output_closed;
                cancel_verified = verified && (!probe.login_requested || probe.cancel_confirmed);
                if verified && probe.completed && probe.cancel_id.is_none() && !self.quitting {
                    op.failed = if self.registry.digest(&provider).ok().as_ref()
                        != Some(&probe.account.digest)
                    {
                        Some("The CLI changed during verification. Review the installation and retry.".into())
                    } else {
                        probe
                            .publish(&mut next, &provider, &mut self.previews)
                            .err()
                    };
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
        next.operations.insert(probe.id.clone(), op);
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

#[cfg(test)]
mod tests {
    use super::*;

    fn legacy_state() -> State {
        let mut state = State::initial(&Lease {
            root_id: "root".into(),
            owner_id: "owner".into(),
            epoch: 1,
        });
        let stored = Account {
            identity: "original".into(),
            models: vec!["native".into()],
            digest: "old-package".into(),
            display: Some("s…".into()),
            ..Default::default()
        };
        state.providers.insert("codex".into(), stored);
        let chat = state.chats.get_mut(MAIN).unwrap();
        chat.account = Some("original".into());
        chat.agent.target.session_id = Some("existing-session".into());
        state.hold_legacy_profiles();
        state
    }

    fn native_probe() -> Probe {
        Probe {
            account: Account {
                identity: "cli:current".into(),
                cli_profile: Some("profile".into()),
                legacy_identity: Some("original".into()),
                models: vec!["native".into()],
                digest: "current-package".into(),
                display: Some("s…".into()),
                ..Default::default()
            },
            ..Default::default()
        }
    }

    #[test]
    fn legacy_preview_is_ephemeral_and_cannot_approve_migration() {
        let mut state = legacy_state();
        let mut previews = BTreeMap::new();
        let mut probe = native_probe();
        assert!(state.verified_account("codex").is_none());
        probe.preview = true;
        probe.publish(&mut state, "codex", &mut previews).unwrap();
        let projected = previews["codex"].preview(state.providers.get("codex"));
        assert_eq!(projected.matches_legacy, Some(true));
        assert_eq!(projected.account, "cli:current");
        assert!(projected.verified_at_ms > 0);
        assert_eq!(state.providers["codex"].identity, "original");
        assert!(state.verified_account("codex").is_none());
        probe.preview = false;
        assert!(probe.publish(&mut state, "codex", &mut previews).is_err());
        assert_eq!(state.chats[MAIN].account.as_deref(), Some("original"));
    }

    #[test]
    fn migration_requires_same_native_user_and_organization_as_both_pins() {
        let mut state = legacy_state();
        let mut previews = BTreeMap::new();
        let mut probe = native_probe();
        probe.expected = Some("cli:current".into());
        probe.migrate_from = Some("original".into());
        for invalid in [None, Some("other-team".to_owned())] {
            probe.account.legacy_identity = invalid;
            let preview = probe.account.preview(state.providers.get("codex"));
            assert_eq!(preview.matches_legacy, Some(false));
            assert_eq!(
                probe
                    .publish(&mut state, "codex", &mut previews)
                    .unwrap_err(),
                MIGRATION
            );
            assert_eq!(state.providers["codex"].identity, "original");
            assert_eq!(state.chats[MAIN].account.as_deref(), Some("original"));
        }
        probe.account.legacy_identity = Some("original".into());
        probe.account.identity = "cli:changed".into();
        assert!(probe.publish(&mut state, "codex", &mut previews).is_err());
        probe.account.identity = "cli:current".into();
        probe.publish(&mut state, "codex", &mut previews).unwrap();
        let verified = state.verified_account("codex").unwrap();
        assert_eq!(verified.identity, "cli:current");
        assert!(verified.legacy_identity.is_none());
        assert!(verified.plan_approval.is_none());
        assert_eq!(state.chats[MAIN].account.as_deref(), Some("cli:current"));
        assert_eq!(
            state.chats[MAIN].agent.target.session_id.as_deref(),
            Some("existing-session")
        );
    }

    #[test]
    fn detached_private_chat_can_be_rematched_after_new_work_with_another_account() {
        let mut state = legacy_state();
        let mut previews = BTreeMap::new();
        let mut other = native_probe();
        other.account.legacy_identity = Some("private-b".into());
        other.account.identity = "cli:b".into();
        other.reviewed = true;
        other.expected = Some("cli:b".into());
        state.providers.remove("codex");
        assert!(
            state
                .detached_match("codex", Some(&other.account))
                .is_none()
        );
        other.publish(&mut state, "codex", &mut previews).unwrap();
        assert_eq!(state.providers["codex"].identity, "cli:b");
        assert_eq!(state.chats[MAIN].account.as_deref(), Some("original"));
        assert!(state.chats[MAIN].launch_account(&state).is_err());
        state.providers.remove("codex");
        let mut back = native_probe();
        back.preview = true;
        back.publish(&mut state, "codex", &mut previews).unwrap();
        let previous = state.detached_match("codex", previews.get("codex"));
        assert_eq!(previous.as_ref().unwrap().identity, "original");
        assert_eq!(
            previews["codex"].preview(previous.as_ref()).matches_legacy,
            Some(true)
        );
        back.preview = false;
        back.expected = Some("cli:current".into());
        back.reviewed = true;
        back.migrate_from = Some("original".into());
        back.publish(&mut state, "codex", &mut previews).unwrap();
        assert_eq!(state.chats[MAIN].account.as_deref(), Some("cli:current"));
        assert_eq!(
            state.chats[MAIN].agent.target.session_id.as_deref(),
            Some("existing-session")
        );
    }

    #[test]
    fn only_live_catalog_discovery_can_overlap_a_turn() {
        let mut state = legacy_state();
        state.operations.insert(
            "scan".into(),
            Operation {
                provider: "codex".into(),
                discovery: true,
                ..Default::default()
            },
        );
        assert!(!state.setup_pending("codex", true));
        assert!(state.setup_pending("codex", false));
        let restored: Operation =
            serde_json::from_value(serde_json::to_value(&state.operations["scan"]).unwrap())
                .unwrap();
        state.operations.insert("interrupted".into(), restored);
        assert!(state.setup_pending("codex", true));
        assert!(!state.setup_pending("claude", true));
        state.operations.get_mut("interrupted").unwrap().completed = true;
        assert!(!state.setup_pending("codex", true));
    }

    #[test]
    fn claude_verified_id_promotes_only_the_exact_prior_cli_pin() {
        for detached in [false, true] {
            let mut state = legacy_state();
            let mut previews = BTreeMap::new();
            let mut probe = native_probe();
            let old = "cli:prior-email-and-org".to_owned();
            let chat = state.chats.get_mut(MAIN).unwrap();
            chat.agent.provider = "claude".into();
            chat.account = Some(old.clone());
            probe.previous_cli = Some(old.clone());
            if detached {
                probe.reviewed = true;
                probe.expected = Some(probe.account.identity.clone());
            } else {
                let mut stored = probe.account.clone();
                stored.identity = old.clone();
                stored.verification_required = true;
                state.providers.insert("claude".into(), stored);
                probe.verify = true;
                probe.expected = Some(old.clone());
                probe.account.cli_profile = Some("changed".into());
                assert!(probe.publish(&mut state, "claude", &mut previews).is_err());
                probe.account.cli_profile = Some("profile".into());
                probe.previous_cli = Some("cli:other-organization".into());
                assert!(probe.publish(&mut state, "claude", &mut previews).is_err());
                assert_eq!(state.chats[MAIN].account.as_ref(), Some(&old));
                probe.previous_cli = Some(old.clone());
            }
            probe.publish(&mut state, "claude", &mut previews).unwrap();
            assert_eq!(state.chats[MAIN].account.as_deref(), Some("cli:current"));
            assert_eq!(
                state.verified_account("claude").unwrap().identity,
                "cli:current"
            );
            let canonical = state.verified_account("claude").unwrap();
            assert_eq!(
                canonical.verified_from.as_ref(),
                (!detached).then_some(&old)
            );
            assert!(
                serde_json::to_value(canonical)
                    .unwrap()
                    .get("verified_from")
                    .is_none()
            );
            // A recycled email cannot stand in for a verified user ID.
            probe.expected = Some("cli:current".into());
            probe.account.identity = "cli:other-user".into();
            probe.verify = true;
            assert!(probe.publish(&mut state, "claude", &mut previews).is_err());
            assert_eq!(state.chats[MAIN].account.as_deref(), Some("cli:current"));
        }
    }

    #[test]
    fn reviewed_distinct_account_cannot_adopt_a_prior_cli_conversation() {
        let mut state = legacy_state();
        state.providers.clear();
        state.chats.get_mut(MAIN).unwrap().account = Some("cli:other".into());
        let mut probe = native_probe();
        let mut previews = BTreeMap::new();
        assert!(probe.publish(&mut state, "codex", &mut previews).is_err());
        probe.reviewed = true;
        probe.expected = Some("cli:current".into());
        probe.publish(&mut state, "codex", &mut previews).unwrap();
        assert_eq!(state.chats[MAIN].account.as_deref(), Some("cli:other"));
        assert!(state.chats[MAIN].launch_account(&state).is_err());
    }

    #[test]
    fn unavailable_telemetry_does_not_break_login_or_clear_a_denial() {
        let mut state = legacy_state();
        state.providers.clear();
        let mut probe = native_probe();
        let mut previews = BTreeMap::new();
        probe.publish(&mut state, "claude", &mut previews).unwrap();
        probe.usage_only = true;
        probe.publish(&mut state, "claude", &mut previews).unwrap();
        assert!(
            state
                .verified_account("claude")
                .unwrap()
                .check_usage()
                .is_ok()
        );
        probe.account.usage = Some(AccountUsage {
            observed_at_ms: now(),
            allowed: None,
            primary: None,
            secondary: None,
            primary_reset_at: None,
            secondary_reset_at: None,
            primary_minutes: None,
            secondary_minutes: None,
            details: UsageDetails {
                spend_limit_reached: Some(true),
                ..Default::default()
            },
        });
        probe.publish(&mut state, "claude", &mut previews).unwrap();
        probe.account.usage = None;
        probe.publish(&mut state, "claude", &mut previews).unwrap();
        assert!(
            state
                .verified_account("claude")
                .unwrap()
                .check_usage()
                .unwrap_err()
                .contains("spending")
        );
        probe.account.cli_profile = Some("other".into());
        assert!(probe.publish(&mut state, "claude", &mut previews).is_err());
    }

    #[test]
    fn late_inventory_cannot_move_to_a_different_billing_account() {
        let mut state = legacy_state();
        let mut previews = BTreeMap::new();
        let mut probe = native_probe();
        probe.publish(&mut state, "claude", &mut previews).unwrap();
        probe.usage_only = true;
        probe.discovery = true;
        assert!(probe.publish(&mut state, "claude", &mut previews).is_err());
        assert!(
            state
                .verified_account("claude")
                .unwrap()
                .check_usage()
                .is_ok()
        );
        let before = state.native.stamp();
        probe.installed_only = true;
        probe.inventory = Some(Vec::new());
        state.providers.get_mut("claude").unwrap().connection_id = Some("new".into());
        assert!(probe.publish(&mut state, "claude", &mut previews).is_err());
        assert_eq!(state.native.stamp(), before);
        state.providers.get_mut("claude").unwrap().connection_id =
            probe.account.connection_id.clone();
        state.providers.get_mut("claude").unwrap().identity = "cli:other".into();
        probe.inventory = Some(Vec::new());
        assert!(probe.publish(&mut state, "claude", &mut previews).is_err());
        assert_eq!(state.native.stamp(), before);
        assert_eq!(
            state.verified_account("claude").unwrap().identity,
            "cli:other"
        );
    }

    #[test]
    fn reverified_native_cursor_keeps_consent_across_an_executable_upgrade() {
        let mut state = legacy_state();
        let mut previews = BTreeMap::new();
        let mut probe = native_probe();
        probe.account.identity = format!("cli:cursor-{}", "d".repeat(64));
        probe.account.cli_profile = Some("a".repeat(64));
        probe.publish(&mut state, "cursor", &mut previews).unwrap();
        assert!(
            state
                .providers
                .get_mut("cursor")
                .unwrap()
                .set_plan(true)
                .is_ok()
        );
        probe.verify = true;
        probe.account.digest = "upgraded".into();
        probe.publish(&mut state, "cursor", &mut previews).unwrap();
        assert!(state.require_plan("cursor").is_ok());
        let before = &state.providers["cursor"].identity.clone();
        probe.account.identity = format!("cli:cursor-{}", "b".repeat(64));
        assert!(probe.publish(&mut state, "cursor", &mut previews).is_err());
        assert_eq!(&state.providers["cursor"].identity, before);
    }
}
