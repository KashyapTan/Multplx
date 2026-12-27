//! Originals are content-addressed within a single private host root. The
//! digest is never a read capability. A verified transcript row supplies it
//! only after conversation and session authorization by the host.
use super::{ImagePayload, MAX_IMAGE_BYTES};
use crate::{
    attachments::{child_directory, private_file},
    protocol::{ChatImage, Reply, Target},
    store::private_directory_handle,
};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use rustix::fs::{AtFlags, Dir, Mode, OFlags, fstatvfs, openat, unlinkat};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{File, Metadata},
    io::{Read, Write},
    os::unix::fs::{FileExt, MetadataExt},
    path::Path,
};

pub(crate) const CHUNK: usize = 384 * 1024;
const MAX_ORIGINALS: usize = 4096;
const MAX_BYTES: u64 = 1024 * 1024 * 1024;
const RESERVE: u64 = 128 * 1024 * 1024;
const STORAGE: &str = "Could not save the image in private workspace storage.";
const MISSING: &str = "This image is unavailable or has changed.";
const FULL: &str = "There is not enough private storage for these images.";
const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK);
type Result<T> = std::result::Result<T, String>;

fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn lower_hex(text: &str, len: usize) -> bool {
    text.len() == len
        && text
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

pub(crate) fn valid_id(id: &str) -> bool {
    id.strip_prefix("img_")
        .is_some_and(|text| lower_hex(text, 32))
}

fn directory(root: &Path, create: bool) -> Result<File> {
    let dir = private_directory_handle(root, false).map_err(|_| STORAGE)?;
    let artifacts = child_directory(&dir, "artifacts", create).map_err(|_| STORAGE)?;
    child_directory(&artifacts, "chat-images", create).map_err(|_| STORAGE.into())
}

fn open(dir: &File, digest: &str) -> Result<File> {
    if !lower_hex(digest, 64) {
        return Err(MISSING.into());
    }
    openat(dir, digest, FLAGS | OFlags::RDONLY, Mode::empty())
        .map(File::from)
        .map_err(|_| MISSING.into())
}

fn checked(file: &File, size: u64) -> Result<Metadata> {
    let meta = private_file(file).map_err(|_| MISSING)?;
    if !(1..=MAX_IMAGE_BYTES as u64).contains(&size) || meta.len() != size {
        return Err(MISSING.into());
    }
    Ok(meta)
}

fn unchanged(file: &File, before: Metadata) -> Result<()> {
    let after = checked(file, before.len())?;
    if before.ctime() != after.ctime() || before.ctime_nsec() != after.ctime_nsec() {
        return Err(MISSING.into());
    }
    Ok(())
}

/// Block digests stay in the owner-only journal. Reading a thumbnail must
/// not repeatedly read and hash a 16 MiB original for each wire chunk.
#[derive(Clone, Serialize, Deserialize)]
struct Blob {
    size: u64,
    chunks: Vec<String>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(crate) struct Index(BTreeMap<String, Blob>);

impl ChatImage {
    pub(crate) fn bind(&mut self, target: &Target) {
        let key = crate::coordinator::key(
            "img",
            &[
                &target.home_id,
                &target.conversation_id,
                &target.task_id,
                &target.attempt_id,
                &target.generation.to_string(),
                &target.revision.to_string(),
                &target.execution_id,
                target.session_id.as_deref().unwrap_or_default(),
                target.turn_id.as_deref().unwrap_or_default(),
                &self.sha256,
            ],
        );
        self.id = format!("img_{}", &key[4..36]);
        self.saved = false;
    }
}

impl ImagePayload {
    pub(crate) fn describe(&self, target: &Target) -> ChatImage {
        let mut image = ChatImage {
            id: String::new(),
            mime: self.mime.into(),
            size: self.len() as u64,
            sha256: hash(&self.bytes.0),
            saved: false,
        };
        image.bind(target);
        image
    }
}

impl Index {
    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub(crate) fn includes(&self, image: &ChatImage) -> bool {
        self.0.contains_key(&image.sha256)
    }

    pub(crate) fn retain(&mut self, retained: &BTreeSet<&str>) -> bool {
        let before = self.0.len();
        self.0.retain(|key, _| retained.contains(key.as_str()));
        before != self.0.len()
    }

    pub(crate) fn verify(&self, root: &Path, image: &ChatImage) -> Result<()> {
        let blob = self.0.get(&image.sha256).ok_or(MISSING)?;
        if blob.size != image.size {
            return Err(MISSING.into());
        }
        let dir = directory(root, false)?;
        let mut file = open(&dir, &image.sha256)?;
        let before = checked(&file, blob.size)?;
        let mut hasher = Sha256::new();
        let mut block = [0_u8; 32 * 1024];
        let mut remaining = blob.size as usize;
        while remaining > 0 {
            let n = remaining.min(block.len());
            file.read_exact(&mut block[..n]).map_err(|_| MISSING)?;
            hasher.update(&block[..n]);
            remaining -= n;
        }
        if format!("{:x}", hasher.finalize()) != image.sha256 {
            return Err(MISSING.into());
        }
        unchanged(&file, before)
    }

    pub(crate) fn reader(&self, image: ChatImage, offset: u64) -> Result<Reader> {
        let blob = self.0.get(&image.sha256).ok_or(MISSING)?;
        if blob.size != image.size || offset >= image.size || !offset.is_multiple_of(CHUNK as u64) {
            return Err(MISSING.into());
        }
        let expected = blob
            .chunks
            .get((offset / CHUNK as u64) as usize)
            .ok_or(MISSING)?
            .clone();
        Ok(Reader {
            image,
            offset,
            expected,
        })
    }

    /// Reserve the entire batch before any write. A crash cannot publish a
    /// partial batch because the index and its transcript commit together.
    pub(crate) fn store(
        &mut self,
        root: &Path,
        pending: BTreeMap<String, ImagePayload>,
    ) -> Result<()> {
        if pending.is_empty() {
            return Ok(());
        }
        let additions = pending.iter().filter(|(key, _)| !self.0.contains_key(*key));
        let added = additions.clone().map(|(_, p)| p.len() as u64).sum::<u64>();
        let used = self
            .0
            .values()
            .fold(0_u64, |total, blob| total.saturating_add(blob.size));
        if used.saturating_add(added) > MAX_BYTES
            || self.0.len() + additions.count() > MAX_ORIGINALS
        {
            return Err(FULL.into());
        }
        let dir = directory(root, true)?;
        let free = fstatvfs(&dir).map_err(|_| STORAGE)?;
        if added > 0 && free.f_bavail.saturating_mul(free.f_frsize) < RESERVE + added {
            return Err(FULL.into());
        }
        let mut created = BTreeMap::new();
        let write = || -> Result<()> {
            for (digest, payload) in pending {
                if !lower_hex(&digest, 64) {
                    return Err(STORAGE.into());
                }
                if self.0.contains_key(&digest) {
                    continue;
                }
                let mut file = File::from(
                    openat(
                        &dir,
                        digest.as_str(),
                        FLAGS | OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL,
                        Mode::RUSR | Mode::WUSR,
                    )
                    .map_err(|_| STORAGE)?,
                );
                let bytes = &payload.bytes.0;
                created.insert(
                    digest,
                    Blob {
                        size: bytes.len() as u64,
                        chunks: bytes.chunks(CHUNK).map(hash).collect(),
                    },
                );
                private_file(&file).map_err(|_| STORAGE)?;
                file.write_all(bytes)
                    .and_then(|()| file.sync_all())
                    .map_err(|_| STORAGE)?;
                checked(&file, bytes.len() as u64)?;
            }
            dir.sync_all().map_err(|_| STORAGE.into())
        };
        if let Err(error) = write() {
            for name in created.keys() {
                let _ = unlinkat(&dir, name.as_str(), AtFlags::empty());
            }
            return Err(error);
        }
        self.0.append(&mut created);
        Ok(())
    }

    /// Sole writer, after the journal commits. Never adopt or follow a
    /// surviving orphan, including a file interrupted by a previous crash.
    pub(crate) fn collect(&self, root: &Path) -> Result<()> {
        let dir = directory(root, false)?;
        let mut orphaned = Vec::new();
        for (i, entry) in Dir::read_from(&dir).map_err(|_| STORAGE)?.enumerate() {
            if i > MAX_ORIGINALS * 2 {
                return Err(STORAGE.into());
            }
            let entry = entry.map_err(|_| STORAGE)?;
            let Ok(name) = entry.file_name().to_str() else {
                continue;
            };
            if lower_hex(name, 64) && !self.0.contains_key(name) {
                orphaned.push(name.to_owned());
            }
        }
        for name in orphaned {
            let file = open(&dir, &name)?;
            private_file(&file).map_err(|_| MISSING)?;
            unlinkat(&dir, name.as_str(), AtFlags::empty()).map_err(|_| STORAGE)?;
        }
        dir.sync_all().map_err(|_| STORAGE.into())
    }
}

/// Captured at admission. The inspection owner rechecks the exact target and
/// selected session before sending the result back to the requesting app.
pub(crate) struct Reader {
    image: ChatImage,
    offset: u64,
    expected: String,
}

impl Reader {
    pub(crate) fn read(self, root: &Path, id: String) -> Result<Reply> {
        let Self {
            image,
            offset,
            expected,
        } = self;
        let dir = directory(root, false)?;
        let file = open(&dir, &image.sha256)?;
        let before = checked(&file, image.size)?;
        let mut data = vec![0; (image.size - offset).min(CHUNK as u64) as usize];
        file.read_exact_at(&mut data, offset).map_err(|_| MISSING)?;
        unchanged(&file, before)?;
        if hash(&data) != expected {
            return Err(MISSING.into());
        }
        Ok(Reply::ChatImage {
            id,
            image_id: image.id,
            offset,
            data: STANDARD.encode(data),
            size: image.size,
            sha256: image.sha256,
        })
    }
}

#[test]
fn original_quota_is_checked_before_opening_or_writing_storage() {
    let temp = tempfile::tempdir().unwrap();
    let payload = ImagePayload::from_bytes(b"GIF89a-private".to_vec(), None).unwrap();
    let new_image = || BTreeMap::from([(hash(&payload.bytes.0), payload.clone())]);
    let mut index = Index::default();
    index.0.insert(
        "a".repeat(64),
        Blob {
            size: MAX_BYTES,
            chunks: vec![],
        },
    );
    assert_eq!(index.store(temp.path(), new_image()).unwrap_err(), FULL);
    index.0.clear();
    for i in 0..MAX_ORIGINALS {
        index.0.insert(
            format!("{i:064x}"),
            Blob {
                size: 1,
                chunks: vec![],
            },
        );
    }
    assert_eq!(index.store(temp.path(), new_image()).unwrap_err(), FULL);
    assert!(!temp.path().join("artifacts").exists());
}
