//! An import receipt is outside the untrusted tree. Its key identifies the
//! directory and the exact SKILL.md file, including its contents. Its value
//! binds the other entries without indexing or executing adjacent files.
use crate::{library, protocol::SettingsAction, store::private_directory_handle};
use multplx_core::skills::Skill;
use rustix::fs::{AtFlags, Dir, Mode, OFlags, RenameFlags, openat, renameat_with, statat};
use rustix::process::geteuid;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    ffi::OsStr,
    fs::File,
    io::{self, Read, Write},
    os::unix::{ffi::OsStrExt, fs::MetadataExt},
    path::Path,
};

const LIMIT: usize = 64 * 1024;
const DOC: &str = "SKILL.md";
const RECORDS: &str = "config/skill-copies";
const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK)
    .union(OFlags::NOCTTY);
pub(super) const STALE: &str =
    "The imported copy changed or is unavailable. Refresh Skills and review the copy again.";
const UNCONFIRMED: &str = "The change could not be confirmed. Refresh Skills before trying again.";
const INVALID: &str = "Use nonempty text and keep SKILL.md within 64 KiB, including its header.";

fn require(ok: bool) -> io::Result<()> {
    ok.then_some(()).ok_or(io::ErrorKind::InvalidData.into())
}

fn directory(path: &Path, create: bool) -> io::Result<File> {
    private_directory_handle(path, create).map_err(|_| io::ErrorKind::PermissionDenied.into())
}

fn read(dir: &File, name: &str) -> io::Result<File> {
    Ok(openat(dir, name, FLAGS | OFlags::RDONLY, Mode::empty())?.into())
}

fn write(dir: &File, name: &str, bytes: &[u8]) -> io::Result<()> {
    let mut out = File::from(openat(
        dir,
        name,
        FLAGS | OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY,
        Mode::RUSR | Mode::WUSR,
    )?);
    out.write_all(bytes)?;
    out.sync_all()
}

fn regular(file: &File, limit: usize) -> io::Result<Vec<u8>> {
    let m = file.metadata()?;
    require(
        m.is_file()
            && m.uid() == geteuid().as_raw()
            && m.nlink() == 1
            && m.mode() & 0o7077 == 0
            && m.len() <= limit as u64,
    )?;
    let mut bytes = Vec::new();
    file.take(limit as u64 + 1).read_to_end(&mut bytes)?;
    require(bytes.len() as u64 == m.len())?;
    Ok(bytes)
}

// Match the importer's depth and entry bounds. Check names, identities and
// change times so a new link, added file or swapped subtree blocks archival.
fn neighbors(dir: &File, budget: &mut usize, depth: usize) -> io::Result<[u8; 32]> {
    require(depth <= 16)?;
    let mut names = BTreeSet::new();
    for entry in Dir::read_from(dir)? {
        let entry = entry?;
        let name = OsStr::from_bytes(entry.file_name().to_bytes());
        if name == "." || name == ".." || (depth == 0 && name == DOC) {
            continue;
        }
        *budget = budget.checked_sub(1).ok_or(io::ErrorKind::InvalidData)?;
        names.insert(name.to_owned());
    }
    let mut digest = Sha256::new();
    for name in names {
        let file = File::from(openat(dir, &name, FLAGS | OFlags::RDONLY, Mode::empty())?);
        let m = file.metadata()?;
        require(
            m.uid() == geteuid().as_raw()
                && m.mode() & 0o7077 == 0
                && (m.is_dir() || (m.is_file() && m.nlink() == 1)),
        )?;
        digest.update(name.as_bytes());
        digest.update([0]);
        digest.update(m.dev().to_le_bytes());
        digest.update(m.ino().to_le_bytes());
        digest.update(m.ctime().to_le_bytes());
        digest.update(m.ctime_nsec().to_le_bytes());
        if m.is_dir() {
            digest.update(neighbors(&file, budget, depth + 1)?);
        }
    }
    Ok(digest.finalize().into())
}

struct Copy {
    key: String,
    text: String,
    dir: File,
}

impl Copy {
    fn load(dir: File, name: &str, file: File) -> io::Result<Self> {
        let parent = dir.metadata()?;
        require(
            parent.is_dir()
                && parent.uid() == geteuid().as_raw()
                && parent.mode() & 0o7777 == 0o700,
        )?;
        let meta = file.metadata()?;
        let bytes = regular(&file, LIMIT)?;
        require(!bytes.contains(&0))?;
        let mut digest = Sha256::new();
        digest.update(name);
        digest.update(parent.dev().to_le_bytes());
        digest.update(parent.ino().to_le_bytes());
        digest.update(meta.dev().to_le_bytes());
        digest.update(meta.ino().to_le_bytes());
        digest.update(meta.mtime().to_le_bytes());
        digest.update(meta.mtime_nsec().to_le_bytes());
        digest.update(&bytes);
        Ok(Self {
            key: format!("{:x}", digest.finalize()),
            text: String::from_utf8(bytes).map_err(|_| io::ErrorKind::InvalidData)?,
            dir,
        })
    }

    fn at(parent: &File, path: &str, name: &str) -> io::Result<Self> {
        let dir = File::from(openat(
            parent,
            path,
            FLAGS | OFlags::DIRECTORY,
            Mode::empty(),
        )?);
        let file = read(&dir, DOC)?;
        Self::load(dir, name, file)
    }

    fn revision(&self, enabled: bool) -> String {
        format!("{:x}", Sha256::digest(format!("{}:{enabled}", self.key)))
    }

    fn record(&self, records: &File, adjacent: &[u8; 32]) -> io::Result<()> {
        write(records, &self.key, adjacent)?;
        records.sync_all()
    }

    fn verify(&self, records: &File) -> io::Result<[u8; 32]> {
        let adjacent = neighbors(&self.dir, &mut 2046, 0)?;
        require(regular(&read(records, &self.key)?, 32)? == adjacent)?;
        Ok(adjacent)
    }

    fn parts(&self) -> Result<(&str, &str), &'static str> {
        let mut lines = self.text.split_inclusive('\n');
        lines.next();
        lines.find(|line| line.trim_end() == "---").ok_or(STALE)?;
        let body_len: usize = lines.map(str::len).sum();
        Ok(self.text.split_at(self.text.len() - body_len))
    }
}

// A folder selection approves only its recorded neighbors. Single-file
// imports have no reference grant, even when selected next to a script.
fn bundle(copy: &Copy, path: &Path, adjacent: &[u8; 32]) -> Result<Option<library::Skill>, String> {
    if *adjacent == <[u8; 32]>::from(Sha256::digest([])) {
        return Ok(None);
    }
    let candidate = library::skills::inspect_at(path, &copy.dir);
    match candidate.payload {
        Some(library::Payload::Skill(skill)) => Ok(skill.document.is_some().then_some(skill)),
        _ => Err(candidate.blocked.unwrap_or_else(|| STALE.into())),
    }
}

/// A single-file import never confers authority to inspect files someone
/// added beside it later. Recheck the receipt around the pinned read.
pub(super) fn preview(home: &Path, row: &Skill) -> Result<Value, String> {
    let parent = directory(&home.join("config/skills"), false).map_err(|_| STALE)?;
    let records = directory(&home.join(RECORDS), false).map_err(|_| STALE)?;
    let copy = Copy::at(&parent, &row.name, &row.name).map_err(|_| STALE)?;
    if Some(copy.revision(row.enabled)) != row.revision {
        return Err(STALE.into());
    }
    let adjacent = copy.verify(&records).map_err(|_| STALE)?;
    if adjacent == <[u8; 32]>::from(Sha256::digest([])) {
        return library::skills::preview_document(&copy.text);
    }
    let candidate = library::skills::inspect_at(row.path.parent().ok_or(STALE)?, &copy.dir);
    copy.verify(&records).map_err(|_| STALE)?;
    let Some(library::Payload::Skill(skill)) = candidate.payload else {
        return Err(STALE.into());
    };
    if skill.document.as_ref().or(skill.preview_document.as_ref()) != Some(&copy.text) {
        return Err(STALE.into());
    }
    skill.preview()
}

pub(super) fn verified_bundle(home: &Path, row: &Skill) -> Result<Option<library::Skill>, String> {
    let parent = directory(&home.join("config/skills"), false).map_err(|_| STALE)?;
    let records = directory(&home.join(RECORDS), false).map_err(|_| STALE)?;
    let copy = Copy::at(&parent, &row.name, &row.name).map_err(|_| STALE)?;
    if Some(copy.revision(row.enabled)) != row.revision {
        return Err(STALE.into());
    }
    let adjacent = copy.verify(&records).map_err(|_| STALE)?;
    let skill = bundle(&copy, row.path.parent().ok_or(STALE)?, &adjacent)?;
    copy.verify(&records).map_err(|_| STALE)?;
    Ok(skill)
}

pub(super) fn prepare(home: &Path, tree: &Path, name: &str) -> Result<(), String> {
    let parent = directory(&home.join("config/skills"), false).map_err(|_| STALE)?;
    if !super::display(name)
        || !matches!(
            statat(&parent, name, AtFlags::SYMLINK_NOFOLLOW),
            Err(rustix::io::Errno::NOENT)
        )
    {
        return Err(STALE.into());
    }
    let dir = directory(tree, false).map_err(|_| STALE)?;
    let file = read(&dir, DOC).map_err(|_| STALE)?;
    let copy = Copy::load(dir, name, file).map_err(|_| INVALID)?;
    let adjacent = neighbors(&copy.dir, &mut 2046, 0).map_err(|_| STALE)?;
    let (header, body) = copy.parts()?;
    if library::skills::private_header(header) || library::skills::sensitive(body) {
        return Err(library::skills::PRIVACY.into());
    }
    bundle(&copy, tree, &adjacent)?;
    copy.record(
        &directory(&home.join(RECORDS), true).map_err(|_| STALE)?,
        &adjacent,
    )
    .map_err(|_| STALE.into())
}

pub(super) fn identify(home: &Path, rows: &mut [Skill]) {
    let (Ok(records), Ok(parent)) = (
        directory(&home.join(RECORDS), false),
        directory(&home.join("config/skills"), false),
    ) else {
        return;
    };
    for row in rows {
        if row.source != "custom"
            || !row.available
            || !super::display(&row.name)
            || row.path != home.join("config/skills").join(&row.name).join(DOC)
        {
            continue;
        }
        let Ok(copy) = Copy::at(&parent, &row.name, &row.name) else {
            continue;
        };
        if read(&records, &copy.key)
            .and_then(|file| regular(&file, 32))
            .is_ok_and(|v| v.len() == 32)
        {
            let revision = copy.revision(row.enabled);
            // A later import of the same bytes cannot revive a withdrawn draft.
            if let Some(token) = &mut row.invocation {
                *token = token.replacen(&row.id, &revision, 1);
            }
            row.revision = Some(revision);
        }
    }
}

pub(super) fn manage(
    home: &Path,
    row: &Skill,
    revision: &str,
    action: &SettingsAction,
) -> Result<Value, String> {
    let name = row.name.as_str();
    let parent = directory(&home.join("config/skills"), false).map_err(|_| STALE)?;
    let records = directory(&home.join(RECORDS), false).map_err(|_| STALE)?;
    let current = || Copy::at(&parent, name, name);
    let old = current().map_err(|_| STALE)?;
    old.dir.try_lock().map_err(|_| STALE)?;
    if old.revision(row.enabled) != revision {
        return Err(STALE.into());
    }
    let adjacent = old.verify(&records).map_err(|_| STALE)?;
    let (header, body) = old.parts()?;
    match action {
        SettingsAction::ReviewSkill { .. } => {
            if library::skills::sensitive(body) {
                return Err(library::skills::PRIVACY.into());
            }
            Ok(json!({"instructions":body,"max_instruction_bytes":LIMIT-header.len()}))
        }
        SettingsAction::EditSkill { instructions, .. } => {
            let next = &instructions.0;
            if library::skills::private_header(header) || library::skills::sensitive(next) {
                return Err(library::skills::PRIVACY.into());
            }
            if next.trim().is_empty() || next.contains('\0') || header.len() + next.len() > LIMIT {
                return Err(INVALID.into());
            }
            if body == next {
                return Ok(Value::Null);
            }
            // Exchange leaves the previous document in private storage. A
            // failed attempt must not block a later save to this revision.
            let mut nonce = [0; 16];
            File::open("/dev/urandom")
                .and_then(|mut f| f.read_exact(&mut nonce))
                .map_err(|_| STALE)?;
            let stage = format!("{}-{:032x}.previous", old.key, u128::from_ne_bytes(nonce));
            let text = format!("{header}{next}");
            write(&records, &stage, text.as_bytes()).map_err(|_| STALE)?;
            let staged = || Copy::load(old.dir.try_clone()?, name, read(&records, &stage)?);
            let new = staged().map_err(|_| STALE)?;
            if new.text != text || !current().is_ok_and(|c| c.key == old.key) {
                return Err(STALE.into());
            }
            // An edit can never claim files added since the import.
            new.record(&records, &adjacent).map_err(|_| STALE)?;
            let swap = || {
                renameat_with(
                    &records,
                    stage.as_str(),
                    &old.dir,
                    DOC,
                    RenameFlags::EXCHANGE,
                )
            };
            swap().map_err(|_| STALE)?;
            if !current().is_ok_and(|c| c.key == new.key) {
                return Err(UNCONFIRMED.into());
            }
            if !staged().is_ok_and(|c| c.key == old.key) || new.verify(&records).is_err() {
                swap().map_err(|_| UNCONFIRMED)?;
                return Err(STALE.into());
            }
            old.dir.sync_all().map_err(|_| UNCONFIRMED)?;
            records.sync_all().map_err(|_| UNCONFIRMED)?;
            Ok(Value::Null)
        }
        SettingsAction::RemoveSkill { .. } => {
            let archive = format!("{}.removed", old.key);
            renameat_with(
                &parent,
                name,
                &records,
                archive.as_str(),
                RenameFlags::NOREPLACE,
            )
            .map_err(|_| STALE)?;
            if !Copy::at(&records, &archive, name)
                .is_ok_and(|c| c.key == old.key && c.verify(&records).is_ok())
            {
                renameat_with(
                    &records,
                    archive.as_str(),
                    &parent,
                    name,
                    RenameFlags::NOREPLACE,
                )
                .map_err(|_| UNCONFIRMED)?;
                return Err(STALE.into());
            }
            parent.sync_all().map_err(|_| UNCONFIRMED)?;
            records.sync_all().map_err(|_| UNCONFIRMED)?;
            Ok(Value::Null)
        }
        _ => Err(STALE.into()),
    }
}
