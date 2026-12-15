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
