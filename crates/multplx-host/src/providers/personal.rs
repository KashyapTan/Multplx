//! A single user document in an already selected Codex profile. The host
//! never puts its bytes into the application contract or the account record.
use super::{Config, Error};
use rustix::fs::{
    AtFlags, Mode, OFlags, RenameFlags, open, openat, renameat_with, statat, unlinkat,
};
use rustix::io::Errno;
use rustix::process::geteuid;
use sha2::{Digest, Sha256};
use std::{
    fs::{File, Metadata},
    io::{self, Read, Write},
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
};

#[cfg(test)]
mod tests;

pub(crate) const LIMIT: usize = 64 * 1024;
const NAME: &str = "AGENTS.md";
const OVERRIDE: &str = "AGENTS.override.md";
const FLAGS: OFlags = OFlags::CLOEXEC
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK)
    .union(OFlags::NOCTTY);

pub(crate) fn valid(s: &str) -> bool {
    s.len() <= LIMIT
        && !s
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum Issue {
    Unsafe,
    Conflict,
    Busy,
    Unconfirmed,
}

impl From<io::Error> for Issue {
    fn from(_: io::Error) -> Self {
        Self::Unsafe
    }
}
impl From<Errno> for Issue {
    fn from(_: Errno) -> Self {
        Self::Unsafe
    }
}

type Result<T> = std::result::Result<T, Issue>;

fn owned(meta: &Metadata) -> bool {
    meta.uid() == geteuid().as_raw() && meta.mode() & 0o022 == 0
}
fn identity(meta: &Metadata) -> (u64, u64) {
    (meta.dev(), meta.ino())
}
fn changed(meta: &Metadata) -> (i64, i64) {
    (meta.ctime(), meta.ctime_nsec())
}

struct Entry {
    text: String,
    meta: Metadata,
}
impl Entry {
    // A rename changes ctime. Compare content and the file itself after
    // exchange, and additionally check ctime before publication.
    fn same(&self, other: &Self) -> bool {
        identity(&self.meta) == identity(&other.meta)
            && self.text == other.text
            && self.meta.mode() == other.meta.mode()
            && self.meta.gid() == other.meta.gid()
            && self.meta.mtime() == other.meta.mtime()
            && self.meta.mtime_nsec() == other.meta.mtime_nsec()
    }
}

fn entry(dir: &File, name: &str, approved: bool) -> Result<Option<Entry>> {
    match statat(dir, name, AtFlags::SYMLINK_NOFOLLOW) {
        Err(Errno::NOENT) => return Ok(None),
        Ok(info)
            if approved
                && rustix::fs::FileType::from_raw_mode(info.st_mode)
                    == rustix::fs::FileType::RegularFile => {}
        _ => return Err(Issue::Unsafe),
    }
    let file = File::from(openat(dir, name, FLAGS | OFlags::RDONLY, Mode::empty())?);
    let meta = file.metadata()?;
    if !meta.is_file()
        || !owned(&meta)
        || meta.nlink() != 1
        || meta.mode() & 0o7111 != 0
        || meta.len() > LIMIT as u64
        || meta.mode() & 0o400 == 0
    {
        return Err(Issue::Unsafe);
    }
    let mut text = String::new();
    (&file).take((LIMIT + 1) as u64).read_to_string(&mut text)?;
    if text.len() as u64 != meta.len()
        || !valid(&text)
        || changed(&file.metadata()?) != changed(&meta)
    {
        return Err(Issue::Unsafe);
    }
    Ok(Some(Entry { text, meta }))
}

fn load(dir: &File, approved: bool) -> Result<Option<Entry>> {
    if !matches!(
        statat(dir, OVERRIDE, AtFlags::SYMLINK_NOFOLLOW),
        Err(Errno::NOENT)
    ) {
        return Err(Issue::Unsafe);
    }
    entry(dir, NAME, approved)
}

pub(crate) fn check(dir: &File, approved: bool) -> std::result::Result<(), Error> {
    load(dir, approved).map(|_| ()).map_err(|_| Error::Policy)
}

fn directory(path: &Path) -> Result<File> {
    if !path.is_absolute() || path.canonicalize()? != path {
        return Err(Issue::Unsafe);
    }
    let file = File::from(open(path, FLAGS | OFlags::DIRECTORY, Mode::empty())?);
    if !owned(&file.metadata()?) {
        return Err(Issue::Unsafe);
    }
    Ok(file)
}

pub(crate) fn check_private(c: &Config) -> std::result::Result<(), Error> {
    check(
        &directory(&c.home).map_err(|_| Error::Policy)?,
        c.personal_instructions_approved,
    )
}

pub(crate) fn reported(c: &Config, path: &Path) -> bool {
    if let Some(home) = &c.codex_home {
        // Codex resolves overrides in the user's approved native profile.
        // The editor still has its own stricter, single-document contract.
        let preferred = home.join(OVERRIDE);
        let selected = if preferred.try_exists().unwrap_or(false) {
            preferred
        } else {
            home.join(NAME)
        };
        return c.personal_instructions_approved
            && path.as_os_str() == selected.as_os_str()
            && selected.is_file();
    }
    let home = &c.home;
    c.personal_instructions_approved
        && path.as_os_str() == home.join(NAME).as_os_str()
        && matches!(
            directory(home).and_then(|dir| load(&dir, true)),
            Ok(Some(_))
        )
}

pub(crate) struct Document {
    path: PathBuf,
    dir: File,
    lock_owner: std::sync::OnceLock<u32>,
    old: Option<Entry>,
    pub(crate) revision: String,
    pub(crate) editable: bool,
}

// Keep exclusion through the entire write and approval transaction. Closing
// alone can leave a concurrent fork holding the lock until its exec.
impl Drop for Document {
    fn drop(&mut self) {
        if self.lock_owner.get() == Some(&std::process::id()) {
            let _ = self.dir.unlock();
        }
    }
}

impl Document {
    pub(crate) fn read(path: &Path, binding: &[u8]) -> Result<Self> {
        let dir = directory(path)?;
        let parent = dir.metadata()?;
        let old = load(&dir, true)?;
        let mut digest = Sha256::new();
        digest.update(binding);
        digest.update(path.as_os_str().as_encoded_bytes());
        digest.update(parent.dev().to_le_bytes());
        digest.update(parent.ino().to_le_bytes());
        if let Some(e) = &old {
            digest.update(e.meta.dev().to_le_bytes());
            digest.update(e.meta.ino().to_le_bytes());
            digest.update(e.meta.ctime().to_le_bytes());
            digest.update(e.meta.ctime_nsec().to_le_bytes());
            digest.update(e.text.as_bytes());
        }
        let editable = parent.mode() & 0o300 == 0o300
            && old.as_ref().is_none_or(|e| e.meta.mode() & 0o200 != 0);
        Ok(Self {
            path: path.into(),
            dir,
            lock_owner: Default::default(),
            old,
            revision: format!("{:x}", digest.finalize()),
            editable,
        })
    }

    pub(crate) fn text(&self) -> Option<&str> {
        self.old.as_ref().map(|e| e.text.as_str())
    }

    fn still_selected(&self) -> Result<bool> {
        Ok(
            identity(&directory(&self.path)?.metadata()?) == identity(&self.dir.metadata()?)
                && matches!(
                    statat(&self.dir, OVERRIDE, AtFlags::SYMLINK_NOFOLLOW),
                    Err(Errno::NOENT)
                ),
        )
    }
    pub(crate) fn save(&self, text: &str, current: impl Fn() -> bool) -> Result<()> {
        if !self.editable || !valid(text) {
            return Err(Issue::Unsafe);
        }
        let dir = &self.dir;
        dir.try_lock().map_err(|_| Issue::Busy)?;
        self.lock_owner.get_or_init(std::process::id);
        let same = match (&self.old, load(dir, true)?) {
            (None, None) => true,
            (Some(old), Some(now)) => old.same(&now) && changed(&old.meta) == changed(&now.meta),
            _ => false,
        };
        if !same || !current() || !self.still_selected()? {
            return Err(Issue::Conflict);
        }
        if self.text() == Some(text) {
            return Ok(());
        }

        let mut nonce = [0; 16];
        File::open("/dev/urandom")?.read_exact(&mut nonce)?;
        let stage = format!(".multplx-personal-{:032x}", u128::from_ne_bytes(nonce));
        let mut file = File::from(openat(
            dir,
            stage.as_str(),
            FLAGS | OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY,
            Mode::RUSR | Mode::WUSR,
        )?);
        let staged = (|| {
            file.write_all(text.as_bytes())?;
            if let Some(old) = &self.old {
                if file.metadata()?.gid() != old.meta.gid() {
                    return Err(Issue::Unsafe);
                }
                file.set_permissions(std::fs::Permissions::from_mode(old.meta.mode() & 0o777))?;
            }
            file.sync_all()?;
            let expected = identity(&file.metadata()?);
            let staged = entry(dir, &stage, true)?.ok_or(Issue::Conflict)?;
            if identity(&staged.meta) != expected
                || staged.text != text
                || !current()
                || !self.still_selected()?
            {
                return Err(Issue::Conflict);
            }
            let flags = if self.old.is_some() {
                RenameFlags::EXCHANGE
            } else {
                RenameFlags::NOREPLACE
            };
            renameat_with(dir, stage.as_str(), dir, NAME, flags).map_err(|_| Issue::Conflict)?;
            Ok(staged)
        })();
        let staged = match staged {
            Ok(value) => value,
            Err(e) => {
                if let Ok(Some(entry)) = entry(dir, &stage, true)
                    && identity(&entry.meta) == identity(&file.metadata()?)
                {
                    let _ = unlinkat(dir, stage.as_str(), AtFlags::empty());
                }
                return Err(e);
            }
        };
        // Never unlink an unexpected displaced file. If a noncooperating
        // editor won the last race, put its file back while ours is current.
        if !matches!(entry(dir,NAME,true), Ok(Some(now)) if staged.same(&now))
            || !self.still_selected().unwrap_or(false)
        {
            return Err(Issue::Unconfirmed);
        }
        if let Some(old) = &self.old {
            if !matches!(entry(dir,&stage,true), Ok(Some(now)) if old.same(&now)) {
                renameat_with(dir, stage.as_str(), dir, NAME, RenameFlags::EXCHANGE)
                    .map_err(|_| Issue::Unconfirmed)?;
                if !matches!(entry(dir,&stage,true), Ok(Some(now)) if staged.same(&now)) {
                    return Err(Issue::Unconfirmed);
                }
                unlinkat(dir, stage.as_str(), AtFlags::empty()).map_err(|_| Issue::Unconfirmed)?;
                return Err(Issue::Conflict);
            }
            unlinkat(dir, stage.as_str(), AtFlags::empty()).map_err(|_| Issue::Unconfirmed)?;
        }
        dir.sync_all().map_err(|_| Issue::Unconfirmed)?;
        Ok(())
    }
}
