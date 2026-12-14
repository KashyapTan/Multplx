//! Serialize Multplx writers and detect concurrent native edits. An atomic
//! swap keeps the displaced inode available for verification and rollback.
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};

use multplx_core::filesystem::read_bounded_regular;
use rustix::fs::{CWD, OFlags, RenameFlags, renameat_with};
use tempfile::NamedTempFile;

use super::Result;

const LIMIT: usize = 8 * 1024 * 1024;
const UNSAFE: &str = "MCP configuration is linked, oversized, unreadable or unsafe.";
const BUSY: &str = "Another MCP change is in progress. Refresh and try again.";
const FAILED: &str = "MCP settings could not be saved. Refresh and try again.";
const DRIFT: &str = "Provider settings changed concurrently. Refresh and review the configuration.";
const PARTIAL: &str =
    "A concurrent change prevented rollback. Review affected profiles before retrying.";

fn parent(path: &Path, create: bool) -> Result<&Path> {
    if !path.is_absolute() || path.components().any(|p| matches!(p, Component::ParentDir)) {
        return Err(UNSAFE);
    }
    let parent = path.parent().ok_or(UNSAFE)?;
    for dir in parent.ancestors().collect::<Vec<_>>().into_iter().rev() {
        // macOS exposes its standard temporary directory through /var.
        if cfg!(target_os = "macos") && matches!(dir.to_str(), Some("/tmp" | "/var" | "/etc")) {
            continue;
        }
        match fs::symlink_metadata(dir) {
            Ok(meta) if meta.is_dir() => (),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                if create {
                    fs::DirBuilder::new()
                        .mode(0o700)
                        .create(dir)
                        .map_err(|_| FAILED)?;
                }
            }
            _ => return Err(UNSAFE),
        }
    }
    Ok(parent)
}

pub(super) fn read(path: &Path) -> Result<Option<Vec<u8>>> {
    parent(path, false)?;
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_file() && meta.nlink() == 1 => read_bounded_regular(path, LIMIT)
            .map(Some)
            .map_err(|_| UNSAFE),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        _ => Err(UNSAFE),
    }
}

pub(super) struct WriterLock(File);

impl Drop for WriterLock {
    fn drop(&mut self) {
        // A concurrent fork can keep a copy of the open file description until exec.
        // Release the advisory lock when this transaction ends, even on error.
        let _ = self.0.unlock();
    }
}

pub(super) fn lock(receipt: &Path) -> Result<WriterLock> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .mode(0o600)
        .custom_flags((OFlags::NOFOLLOW | OFlags::NONBLOCK).bits() as i32)
        .open(parent(receipt, true)?.join(".mcp.lock"))
        .map_err(|_| UNSAFE)?;
    if !file.metadata().is_ok_and(|m| m.is_file() && m.nlink() == 1) {
        return Err(UNSAFE);
    }
    file.try_lock().map_err(|_| BUSY)?;
    Ok(WriterLock(file))
}

pub(super) struct Change {
    pub path: PathBuf,
    pub before: Option<Vec<u8>>,
    pub after: Vec<u8>,
}

struct Prepared {
    change: Change,
    temp: NamedTempFile,
}

impl Prepared {
    fn stage(change: Change) -> Result<Self> {
        if change.after.len() > LIMIT {
            return Err(UNSAFE);
        }
        let mut temp = tempfile::Builder::new()
            .prefix(".mx-mcp-")
            .tempfile_in(parent(&change.path, true)?)
            .map_err(|_| FAILED)?;
        temp.write_all(&change.after)
            .and_then(|_| temp.as_file().sync_all())
            .map_err(|_| FAILED)?;
        Ok(Self { change, temp })
    }

    fn swap(&self, rollback: bool) -> Result<()> {
        let path = self.change.path.as_path();
        let tmp = self.temp.path();
        let (from, to) = if rollback { (path, tmp) } else { (tmp, path) };
        let flags = if self.change.before.is_some() {
            RenameFlags::EXCHANGE
        } else {
            RenameFlags::NOREPLACE
        };
        renameat_with(CWD, from, CWD, to, flags).map_err(|_| DRIFT)
    }

    fn publish(&self) -> Result<()> {
        if read(&self.change.path)? != self.change.before {
            return Err(DRIFT);
        }
        self.swap(false)?;
        if read(self.temp.path()).is_ok_and(|old| old == self.change.before) {
            return Ok(());
        }
        self.undo()?;
        Err(DRIFT)
    }

    fn undo(&self) -> Result<()> {
        if !read(&self.change.path).is_ok_and(|bytes| bytes.as_ref() == Some(&self.change.after)) {
            return Err(PARTIAL);
        }
        self.swap(true).map_err(|_| PARTIAL)
    }
}

pub(super) fn commit(changes: Vec<Change>) -> Result<()> {
    let staged = changes
        .into_iter()
        .map(Prepared::stage)
        .collect::<Result<Vec<_>>>()?;
    for (index, item) in staged.iter().enumerate() {
        if let Err(mut message) = item.publish() {
            for done in staged[..index].iter().rev() {
                if done.undo().is_err() {
                    message = PARTIAL;
                }
            }
            return Err(message);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writer_lifetime_is_independent_of_an_inherited_descriptor() {
        let home = tempfile::tempdir().unwrap();
        let receipt = home.path().canonicalize().unwrap().join("mcp.json");
        let owner = lock(&receipt).unwrap();
        // Model the shared file description held briefly by a process being spawned.
        let inherited = owner.0.try_clone().unwrap();
        assert!(matches!(lock(&receipt), Err(BUSY)));
        drop(owner);

        let next = lock(&receipt).unwrap();
        drop(inherited);
        assert!(matches!(lock(&receipt), Err(BUSY)));
        drop(next);
        assert!(lock(&receipt).is_ok());
    }
}
