//! The official Unix installer can also publish a helper and manage PATH.
//! Constrain this action to an existing, unpinned native installation. A
//! daemon, custom root, or foreign helper needs the owner's own workflow.
use super::*;

fn permits_updates(profile: &Path) -> bool {
    let path = profile.join("config.toml");
    if vacant(&path) {
        return true;
    }
    let Some(config) = read_bounded(&path, 1024 * 1024)
        .and_then(|data| String::from_utf8(data).ok())
        .and_then(|s| s.parse::<toml_edit::DocumentMut>().ok())
    else {
        return false;
    };
    // The vendor documents a disabled startup check for centrally managed
    // installations. Do not bypass the setting or infer an active profile.
    config
        .get("check_for_update_on_startup")
        .is_none_or(|v| v.as_bool() == Some(true))
        && config.get("profiles").is_none_or(|profiles| {
            profiles.as_table_like().is_some_and(|items| {
                items.iter().all(|(_, v)| {
                    v.get("check_for_update_on_startup")
                        .is_none_or(|v| v.as_bool() == Some(true))
                })
            })
        })
}

pub(super) fn owner(installed: &Installation, home: &Path) -> Option<(Owner, PathBuf)> {
    let profile = home.join(".codex");
    let version = semver::Version::parse(&installed.version).ok()?;
    if version < semver::Version::new(0, 180, 0)
        || !version.pre.is_empty()
        || !version.build.is_empty()
        || environment::profile("codex", home).ok()? != profile
        || std::env::join_paths([home.join(".local/bin")]).is_err()
    {
        return None;
    }
    let bin = home.join(".local/bin");
    let root = profile.join("packages/standalone");
    let current = root.join("current");
    let label = format!("{version}-aarch64-apple-darwin");
    let dir = root.join("releases").join(&label);
    let helper = bin.join("codex-code-mode-host");
    if !crate::providers::registry::profile::standalone::selected(installed, home)
        || !vacant(&helper)
            && (std::fs::read_link(&helper).ok()? != current.join("bin/codex-code-mode-host")
                || !points_at(&helper, &dir.join("bin/codex-code-mode-host")))
        || read_bounded(&root.join("auto-update-version"), 256)? != label.as_bytes()
        || !vacant(&profile.join("app-server-daemon"))
        || !vacant(&profile.join("packages/app-server-daemon"))
        || !vacant(&profile.join("managed_config.toml"))
        || !vacant(&profile.join("requirements.toml"))
        || !cfg!(test)
            && (!vacant(Path::new("/etc/codex/managed_config.toml"))
                || !vacant(Path::new("/etc/codex/requirements.toml"))
                || !vacant(Path::new(
                    "/Library/Managed Preferences/com.openai.codex.plist",
                )))
        || !permits_updates(&profile)
    {
        return None;
    }
    Some((Owner::Codex, installed.resolved.clone()))
}

pub(super) fn configure(cmd: &mut Command, home: &Path) -> Result<(), Error> {
    // The official installer leaves shell profiles untouched when its
    // existing bin directory is on PATH. Resolve system utilities first.
    let path = std::env::join_paths(
        ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .map(PathBuf::from)
            .into_iter()
            .chain([home.join(".local/bin")]),
    )
    .map_err(|_| Error::Environment)?;
    cmd.env("PATH", path).env("CODEX_NON_INTERACTIVE", "1");
    Ok(())
}
