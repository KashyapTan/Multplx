//! Reuse the UID owner's selected profile only after the registry has
//! selected it. Never read or copy the user's settings or credentials.
pub(super) mod managed;
use super::*;
use std::{fs, os::unix::fs::MetadataExt, path::Path};

pub(crate) fn supports_cli_login() -> bool {
    cfg!(target_os = "macos")
}

fn owned(path: &Path) -> Result<fs::Metadata, Error> {
    let meta = fs::symlink_metadata(path).map_err(|_| Error::Auth)?;
    if !meta.is_dir()
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.mode() & 0o022 != 0
        || path.canonicalize().as_deref().ok() != Some(path)
    {
        return Err(Error::Policy);
    }
    Ok(meta)
}

fn profile_digest(config: &Config, profile: &Path) -> Result<String, Error> {
    let home = profile.parent().ok_or(Error::InvalidConfig)?;
    if config.provider != "claude"
        || config.logout
        || config.private_login
        || profile.file_name().is_none()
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
        let meta = owned(dir)?;
        h.update(meta.uid().to_le_bytes());
        h.update(meta.dev().to_le_bytes());
        h.update(meta.ino().to_le_bytes());
    }
    // The CLI owns settings, plugin locations, managed policy and cache files.
    // Their contents and replacement during profile refresh are not identity.
    Ok(format!("{:x}", h.finalize()))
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
    match (&config.claude_home, &config.existing_native) {
        (None, None) if config.native_home.is_none() => Ok(()),
        (Some(path), Some(previous)) if profile_digest(config, path)? == *previous => Ok(()),
        _ => Err(Error::Auth),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profile_binding_rejects_redirects_and_replacement_without_reading_settings() {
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
        let custom = root.join("work-profile");
        fs::create_dir(&custom).unwrap();
        let pin = profile_digest(&c, &custom).unwrap();
        fs::write(
            custom.join("remote-settings.json"),
            br#"{"hooks":{},"forceRemoteSettingsRefresh":true}"#,
        )
        .unwrap();
        assert_eq!(profile_digest(&c, &custom).unwrap(), pin);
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
        c.native_login = true;
        let mut a = new(&c).unwrap();
        a.status(
            1,
            json!({"configDirectory":profile,"loggedIn":false,"authMethod":"none"}),
        )
        .unwrap();
        assert_eq!(a.login_args().unwrap(), ["auth", "login"]);
        a.status(0, signed.clone()).unwrap();
        assert!(a.login_args().is_none());
        c.native_login = false;
        let identity = a.identity.unwrap();
        assert!(identity.legacy.is_some());
        let binding = identity.binding;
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
