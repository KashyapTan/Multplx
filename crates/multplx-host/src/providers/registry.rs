//! The workspace stores a verified reference to an installed CLI. Discovery
//! and account binding are independent. Provider credentials remain in the
//! CLI's own profile. Retain legacy receipts for recovery and never launch
//! them as the user's active installation.
mod install;
mod package;
mod profile;
pub(crate) use package::discovery::detect;
pub(super) use profile::controlled_digest;
pub(crate) use profile::history::HistoryProfile;
pub(crate) use profile::standard_home;
#[cfg(test)]
mod tests;

use super::common::{Config, Error};
use crate::protocol::{ProviderInfo, Target};
use crate::store::private_directory;
use crate::upgrade::Installation;
use package::{Installed, Package, Release};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};

const PROVIDERS: [&str; 3] = ["codex", "claude", "cursor"];
type Slot = Result<Option<Installed>, Error>;
type UpdateOffers = BTreeMap<String, (Installation, Option<crate::protocol::ProviderUpdate>)>;

/// Opaque evidence passed from the registry to the launch worker. A CLI
/// alias or a companion script can change after a request was accepted.
#[derive(Clone, PartialEq)]
pub struct LaunchPin(Arc<Installed>);

impl LaunchPin {
    fn verify(&self, config: &Config) -> Result<(), Error> {
        let installed = &self.0;
        if installed.release.identity() != config.sha256
            || installed.release.sha256 != config.launch_sha256()
            || installed.executable() != config.executable
            || installed.profile() != config.home
            || installed.release.version != config.version
        {
            return Err(Error::Stale);
        }
        installed.check()
    }
}

#[derive(Default, Clone)]
pub struct Registry {
    root: PathBuf,
    profile_home: Option<PathBuf>,
    slots: Arc<RwLock<BTreeMap<&'static str, Slot>>>,
    importing: Arc<Mutex<()>>,
    update_offers: Arc<Mutex<UpdateOffers>>,
    // Per workspace and owner. Manual verification always remains available.
    cursor_backoff: Arc<Mutex<CursorBackoff>>,
}

#[derive(Default)]
struct CursorBackoff {
    failed: Option<std::time::Instant>,
    offline_retry: bool,
}

impl CursorBackoff {
    fn recent(&self) -> bool {
        self.failed
            .is_some_and(|when| when.elapsed() < std::time::Duration::from_secs(15 * 60))
    }
    fn record(&mut self, error: Option<&Error>) {
        self.offline_retry = error == Some(&Error::Outage) && !self.recent();
        self.failed = error.map(|_| std::time::Instant::now());
    }
    fn paused(&self) -> bool {
        self.recent() && !self.offline_retry
    }
}

impl Registry {
    /// No executable discovery, creation, provider startup or network I/O.
    /// Rehash published releases once on open. Subsequent observations compare
    /// the same files' disk identities. Driver hashes the entry at launch.
    pub fn load(root: &Path) -> Self {
        if crate::store::private_directory_handle(root, false).is_err() {
            return Self::default();
        }
        let Ok(root) = root.canonicalize() else {
            return Self::default();
        };
        if package::private(&root).is_err() {
            return Self::default();
        }
        let slots = PROVIDERS
            .into_iter()
            .map(|id| (id, Installed::load(&location(&root, id), id)))
            .collect();
        Self {
            root,
            slots: Arc::new(RwLock::new(slots)),
            // Resolve the home once. Routine snapshots only stat the profile
            // directory, never the credential store or a CLI process.
            profile_home: profile::standard_home().ok(),
            ..Self::default()
        }
    }

    fn selected(&self, id: &str) -> Slot {
        let installation = self
            .slots
            .read()
            .map_err(|_| Error::Uncertain)?
            .get(id)
            .ok_or(Error::Unsupported)?
            .clone()?;
        if let Some(installed) = &installation {
            installed.check()?;
        }
        Ok(installation)
    }

    pub fn installation(&self, provider: &str) -> Option<Installation> {
        self.selected(provider)
            .ok()
            .flatten()
            .map(|s| identity(provider, &s))
    }

    /// Only the owner can request a rollback after exclusive drain. Compare
    /// both ends, rehash the retained package and leave the profile untouched.
    pub fn rollback(
        &self,
        provider: &str,
        from: &Installation,
        to: &Installation,
    ) -> Result<(), Error> {
        let _guard = self.importing.try_lock().map_err(|_| Error::Busy)?;
        let current = self.selected(provider)?.ok_or(Error::Stale)?;
        if &identity(provider, &current) != from {
            return Err(Error::Stale);
        }
        let previous = current.previous(provider)?;
        if &identity(provider, &previous) != to {
            return Err(Error::Stale);
        }
        let mut slots = self.slots.write().map_err(|_| Error::Uncertain)?;
        let slot = slots.get_mut(provider).ok_or(Error::Stale)?;
        current.restore(&previous)?;
        *slot = Ok(Some(previous));
        Ok(())
    }

    pub fn digest(&self, provider: &str) -> Result<String, Error> {
        let installed = self.selected(provider)?.ok_or(Error::Unsupported)?;
        Ok(installed.release.identity().to_owned())
    }

    pub fn info(&self) -> Vec<ProviderInfo> {
        PROVIDERS.into_iter().map(|id| self.describe(id)).collect()
    }

    fn describe(&self, id: &str) -> ProviderInfo {
        let detail;
        let (state, version, reason) = match self.selected(id) {
            Ok(Some(installed)) if !installed.direct() && installed.release.order != 0 => (
                "changed",
                None,
                "Reconnect the installed CLI. Your previous profile and conversations are retained.",
            ),
            Ok(Some(installed)) => (
                "installed",
                Some(installed.release.version.to_owned()),
                "Connect to verify the account and available models.",
            ),
            Err(Error::Unsupported) => ("unavailable", None, "This workspace is unavailable."),
            Err(error @ (Error::CursorAlias | Error::CursorPackage | Error::CursorRuntime)) => {
                detail = error.to_string();
                ("changed", None, detail.as_str())
            }
            Err(_) => (
                "changed",
                None,
                "The installation or profile changed. Work is held until verified again.",
            ),
            Ok(None) if Release::available(id) => (
                "missing",
                None,
                "Connect to detect your installed CLI or install it with Homebrew.",
            ),
            Ok(None) => (
                "unavailable",
                None,
                "These verified provider releases require an Apple silicon Mac.",
            ),
        };
        ProviderInfo {
            automatic_update: None,
            provider_update: None,
            execution_blocked: false,
            execution_block_reason: None,
            recovery_expected: None,
            verified_at_ms: None,
            verified_from: None,
            controls: Default::default(),
            preview: None,
            auth_source: None,
            personal_instructions_approved: false,
            manual_approvals_unavailable: false,
            supports_cli_login: Self::supports_cli_login(id),
            cli_profile: version
                .as_ref()
                .and(self.profile_home.as_deref())
                .and_then(|home| package::discovery::profile_hint(id, home)),
            supports_private_login: Self::supports_private_login(id),
            can_retry_private_login: false,
            roles: vec![],
            requires_plan_consent: false,
            plan_approved: false,
            id: id.into(),
            state: state.into(),
            version,
            reason: Some(reason.into()),
            login_url: None,
            connect_id: None,
            models: vec![],
            account: None,
            account_display: None,
            usage: None,
            efforts: BTreeMap::new(),
        }
    }

    pub(crate) fn successor(id: &str, prior: &Installation, next: &Installation) -> bool {
        Installed::successor(id, prior, next)
    }

    pub(crate) fn cursor_paused(&self) -> bool {
        !self
            .cursor_backoff
            .lock()
            .is_ok_and(|attempts| !attempts.paused())
    }

    pub(crate) fn follow_installation(
        &self,
        provider: &str,
        previous: &Installation,
    ) -> Result<(), Error> {
        let _guard = self.importing.try_lock().map_err(|_| Error::Busy)?;
        let id = PROVIDERS
            .into_iter()
            .find(|p| *p == provider)
            .ok_or(Error::Unsupported)?;
        if !self.root.is_absolute() || !Release::available(id) {
            return Err(Error::Unsupported);
        }
        #[cfg(test)]
        let enabled = previous.origin == "controlled-peer" && previous.sha256 == tests::PIN;
        #[cfg(not(test))]
        let enabled = profile::standard();
        if !enabled {
            return Err(Error::Unsupported);
        }
        if id == "cursor" && self.cursor_paused() {
            return Err(Error::CursorPackage);
        }
        let next = Installed::follow(&location(&self.root, id), id, previous);
        if id == "cursor" {
            self.cursor_backoff
                .lock()
                .map_err(|_| Error::Uncertain)?
                .record(next.as_ref().err());
        }
        let next = next?;
        self.slots
            .write()
            .map_err(|_| Error::Uncertain)?
            .insert(id, Ok(Some(next)));
        Ok(())
    }

    /// Blocking. Call only after explicit user selection, acceptance by the
    /// durable owner and verified drain. Staging never changes a live release.
    pub fn adopt(&self, provider: &str, path: &Path) -> Result<(), Error> {
        self.adopt_expected(provider, path, None)
    }

    pub(crate) fn adopt_expected(
        &self,
        provider: &str,
        path: &Path,
        expected_version: Option<&str>,
    ) -> Result<(), Error> {
        self.adopt_checked(provider, path, expected_version, true, false)
    }

    pub(crate) fn adopt_checked(
        &self,
        provider: &str,
        path: &Path,
        expected_version: Option<&str>,
        allow_replacement: bool,
        allow_downgrade: bool,
    ) -> Result<(), Error> {
        let _guard = self.importing.try_lock().map_err(|_| Error::Busy)?;
        let id = PROVIDERS
            .into_iter()
            .find(|id| *id == provider)
            .ok_or(Error::Unsupported)?;
        if !self.root.is_absolute() || !path.is_absolute() || !Release::available(id) {
            return Err(Error::Unsupported);
        }
        let recheck = || {
            if let Some(version) = expected_version
                && !detect(id).matches(path, version)
            {
                return Err(Error::Stale);
            }
            Ok(())
        };
        let base = location(&self.root, id);
        let alias = if let Some(version) = expected_version {
            detect(id).alias(path, version).ok_or(Error::Stale)?
        } else {
            path.to_owned()
        };
        for directory in [
            self.root.join("artifacts"),
            self.root.join("artifacts/providers"),
            base.clone(),
        ] {
            private_directory(&directory).map_err(|_| Error::InvalidConfig)?;
        }
        if profile::standard() {
            let installed = Installed::register(
                &base,
                id,
                &alias,
                expected_version.map(|v| (path, v)),
                allow_replacement,
                allow_downgrade,
            )?;
            self.slots
                .write()
                .map_err(|_| Error::Uncertain)?
                .insert(id, Ok(Some(installed)));
            return Ok(());
        }
        // Only pinned controlled peers and disposable test archives use
        // private staging. A production CLI is always referenced directly.
        if !cfg!(any(test, all(feature = "host-fixtures", debug_assertions))) {
            return Err(Error::Unsupported);
        }
        let previous = self.selected(id)?;
        let source = path.canonicalize().map_err(|_| Error::InvalidConfig)?;
        let release = Package::resolve(id, &source)?;
        if expected_version.is_some_and(|version| source != path || release.version != version) {
            return Err(Error::Stale);
        }
        let staged = release.stage(&base, &source)?;
        if !allow_downgrade
            && previous.as_ref().is_some_and(|old| {
                super::version::compare(id, &old.release.version, &staged.release.version).is_gt()
            })
        {
            return Err(Error::Policy);
        }
        recheck()?;
        let mut slots = self.slots.write().map_err(|_| Error::Uncertain)?;
        // Do not overwrite a concurrent or out-of-band change during staging.
        if let Some(old) = &previous {
            old.check()?;
            if matches!(id, "claude" | "cursor") && old.release == staged.release {
                return Ok(());
            }
            if !allow_replacement {
                return Err(Error::Resume);
            }
        } else if base.join("current.json").symlink_metadata().is_ok() {
            return Err(Error::Stale);
        }
        let installed = staged.publish(&base, previous.as_ref())?;
        slots.insert(id, Ok(Some(installed)));
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn prepare(
        &self,
        target: &Target,
        provider: &str,
        role: &str,
        instructions: &str,
        cwd: &Path,
        model: Option<&str>,
        writable: bool,
    ) -> Result<Config, Error> {
        target.validate().map_err(|_| Error::InvalidConfig)?;
        let installed = self.selected(provider)?.ok_or(Error::Unsupported)?;
        if !installed.direct() && installed.release.order != 0 {
            return Err(Error::Stale);
        }
        if target.turn_id.is_some() || !cwd.is_absolute() || !cwd.is_dir() {
            return Err(Error::InvalidConfig);
        }
        let cwd = cwd.canonicalize().map_err(|_| Error::InvalidConfig)?;
        let home = installed.profile();
        if cwd.starts_with(self.root.join("artifacts/providers"))
            || (writable && (self.root.starts_with(&cwd) || home.starts_with(&cwd)))
        {
            return Err(Error::Policy);
        }
        Ok(Config {
            installation_pin: installed
                .direct()
                .then(|| LaunchPin(Arc::new(installed.clone()))),
            provider: provider.into(),
            executable: installed.executable(),
            version: installed.release.version.clone(),
            sha256: installed.release.identity().to_owned(),
            executable_sha256: installed
                .release
                .external
                .then(|| installed.release.sha256.clone()),
            role: role.into(),
            instructions: instructions.into(),
            cwd,
            home,
            writable,
            model: model.map(str::to_owned),
            resume: target.session_id.clone(),
            ..Config::default()
        })
    }
}

fn location(root: &Path, id: &str) -> PathBuf {
    root.join("artifacts/providers").join(id)
}

fn identity(id: &str, installed: &Installed) -> Installation {
    let release = &installed.release;
    Installation {
        path: installed.alias(),
        resolved: installed.executable(),
        version: release.version.clone(),
        sha256: release.identity().to_owned(),
        origin: if release.order == 0 {
            "controlled-peer"
        } else {
            match id {
                "claude" => "anthropic-native",
                "cursor" => "cursor-agent",
                _ => "openai-github",
            }
        }
        .into(),
        protocol: match id {
            "codex" => "app-server-v2",
            "claude" => "stream-json",
            _ => "acp-v1",
        }
        .into(),
    }
}
