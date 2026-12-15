//! This check runs only after a request for the selected CLI profile and
//! before provider startup. Use a closed list of harmless settings. Never
//! return parser diagnostics, read credentials or enumerate user history.
use super::Error;
use rustix::fs::{AtFlags, Mode, OFlags, openat, statat};
use rustix::io::Errno;
use rustix::process::geteuid;
use std::{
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

fn owned(meta: &Metadata) -> bool {
    meta.uid() == geteuid().as_raw() && meta.mode() & 0o022 == 0
}

fn absent(file: &File, name: &str) -> bool {
    matches!(
        statat(file, name, AtFlags::SYMLINK_NOFOLLOW),
        Err(Errno::NOENT)
    )
}

pub(super) fn profile(path: &Path, cwd: &Path, home: &Path) -> Result<Metadata, Error> {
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
        return Err(Error::Policy);
    }
    for name in [
        "AGENTS.md",
        "AGENTS.override.md",
        "hooks.json",
        "hooks",
        "managed_config.toml",
        "requirements.toml",
    ] {
        if !absent(&dir, name) {
            return Err(Error::Policy);
        }
    }
    let file = match openat(&dir, "config.toml", FLAGS, Mode::empty()) {
        Err(Errno::NOENT) => return Ok(meta),
        Err(_) => return Err(Error::Policy),
        Ok(file) => File::from(file),
    };
    let info = file.metadata().map_err(|_| Error::Policy)?;
    if !info.is_file() || !owned(&info) || info.nlink() != 1 || info.len() > MAX {
        return Err(Error::Policy);
    }
    let mut text = String::new();
    file.take(MAX + 1)
        .read_to_string(&mut text)
        .map_err(|_| Error::Policy)?;
    if text.len() as u64 != info.len() || !allowed(&text, cwd, home) {
        return Err(Error::Policy);
    }
    Ok(meta)
}

fn simple(value: &Item) -> bool {
    value.as_str().is_some_and(|s| {
        !s.is_empty()
            && s.len() <= 128
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    })
}

fn allowed(text: &str, cwd: &Path, home: &Path) -> bool {
    let Ok(config) = text.parse::<DocumentMut>() else {
        return false;
    };
    config.iter().all(|(key, value)| match key {
        "model"
        | "review_model"
        | "model_reasoning_effort"
        | "plan_mode_reasoning_effort"
        | "model_reasoning_summary"
        | "model_verbosity"
        | "personality" => simple(value),
        "cli_auth_credentials_store" => value.as_str() == Some("file"),
        "check_for_update_on_startup" | "suppress_unstable_features_warning" => value.is_bool(),
        "projects" => value.as_table_like().is_some_and(|projects| {
            projects.iter().all(|(path, entry)| {
                let path = Path::new(path);
                entry.as_table_like().is_some_and(|t| t.len() == 1)
                    && path.is_absolute()
                    && match entry.get("trust_level").and_then(Item::as_str) {
                        Some("untrusted") => true,
                        Some("trusted") => !cwd.starts_with(path) && !home.starts_with(path),
                        _ => false,
                    }
            })
        }),
        "notice" => value.as_table_like().is_some_and(|t| {
            t.iter().all(|(key, v)| {
                (key.starts_with("hide_") && v.is_bool())
                    || (key == "model_migrations"
                        && v.as_table_like()
                            .is_some_and(|m| m.iter().all(|(_, v)| simple(v))))
            })
        }),
        "features" => value
            .as_table_like()
            .is_some_and(|t| t.iter().all(|(_, v)| v.as_bool() == Some(false))),
        _ => false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn only_harmless_preferences_and_unrelated_trust_are_accepted() {
        let accepts = |text| {
            allowed(
                text,
                Path::new("/sandbox/work"),
                Path::new("/workspace/cli-process"),
            )
        };
        assert!(accepts(
            r#"model="gpt-6.1"
model_reasoning_effort="high"
personality="pragmatic"
cli_auth_credentials_store="file"
[features]
plugins=false
[projects."/elsewhere"]
trust_level="trusted"
[projects."/sandbox/work"]
trust_level="untrusted"
[notice]
hide_full_access_warning=true
[notice.model_migrations]
"gpt-5"="gpt-6.1"
"#
        ));
        for blocked in [
            "model = [",
            "model_provider='other'",
            "cli_auth_credentials_store='auto'",
            "forced_login_method='chatgpt'",
            "forced_chatgpt_workspace_id='other'",
            "chatgpt_base_url='https://example.invalid'",
            "profile='custom'",
            "features.hooks=true",
            "mcp_servers.docs.command='other'",
            "notify=['other']",
            "developer_instructions='other'",
            "projects.'/sandbox'.trust_level='trusted'",
            "projects.'/workspace'.trust_level='trusted'",
            "projects.'/elsewhere'.model_provider='other'",
        ] {
            assert!(!accepts(blocked));
        }
    }

    #[test]
    fn missing_unowned_linked_or_unsafe_inputs_prevent_launch() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join("profile");
        let check = || profile(&dir, &root.join("work"), &root.join("home"));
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
        for name in ["hooks.json", "AGENTS.md", "AGENTS.override.md"] {
            fs::write(dir.join(name), "").unwrap();
            assert!(check().is_err());
            fs::remove_file(dir.join(name)).unwrap();
        }
        fs::remove_dir(&dir).unwrap();
        symlink(root.join("other"), &dir).unwrap();
        assert!(check().is_err());
    }
}
