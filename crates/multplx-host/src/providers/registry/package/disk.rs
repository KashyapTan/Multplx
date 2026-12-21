//! One replaceable private pointer, no execution via a symlink. A release
//! that loses the publication race is inert. Never delete old releases or
//! credentials to recover a malformed or interrupted selection.
mod linked;
use super::{Error, LIMIT, Layout, Package, Staged, private_directory, runtime};
use rustix::fs::{Mode, OFlags, open};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::{self, File, Metadata};
use std::io::{self, Read};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

pub(in crate::providers::registry) fn private(path: &Path) -> Result<Metadata, Error> {
    let metadata = path.symlink_metadata().map_err(io_error)?;
    ensure(
        metadata.is_dir()
            && metadata.uid() == rustix::process::geteuid().as_raw()
            && metadata.mode() & 0o7777 == 0o700
            && path.canonicalize().map_err(io_error)? == path,
    )?;
    Ok(metadata)
}

pub(super) fn ensure(condition: bool) -> Result<(), Error> {
    condition.then_some(()).ok_or(Error::InvalidConfig)
}

pub(super) fn io_error<T>(_: T) -> Error {
    Error::InvalidConfig
}

pub(super) fn checked_file(path: &Path) -> Result<File, Error> {
    ensure(
        path.canonicalize().map_err(io_error)? == path
            && path.symlink_metadata().map_err(io_error)?.is_file(),
    )?;
    let file = File::from(
        open(
            path,
            OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
            Mode::empty(),
        )
        .map_err(io_error)?,
    );
    ensure(file.metadata().map_err(io_error)?.is_file())?;
    Ok(file)
}

pub(super) fn digest(file: &mut File) -> Result<String, Error> {
    let mut sha = Sha256::new();
    ensure(io::copy(&mut file.take(LIMIT + 1), &mut sha).map_err(io_error)? <= LIMIT)?;
    Ok(format!("{:x}", sha.finalize()))
}

fn inode(meta: &Metadata) -> [u64; 2] {
    [meta.dev(), meta.ino()]
}

fn stamp(meta: &Metadata) -> [u64; 7] {
    [
        meta.dev(),
        meta.ino(),
        meta.len(),
        meta.ctime() as u64,
        meta.ctime_nsec() as u64,
        meta.mtime() as u64,
        meta.mtime_nsec() as u64,
    ]
}

fn verify_layout(
    root: &Path,
    dir: &Path,
    allowed: &HashSet<&Path>,
    cursor: bool,
) -> Result<(), Error> {
    for entry in fs::read_dir(dir).map_err(io_error)? {
        let entry = entry.map_err(io_error)?;
        let path = entry.path();
        let relative = path.strip_prefix(root).map_err(io_error)?;
        if cursor && relative == Path::new(runtime::DIRECTORY) {
            runtime::check(&path)?;
            continue;
        }
        let ty = entry.file_type().map_err(io_error)?;
        ensure(allowed.contains(relative))?;
        if ty.is_dir() {
            let meta = path.symlink_metadata().map_err(io_error)?;
            ensure(meta.mode() & 0o7022 == 0 && meta.uid() == rustix::process::geteuid().as_raw())?;
            verify_layout(root, &path, allowed, cursor)?;
        } else {
            ensure(ty.is_file())?;
        }
    }
    Ok(())
}

pub(super) fn scan(dir: &Path, release: &Package, hash: bool) -> Result<[u8; 32], Error> {
    let mut snapshot = Sha256::new();
    let mut tree = Sha256::new();
    let mut left = release.package_limit();
    for component in inode(&private(dir)?) {
        snapshot.update(component.to_le_bytes());
    }
    // Hundreds of files in Cursor. Index the exact allowed files and
    // their parent directories once instead of a linear scan per entry.
    let allowed = release
        .files()
        .lines()
        .flat_map(|name| Path::new(name).ancestors())
        .collect();
    let cursor = release.layout == Layout::Cursor;
    #[cfg(all(feature = "host-fixtures", debug_assertions))]
    let cursor = cursor || release.layout == Layout::CursorPeer;
    verify_layout(dir, dir, &allowed, cursor)?;
    for name in release.files().lines() {
        let path = dir.join(name);
        let meta = path.symlink_metadata().map_err(io_error)?;
        ensure(
            meta.uid() == rustix::process::geteuid().as_raw()
                && meta.nlink() == 1
                && meta.is_file()
                && meta.mode() & 0o7277 == 0
                && meta.len() <= left,
        )?;
        #[cfg(all(feature = "host-fixtures", debug_assertions))]
        if release.layout == super::Layout::CursorPeer && name == "index.js" {
            ensure(meta.len() == 0)?;
        }
        if release.executable(name) {
            ensure(meta.mode() & 0o100 != 0)?;
        }
        left -= meta.len();
        let before = stamp(&meta);
        if hash {
            let mut file = checked_file(&path)?;
            let sha = digest(&mut file)?;
            ensure(stamp(&file.metadata().map_err(io_error)?) == before)?;
            if name == release.entry() {
                ensure(sha == release.sha256)?;
            }
            tree.update(format!("{name} {sha}\n"));
        }
        for component in before {
            snapshot.update(component.to_le_bytes());
        }
    }
    if hash && !release.tree.is_empty() {
        ensure(format!("{:x}", tree.finalize()) == release.tree)?;
    }
    Ok(snapshot.finalize().into())
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Selection {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    link: Option<linked::Link>,
    directory: String,
    sha256: String,
    version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tree: Option<String>,
    profile: [u64; 2],
    package: [u64; 2],
}

#[derive(Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Pointer {
    current: Selection,
    previous: Option<Selection>,
}

impl Pointer {
    fn read(base: &Path) -> Result<Self, Error> {
        let file = checked_file(&base.join("current.json"))?;
        let meta = file.metadata().map_err(io_error)?;
        ensure(
            meta.nlink() == 1
                && meta.uid() == rustix::process::geteuid().as_raw()
                && meta.mode() & 0o7777 == 0o600
                && meta.len() <= 20480,
        )?;
        serde_json::from_reader(file.take(20481)).map_err(io_error)
    }

    fn publish(&self, base: &Path) -> Result<(), Error> {
        let mut next = tempfile::NamedTempFile::new_in(base).map_err(io_error)?;
        serde_json::to_writer(&mut next, self).map_err(io_error)?;
        next.as_file().sync_all().map_err(io_error)?;
        let directory = File::open(base).map_err(io_error)?;
        directory.sync_all().map_err(io_error)?;
        next.persist(base.join("current.json")).map_err(io_error)?;
        directory.sync_all().map_err(|_| Error::Uncertain)
    }
}

#[derive(Clone, PartialEq)]
pub(in crate::providers::registry) struct Installed {
    base: PathBuf,
    pointer: Pointer,
    pub release: std::sync::Arc<Package>,
    stamp: [u8; 32],
}

impl Installed {
    pub fn profile(&self) -> PathBuf {
        self.base.join(if self.direct() {
            "cli-process"
        } else {
            "profile"
        })
    }
    fn dir(&self) -> PathBuf {
        self.base.join(&self.pointer.current.directory)
    }
    pub fn executable(&self) -> PathBuf {
        self.pointer.current.link.as_ref().map_or_else(
            || self.dir().join(self.release.entry()),
            |link| link.executable(&self.release),
        )
    }

    fn validate(&self) -> Result<(), Error> {
        private(&self.base)?;
        if let Some(link) = &self.pointer.current.link {
            return link.check(&self.release, self.stamp);
        }
        ensure(inode(&private(&self.profile())?) == self.pointer.current.profile)?;
        ensure(inode(&private(&self.dir())?) == self.pointer.current.package)
    }

    pub fn check(&self) -> Result<(), Error> {
        self.validate()?;
        ensure(
            Pointer::read(&self.base)? == self.pointer
                && (self.direct() || scan(&self.dir(), &self.release, false)? == self.stamp),
        )
    }

    fn verify(base: &Path, id: &str, pointer: Pointer) -> Result<Self, Error> {
        if pointer.current.link.is_some() {
            return Self::inspect(base, id, pointer);
        }
        let selection = &pointer.current;
        ensure(
            selection.directory.starts_with("release-")
                && selection
                    .directory
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-'),
        )?;
        let dir = base.join(&selection.directory);
        ensure(inode(&private(&dir)?) == selection.package)?;
        let release = std::sync::Arc::new(Package::restore(
            id,
            &selection.version,
            &selection.sha256,
            selection.tree.as_deref(),
            &dir,
        )?);
        let mut installed = Self {
            base: base.into(),
            pointer,
            release,
            stamp: [0; 32],
        };
        installed.validate()?;
        installed.stamp = scan(&installed.dir(), &installed.release, true)?;
        if installed.release.external {
            installed.release.verify_signature(&installed.dir())?;
            ensure(scan(&installed.dir(), &installed.release, false)? == installed.stamp)?;
        }
        Ok(installed)
    }

    pub fn load(base: &Path, id: &str) -> Result<Option<Self>, Error> {
        let providers = base.parent().ok_or(Error::InvalidConfig)?;
        for path in [
            providers.parent().ok_or(Error::InvalidConfig)?,
            providers,
            base,
        ] {
            match path.symlink_metadata() {
                Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
                _ => {
                    private(path)?;
                }
            }
        }
        if let Err(e) = base.join("current.json").symlink_metadata()
            && e.kind() == io::ErrorKind::NotFound
        {
            return Ok(None);
        }
        Self::verify(base, id, Pointer::read(base)?).map(Some)
    }

    pub fn previous(&self, id: &str) -> Result<Self, Error> {
        let previous = self.pointer.previous.clone().ok_or(Error::Stale)?;
        Self::verify(
            &self.base,
            id,
            Pointer {
                current: previous,
                previous: Some(self.pointer.current.clone()),
            },
        )
    }

    pub fn restore(&self, previous: &Self) -> Result<(), Error> {
        self.check()?;
        previous.validate()?;
        if !previous.direct() {
            ensure(scan(&previous.dir(), &previous.release, false)? == previous.stamp)?;
        }
        previous.pointer.publish(&self.base)
    }
}

impl Staged {
    pub fn publish(self, base: &Path, previous: Option<&Installed>) -> Result<Installed, Error> {
        let profile = base.join("profile");
        private_directory(&profile).map_err(io_error)?;
        let directory = self
            .stage
            .path()
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(Error::InvalidConfig)?
            .into();
        let pointer = Pointer {
            current: Selection {
                link: None,
                directory,
                profile: inode(&private(&profile)?),
                package: inode(&private(self.stage.path())?),
                sha256: self.release.sha256.clone(),
                tree: self.release.external.then(|| self.release.tree.clone()),
                version: self.release.version.clone(),
            },
            previous: previous.map(|p| p.pointer.current.clone()),
        };
        let installed = Installed {
            base: base.into(),
            pointer,
            stamp: self.stamp,
            release: self.release,
        };
        installed.validate()?;
        ensure(scan(&installed.dir(), &installed.release, false)? == self.stamp)?;
        File::open(self.stage.path())
            .and_then(|f| f.sync_all())
            .map_err(io_error)?;
        // Ownership transfers before rename. Even if the last fsync fails,
        // the selector can never point at an auto-deleted temporary directory.
        let _ = self.stage.keep();
        installed.pointer.publish(base)?;
        Ok(installed)
    }
}
