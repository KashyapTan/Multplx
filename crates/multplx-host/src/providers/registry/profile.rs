//! Opt-in CLI login. The host selects a single UID-owned profile,
//! never a client path, environment variable, credential or session file.
//! Only the reviewed provider receives its profile. HOME stays private.

mod admissible;
use super::{Config, Error, Registry, location};
use crate::{
    providers::{claude, cursor},
    store::private_directory,
};
use sha2::{Digest, Sha256};
use std::{
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

fn controlled(provider: &str) -> bool {
    cfg!(all(feature = "host-fixtures", debug_assertions))
        && option_env!("MULTPLX_TEST_CLI_PROFILE") == Some("1")
        && match provider {
            "codex" => option_env!("MULTPLX_TEST_CODEX_SHA256"),
            "claude" => option_env!("MULTPLX_TEST_CLAUDE_SHA256"),
            _ => None,
        }
        .is_some_and(|s| s.len() == 64)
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

fn binding(config: &Config, profile: &Path) -> Result<(String, admissible::Preferences), Error> {
    for path in [&config.cwd, &config.home, &config.executable] {
        if path.starts_with(profile) || profile.starts_with(path) {
            return Err(Error::Policy);
        }
    }
    let (meta, prefs) = admissible::profile(
        profile,
        &config.cwd,
        &config.home,
        config.personal_instructions_approved,
    )?;
    let mut digest = Sha256::new();
    digest.update(profile.as_os_str().as_encoded_bytes());
    digest.update(meta.dev().to_le_bytes());
    digest.update(meta.ino().to_le_bytes());
    // Tool changes require a fresh launch check, not a new account.
    digest.update(prefs.store.as_bytes());
    Ok((format!("{:x}", digest.finalize()), prefs))
}

impl Registry {
    pub(crate) fn supports_private_login(provider: &str) -> bool {
        provider == "codex"
            || matches!(provider, "claude" | "cursor") && super::Release::available(provider)
    }

    pub(crate) fn supports_cli_login(provider: &str) -> bool {
        (controlled(provider) || standard())
            && super::Release::available(provider)
            && match provider {
                "codex" => true,
                "claude" => claude::supports_cli_login(),
                "cursor" => cursor::supports_cli_login(),
                _ => false,
            }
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
        if installed.release.identity() != config.sha256
            || installed.release.sha256 != config.launch_sha256()
            || installed.executable() != config.executable
            || installed.profile() != config.home
        {
            return Err(Error::Stale);
        }
        let base = location(&self.root, id);
        let profile = if controlled(id) && installed.release.order == 0 {
            let fixture = base.join("cli-profile");
            if expected.is_none() {
                private_directory(&fixture).map_err(|_| Error::Auth)?;
            }
            if id == "codex" {
                fixture
            } else {
                fixture.join(format!(".{id}"))
            }
        } else if standard() && installed.release.order != 0 {
            standard_home()?.join(format!(".{id}"))
        } else {
            return Err(Error::Unsupported);
        };
        config.home = base.join("cli-process");
        private_directory(&config.home).map_err(|_| Error::Policy)?;
        if id != "codex" {
            let pin = match id.as_str() {
                "claude" => claude::use_cli_profile(config, &profile)?,
                "cursor" => cursor::use_cli_profile(config, &profile)?,
                _ => return Err(Error::Unsupported),
            };
            if pin.len() != 64
                || !pin.bytes().all(|b| b.is_ascii_hexdigit())
                || expected.is_some_and(|old| old != pin)
            {
                return Err(Error::Auth);
            }
            config.existing_native = Some(pin);
            return Ok(());
        }
        let (pin, prefs) = binding(config, &profile)?;
        if expected.is_some_and(|old| old != pin) {
            return Err(Error::Auth);
        }
        config.codex_shell = prefs.shell;
        config.codex_store = Some(prefs.store);
        config.codex_inactive_servers = prefs.inactive_servers;
        config.codex_home = Some(profile);
        config.existing_codex = Some(pin);
        Ok(())
    }

    // Check again on the launch worker before starting any provider. A
    // profile replacement or new unsafe setting invalidates the selection.
    pub(crate) fn check_cli_launch(config: &Config) -> Result<(), Error> {
        if matches!(config.provider.as_str(), "claude" | "cursor") {
            let is_claude = config.provider == "claude";
            if config.existing_codex.is_some()
                || config.codex_home.is_some()
                || config.codex_store.is_some()
                || config.logout
                || (is_claude && config.cursor_home.is_some())
                || (!is_claude && config.claude_home.is_some())
            {
                return Err(Error::Policy);
            }
            let profile = config.claude_home.as_ref().or(config.cursor_home.as_ref());
            if profile.is_some() != config.existing_native.is_some() {
                return Err(Error::Policy);
            }
            if let Some(selected) = profile
                && (config.private_login
                    || !Self::supports_cli_login(&config.provider)
                    || standard()
                        && *selected != standard_home()?.join(format!(".{}", config.provider)))
            {
                return Err(Error::Policy);
            }
            return if is_claude {
                claude::check_cli_launch(config)
            } else {
                cursor::check_cli_launch(config)
            };
        }
        if !Self::supports_cli_login(&config.provider)
            || config.logout
            || config.private_login
            || config.existing_native.is_some()
            || config.cursor_home.is_some()
            || config.claude_home.is_some()
        {
            return Err(Error::Unsupported);
        }
        let profile = config.codex_home.as_deref().ok_or(Error::Policy)?;
        if standard() && profile != standard_home()?.join(".codex") {
            return Err(Error::Policy);
        }
        let (pin, prefs) = binding(config, profile)?;
        if config.existing_codex.as_ref() != Some(&pin)
            || config.codex_store.as_ref() != Some(&prefs.store)
        {
            return Err(Error::Auth);
        }
        if config.codex_shell != prefs.shell {
            return Err(Error::CodexPreference(
                "shell_environment_policy changed during launch",
            ));
        }
        if config.codex_inactive_servers != prefs.inactive_servers {
            return Err(Error::CodexMcpIsolation);
        }
        Ok(())
    }
}
