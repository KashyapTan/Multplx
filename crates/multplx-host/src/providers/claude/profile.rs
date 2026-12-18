//! Reuse the UID owner's default profile only after the registry has
//! selected it. Never read or copy the user's settings or credentials.
pub(super) mod managed;
use super::*;
use std::{fs, io::ErrorKind, os::unix::fs::MetadataExt, path::Path};

pub(crate) fn supports_cli_login() -> bool {
    cfg!(target_os = "macos")
}

fn owned(path: &Path, directory: bool) -> Result<fs::Metadata, Error> {
    let meta = fs::symlink_metadata(path).map_err(|_| Error::Auth)?;
    if (directory && !meta.is_dir())
        || (!directory && (!meta.is_file() || meta.nlink() != 1))
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.mode() & 0o022 != 0
        || path.canonicalize().as_deref().ok() != Some(path)
    {
        return Err(Error::Policy);
    }
    Ok(meta)
}

fn exists(path: &Path) -> Result<bool, Error> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(_) => Err(Error::Policy),
    }
}

fn profile_digest(config: &Config, profile: &Path) -> Result<String, Error> {
    let home = profile.parent().ok_or(Error::InvalidConfig)?;
    if config.provider != "claude"
        || config.logout
        || config.private_login
        || profile.file_name() != Some(".claude".as_ref())
        || !profile.is_absolute()
        || profile.to_str().is_none()
        || [&config.cwd, &config.home, &config.executable]
            .into_iter()
            .any(|p| profile.starts_with(p) || p.starts_with(profile))
    {
        return Err(Error::Policy);
    }
    let mut h = Sha256::new();
    h.update(b"claude-default-profile\0");
    h.update(profile.as_os_str().as_encoded_bytes());
    for dir in [home, profile] {
        let meta = owned(dir, true)?;
        h.update(meta.uid().to_le_bytes());
        h.update(meta.dev().to_le_bytes());
        h.update(meta.ino().to_le_bytes());
    }
    // The vendor replaces these files in normal use. Check metadata only.
    for path in [
        home.join(".claude.json"),
        profile.join(".claude.json"),
        profile.join("settings.json"),
    ] {
        if exists(&path)? {
            owned(&path, false)?;
        }
    }
    for name in [
        "projects", "sessions", "backups", "plugins", "tasks", "debug",
    ] {
        let dir = profile.join(name);
        if exists(&dir)? {
            owned(&dir, true)?;
        }
    }
    Ok(format!("{:x}", h.finalize()))
}

// Safe mode preserves endpoint-managed hooks and forced plugins. Reject
// known sources before launch, then check effective policy in-process.
#[cfg(any(test, target_os = "macos"))]
fn check_management(library: &Path, user: &str, profile: &Path) -> Result<(), Error> {
    let dir = library.join("Application Support/ClaudeCode");
    let prefs = library.join("Managed Preferences");
    let plist = "com.anthropic.claudecode.plist";
    for path in [
        dir.join("managed-mcp.json"),
        prefs.join(plist),
        prefs.join(user).join(plist),
    ] {
        if exists(&path).map_err(|_| Error::ClaudePolicy)? {
            return Err(Error::ClaudePolicy);
        }
    }
    managed::check_cached(profile).map_err(|_| Error::ClaudePolicy)?;
    managed::check(&dir).map_err(|_| Error::ClaudePolicy)
}

pub(crate) fn use_cli_profile(config: &mut Config, profile: &Path) -> Result<String, Error> {
    if !supports_cli_login() || config.existing_native.is_some() || config.claude_home.is_some() {
        return Err(Error::Policy);
    }
    let digest = profile_digest(config, profile)?;
    config.claude_home = Some(profile.to_owned());
    Ok(digest)
}

pub(crate) fn check_cli_launch(config: &Config) -> Result<(), Error> {
    let profile = match (&config.claude_home, &config.existing_native) {
        (None, None) => &config.home,
        (Some(path), Some(previous)) if profile_digest(config, path)? == *previous => path,
        _ => return Err(Error::Auth),
    };
    #[cfg(target_os = "macos")]
    {
        use nix::unistd::{Uid, User};
        let user = User::from_uid(Uid::effective())
            .map_err(|_| Error::Policy)?
            .ok_or(Error::Policy)?;
        check_management(Path::new("/Library"), &user.name, profile)?;
    }
    #[cfg(not(target_os = "macos"))]
    let _ = profile;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profile_binding_rejects_redirects_replacement_and_policy_without_reading_settings() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let profile = root.join(".claude");
        fs::create_dir(&profile).unwrap();
        let c = Config {
            provider: "claude".into(),
            home: root.join("app"),
            cwd: root.join("source"),
            executable: root.join("cli"),
            ..Default::default()
        };
        let digest = profile_digest(&c, &profile).unwrap();
        let settings = profile.join("settings.json");
        fs::write(&settings, b"fixture").unwrap();
        assert_eq!(profile_digest(&c, &profile).unwrap(), digest);
        fs::rename(&profile, root.join("old")).unwrap();
        std::os::unix::fs::symlink(root.join("old"), &profile).unwrap();
        assert_eq!(profile_digest(&c, &profile), Err(Error::Policy));
        fs::remove_file(&profile).unwrap();
        fs::create_dir(&profile).unwrap();
        assert_ne!(profile_digest(&c, &profile).unwrap(), digest);
        std::os::unix::fs::symlink(root.join("old"), profile.join("projects")).unwrap();
        assert_eq!(profile_digest(&c, &profile), Err(Error::Policy));
        assert_eq!(check_management(&root, "fixture", &profile), Ok(()));
        let managed = root.join("Managed Preferences/fixture");
        fs::create_dir_all(&managed).unwrap();
        fs::write(managed.join("com.anthropic.claudecode.plist"), b"fixture").unwrap();
        assert_eq!(
            check_management(&root, "fixture", &profile),
            Err(Error::ClaudePolicy)
        );
    }
    #[test]
    #[cfg(target_os = "macos")]
    fn existing_profile_is_bound_to_cli_account_without_login_or_config_override() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let profile = root.join(".claude");
        fs::create_dir(&profile).unwrap();
        let mut c = Config {
            provider: "claude".into(),
            version: "2.1.332".into(),
            home: root.join("app"),
            cwd: root.join("source"),
            executable: root.join("cli"),
            probe: true,
            ..Default::default()
        };
        let selected = use_cli_profile(&mut c, &profile).unwrap();
        c.existing_native = Some(selected);
        let mut a = new(&c).unwrap();
        assert!(a.env().is_empty());
        assert_eq!(
            a.status(
                1,
                json!({"configDirectory":profile,"loggedIn":false,"authMethod":"none"})
            ),
            Err(Error::Auth)
        );
        assert!(a.login_args().is_none());
        let signed = json!({"configDirectory":profile,"loggedIn":true,"authMethod":"claude.ai",
            "apiProvider":"firstParty","orgId":"org001","orgName":"example","email":"user@example.invalid","subscriptionType":"pro"});
        let mut a = new(&c).unwrap();
        a.status(0, signed.clone()).unwrap();
        let binding = a.identity.unwrap().binding;
        assert!(binding.starts_with("cli:") && binding.len() == 68);
        c.account = Some(binding);
        let mut resumed = new(&c).unwrap();
        resumed.status(0, signed.clone()).unwrap();
        assert!(resumed.login_args().is_none());
        let mut wrong_org = signed;
        wrong_org["orgId"] = json!("org002");
        assert_eq!(new(&c).unwrap().status(0, wrong_org), Err(Error::Auth));
        c.private_login = true;
        assert!(matches!(new(&c), Err(Error::Unsupported)));
        c.private_login = false;
        c.logout = true;
        assert!(matches!(new(&c), Err(Error::Unsupported)));
        c.logout = false;
        fs::rename(&profile, root.join("old")).unwrap();
        fs::create_dir(&profile).unwrap();
        assert_eq!(check_cli_launch(&c), Err(Error::Auth));
    }
}
