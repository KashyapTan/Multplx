//! Opt-in, inert snapshots. No discovery, provider session references, tool
//! access, or chat state. The user reviews exactly the bytes we will store.
//! Sources are opened only by review and its digest-bound confirmation.
mod parse;
#[cfg(test)]
mod tests;

use super::{StoreError, private_directory_handle};
use crate::protocol::{HistoryProvider, SettingsAction};
use rustix::fs::{AtFlags, Dir, Mode, OFlags, RenameFlags, openat, renameat_with, unlinkat};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::{Read, Write},
    os::unix::fs::MetadataExt,
    path::Path,
};

const SOURCE: &str = "Choose a local JSONL transcript you own, up to 16 MiB, without links.";
const INVALID: &str =
    "No supported chat found. Check the provider and choose a single conversation in JSONL format.";
const STORAGE: &str = "Could not verify the private chat archive.";
const CHANGED: &str = "The transcript changed. Choose the file again to review it.";
const LARGE: &str = "Choose a shorter chat with up to 512 KiB of messages.";
const CAPACITY: usize = 128;
const MAX_CHAT: u64 = 512 * 1024;
const MAX_SOURCE: u64 = 16 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Transcript {
    provider: HistoryProvider,
    project: Option<String>,
    messages: Vec<Message>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Message {
    user: bool,
    text: String,
}

fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn contents(file: File, limit: u64, error: &str) -> Result<Vec<u8>, String> {
    let m = file.metadata().map_err(|_| error)?;
    if !m.is_file()
        || m.uid() != rustix::process::geteuid().as_raw()
        || m.nlink() != 1
        || m.len() > limit
    {
        return Err(error.into());
    }
    let mut bytes = Vec::new();
    (&file)
        .take(limit + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| error)?;
    let after = file.metadata().map_err(|_| error)?;
    if bytes.len() as u64 != m.len()
        || m.ctime() != after.ctime()
        || m.ctime_nsec() != after.ctime_nsec()
    {
        return Err(error.into());
    }
    Ok(bytes)
}

fn source(provider: HistoryProvider, path: &Path) -> Result<(Transcript, Vec<u8>), String> {
    if !path
        .extension()
        .is_some_and(|v| v.eq_ignore_ascii_case("jsonl"))
    {
        return Err(SOURCE.into());
    }
    let file = crate::library::discovery::open(path, false).map_err(|_| SOURCE)?;
    let transcript = parse::transcript(provider, &contents(file, MAX_SOURCE, SOURCE)?)?;
    let data = serde_json::to_vec(&transcript).map_err(|_| LARGE)?;
    if data.len() as u64 > MAX_CHAT {
        return Err(LARGE.into());
    }
    Ok((transcript, data))
}

fn valid_id(id: &str) -> bool {
    id.len() == 64
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn read(dir: &File, id: &str) -> Result<Transcript, String> {
    if !valid_id(id) {
        return Err(STORAGE.into());
    }
    let flags = OFlags::RDONLY | OFlags::NONBLOCK | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let file = File::from(openat(dir, id, flags, Mode::empty()).map_err(|_| STORAGE)?);
    if file.metadata().map_err(|_| STORAGE)?.mode() & 0o7777 != 0o600 {
        return Err(STORAGE.into());
    }
    let data = contents(file, MAX_CHAT, STORAGE)?;
    if hash(&data) != id {
        return Err(STORAGE.into());
    }
    serde_json::from_slice(&data).map_err(|_| STORAGE.into())
}

fn ids(dir: &File) -> Result<Vec<String>, String> {
    let mut ids = Vec::new();
    for row in Dir::read_from(dir).map_err(|_| STORAGE)? {
        let row = row.map_err(|_| STORAGE)?;
        let name = row.file_name().to_str().map_err(|_| STORAGE)?;
        if matches!(name, "." | ".." | ".next") {
            continue;
        }
        if !valid_id(name) || ids.len() >= CAPACITY {
            return Err(STORAGE.into());
        }
        ids.push(name.to_owned());
    }
    ids.sort_unstable();
    Ok(ids)
}

// Settings writes run on the serialized owner. A crash may leave only
// ".next", which is never listed or adopted and holds no source metadata.
fn save(dir: &File, id: &str, bytes: &[u8]) -> Result<(), String> {
    let names = ids(dir)?;
    if names.iter().any(|s| s == id) {
        return read(dir, id).map(drop);
    }
    if names.len() >= CAPACITY {
        return Err("The archive holds 128 chats. Remove a copy before importing more.".into());
    }
    match unlinkat(dir, ".next", AtFlags::empty()) {
        Ok(()) | Err(rustix::io::Errno::NOENT) => (),
        Err(_) => return Err(STORAGE.into()),
    }
    let flags = OFlags::WRONLY | OFlags::NOFOLLOW | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC;
    let mut file =
        File::from(openat(dir, ".next", flags, Mode::RUSR | Mode::WUSR).map_err(|_| STORAGE)?);
    file.write_all(bytes).map_err(|_| STORAGE)?;
    file.sync_all().map_err(|_| STORAGE)?;
    renameat_with(dir, ".next", dir, id, RenameFlags::NOREPLACE).map_err(|_| STORAGE)?;
    dir.sync_all().map_err(|_| STORAGE.into())
}

// Static file-picker hints. Neither requesting them nor opening the archive
// resolves, checks for or enumerates any provider folder.
fn catalog(rows: Vec<Value>) -> Value {
    json!({"rows":rows, "folders":{
        "codex":".codex/sessions", "claude":".claude/projects", "cursor":".cursor/projects"
    }})
}

fn list(dir: &File, query: &str) -> Result<Value, String> {
    let query = query.trim().to_lowercase();
    let mut rows = vec![];
    for id in ids(dir)? {
        let chat = read(dir, &id)?;
        let matches = |s: &str| s.to_lowercase().contains(&query);
        if !query.is_empty()
            && !chat.project.as_deref().is_some_and(matches)
            && !chat.messages.iter().any(|m| matches(&m.text))
        {
            continue;
        }
        let title = chat
            .messages
            .iter()
            .find(|m| m.user)
            .or_else(|| chat.messages.first())
            .ok_or(STORAGE)?;
        rows.push(
            json!({"digest":id, "provider":chat.provider, "project":chat.project,
            "title":title.text.chars().take(100).collect::<String>()}),
        );
    }
    Ok(catalog(rows))
}

pub(super) fn execute(home: &Path, action: &SettingsAction) -> Result<Value, String> {
    use SettingsAction::*;
    let folder = home.join("history");
    if let HistoryReview { provider, path } = action {
        let (chat, bytes) = source(*provider, Path::new(path))?;
        return Ok(json!({"digest":hash(&bytes), "chat":chat}));
    }
    if let HistoryImport {
        provider,
        path,
        digest,
    } = action
    {
        let (_, bytes) = source(*provider, Path::new(path))?;
        if hash(&bytes) != *digest {
            return Err(CHANGED.into());
        }
        let dir = private_directory_handle(&folder, true).map_err(|_| STORAGE)?;
        save(&dir, digest, &bytes)?;
        return Ok(Value::Null);
    }
    let dir = match private_directory_handle(&folder, false) {
        Ok(dir) => dir,
        Err(StoreError::Io(e))
            if e.kind() == std::io::ErrorKind::NotFound && matches!(action, HistoryList { .. }) =>
        {
            return Ok(catalog(vec![]));
        }
        Err(_) => return Err(STORAGE.into()),
    };
    match action {
        HistoryList { query } => list(&dir, &query.0),
        HistoryRead { digest } => Ok(json!(read(&dir, digest)?)),
        HistoryRemove { digest } => {
            read(&dir, digest)?;
            unlinkat(&dir, digest.as_str(), AtFlags::empty()).map_err(|_| STORAGE)?;
            dir.sync_all().map_err(|_| STORAGE)?;
            Ok(Value::Null)
        }
        _ => Err(STORAGE.into()),
    }
}
