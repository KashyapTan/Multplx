//! ACP's mcpServers field is additive. Refuse other local launch sources
//! without treating native skill folders or team membership as tool grants.
use super::*;
use rustix::fs::{Mode, OFlags, open, openat};
use serde::Deserialize;
use std::{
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
        for name in [".mcp.json", ".envrc"] {
            absent(&config.cwd.join(name))?;
        }
    }
    Ok(())
}

fn cursor_files(dir: &Path) -> Result<(), Error> {
    match dir.symlink_metadata() {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Ok(meta) if meta.is_dir() => (),
        _ => return Err(Error::CursorAmbient),
    }
    for name in [
        "mcp.json",
        "hooks.json",
        "plugins",
        "cli.json",
        "worktrees.json",
    ] {
        absent(&dir.join(name))?;
    }
    Ok(())
}

fn absent(path: &Path) -> Result<(), Error> {
    match path.symlink_metadata() {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
        _ => Err(Error::CursorAmbient),
    }
}

// Cursor also translates Claude hooks. Ignore unrelated settings, including
// credentials. Reject duplicate hooks keys, redirects and ambiguous JSON.
#[derive(Deserialize)]
struct Settings {
    #[serde(rename = "hooks")]
    _hooks: Option<EmptyHooks>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EmptyHooks {}

fn claude_hooks(root: &Path, project: bool) -> Result<(), Error> {
    const LIMIT: u64 = 1024 * 1024;
    let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK;
    let dir = match open(
        root.join(".claude"),
        flags | OFlags::DIRECTORY,
        Mode::empty(),
    ) {
        Ok(dir) => dir,
        Err(rustix::io::Errno::NOENT) => return Ok(()),
        Err(_) => return Err(Error::CursorAmbient),
    };
    for name in ["settings.json", "settings.local.json"] {
        if name == "settings.local.json" && !project {
            continue;
        }
        let file = match openat(&dir, name, flags, Mode::empty()) {
            Ok(fd) => File::from(fd),
            Err(rustix::io::Errno::NOENT) => continue,
            Err(_) => return Err(Error::CursorAmbient),
        };
        let meta = file.metadata().map_err(|_| Error::CursorAmbient)?;
        if !meta.is_file() || meta.nlink() != 1 || meta.len() > LIMIT {
            return Err(Error::CursorAmbient);
        }
        let mut data = Vec::new();
        file.take(LIMIT + 1)
            .read_to_end(&mut data)
            .map_err(|_| Error::CursorAmbient)?;
        if data.len() as u64 != meta.len()
            || data.trim_ascii_start().first() != Some(&b'{')
            || serde_json::from_slice::<Settings>(&data).is_err()
        {
            return Err(Error::CursorAmbient);
        }
    }
    Ok(())
}
