//! Check the selected directory, never the vendor configuration schema.
//! Codex owns its settings, managed layers and credential resolution.
use super::Error;
use crate::providers::codex::ShellPolicy;
use rustix::fs::{AtFlags, Mode, OFlags, openat, statat};
use rustix::io::Errno;
use rustix::process::geteuid;
use std::{
    collections::BTreeSet,
    fs::{File, Metadata},
    io::Read,
    os::unix::fs::MetadataExt,
    path::Path,
};
use toml_edit::{DocumentMut, Item};

const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK)
    .union(OFlags::RDONLY);
const MAX: u64 = 256 * 1024;

#[derive(Debug, PartialEq)]
pub(super) struct Preferences {
    pub store: String,
    pub shell: Option<ShellPolicy>,
    pub inactive_servers: BTreeSet<String>,
}

fn owned(meta: &Metadata) -> bool {
    meta.uid() == geteuid().as_raw() && meta.mode() & 0o022 == 0
}

fn absent(file: &File, name: &str) -> bool {
    matches!(
        statat(file, name, AtFlags::SYMLINK_NOFOLLOW),
        Err(Errno::NOENT)
    )
}

pub(super) fn profile(
    path: &Path,
    _cwd: &Path,
    _home: &Path,
    approved: bool,
) -> Result<(Metadata, Preferences), Error> {
    if !path.is_absolute() || path.canonicalize().as_deref().ok() != Some(path) {
        return Err(Error::Auth);
    }
    let dir = File::from(
        rustix::fs::open(path, FLAGS | OFlags::DIRECTORY, Mode::empty())
            .map_err(|_| Error::Auth)?,
    );
    let meta = dir.metadata().map_err(|_| Error::Policy)?;
    if !owned(&meta)
        || path.to_str().is_none()
        || path
            .parent()
            .and_then(|p| p.metadata().ok())
            .is_none_or(|m| !owned(&m))
    {
        return Err(Error::CodexPreference(
            "ownership and write permissions on the CLI directory and its parent",
        ));
    }
    if !approved {
        crate::providers::personal::check(&dir, false)?;
    }
    // A script directory is not a registration. Never enumerate its contents.
    // Codex reports effective handlers and trust through hooks/list.
    if !absent(&dir, "hooks") {
        let scripts = File::from(
            openat(&dir, "hooks", FLAGS | OFlags::DIRECTORY, Mode::empty())
                .map_err(|_| Error::CodexHooksDirectory)?,
        );
        if !scripts.metadata().is_ok_and(|m| owned(&m)) {
            return Err(Error::CodexHooksDirectory);
        }
    }
    if !absent(&dir, "hooks.json") {
        let hooks = File::from(
            openat(&dir, "hooks.json", FLAGS, Mode::empty()).map_err(|_| Error::CodexHooks)?,
        );
        let info = hooks.metadata().map_err(|_| Error::CodexHooks)?;
        if !info.is_file() || !owned(&info) || info.nlink() != 1 {
            return Err(Error::CodexHooks);
        }
    }
    let file = match openat(&dir, "config.toml", FLAGS, Mode::empty()) {
        Err(Errno::NOENT) => return Ok((meta, preferences(""))),
        Err(_) => {
            return Err(Error::CodexPreference(
                "the CLI config.toml file and its permissions",
            ));
        }
        Ok(file) => File::from(file),
    };
    let info = file.metadata().map_err(|_| Error::Policy)?;
    if !info.is_file() || !owned(&info) || info.nlink() != 1 {
        return Err(Error::CodexPreference(
            "the ownership, permissions, and links of CLI config.toml",
        ));
    }
    // Preserve compatible existing CLI pins without evaluating settings or
    // interpreting a parser failure as an auth failure. This legacy tag
    // never selects, changes or authorizes a credential store.
    let mut text = String::new();
    if info.len() > MAX || file.take(MAX + 1).read_to_string(&mut text).is_err() {
        text.clear();
    }
    Ok((meta, preferences(&text)))
}

fn preferences(text: &str) -> Preferences {
    let config = text.parse::<DocumentMut>().unwrap_or_default();
    let store = config
        .get("cli_auth_credentials_store")
        .and_then(Item::as_str)
        .filter(|s| matches!(*s, "file" | "auto" | "keyring"))
        .unwrap_or("file");
    Preferences {
        store: store.to_owned(),
        shell: None,
        inactive_servers: BTreeSet::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    #[test]
    fn native_settings_are_opaque_and_never_generate_launch_overrides() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join(".codex");
        fs::create_dir(&dir).unwrap();
        for name in [
            "managed_config.toml",
            "requirements.toml",
            "AGENTS.override.md",
        ] {
            fs::write(dir.join(name), "").unwrap();
        }
        let config = dir.join("config.toml");
        let text = r#"
cli_auth_credentials_store="keyring"
profile="local"
forced_login_method="chatgpt"
[marketplaces.company]
source="ssh://git.example.invalid/marketplace"
[plugins."demo@company".mcp_servers.assets]
enabled=true
[mcp_servers.files]
command="fixture"
[features]
future_extension=true
[shell_environment_policy.set]
EXAMPLE="synthetic"
[model_providers.internal]
base_url="https://example.invalid"
"#;
        fs::write(&config, text).unwrap();
        let check = || profile(&dir, &root.join("work"), &root.join("home"), true);
        let prefs = check().unwrap().1;
        assert_eq!(prefs.store, "keyring");
        assert_eq!(prefs.shell, None);
        assert!(prefs.inactive_servers.is_empty());
        assert_eq!(fs::read_to_string(&config).unwrap(), text);
        fs::write(&config, "newer-syntax=[").unwrap();
        assert!(check().is_ok());
    }

    #[test]
    fn missing_unowned_linked_or_unsafe_inputs_prevent_launch() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join("profile");
        let check = || profile(&dir, &root.join("work"), &root.join("home"), false);
        assert!(check().is_err());
        fs::create_dir(&dir).unwrap();
        assert!(check().is_ok());
        let config = dir.join("config.toml");
        fs::write(&config, "model='gpt-6'").unwrap();
        assert!(check().is_ok());
        fs::set_permissions(&config, fs::Permissions::from_mode(0o666)).unwrap();
        assert!(check().is_err());
        fs::remove_file(&config).unwrap();
        let external = root.join("unrelated");
        fs::write(&external, "").unwrap();
        symlink(&external, &config).unwrap();
        assert!(check().is_err());
        fs::remove_file(&config).unwrap();
        fs::hard_link(&external, &config).unwrap();
        assert!(check().is_err());
        fs::remove_file(&config).unwrap();
        let hooks = dir.join("hooks.json");
        fs::write(&hooks, "{}").unwrap();
        assert!(check().is_ok());
        fs::remove_file(&hooks).unwrap();
        symlink(&external, &hooks).unwrap();
        assert!(check().is_err());
        fs::remove_file(&hooks).unwrap();
        for name in ["AGENTS.md", "AGENTS.override.md"] {
            fs::write(dir.join(name), "").unwrap();
            assert!(check().is_err());
            fs::remove_file(dir.join(name)).unwrap();
        }
        fs::remove_dir(&dir).unwrap();
        symlink(root.join("other"), &dir).unwrap();
        assert!(check().is_err());
    }

    #[test]
    fn notification_and_connector_preferences_never_grant_execution() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join(".codex");
        fs::create_dir(&dir).unwrap();
        let check =
            || profile(&dir, &root.join("work"), &root.join("home"), false).map(|(_, s)| s.store);
        let scripts = dir.join("hooks");
        let config = dir.join("config.toml");
        for prefs in [
            "notify=['private-notifier']",
            "apps._default.enabled=true",
            "apps.foo.tools.bar.approval_mode='prompt'",
        ] {
            fs::write(&config, prefs).unwrap();
            assert_eq!(check(), Ok("file".into()));
        }
        fs::remove_file(&config).unwrap();
        fs::create_dir(&scripts).unwrap();
        assert!(check().is_ok());
        fs::write(
            &config,
            "notify=['private-notifier']\n[apps.foo]\nenabled=true",
        )
        .unwrap();
        assert!(check().is_ok());
        fs::set_permissions(&scripts, fs::Permissions::from_mode(0o777)).unwrap();
        assert_eq!(check(), Err(Error::CodexHooksDirectory));
        fs::remove_dir(&scripts).unwrap();
        symlink(&root, &scripts).unwrap();
        assert_eq!(check(), Err(Error::CodexHooksDirectory));
        fs::remove_file(&scripts).unwrap();
    }
}
