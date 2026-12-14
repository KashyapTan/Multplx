//! Historical inventory and reversible import of **sealed backup records only**.
//!
//! A live legacy tree has no shared exclusion mechanism with this host. It is
//! never writable here, even if no owner is visible. A single prior generation
//! backup is immutable by contract. Store its exact bytes as an opaque archive,
//! never as current tasks, settings, endpoints or queue entries.

mod archive;
mod inventory;

use crate::protocol::SettingsAction;
use rustix::fs::{Dir, Mode, OFlags, openat};
use rustix::process::geteuid;
use serde::Serialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::fs::{File, Metadata};
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path};

const MAX_BYTES: usize = 16 << 20;
const MAX_ENTRIES: usize = 32_768;
const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK);

#[derive(Default, Debug, Serialize)]
pub struct Preview {
    pub path: String,
    pub digest: String,
    pub homes: usize,
    pub projects: usize,
    pub tasks: usize,
    pub files: usize,
    pub blockers: Vec<String>,
    pub records: Vec<String>,
    pub can_import: bool,
}

impl Preview {
    fn block(&mut self, reason: impl Into<String>) {
        let reason = reason.into();
        if self.blockers.len() < 128 && !self.blockers.contains(&reason) {
            self.blockers.push(reason);
        } else if self.blockers.len() == 128 {
            self.blockers
                .push("Further issues omitted. Inspection is incomplete.".into());
        }
    }

    fn note(&mut self, record: String) {
        if self.records.len() < 512 {
            self.records.push(record.chars().take(400).collect());
        } else if self.records.len() == 512 {
            self.records
                .push("Additional names omitted. Totals cover the scan.".into());
        }
    }
}

fn sha(data: &[u8]) -> String {
    format!("{:x}", Sha256::digest(data))
}

fn io(error: impl std::fmt::Display) -> String {
    format!("Cannot verify recovery records ({error}). Keep both copies and inspect again.")
}

fn identity(meta: &Metadata) -> (u64, u64) {
    (meta.dev(), meta.ino())
}

fn directory(path: &Path) -> Result<File, String> {
    if !path.is_absolute() || path.file_name().is_none() {
        return Err("Choose an absolute workspace folder.".into());
    }
    let mut dir = File::open("/").map_err(io)?;
    for component in path.components().skip(1) {
        let Component::Normal(name) = component else {
            return Err("Choose the physical folder without aliases.".into());
        };
        dir = File::from(openat(&dir, name, FLAGS | OFlags::DIRECTORY, Mode::empty()).map_err(io)?);
    }
    let meta = dir.metadata().map_err(io)?;
    if meta.uid() != geteuid().as_raw() || meta.mode() & 0o022 != 0 {
        return Err("The folder is foreign or writable by other accounts.".into());
    }
    Ok(dir)
}

fn names(dir: &File, budget: usize) -> Result<BTreeSet<String>, String> {
    let mut names = BTreeSet::new();
    for entry in Dir::read_from(dir).map_err(io)? {
        let entry = entry.map_err(io)?;
        let name = entry.file_name().to_str().map_err(io)?;
        if !matches!(name, "." | "..")
            && (names.len() >= budget
                || name.chars().any(char::is_control)
                || !names.insert(name.into()))
        {
            return Err("Inventory is too large or contains ambiguous names.".into());
        }
    }
    Ok(names)
}

fn read(file: &File, limit: usize) -> Result<Vec<u8>, String> {
    let meta = file.metadata().map_err(io)?;
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.uid() != geteuid().as_raw()
        || meta.mode() & 0o022 != 0
        || meta.len() > limit as u64
    {
        return Err("Unsafe or oversized recovery record.".into());
    }
    let mut bytes = Vec::new();
    file.take(limit as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(io)?;
    if bytes.len() as u64 != meta.len() || file.metadata().map_err(io)?.mtime() != meta.mtime() {
        return Err("A recovery record changed. Inspect again.".into());
    }
    Ok(bytes)
}

pub fn inspect(path: &Path) -> Result<Preview, String> {
    let mut result = Preview {
        path: path.to_str().ok_or("Invalid folder name.")?.to_owned(),
        ..Default::default()
    };
    if let Err(reason) = inventory::scan(path, &mut result) {
        result.block(reason);
    }
    if serde_json::to_vec(&result).map_err(io)?.len() > 850_000 {
        result.records.clear();
        result.blockers.clear();
        result.block("Report exceeds the safe size limit. Inspect a smaller collection.");
    }
    result.can_import &= result.blockers.is_empty();
    Ok(result)
}

pub fn control(home: &Path, action: &SettingsAction, request_id: &str) -> Result<Value, String> {
    use SettingsAction::*;
    match action {
        InspectLegacy { path } => serde_json::to_value(inspect(Path::new(path))?).map_err(io),
        ImportLegacy { path, digest } => archive::import(home, Path::new(path), digest, request_id),
        LegacyStatus { digest } => archive::status(home, digest, None),
        RollbackLegacy { digest } => archive::status(home, digest, Some(request_id)),
        _ => Err("Unsupported recovery action.".into()),
    }
}
