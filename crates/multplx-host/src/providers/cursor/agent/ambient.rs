//! ACP's mcpServers field is additive. Refuse other local launch sources
//! without treating native skill folders or team membership as tool grants.
use super::*;
use rustix::fs::{Mode, OFlags, open, openat};
use serde::Deserialize;
use std::{
    collections::BTreeMap,
    fs::File,
    io::{ErrorKind, Read},
    os::unix::fs::MetadataExt,
};

pub(super) fn check(config: &Config) -> Result<(), Error> {
    cursor_files(&config.home)?;
    cursor_files(&config.home.join(".cursor"))?;
    // During setup cwd is the private HOME. During a turn it is the
    // assigned checkout. Only the project loads settings.local.json.
    claude_hooks(&config.home, config.probe)?;
    if !config.probe {
        if config.cwd.starts_with(&config.home) || config.home.starts_with(&config.cwd) {
            return Err(Error::Policy);
        }
        cursor_files(&config.cwd.join(".cursor"))?;
        claude_hooks(&config.cwd, true)?;
        check_file::<Mcp>(&config.cwd, ".mcp.json")?;
        absent(&config.cwd, ".envrc")?;
    }
    Ok(())
}

fn cursor_files(dir: &Path) -> Result<(), Error> {
    match dir.symlink_metadata() {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Ok(meta) if meta.is_dir() => (),
        _ => return Err(Error::CursorAmbient("the Cursor configuration directory")),
    }
    check_file::<Mcp>(dir, "mcp.json")?;
    check_file::<Hooks>(dir, "hooks.json")?;
    check_file::<Empty>(dir, "cli.json")?;
    check_file::<Empty>(dir, "worktrees.json")?;
    absent(dir, "plugins")?;
    Ok(())
}

fn absent(dir: &Path, name: &'static str) -> Result<(), Error> {
    match dir.join(name).symlink_metadata() {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        _ => Err(Error::CursorAmbient(name)),
    }
}

// A native tool file with no entries grants nothing. Only accept known
// empty shapes. Never materialize the values of any server definitions.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Mcp {
    #[serde(default, rename = "mcpServers")]
    _servers: Empty,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Hooks {
    #[serde(default, rename = "hooks")]
    _hooks: Empty,
    #[serde(default, rename = "version")]
    _version: u8,
}

#[derive(Default, Deserialize)]
#[serde(try_from = "BTreeMap<String, serde::de::IgnoredAny>")]
struct Empty;

impl TryFrom<BTreeMap<String, serde::de::IgnoredAny>> for Empty {
    type Error = &'static str;

    fn try_from(entries: BTreeMap<String, serde::de::IgnoredAny>) -> Result<Self, Self::Error> {
        entries.is_empty().then_some(Self).ok_or("active entries")
    }
}

// Cursor also translates Claude hooks. Ignore unrelated settings, including
// credentials. Reject duplicate hooks keys, redirects and ambiguous JSON.
#[derive(Deserialize)]
struct Settings {
    #[serde(rename = "hooks")]
    _hooks: Option<Empty>,
}

fn claude_hooks(root: &Path, project: bool) -> Result<(), Error> {
    let dir = root.join(".claude");
    check_file::<Settings>(&dir, "settings.json")?;
    if project {
        check_file::<Settings>(&dir, "settings.local.json")?;
    }
    Ok(())
}

fn check_file<T: serde::de::DeserializeOwned>(dir: &Path, name: &'static str) -> Result<(), Error> {
    const LIMIT: u64 = 1024 * 1024;
    let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK;
    let dir = match open(dir, flags | OFlags::DIRECTORY, Mode::empty()) {
        Ok(dir) => dir,
        Err(rustix::io::Errno::NOENT) => return Ok(()),
        Err(_) => return Err(Error::CursorAmbient(name)),
    };
    let file = match openat(&dir, name, flags, Mode::empty()) {
        Ok(fd) => File::from(fd),
        Err(rustix::io::Errno::NOENT) => return Ok(()),
        Err(_) => return Err(Error::CursorAmbient(name)),
    };
    let meta = file.metadata().map_err(|_| Error::CursorAmbient(name))?;
    if !meta.is_file() || meta.nlink() != 1 || meta.len() > LIMIT {
        return Err(Error::CursorAmbient(name));
    }
    let mut data = Vec::new();
    file.take(LIMIT + 1)
        .read_to_end(&mut data)
        .map_err(|_| Error::CursorAmbient(name))?;
    if data.len() as u64 != meta.len()
        || data.trim_ascii_start().first() != Some(&b'{')
        || serde_json::from_slice::<T>(&data).is_err()
    {
        return Err(Error::CursorAmbient(name));
    }
    Ok(())
}
