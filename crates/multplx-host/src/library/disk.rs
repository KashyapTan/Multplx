//! The main settings handler serializes writes. Readers see one complete
//! snapshot, opened relative to a pinned, private directory descriptor.
use super::*;
use crate::store::{StoreError, private_directory_handle};
use rustix::fs::{AtFlags, Mode, OFlags, openat, renameat, unlinkat};
use rustix::io::Errno;
use std::{
    fs::File,
    io::{Read, Write},
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicBool, Ordering},
    },
};

// The writer invalidates outstanding asynchronous widget approvals as
// soon as a catalog replacement succeeds. No reader must reopen the file
// to do its final delivery check on the host's event loop.
static WATCHES: Mutex<BTreeMap<PathBuf, Weak<AtomicBool>>> = Mutex::new(BTreeMap::new());

pub(crate) fn watch_catalog(root: &Path) -> Arc<AtomicBool> {
    let mut watches = WATCHES.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(flag) = watches.get(root).and_then(Weak::upgrade) {
        return flag;
    }
    watches.retain(|_, flag| flag.strong_count() != 0);
    let flag = Arc::new(AtomicBool::new(true));
    watches.insert(root.to_owned(), Arc::downgrade(&flag));
    flag
}

const FILE: &str = "tools-v1.json";
const MAX_BYTES: usize = 16 * 1024 * 1024;
const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK);

pub(super) fn nonce() -> LibraryResult<String> {
    let mut bytes = [0; 32];
    File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|_| UNSAFE)?;
    digest(&bytes)
}

fn read(dir: &File) -> LibraryResult<Option<Catalog>> {
    let file = match openat(dir, FILE, FLAGS | OFlags::RDONLY, Mode::empty()) {
        Ok(fd) => File::from(fd),
        Err(Errno::NOENT) => return Ok(None),
        Err(_) => return Err(UNSAFE.into()),
    };
    let meta = file.metadata().map_err(|_| UNSAFE)?;
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.uid() != rustix::process::geteuid().as_raw()
        || meta.mode() & 0o7777 != 0o600
        || meta.len() > MAX_BYTES as u64
    {
        return Err(UNSAFE.into());
    }
    let mut bytes = Vec::new();
    file.take((MAX_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| UNSAFE)?;
    if bytes.len() as u64 != meta.len() {
        return Err(UNSAFE.into());
    }
    serde_json::from_slice(&bytes)
        .map(Some)
        .map_err(|_| UNSAFE.into())
}

pub(super) fn load(root: &Path) -> LibraryResult<Catalog> {
    let meta = private_directory_handle(root, false)
        .and_then(|dir| Ok(dir.metadata()?))
        .map_err(|_| UNSAFE)?;
    let workspace = digest(&("tools-v1", root, meta.dev(), meta.ino()))?;
    let existing = match private_directory_handle(&root.join("artifacts/settings"), false) {
        Ok(dir) => read(&dir)?,
        Err(StoreError::Io(e)) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(_) => return Err(UNSAFE.into()),
    };
    if let Some(catalog) = existing {
        if workspace != catalog.workspace || catalog.saved.len() > LIMIT {
            return Err(UNSAFE.into());
        }
        for (id, record) in &catalog.saved {
            if catalog.id(&record.copy, record.project.as_ref())? != *id
                || record.revision != record.digest(id)?
            {
                return Err(UNSAFE.into());
            }
        }
        return Ok(catalog);
    }
    Ok(Catalog {
        workspace,
        saved: BTreeMap::new(),
    })
}

pub(super) fn save(root: &Path, catalog: &Catalog) -> LibraryResult<()> {
    if catalog.saved.len() > LIMIT {
        return Err("Keep up to 128 tools in this workspace.".into());
    }
    let bytes = serde_json::to_vec(catalog).map_err(|_| UNSAFE)?;
    if bytes.len() > MAX_BYTES {
        return Err("Keep the combined tool library under 16 MiB.".into());
    }
    let dir =
        private_directory_handle(&root.join("artifacts/settings"), true).map_err(|_| UNSAFE)?;
    let stage = format!(".tools-{}", nonce()?);
    let mut out = File::from(
        openat(
            &dir,
            stage.as_str(),
            FLAGS | OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY,
            Mode::RUSR | Mode::WUSR,
        )
        .map_err(|_| UNSAFE)?,
    );
    if out.write_all(&bytes).and_then(|_| out.sync_all()).is_err()
        || renameat(&dir, stage.as_str(), &dir, FILE).is_err()
    {
        let _ = unlinkat(&dir, stage.as_str(), AtFlags::empty());
        return Err(UNSAFE.into());
    }
    if let Some(flag) = WATCHES
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(root)
        .and_then(|flag| flag.upgrade())
    {
        flag.store(false, Ordering::Release);
    }
    dir.sync_all()
        .map_err(|_| "Refresh the tool library to check the last change.".into())
}
