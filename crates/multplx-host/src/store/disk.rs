//! All storage operations are relative to a pinned directory descriptor.
//! The root directory and each home writer file have lifetime OS locks.
//! These are nonblocking and close on exec. Never unlink a published lock.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{File, Metadata, TryLockError};
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};

use rustix::fs::{AtFlags, Dir, Mode, OFlags, mkdirat, openat, renameat, unlinkat};
use rustix::io::Errno;
use rustix::process::geteuid;
use serde::{Deserialize, Serialize};

use super::{Domain, Image, Result, StoreError, digest};

const CURRENT: &str = "host.state";
const STAGE: &str = ".host.next";
const ARTIFACTS: &str = "artifacts";
const MAX_IMAGE: usize = 64 * 1024 * 1024;
const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK);
const DIRECTORY: OFlags = FLAGS.union(OFlags::DIRECTORY).union(OFlags::RDONLY);

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Root {
    path: PathBuf,
    inode: u64,
}

fn private(meta: &Metadata, mode: u32) -> Result<()> {
    if meta.uid() != geteuid().as_raw() || meta.mode() & 0o7777 != mode {
        return Err(StoreError::Unsafe);
    }
    Ok(())
}

fn directory_at(dir: &File, name: &std::ffi::OsStr) -> rustix::io::Result<File> {
    openat(dir, name, DIRECTORY, Mode::empty()).map(File::from)
}

pub(super) fn directory(path: &Path, create: bool) -> Result<File> {
    if !path.is_absolute()
        || path.file_name().is_none()
        || path.components().any(|c| c == Component::ParentDir)
    {
        return Err(StoreError::Unsafe);
    }
    let mut dir = File::open("/")?;
    for (index, component) in path.components().skip(1).enumerate() {
        let name = component.as_os_str();
        // The only symlink aliases we support are macOS's fixed /var and
        // /tmp. Walk /private/{var,tmp} directly; never follow a symlink.
        if cfg!(target_os = "macos") && index == 0 && (name == "var" || name == "tmp") {
            dir = directory_at(&dir, "private".as_ref())?;
        }
        dir = match directory_at(&dir, name) {
            Err(Errno::NOENT) if create => {
                match mkdirat(&dir, name, Mode::RWXU) {
                    Ok(()) => dir.sync_all()?,
                    Err(Errno::EXIST) => (),
                    Err(error) => return Err(error.into()),
                }
                directory_at(&dir, name)?
            }
            result => result?,
        };
    }
    private(&dir.metadata()?, 0o700)?;
    Ok(dir)
}

fn lock(file: &File) -> Result<()> {
    file.try_lock().map_err(|error| match error {
        TryLockError::WouldBlock => StoreError::Busy,
        TryLockError::Error(error) => error.into(),
    })
}

fn regular(dir: &File, name: &str, create: bool) -> Result<File> {
    let flags = if create {
        FLAGS | OFlags::CREATE | OFlags::EXCL | OFlags::RDWR
    } else {
        FLAGS | OFlags::RDONLY
    };
    let file = File::from(openat(dir, name, flags, Mode::RUSR | Mode::WUSR)?);
    let meta = file.metadata()?;
    if !meta.is_file() || meta.nlink() != 1 {
        return Err(StoreError::Unsafe);
    }
    private(&meta, 0o600)?;
    Ok(file)
}

fn writer(dir: &File, name: &str, create: bool) -> Result<File> {
    let file = regular(dir, name, create)?;
    if file.metadata()?.len() != 0 {
        return Err(StoreError::Corrupt);
    }
    lock(&file)?;
    Ok(file)
}

fn writer_names<S>(image: &Image<S>) -> BTreeSet<String> {
    image
        .homes
        .keys()
        .map(|id| format!(".writer-{}", digest(id.as_bytes())))
        .collect()
}

fn same(a: &Metadata, b: &Metadata) -> bool {
    (a.dev(), a.ino()) == (b.dev(), b.ino())
}

fn entries(dir: &File) -> Result<BTreeSet<String>> {
    let mut names = BTreeSet::new();
    for row in Dir::read_from(dir)? {
        let row = row?;
        let name = row.file_name().to_str().map_err(|_| StoreError::Unsafe)?;
        match name {
            "." | ".." => (),
            ARTIFACTS => {
                let file = directory_at(dir, ARTIFACTS.as_ref())?;
                private(&file.metadata()?, 0o700)?;
                names.insert(name.to_owned());
            }
            _ => {
                names.insert(name.to_owned());
            }
        }
    }
    // Provider configuration and retained files from an unidentifiable
    // installation must never become inputs to a newly initialized root.
    if names.remove(ARTIFACTS) && !names.contains(CURRENT) {
        return Err(StoreError::Corrupt);
    }
    Ok(names)
}

fn read_image<S: Domain>(dir: &File, name: &str, root: &Root) -> Result<(Metadata, Image<S>)> {
    let file = regular(dir, name, false)?;
    let meta = file.metadata()?;
    if meta.len() > MAX_IMAGE as u64 {
        return Err(StoreError::Limit);
    }
    let mut data = Vec::new();
    file.take(MAX_IMAGE as u64 + 1).read_to_end(&mut data)?;
    let Some((hash, payload)) = data.split_at_checked(64) else {
        return Err(StoreError::Corrupt);
    };
    if data.len() as u64 != meta.len() || digest(payload).as_bytes() != hash {
        return Err(StoreError::Corrupt);
    }
    let image: Image<S> = serde_json::from_slice(payload).map_err(|_| StoreError::Corrupt)?;
    image.validate(root)?;
    Ok((meta, image))
}

pub(super) struct Disk {
    pub(super) root: Root,
    dir: File,
    writers: BTreeMap<String, File>,
    current: Option<Metadata>,
    pid: u32,
    fenced: bool,
    #[cfg(test)]
    pub(super) boundary: fn(&str) -> Result<()>,
}

impl Drop for Disk {
    fn drop(&mut self) {
        if self.pid == std::process::id() {
            // CLOEXEC takes effect at exec, not at fork. A concurrently
            // spawning child may still hold duplicate open descriptions
            // after our close. Explicitly unlock, releasing the root last.
            for writer in self.writers.values() {
                let _ = writer.unlock();
            }
            let _ = self.dir.unlock();
        }
    }
}

impl Disk {
    #[cfg(test)]
    pub(super) fn duplicate_descriptors(&self) -> Vec<File> {
        std::iter::once(&self.dir)
            .chain(self.writers.values())
            .map(|file| file.try_clone().unwrap())
            .collect()
    }

    pub(super) fn open<S: Domain>(path: &Path) -> Result<(Self, Option<Image<S>>)> {
        let dir = directory(path, true)?;
        lock(&dir)?;
        let root = Root {
            path: path.canonicalize()?,
            inode: dir.metadata()?.ino(),
        };
        let mut files = entries(&dir)?;
        let mut writers = BTreeMap::new();
        let (current, previous) = if files.remove(CURRENT) {
            let (meta, image) = read_image::<S>(&dir, CURRENT, &root)?;
            for name in writer_names(&image) {
                if !files.remove(&name) {
                    return Err(StoreError::Corrupt);
                }
                writers.insert(name.clone(), writer(&dir, &name, false)?);
            }
            (Some(meta), Some(image))
        } else {
            (None, None)
        };

        // No records are adopted from a stage. New zero-byte lock files can
        // be left by an interrupted first enrollment. Remove only those
        // specifically identified by an intact, uncommitted transaction.
        if files.remove(STAGE) {
            let stage = regular(&dir, STAGE, false)?;
            if previous.is_none() || !files.is_empty() {
                let (_, pending) = read_image::<S>(&dir, STAGE, &root)?;
                let follows = match &previous {
                    None => pending.cursor == 0 && pending.lease.epoch == 1,
                    Some(old) => {
                        pending.lease == old.lease
                            && old.cursor.checked_add(1) == Some(pending.cursor)
                    }
                };
                if !follows || !files.is_subset(&writer_names(&pending)) {
                    return Err(StoreError::Corrupt);
                }
                for name in &files {
                    let _held = writer(&dir, name, false)?;
                    unlinkat(&dir, name.as_str(), AtFlags::empty())?;
                }
                files.clear();
                dir.sync_all()?;
            }
            if !same(
                &stage.metadata()?,
                &regular(&dir, STAGE, false)?.metadata()?,
            ) {
                return Err(StoreError::Fenced);
            }
            unlinkat(&dir, STAGE, AtFlags::empty())?;
            dir.sync_all()?;
        }
        if !files.is_empty() {
            return Err(StoreError::Unsafe);
        }
        let disk = Self {
            root,
            dir,
            writers,
            current,
            fenced: false,
            pid: std::process::id(),
            #[cfg(test)]
            boundary: |_| Ok(()),
        };
        disk.verify()?;
        Ok((disk, previous))
    }

    fn check(&self, stage: Option<&File>) -> Result<()> {
        let dir = directory(&self.root.path, false)?;
        if !same(&self.dir.metadata()?, &dir.metadata()?) {
            return Err(StoreError::Fenced);
        }
        let mut files = entries(&self.dir)?;
        for (name, held) in &self.writers {
            let file = regular(&self.dir, name, false)?;
            let meta = file.metadata()?;
            if !files.remove(name) || meta.len() != 0 || !same(&meta, &held.metadata()?) {
                return Err(StoreError::Fenced);
            }
        }
        if let Some(old) = &self.current {
            let meta = regular(&self.dir, CURRENT, false)?.metadata()?;
            if !files.remove(CURRENT)
                || !same(old, &meta)
                || old.len() != meta.len()
                || old.ctime() != meta.ctime()
                || old.ctime_nsec() != meta.ctime_nsec()
            {
                return Err(StoreError::Fenced);
            }
        }
        if let Some(stage) = stage
            && (!files.remove(STAGE)
                || !same(
                    &stage.metadata()?,
                    &regular(&self.dir, STAGE, false)?.metadata()?,
                ))
        {
            return Err(StoreError::Fenced);
        }
        if !files.is_empty() {
            return Err(StoreError::Unsafe);
        }
        Ok(())
    }

    pub(super) fn verify(&self) -> Result<()> {
        if self.fenced {
            return Err(StoreError::Fenced);
        }
        self.check(None)
    }

    pub(super) fn publish<S: Domain>(&mut self, image: &Image<S>) -> Result<()> {
        self.verify()?;
        let payload = serde_json::to_vec(image).map_err(|_| StoreError::Corrupt)?;
        if payload.len() > MAX_IMAGE - 64 {
            return Err(StoreError::Limit);
        }
        // Any I/O failure from here may have made part of the operation
        // visible. Never continue on an old in-memory image after failure.
        self.fenced = true;
        let mut stage = regular(&self.dir, STAGE, true)?;
        stage.write_all(digest(&payload).as_bytes())?;
        #[cfg(test)]
        (self.boundary)("header")?;
        stage.write_all(&payload)?;
        stage.sync_all()?;
        #[cfg(test)]
        (self.boundary)("flush")?;
        let names = writer_names(image);
        if names.len() > self.writers.len() {
            self.dir.sync_all()?;
            for name in names {
                if !self.writers.contains_key(&name) {
                    let file = writer(&self.dir, &name, true)?;
                    self.writers.insert(name, file);
                }
            }
            self.dir.sync_all()?;
        }
        self.check(Some(&stage))?;
        #[cfg(test)]
        (self.boundary)("locks")?;
        renameat(&self.dir, STAGE, &self.dir, CURRENT)?;
        #[cfg(test)]
        (self.boundary)("rename")?;
        self.dir.sync_all()?;
        self.current = Some(stage.metadata()?);
        #[cfg(test)]
        (self.boundary)("sync")?;
        self.check(None)?;
        self.fenced = false;
        Ok(())
    }
}
