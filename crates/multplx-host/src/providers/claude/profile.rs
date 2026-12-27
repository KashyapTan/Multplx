//! Reuse the UID owner's selected profile only after the registry has
//! selected it. Never read or copy the user's settings or credentials.
pub(super) mod managed;
use super::*;
use crate::providers::registry::controlled_digest;
use std::{fs, os::unix::fs::MetadataExt, path::Path};

// A pinned protocol peer is portable. The platform restriction applies
// to the installed Claude CLI, including pre-registry login requests.
pub(crate) fn supports_cli_login() -> bool {
    cfg!(target_os = "macos") || controlled_digest("claude").is_some()
}

pub(super) fn login_capable(config: &Config) -> bool {
    match controlled_digest("claude") {
        Some(pin) => config.launch_sha256() == pin,
        None => cfg!(target_os = "macos"),
    }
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
        || [&config.home, &config.executable]
            .into_iter()
            .any(|p| profile.starts_with(p) || p.starts_with(profile))
    {
        return Err(Error::Policy);
    }
    Ok(profile_pin(profile, &owned(home)?, &owned(profile)?))
}

pub(crate) fn profile_pin(profile: &Path, home: &fs::Metadata, directory: &fs::Metadata) -> String {
    let mut h = Sha256::new();
    h.update(b"claude-default-profile\0");
    h.update(profile.as_os_str().as_encoded_bytes());
    for meta in [home, directory] {
        h.update(meta.uid().to_le_bytes());
        h.update(meta.dev().to_le_bytes());
        h.update(meta.ino().to_le_bytes());
    }
    // The CLI owns settings, plugin locations, managed policy and cache files.
    // Their contents and replacement during profile refresh are not identity.
    format!("{:x}", h.finalize())
}

pub(crate) fn use_cli_profile(
    config: &mut Config,
    profile: &Path,
    expected: Option<&str>,
) -> Result<String, Error> {
    if !login_capable(config) || config.existing_native.is_some() || config.claude_home.is_some() {
        return Err(Error::Policy);
    }
    let digest = profile_digest(config, profile)?;
    if expected.is_some_and(|pin| pin != digest) {
        return Err(Error::Auth);
    }
    config.check_profile_cwd(profile)?;
    config.claude_home = Some(profile.to_owned());
    Ok(digest)
}

pub(crate) fn check_cli_launch(config: &Config) -> Result<(), Error> {
    match (&config.claude_home, &config.existing_native) {
        (None, None) if config.native_home.is_none() => Ok(()),
        (Some(path), Some(previous)) if profile_digest(config, path)? == *previous => {
            config.check_profile_cwd(path)
        }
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
    fn existing_profile_requires_a_supported_cli_or_the_exact_pinned_peer() {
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
        let peer = controlled_digest("claude");
        if peer.is_some() || !cfg!(target_os = "macos") {
            assert_eq!(use_cli_profile(&mut c, &profile, None), Err(Error::Policy));
            let mut forged = c.clone();
            forged.native_login = true;
            forged.claude_home = Some(profile.clone());
            forged.existing_native = Some(profile_digest(&c, &profile).unwrap());
            assert!(matches!(new(&forged), Err(Error::Unsupported)));
        }
        if let Some(pin) = peer {
            c.sha256 = pin.into();
        } else if !cfg!(target_os = "macos") {
            assert!(!supports_cli_login());
            return;
        }
        assert!(supports_cli_login());
        let selected = use_cli_profile(&mut c, &profile, None).unwrap();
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
        let mut unknown = signed.clone();
        unknown["email"] = Value::Null;
        let mut wrong_org = signed;
        wrong_org["orgId"] = json!("org002");
        for (response, error) in [
            (unknown, Error::AccountMetadata),
            (wrong_org, Error::AccountChanged),
        ] {
            let mut rejected = new(&c).unwrap();
            assert_eq!(rejected.status(0, response), Err(error));
            assert!(rejected.login_args().is_none());
            assert!(rejected.handle(Input::Open).is_err());
        }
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

    #[test]
    fn project_profile_overlap_keeps_claude_pin_and_policy_checks() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let profile = root.join(".claude");
        fs::create_dir(&profile).unwrap();
        let mut c = Config {
            provider: "claude".into(),
            home: root.join("process"),
            executable: root.join("cli"),
            cwd: root.join("scratch"),
            claude_home: Some(profile.clone()),
            ..Default::default()
        };
        c.existing_native = Some(profile_digest(&c, &profile).unwrap());
        check_cli_launch(&c).unwrap();
        c.cwd = profile.join("projects/task");
        assert!(
            check_cli_launch(&c)
                .unwrap_err()
                .to_string()
                .contains("separate project folder")
        );
        c.executable = profile.join("cli");
        assert_eq!(check_cli_launch(&c), Err(Error::Policy));
        c.executable = root.join("cli");
        c.existing_native = Some("replaced".into());
        assert_eq!(check_cli_launch(&c), Err(Error::Auth));
    }
}
