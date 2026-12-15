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
    login_requested: bool,
    logout: bool,
    usage_only: bool,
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

impl Host {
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
                p.login_url = probe.login_url.clone();
                p.reason = None;
            } else if let Some(error) = self.diagnostics.get(&p.id) {
                p.state = "failed".into();
                p.reason = Some(error.clone());
            } else if let Some(account) = self.store.state().providers.get(&p.id)
                && self.registry.digest(&p.id).ok().as_ref() == Some(&account.digest)
            {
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

    pub(super) fn stage_setup(&self, state: &mut State, req: &Request) -> Result<(), Fault> {
        let mut operation = Operation::default();
        match &req.command {
            Command::AdoptProvider { provider, .. }
            | Command::Connect { provider, .. }
            | Command::SignOut { provider, .. }
            | Command::RefreshUsage { provider, .. } => {
                let refresh = matches!(req.command, Command::RefreshUsage { .. });
                if state
                    .operations
                    .values()
                    .any(|op| op.provider == *provider && !op.completed)
                    || !refresh
                        && (self.runs.values().any(|r| r.provider == *provider)
                            || state
                                .chats
                                .values()
                                .any(|c| c.agent.provider == *provider && c.execution.is_some()))
                {
                    return Err("Stop or reconcile this provider before changing setup."
                        .to_owned()
                        .into());
                }
                if let Command::SignOut { account, .. } | Command::RefreshUsage { account, .. } =
                    &req.command
                {
                    if provider != "codex"
                        || !state.providers.get(provider).is_some_and(|a| {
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
                        for chat in state.chats.values_mut().filter(|c| {
                            c.agent.provider == *provider && !c.queue.items().is_empty()
                        }) {
                            chat.queue.recover();
                        }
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
                }
                operation.provider = provider.clone();
                if refresh {
                    // A failed refresh must not continue advertising an old allowance.
                    if let Some(account) = state.providers.get_mut(provider) {
                        account.usage = None;
                    }
                } else {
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
                let expected = expected_version.clone();
                let provider = provider.clone();
                let path = PathBuf::from(path);
                let registry = self.registry.clone();
                let tx = self.updates.clone();
                thread::spawn(move || {
                    let result = registry.adopt_expected(&provider, &path, expected.as_deref())
                        .map_err(|e| match (expected.is_some(), e) {
                            (true, crate::providers::Error::InvalidConfig
                                | crate::providers::Error::Unsupported
                                | crate::providers::Error::Stale) =>
                                "The detected Codex installation changed or failed verification. Select it again.".into(),
                            _ => e.to_string(),
                        });
                    let _ = tx.send(Update::Setup(Finished { id, result }));
                });
                return Ok(());
            }
            Command::Connect { target, provider }
            | Command::SignOut {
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
                prepared.execute(action, &id).map(|_| ())
            }
            _ => return Err("Unexpected action".to_owned().into()),
        };
        if result.is_ok()
            && matches!(
                req.command,
                Command::Connect { .. } | Command::SignOut { .. } | Command::RefreshUsage { .. }
            )
        {
            return Ok(());
        }
        self.setup_done(Finished { id, result })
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
        config.account = match &req.command {
            Command::SignOut { account, .. } | Command::RefreshUsage { account, .. } => {
                Some(account.clone())
            }
            _ => None,
        };
        let probe = Probe {
            logout: config.logout,
            usage_only: config.usage_only,
            id: req.id.clone(),
            account: Account {
                digest: config.sha256.clone(),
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
        if !op.provider.is_empty() && !next.providers.contains_key(&op.provider) {
            self.diagnostics.remove(&op.provider);
            if let Some(message) = op.failed.clone() {
                self.diagnostics.insert(op.provider.clone(), message);
            }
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
        let op = next
            .operations
            .get_mut(&probe.id)
            .ok_or("Missing setup receipt".to_owned())?;
        let mut remove = false;
        let mut control = None;
        let mut cancel_verified = false;
        let mut uncertain = false;
        match event {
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
            Observation::Event(Event::AccountDisplay(display)) if !probe.logout => {
                probe.account.display = Some(display)
            }
            Observation::Event(Event::LoggedOut) if probe.logout => probe.completed = true,
            Observation::Event(Event::Models(models)) => probe.account.models = models,
            Observation::Event(Event::Efforts { model, efforts }) => {
                probe.account.efforts.insert(model, efforts);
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
                op.failed = Some(e.to_string());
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
                        || (!probe.account.identity.is_empty() && !probe.account.models.is_empty()))
                {
                    if probe.usage_only {
                        if let Some(account) = next.providers.get_mut(&provider)
                            && account.identity == probe.account.identity
                            && account.digest == probe.account.digest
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
