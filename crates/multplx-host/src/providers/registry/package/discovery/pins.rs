use super::super::{CLAUDE, CODEX, CURSOR, LAUNCHER_SIZE, Release};
use rustix::fs::{AtFlags, FileType, Mode, OFlags, openat, statat};
use sha2::{Digest, Sha256};
use std::{fs::File, io::Read, path::Path};

/// Preserve the additional cheap checks for the known layouts. Never
/// downgrade to a generic layout match on a damaged pinned package.
pub(super) fn valid(provider: &str, path: &Path, version: &str) -> Option<()> {
    let dir = || {
        directory(
            &File::open("/").ok()?,
            path.parent()?.strip_prefix("/").ok()?,
        )
    };
    match provider {
        "codex" => {
            if let Some(pin) = CODEX.into_iter().find(|pin| pin.version == version) {
                let root = path.parent()?.parent()?;
                inspect(
                    &directory(&File::open("/").ok()?, root.strip_prefix("/").ok()?)?,
                    pin,
                )?;
            }
        }
        "claude" if version == CLAUDE.version => regular(
            &dir()?,
            path.file_name()?.to_str()?,
            CLAUDE.entry_size,
            true,
        )?,
        "cursor" if version == CURSOR.version => cursor(&dir()?, CURSOR)?,
        _ => (),
    }
    Some(())
}

pub(super) fn cursor(dir: &File, release: Release) -> Option<()> {
    regular(dir, "node", release.entry_size, true)?;
    regular(dir, "index.js", 8200126, false)?;
    regular(dir, "cursor-agent-worker-sea", 161835888, true)?;
    regular(dir, "cursor-agent", LAUNCHER_SIZE, true)?;
    let launcher = File::from(openat(dir, "cursor-agent", READ, Mode::empty()).ok()?);
    let mut bytes = Vec::new();
    launcher
        .take(LAUNCHER_SIZE + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    if format!("{:x}", Sha256::digest(&bytes)) != release.metadata_sha256 {
        return None;
    }

    Some(())
}
const READ: OFlags = OFlags::RDONLY
    .union(OFlags::CLOEXEC)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK);

fn directory(base: &File, relative: &Path) -> Option<File> {
    let mut dir = base.try_clone().ok()?;
    for name in relative.components() {
        let std::path::Component::Normal(name) = name else {
            return None;
        };
        dir = openat(&dir, name, READ | OFlags::DIRECTORY, Mode::empty())
            .ok()?
            .into();
    }
    Some(dir)
}

fn regular(dir: &File, name: &str, size: u64, executable: bool) -> Option<()> {
    let meta = statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).ok()?;
    (FileType::from_raw_mode(meta.st_mode) == FileType::RegularFile
        && meta.st_size == size as i64
        && (!executable || meta.st_mode & 0o111 != 0))
        .then_some(())
}

fn inspect(dir: &File, release: Release) -> Option<()> {
    for name in release.files().lines() {
        let file = Path::new(name);
        let parent = directory(dir, file.parent()?)?;
        let meta = statat(&parent, file.file_name()?, AtFlags::SYMLINK_NOFOLLOW).ok()?;
        if FileType::from_raw_mode(meta.st_mode) != FileType::RegularFile
            || meta.st_size <= 0
            || (name == "bin/codex"
                && (meta.st_size as u64 != release.entry_size || meta.st_mode & 0o111 == 0))
        {
            return None;
        }
    }
    let manifest = File::from(openat(dir, "codex-package.json", READ, Mode::empty()).ok()?);
    let mut bytes = Vec::new();
    manifest.take(1025).read_to_end(&mut bytes).ok()?;
    (format!("{:x}", Sha256::digest(&bytes)) == release.metadata_sha256).then_some(())
}
