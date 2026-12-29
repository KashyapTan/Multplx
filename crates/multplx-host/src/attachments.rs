//! Private, recipient-bound attachments for native chat.

use std::collections::BTreeMap;
use std::fmt;
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::fs::MetadataExt;
use std::path::Path;

use rustix::fs::{AtFlags, Dir, Mode, OFlags, mkdirat, openat, unlinkat};
use rustix::process::geteuid;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::protocol::Target;
use crate::store::private_directory_handle;

/// Verified bytes for a single provider submission. No client path, no logs.
#[derive(Clone, PartialEq, Eq)]
pub struct Attachment {
    pub name: String,
    pub mime: String,
    pub bytes: Vec<u8>,
}

impl fmt::Debug for Attachment {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Attachment").finish_non_exhaustive()
    }
}

/// RFC 4648 standard alphabet, padded, no line wrapping.
pub fn base64(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut encoded = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let mut group = [0_u8; 4];
        group[1..=chunk.len()].copy_from_slice(chunk);
        let bits = u32::from_be_bytes(group);
        for i in 0..4 {
            encoded.push(if i <= chunk.len() {
                DIGITS[((bits >> (18 - 6 * i)) & 63) as usize] as char
            } else {
                '='
            });
        }
    }
    encoded
}

// Leave space in a 1 MiB frame for base64 expansion and the message.
const LIMIT: u64 = 512 * 1024;
const RETAINED_BYTES: u64 = 256 * 1024 * 1024;
const RETAINED_FILES: usize = 4096;
const INVALID: &str = "Attachment unavailable or changed. Attach the file again.";
const STORAGE: &str = "Could not access private attachment storage.";
const SIZE: &str = "Choose up to eight files totaling at most 512 KiB.";
const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK);
type Result<T> = std::result::Result<T, String>;

/// The host mutates a staged clone after verifying the entire current Target.
/// Store::accept publishes the index with its request receipt and queue state.
/// Neither provider callbacks nor tools may register a file.
#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Attachments {
    files: BTreeMap<String, Record>,
    receipts: BTreeMap<String, String>,
}

impl fmt::Debug for Attachments {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Attachments")
            .field("count", &self.files.len())
            .finish()
    }
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    recipient: String,
    staging: String,
    name: String,
    digest: String,
    size: u64,
    pinned: bool,
}

fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

// The host checks revision, execution, owner and turn on each mutation and
// dispatch. A pinned message may span restarts and an explicit follow-up.
fn recipient(target: &Target) -> Result<String> {
    target.validate()?;
    let scope = (
        &target.home_id,
        &target.conversation_id,
        &target.task_id,
        &target.attempt_id,
        target.generation,
    );
    Ok(hash(&serde_json::to_vec(&scope).map_err(|_| INVALID)?))
}

fn valid_id(id: &str) -> bool {
    id.strip_prefix("att_").is_some_and(|s| {
        s.len() == 32
            && s.bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    })
}

fn valid_uuid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => b == b'-',
            _ => b.is_ascii_hexdigit(),
        })
}

/// Staged composer registrations have a stable client UUID and slot. Older
/// registrations and already pinned references keep their original ownership.
pub(crate) fn registration_owner(request_id: &str) -> Option<&str> {
    let (id, index) = request_id
        .strip_prefix("chat-add-")
        .or_else(|| request_id.strip_prefix("chat-edit-"))?
        .rsplit_once('-')?;
    (valid_uuid(id) && matches!(index.as_bytes(), [b'0'..=b'7'])).then_some(id)
}

pub(crate) fn child_directory(parent: &File, name: &str, create: bool) -> Result<File> {
    if create {
        match mkdirat(parent, name, Mode::RWXU) {
            Ok(()) => parent.sync_all().map_err(|_| STORAGE)?,
            Err(rustix::io::Errno::EXIST) => (),
            Err(_) => return Err(STORAGE.into()),
        }
    }
    let file = File::from(
        openat(
            parent,
            name,
            FLAGS | OFlags::DIRECTORY | OFlags::RDONLY,
            Mode::empty(),
        )
        .map_err(|_| STORAGE)?,
    );
    let meta = file.metadata().map_err(|_| STORAGE)?;
    if meta.uid() != geteuid().as_raw() || meta.mode() & 0o7777 != 0o700 {
        return Err(STORAGE.into());
    }
    Ok(file)
}

fn directory(root: &Path) -> Result<File> {
    let dir = private_directory_handle(root, false).map_err(|_| STORAGE)?;
    let artifacts = child_directory(&dir, "artifacts", true)?;
    child_directory(&artifacts, "attachments", true)
}

pub(crate) fn private_file(file: &File) -> Result<std::fs::Metadata> {
    let meta = file.metadata().map_err(|_| INVALID)?;
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.uid() != geteuid().as_raw()
        || meta.mode() & 0o7777 != 0o600
    {
        return Err(INVALID.into());
    }
    Ok(meta)
}

fn read(dir: &File, name: &str) -> Result<Vec<u8>> {
    let file =
        File::from(openat(dir, name, FLAGS | OFlags::RDONLY, Mode::empty()).map_err(|_| INVALID)?);
    let before = private_file(&file)?;
    if before.len() > LIMIT {
        return Err(SIZE.into());
    }
    let mut bytes = Vec::with_capacity(before.len() as usize);
    (&file)
        .take(LIMIT + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| INVALID)?;
    let after = private_file(&file)?;
    if before.len() != bytes.len() as u64
        || after.len() != before.len()
        || before.ctime() != after.ctime()
        || before.ctime_nsec() != after.ctime_nsec()
    {
        return Err(INVALID.into());
    }
    Ok(bytes)
}

pub(crate) fn mime(data: &[u8]) -> &'static str {
    match data {
        [137, b'P', b'N', b'G', 13, 10, 26, 10, ..] => "image/png",
        [255, 216, 255, ..] => "image/jpeg",
        [b'G', b'I', b'F', b'8', b'7' | b'9', b'a', ..] => "image/gif",
        _ if data.starts_with(b"RIFF") && data.get(8..12) == Some(b"WEBP") => "image/webp",
        [b'%', b'P', b'D', b'F', b'-', ..] => "application/pdf",
        _ if !data.contains(&0) && std::str::from_utf8(data).is_ok() => "text/plain",
        _ => "application/octet-stream",
    }
}

// A single verified registration. Never carry the original name, private
// index, or unrelated attachment contents across the inspection boundary.
pub(crate) struct SentFile {
    id: String,
    digest: String,
    size: u64,
}

impl SentFile {
    pub(crate) fn read(
        self,
        root: &Path,
        id: String,
        message_id: String,
    ) -> Result<crate::protocol::Reply> {
        let home = private_directory_handle(root, false).map_err(|_| STORAGE)?;
        let artifacts = child_directory(&home, "artifacts", false)?;
        let dir = child_directory(&artifacts, "attachments", false)?;
        let bytes = verified_bytes(&dir, &self.id, self.size, &self.digest)?;
        let mime = mime(&bytes);
        let data = match mime {
            "text/plain" | "image/png" | "image/jpeg" | "image/gif" | "image/webp" => {
                base64(&bytes)
            }
            _ => String::new(),
        };
        Ok(crate::protocol::Reply::SentAttachment {
            id,
            message_id,
            attachment_id: self.id,
            mime: mime.into(),
            data,
        })
    }
}

fn verified_bytes(dir: &File, id: &str, size: u64, digest: &str) -> Result<Vec<u8>> {
    let bytes = read(dir, id)?;
    if bytes.len() as u64 != size || hash(&bytes) != digest {
        return Err(INVALID.into());
    }
    Ok(bytes)
}

impl Attachments {
    pub(crate) fn sent_file(&self, target: &Target, id: &str) -> Result<SentFile> {
        let record = self.record(&recipient(target)?, id)?;
        if !record.pinned || record.size > LIMIT {
            return Err(INVALID.into());
        }
        Ok(SentFile {
            id: id.into(),
            size: record.size,
            digest: record.digest.clone(),
        })
    }

    /// Keep unsent drafts and queued file references usable only in this
    /// same home's recovered conversation. Prior sent files stay historical.
    pub(crate) fn recover_pending(
        &mut self,
        old: &Target,
        new: &Target,
        pending: &[crate::protocol::QueueItem],
    ) -> Result<()> {
        if old.home_id != new.home_id
            || old.task_id != new.task_id
            || old.conversation_id != new.conversation_id
            || old.revision != new.revision
            || old.generation.checked_add(1) != Some(new.generation)
        {
            return Err("Attachment assignment changed.".into());
        }
        let prior = recipient(old)?;
        let next = recipient(new)?;
        let mut carry = std::collections::BTreeSet::new();
        for item in pending {
            self.validate(old, &item.attachments)?;
            carry.extend(item.attachments.iter().cloned());
        }
        for (id, file) in &mut self.files {
            if file.recipient == prior && (!file.pinned || carry.contains(id)) {
                file.recipient.clone_from(&next);
            }
        }
        Ok(())
    }

    pub(crate) fn has_drafts(&self, target: &Target) -> Result<bool> {
        let key = recipient(target)?;
        Ok(self
            .files
            .values()
            .any(|file| file.recipient == key && !file.pinned))
    }

    /// Retire only registrations belonging to a specific submission and
    /// recipient, preserving prior receipts and all handles pinned by history.
    /// This runs on the staged image before accepting either Send or its fence.
    pub(crate) fn discard_registrations(&mut self, target: &Target, id: &str) -> Result<bool> {
        if !valid_uuid(id) {
            return Ok(false);
        }
        let expected = recipient(target)?;
        let mut unused = Vec::new();
        for key in ["chat-add", "chat-edit"]
            .into_iter()
            .flat_map(|kind| (0..8).map(move |index| format!("{kind}-{id}-{index}")))
        {
            if let Some(handle) = self.receipts.get(&key)
                && let Some(file) = self.files.get(handle)
                && !file.pinned
            {
                if file.recipient != expected {
                    return Err(INVALID.into());
                }
                unused.push(handle);
            }
        }
        for handle in &unused {
            self.files.remove(*handle);
        }
        Ok(!unused.is_empty())
    }

    /// Return only after Store::lookup matched the complete original request.
    /// Removal retires access, but cannot change a prior receipt.
    pub fn receipt(&self, request_id: &str) -> Option<String> {
        self.receipts.get(request_id).cloned()
    }

    /// Only the app's private, single-selection staging convention is accepted.
    /// No raw project path or path from a message is ever opened.
    pub fn add(
        &mut self,
        root: &Path,
        target: &Target,
        request_id: &str,
        path: &Path,
    ) -> Result<String> {
        let recipient = recipient(target)?;
        if self.receipts.contains_key(request_id) || request_id.trim().is_empty() {
            return Err("Check the existing attachment receipt.".into());
        }
        let staging = root.parent().ok_or(INVALID)?.join("Attachments");
        let folder = path.parent().ok_or(INVALID)?;
        let uuid = folder.file_name().and_then(|s| s.to_str()).ok_or(INVALID)?;
        let name = path.file_name().and_then(|s| s.to_str()).ok_or(INVALID)?;
        if !valid_uuid(uuid)
            || name.chars().any(char::is_control)
            || staging.join(uuid).join(name).as_os_str() != path.as_os_str()
        {
            return Err(INVALID.into());
        }
        let staged_id = hash(uuid.to_ascii_lowercase().as_bytes());
        if self
            .files
            .values()
            .any(|r| r.staging == staged_id && r.recipient != recipient)
        {
            return Err(INVALID.into());
        }
        let staging = private_directory_handle(&staging, false).map_err(|_| INVALID)?;
        let source = child_directory(&staging, uuid, false).map_err(|_| INVALID)?;
        let bytes = read(&source, name)?;
        let size = bytes.len() as u64;
        if self.files.len() >= RETAINED_FILES
            || self
                .files
                .values()
                .fold(size, |sum, f| sum.saturating_add(f.size))
                > RETAINED_BYTES
        {
            return Err("Private attachment storage is full.".into());
        }
        let mut random = [0_u8; 16];
        File::open("/dev/urandom")
            .and_then(|mut f| f.read_exact(&mut random))
            .map_err(|_| STORAGE)?;
        let id = format!("att_{:032x}", u128::from_be_bytes(random));
        let dir = directory(root)?;
        let mut blob = File::from(
            openat(
                &dir,
                id.as_str(),
                FLAGS | OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY,
                Mode::RUSR | Mode::WUSR,
            )
            .map_err(|_| STORAGE)?,
        );
        private_file(&blob)?;
        // Even a complete orphan is invisible until the index is committed.
        blob.write_all(&bytes)
            .and_then(|()| blob.sync_all())
            .and_then(|()| dir.sync_all())
            .map_err(|_| STORAGE)?;
        self.files.insert(
            id.clone(),
            Record {
                recipient,
                staging: staged_id,
                name: name.into(),
                digest: hash(&bytes),
                size,
                pinned: false,
            },
        );
        self.receipts.insert(request_id.into(), id.clone());
        Ok(id)
    }

    fn record(&self, recipient: &str, id: &str) -> Result<&Record> {
        self.files
            .get(id)
            .filter(|r| valid_id(id) && r.recipient == recipient)
            .ok_or_else(|| INVALID.into())
    }

    fn validate(&self, target: &Target, ids: &[String]) -> Result<()> {
        if ids.len() > 8 {
            return Err(SIZE.into());
        }
        let recipient = recipient(target)?;
        let mut total = 0_u64;
        for (index, id) in ids.iter().enumerate() {
            if ids[..index].contains(id) {
                return Err("Duplicate attachment.".into());
            }
            let record = self.record(&recipient, id)?;
            total = total.saturating_add(record.size);
            if total > LIMIT {
                return Err(SIZE.into());
            }
        }
        Ok(())
    }

    /// Persist pins in the same transaction as Send/Edit. Older versions stay
    /// readable through queue holds, cancellation, history and uncertain sends.
    pub fn pin(&mut self, target: &Target, ids: &[String]) -> Result<()> {
        self.validate(target, ids)?;
        for id in ids {
            self.files.get_mut(id).ok_or(INVALID)?.pinned = true;
        }
        Ok(())
    }

    pub fn remove(&mut self, target: &Target, id: &str) -> Result<()> {
        if self.record(&recipient(target)?, id)?.pinned {
            return Err("This attachment is retained with a message.".into());
        }
        self.files.remove(id);
        Ok(())
    }

    /// Recheck the current assignment and all bytes before provider handoff.
    /// No partial delivery on corruption, duplication or a changed recipient.
    pub fn resolve(&self, root: &Path, target: &Target, ids: &[String]) -> Result<Vec<Attachment>> {
        if ids.is_empty() {
            return Ok(vec![]);
        }
        self.validate(target, ids)?;
        let dir = directory(root)?;
        ids.iter()
            .map(|id| {
                let record = &self.files[id];
                if !record.pinned {
                    return Err(INVALID.into());
                }
                let bytes = verified_bytes(&dir, id, record.size, &record.digest)?;
                Ok(Attachment {
                    name: record.name.clone(),
                    mime: mime(&bytes).into(),
                    bytes,
                })
            })
            .collect()
    }

    /// Only run on the published index with the sole writer lease, after a
    /// removal or on restart. Never traverse or follow an unexpected entry.
    pub fn collect(&self, root: &Path) -> Result<()> {
        let dir = directory(root)?;
        let entries = Dir::read_from(&dir).map_err(|_| STORAGE)?;
        let mut orphaned = Vec::new();
        for (index, entry) in entries.enumerate() {
            if index > RETAINED_FILES * 2 {
                return Err(STORAGE.into());
            }
            let entry = entry.map_err(|_| STORAGE)?;
            let Ok(id) = entry.file_name().to_str() else {
                continue;
            };
            if valid_id(id) && !self.files.contains_key(id) {
                orphaned.push(id.to_owned());
            }
        }
        for id in orphaned {
            let file = File::from(
                openat(&dir, id.as_str(), FLAGS | OFlags::RDONLY, Mode::empty())
                    .map_err(|_| STORAGE)?,
            );
            private_file(&file)?;
            unlinkat(&dir, id.as_str(), AtFlags::empty()).map_err(|_| STORAGE)?;
        }
        dir.sync_all().map_err(|_| STORAGE.into())
    }
}
