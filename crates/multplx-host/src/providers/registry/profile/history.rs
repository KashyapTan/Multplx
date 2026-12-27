//! A read-only snapshot of a connected CLI selection. Reuse the launch
//! fingerprints, but never run setup, create a profile or open its preferences.
use super::{
    Registry, claude, codex_pin, controlled, controlled_codex, environment, location, standard,
};
use crate::providers::registry::Installed;
use multplx_core::usage::history_directory;
use std::{
    fs::File,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

pub(crate) struct HistoryProfile {
    provider: &'static str,
    pin: String,
    installation: Option<Installed>,
    root: PathBuf,
    user_home: Option<PathBuf>,
}

impl Registry {
    // Only copy the selection on the host thread. All disk validation runs
    // on the history worker, which cannot launch or change the installation.
    pub(crate) fn history_profile(
        &self,
        provider: &'static str,
        digest: &str,
        pin: &str,
    ) -> HistoryProfile {
        let installation = self
            .slots
            .try_read()
            .ok()
            .and_then(|slots| slots.get(provider)?.as_ref().ok()?.clone())
            .filter(|selected| selected.release.identity() == digest);
        HistoryProfile {
            provider,
            pin: pin.to_owned(),
            installation,
            root: self.root.clone(),
            user_home: self.profile_home.clone(),
        }
    }
}

impl HistoryProfile {
    pub(crate) fn resolve(&self) -> Option<(PathBuf, u64, u64)> {
        let id = self.provider;
        if !matches!(id, "codex" | "claude") || !Registry::supports_cli_login(id) {
            return None;
        }
        let installed = self.installation.as_ref()?;
        installed.check().ok()?;
        let path = if controlled(id) && installed.release.order == 0 {
            let fixture = location(&self.root, id).join("cli-profile");
            if id == "codex" {
                controlled_codex(&self.root, fixture).ok()?
            } else {
                fixture.join(".claude")
            }
        } else if standard() && installed.direct() {
            environment::profile(id, self.user_home.as_ref()?).ok()?
        } else {
            return None;
        };
        pinned(id, &path, &self.pin)
    }
}

fn pinned(id: &str, path: &Path, pin: &str) -> Option<(PathBuf, u64, u64)> {
    use rustix::fs::{Mode, OFlags, openat};
    if !path.is_absolute() || pin.len() != 64 {
        return None;
    }
    let parent = history_directory(path.parent()?).ok()?;
    let dir = File::from(
        openat(
            &parent,
            path.file_name()?,
            OFlags::RDONLY
                | OFlags::CLOEXEC
                | OFlags::NOFOLLOW
                | OFlags::DIRECTORY
                | OFlags::NONBLOCK,
            Mode::empty(),
        )
        .ok()?,
    );
    let home = parent.metadata().ok()?;
    let meta = dir.metadata().ok()?;
    if [&home, &meta]
        .iter()
        .any(|m| m.uid() != rustix::process::geteuid().as_raw() || m.mode() & 0o022 != 0)
    {
        return None;
    }
    let matches = match id {
        // This legacy tag is part of the directory fingerprint. It grants
        // no credential access, so do not read config.toml to resolve it.
        "codex" => ["file", "auto", "keyring"]
            .iter()
            .any(|tag| codex_pin(path, &meta, tag) == pin),
        "claude" => claude::profile_pin(path, &home, &meta) == pin,
        _ => false,
    };
    matches.then(|| (path.to_owned(), meta.dev(), meta.ino()))
}

#[test]
fn device_history_reuses_directory_pins_without_opening_configuration_or_credentials() {
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.join("home");
    let profile = home.join("profile");
    fs::create_dir_all(&profile).unwrap();
    let meta = profile.metadata().unwrap();
    let original = (profile.clone(), meta.dev(), meta.ino());
    let codex = codex_pin(&profile, &meta, "keyring");
    let claude = claude::profile_pin(&profile, &home.metadata().unwrap(), &meta);
    for name in ["config.toml", "auth.json", ".credentials.json"] {
        symlink("missing", profile.join(name)).unwrap();
    }
    for store in ["auto", "file", "keyring"] {
        let pin = codex_pin(&profile, &meta, store);
        assert_eq!(pinned("codex", &profile, &pin).as_ref(), Some(&original));
    }
    assert_eq!(pinned("claude", &profile, &claude), Some(original));
    assert!(pinned("codex", &profile, &claude).is_none());
    assert!(pinned("cursor", &profile, &codex).is_none());
    fs::set_permissions(&home, fs::Permissions::from_mode(0o777)).unwrap();
    assert!(pinned("codex", &profile, &codex).is_none());
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    fs::rename(&profile, home.join("original")).unwrap();
    symlink("original", &profile).unwrap();
    assert!(pinned("codex", &profile, &codex).is_none());
    fs::remove_file(&profile).unwrap();
    fs::create_dir(&profile).unwrap();
    assert!(pinned("claude", &profile, &claude).is_none());
    assert!(pinned("codex", &profile, &codex).is_none());
    fs::rename(home.join("original"), root.join("original")).unwrap();
    fs::rename(&home, root.join("moved")).unwrap();
    fs::rename(root.join("original"), root.join("moved/profile")).unwrap();
    symlink("moved", &home).unwrap();
    assert!(pinned("codex", &profile, &codex).is_none());
}
