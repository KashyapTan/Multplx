//! Opt-in Codex CLI login. The host selects a single UID-owned profile,
//! never a client path, environment variable, credential or session file.
//! Only the reviewed provider receives CODEX_HOME. HOME stays private.

mod admissible;
use super::{Config, Error, Registry, location};
use crate::store::private_directory;
use sha2::{Digest, Sha256};
use std::{
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

fn controlled() -> bool {
    cfg!(all(feature = "host-fixtures", debug_assertions))
        && option_env!("MULTPLX_TEST_CLI_PROFILE") == Some("1")
        && option_env!("MULTPLX_TEST_CODEX_SHA256").is_some_and(|s| s.len() == 64)
}

fn standard() -> bool {
    cfg!(all(
        target_os = "macos",
        target_arch = "aarch64",
        not(test),
        not(all(feature = "host-fixtures", debug_assertions))
    ))
}

#[cfg(target_os = "macos")]
pub(crate) fn standard_home() -> Result<PathBuf, Error> {
    use nix::unistd::{Uid, User};
    if !standard() {
        return Err(Error::Unsupported);
    }
    let uid = Uid::effective();
    if uid != Uid::current() || uid.is_root() {
        return Err(Error::Policy);
    }
    let user = User::from_uid(uid)
        .map_err(|_| Error::Auth)?
        .ok_or(Error::Auth)?;
    if user.uid != uid || !user.dir.is_absolute() || user.dir.parent().is_none() {
        return Err(Error::Auth);
    }
    Ok(user.dir)
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn standard_home() -> Result<PathBuf, Error> {
    Err(Error::Unsupported)
}

fn binding(config: &Config, profile: &Path) -> Result<(String, String), Error> {
    for path in [&config.cwd, &config.home, &config.executable] {
        if path.starts_with(profile) || profile.starts_with(path) {
            return Err(Error::Policy);
        }
    }
    let (meta, store) = admissible::profile(profile, &config.cwd, &config.home)?;
    let mut digest = Sha256::new();
    digest.update(profile.as_os_str().as_encoded_bytes());
    digest.update(meta.dev().to_le_bytes());
    digest.update(meta.ino().to_le_bytes());
    digest.update(store.as_bytes());
    Ok((format!("{:x}", digest.finalize()), store))
}

impl Registry {
    pub(crate) fn supports_private_login(provider: &str) -> bool {
        provider == "codex"
            || matches!(provider, "claude" | "cursor") && super::Release::available(provider)
    }

    pub(crate) fn supports_cli_login(provider: &str) -> bool {
        provider == "codex" && (controlled() || standard())
    }

    pub(crate) fn use_cli_profile(
        &self,
        config: &mut Config,
        expected: Option<&str>,
    ) -> Result<(), Error> {
        if !Self::supports_cli_login(&config.provider)
            || config.logout
            || (expected.is_none() && (!config.probe || config.usage_only))
        {
            return Err(Error::Unsupported);
        }
        let id = &config.provider;
        let installed = self.selected(id)?.ok_or(Error::Unsupported)?;
        if installed.release.sha256 != config.sha256
            || installed.executable() != config.executable
            || installed.profile() != config.home
        {
            return Err(Error::Stale);
        }
        let base = location(&self.root, id);
        let profile = if controlled() && installed.release.order == 0 {
            let fixture = base.join("cli-profile");
            if expected.is_none() {
                private_directory(&fixture).map_err(|_| Error::Auth)?;
            }
            fixture
        } else if standard() && installed.release.order != 0 {
            standard_home()?.join(".codex")
        } else {
            return Err(Error::Unsupported);
        };
        config.home = base.join("cli-process");
        private_directory(&config.home).map_err(|_| Error::Policy)?;
        let (pin, store) = binding(config, &profile)?;
        if expected.is_some_and(|old| old != pin) {
            return Err(Error::Auth);
        }
        config.codex_store = Some(store);
        config.codex_home = Some(profile);
        config.existing_codex = Some(pin);
        Ok(())
    }

    // Check again on the launch worker before starting any provider. A
    // profile replacement or new unsafe setting invalidates the selection.
    pub(crate) fn check_cli_launch(config: &Config) -> Result<(), Error> {
        if !Self::supports_cli_login(&config.provider) || config.logout {
            return Err(Error::Unsupported);
        }
        let profile = config.codex_home.as_deref().ok_or(Error::Policy)?;
        if standard() && profile != standard_home()?.join(".codex") {
            return Err(Error::Policy);
        }
        let (pin, store) = binding(config, profile)?;
        if config.existing_codex.as_ref() != Some(&pin)
            || config.codex_store.as_ref() != Some(&store)
        {
            return Err(Error::Auth);
        }
        Ok(())
    }
}
