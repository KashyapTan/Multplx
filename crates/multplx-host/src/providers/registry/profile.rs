//! Resolve the CLI's selected profile without reading credential files.
//! The provider receives its real HOME, the host keeps separate scratch space.
use crate::providers::driver::environment;
mod admissible;
pub(super) mod history;
pub(super) mod standalone;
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

pub(in crate::providers) fn controlled_digest(provider: &str) -> Option<&'static str> {
    if !cfg!(all(feature = "host-fixtures", debug_assertions))
        || option_env!("MULTPLX_TEST_CLI_PROFILE") != Some("1")
    {
        return None;
    }
    match provider {
        "codex" => option_env!("MULTPLX_TEST_CODEX_SHA256"),
        "claude" => option_env!("MULTPLX_TEST_CLAUDE_SHA256"),
        "cursor" => option_env!("MULTPLX_TEST_CURSOR_NODE_SHA256"),
        _ => None,
    }
    .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn controlled(provider: &str) -> bool {
    super::controlled_digest(provider).is_some()
}

pub(super) fn standard() -> bool {
    cfg!(all(
        target_os = "macos",
        target_arch = "aarch64",
        not(test),
        not(all(feature = "host-fixtures", debug_assertions))
    ))
}

#[cfg(target_os = "macos")]
pub(crate) fn standard_home() -> Result<PathBuf, Error> {
    if !standard() {
        return Err(Error::Unsupported);
    }
    if nix::unistd::Uid::effective().is_root() {
        return Err(Error::Policy);
    }
    let user = environment::effective_user()?;
    Ok(user.dir)
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn standard_home() -> Result<PathBuf, Error> {
    Err(Error::Unsupported)
}

fn binding(config: &Config, profile: &Path) -> Result<(String, admissible::Preferences), Error> {
    if config.home.starts_with(profile)
        || profile.starts_with(&config.home)
        || profile.starts_with(&config.executable)
        || (config.executable.starts_with(profile) && !standalone::permitted(config, profile))
    {
        return Err(Error::Policy);
    }
    let (meta, prefs) = admissible::profile(
        profile,
        &config.cwd,
        &config.home,
        // An account preview cannot start a session or submit a turn.
        config.personal_instructions_approved
            || (config.probe && !config.native_login && config.account.is_none()),
    )?;
    Ok((codex_pin(profile, &meta, &prefs.store), prefs))
}

fn codex_pin(profile: &Path, meta: &std::fs::Metadata, store: &str) -> String {
    let mut digest = Sha256::new();
    digest.update(profile.as_os_str().as_encoded_bytes());
    digest.update(meta.dev().to_le_bytes());
    digest.update(meta.ino().to_le_bytes());
    // Tool changes require a fresh launch check, not a new account.
    digest.update(store.as_bytes());
    format!("{:x}", digest.finalize())
}

fn controlled_codex(_root: &Path, fixture: PathBuf) -> Result<PathBuf, Error> {
    // A project cannot be registered inside Workspace. Only a
    // pinned test peer can opt into the lab's sibling CODEX_HOME.
    #[cfg(all(feature = "host-fixtures", debug_assertions))]
    let fixture = if _root.ends_with("Workspace")
        && let Some(lab) = _root.parent()
        && super::package::private(lab).is_ok()
        && super::package::private(&lab.join(".host-e2e")).is_ok()
    {
        let profile = lab.join(".host-e2e/cli-profile");
        match profile.symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => fixture,
            _ => {
                super::package::private(&profile)?;
                profile
            }
        }
    } else {
        fixture
    };
    Ok(fixture)
}

impl Registry {
    pub(crate) fn supports_private_login(provider: &str) -> bool {
        cfg!(any(test, all(feature = "host-fixtures", debug_assertions)))
            && (provider == "codex"
                || matches!(provider, "claude" | "cursor") && super::Release::available(provider))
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
            config.native_home = Some(fixture.clone());
            if id == "codex" {
                controlled_codex(&self.root, fixture)?
            } else {
                fixture.join(format!(".{id}"))
            }
        } else if standard() && installed.direct() {
            let home = standard_home()?;
            let profile = environment::profile(id, &home)?;
            config.native_home = Some(home);
            profile
        } else {
            return Err(Error::Unsupported);
        };
        if expected.is_none()
            && (config.native_login || controlled(id))
            && profile
                .symlink_metadata()
                .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        {
            use std::os::unix::fs::DirBuilderExt;
            std::fs::DirBuilder::new()
                .mode(0o700)
                .create(&profile)
                .map_err(|_| Error::Auth)?;
        }
        config.home = base.join("cli-process");
        private_directory(&config.home).map_err(|_| Error::Policy)?;
        if id != "codex" {
            let pin = match id.as_str() {
                "claude" => claude::use_cli_profile(config, &profile, expected)?,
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
        config.check_profile_cwd(&profile)?;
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
        if let Some(pin) = &config.installation_pin {
            pin.verify(config)?;
        }
        // Generic ACP and isolated adapter tests use no native profile.
        // Only verified, pinned registrations may receive one.
        let selected = config
            .codex_home
            .as_ref()
            .or(config.claude_home.as_ref())
            .or(config.cursor_home.as_ref());
        if standard()
            && (config.installation_pin.is_some()
                || config.native_home.is_some()
                || selected.is_some())
        {
            config.installation_pin.as_ref().ok_or(Error::Stale)?;
            let home = standard_home()?;
            if config.native_home.as_ref() != Some(&home)
                || selected != Some(&environment::profile(&config.provider, &home)?)
            {
                return Err(Error::Policy);
            }
        }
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
            if profile.is_some()
                && (config.private_login || !Self::supports_cli_login(&config.provider))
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
        Self::check_codex_launch(config)
    }

    fn check_codex_launch(config: &Config) -> Result<(), Error> {
        let profile = config.codex_home.as_deref().ok_or(Error::Policy)?;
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
        config.check_profile_cwd(profile)
    }
}

#[test]
fn project_profile_overlap_preserves_codex_policy_and_profile_pin() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let profile = root.join("user/.codex");
    std::fs::create_dir_all(&profile).unwrap();
    let mut c = Config {
        provider: "codex".into(),
        home: root.join("process"),
        executable: root.join("cli"),
        cwd: root.join("user/.codex-other"),
        codex_home: Some(profile.clone()),
        codex_store: Some("file".into()),
        ..Default::default()
    };
    c.existing_codex = Some(binding(&c, &profile).unwrap().0);
    let check = Registry::check_codex_launch;
    check(&c).unwrap();
    for cwd in [
        root.join("user"),
        profile.clone(),
        profile.join("examples/task"),
    ] {
        c.cwd = cwd;
        assert_eq!(check(&c), Err(Error::ProjectProfileOverlap));
    }
    c.full_access = true;
    assert_eq!(check(&c), Err(Error::ProjectProfileOverlap));
    c.probe = true;
    assert_eq!(check(&c), Err(Error::Policy));
    c.probe = false;
    c.home = profile.join("scratch");
    assert_eq!(check(&c), Err(Error::Policy));
    c.home = root.join("process");
    c.executable = profile.join("cli");
    assert_eq!(check(&c), Err(Error::Policy));
    c.executable = root.join("cli");
    c.existing_codex = Some("replaced".into());
    assert_eq!(check(&c), Err(Error::Auth));
    std::fs::write(profile.join("hooks"), "").unwrap();
    assert_eq!(check(&c), Err(Error::CodexHooksDirectory));
}
