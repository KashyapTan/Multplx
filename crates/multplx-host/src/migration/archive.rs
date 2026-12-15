//! Exact opaque backup plus append-only, hash-bound publication markers.
//! "Withdrawn" takes precedence over "published". No recovery path modifies
//! source bytes, removes a backup, writes active state, or runs a program.

use super::*;
use crate::store::private_directory_handle;
use multplx_domain::{
    lifecycle::{migration::MigrationMarker, subagent_model},
    project_registry::ProjectCatalog,
};
use serde::Deserialize;
use serde_json::json;
use std::io::Write;
use std::path::PathBuf;

const DRIFT: &str = "Recovery evidence changed or is incomplete. Preserve both generations and review the originals.";
const MANIFEST: &str = "manifest.json";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    version: u32,
    operation_id: String,
    runtime_version: String,
    home_identity: (u64, u64),
    files: Vec<Record>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    path: String,
    before: Option<Vec<u8>>,
    after: Vec<u8>,
    after_sha256: String,
}

pub(super) fn validate(
    bytes: &[u8],
    expected: Option<(u64, u64)>,
    mut preview: Option<&mut Preview>,
) -> Result<(), String> {
    let manifest: Manifest =
        serde_json::from_slice(bytes).map_err(|_| "Unknown or malformed historical backup.")?;
    if manifest.version != 1
        || manifest.runtime_version != env!("CARGO_PKG_VERSION")
        || manifest.operation_id.is_empty()
        || manifest.operation_id.len() > 128
        || matches!(manifest.operation_id.as_str(), "." | "..")
        || !manifest
            .operation_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err("Unknown backup version or operation.".into());
    }
    if let Some(expected) = expected
        && expected != manifest.home_identity
    {
        return Err(format!(
            "Changed disk or home. Recorded {:?}, observed {expected:?}. Locate the original folder. Automatic rebinding is disabled.",
            manifest.home_identity
        ));
    }
    let mut names = BTreeSet::new();
    for record in &manifest.files {
        if !names.insert(record.path.as_str()) || sha(&record.after) != record.after_sha256 {
            return Err(DRIFT.into());
        }
        let path = Path::new(&record.path);
        match record.path.as_str() {
            "state/.home-schema-version" => {
                let mark: MigrationMarker =
                    serde_json::from_slice(&record.after).map_err(|_| DRIFT)?;
                if mark.operation_id != manifest.operation_id
                    || mark.schema_version != 1
                    || mark.task_writer_version != 2
                    || mark.runtime_version != manifest.runtime_version
                    || mark.backup_manifest
                        != format!(
                            "state/.migration-backups/{}/manifest.json",
                            manifest.operation_id
                        )
                {
                    return Err(DRIFT.into());
                }
            }
            "state/.task-writer-version" if record.after == b"2\n" => {}
            "config/subagent-harness"
            | "config/persistent-subagent-harness"
            | "config/subagent-dispatch.json" => {}
            "data/projects.json" => {
                let catalog: ProjectCatalog =
                    serde_json::from_slice(&record.after).map_err(|_| DRIFT)?;
                catalog.validate().map_err(|_| DRIFT)?;
                if let Some(view) = preview.as_deref_mut() {
                    view.projects += catalog.projects.len()
                }
            }
            _ if path.parent() == Some(Path::new("state"))
                && path.extension() == Some("meta".as_ref()) =>
            {
                let id = path.file_stem().and_then(|s| s.to_str()).ok_or(DRIFT)?;
                let task =
                    subagent_model::read_meta(id, std::str::from_utf8(&record.after).map_err(io)?)
                        .map_err(|_| DRIFT)?;
                if task.runtime.endpoint.is_some()
                    || task.attempt.is_some()
                    || task.schedule.decisions.iter().any(|d| d.answer.is_none())
                {
                    return Err("A task contains a live route, unresolved attempt or decision. Preserve it for reconciliation.".into());
                }
                if let Some(view) = preview.as_deref_mut() {
                    view.tasks += 1
                }
            }
            _ => {
                return Err(
                    "Unknown backup entry or pending operation. Keep this generation read-only."
                        .into(),
                );
            }
        }
        if let Some(view) = preview.as_deref_mut() {
            view.note(format!(
                "{} · {} before bytes · {} after bytes",
                record.path,
                record.before.as_ref().map_or(0, Vec::len),
                record.after.len()
            ));
        }
    }
    if !names.contains("state/.home-schema-version") {
        return Err(DRIFT.into());
    }
    if let Some(view) = preview {
        view.files = manifest.files.len();
        view.note(format!("Backup {} · recorded device and inode {:?}. Only the records in this backup will be copied. No ownership will transfer.",manifest.operation_id,manifest.home_identity));
    }
    Ok(())
}

#[derive(Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct Source {
    path: PathBuf,
    directory: (u64, u64),
    file: (u64, u64),
    mode: u32,
    hash: String,
}

impl Source {
    fn digest(&self) -> Result<String, String> {
        Ok(sha(&serde_json::to_vec(self).map_err(io)?))
    }
}

fn snapshot(
    path: &Path,
    dir: &File,
    file: &File,
    view: Option<&mut Preview>,
) -> Result<(Source, Vec<u8>), String> {
    if names(dir, 2)? != BTreeSet::from([MANIFEST.into()]) {
        return Err(DRIFT.into());
    }
    let meta = file.metadata().map_err(io)?;
    let bytes = read(file, MAX_BYTES)?;
    let expected = if path.parent().and_then(Path::file_name) == Some(".migration-backups".as_ref())
    {
        let home = path.ancestors().nth(3).ok_or(DRIFT)?;
        Some(identity(&directory(home)?.metadata().map_err(io)?))
    } else {
        None
    };
    validate(&bytes, expected, view)?;
    let source = Source {
        path: path.to_owned(),
        directory: identity(&dir.metadata().map_err(io)?),
        file: identity(&meta),
        mode: meta.mode(),
        hash: sha(&bytes),
    };
    Ok((source, bytes))
}

fn open(dir: &File, name: &str) -> Result<File, String> {
    openat(dir, name, FLAGS, Mode::empty())
        .map(File::from)
        .map_err(io)
}

pub(super) fn preview(path: &Path, dir: &File, view: &mut Preview) -> Result<(), String> {
    let file = open(dir, MANIFEST)?;
    let (source, _) = snapshot(path, dir, &file, Some(view))?;
    view.digest = source.digest()?;
    view.can_import = true;
    Ok(())
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Intent {
    version: u32,
    operation: String,
    home: (u64, u64),
    destination: (u64, u64),
    source: Source,
}

fn folder(home: &Path, digest: &str, create: bool) -> Result<File, String> {
    if digest.len() != 64
        || !digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err("Invalid archive ID.".into());
    }
    private_directory_handle(home, false).map_err(io)?;
    let dir = private_directory_handle(&home.join("artifacts/legacy").join(digest), create)
        .map_err(io)?;
    dir.try_lock().map_err(io)?;
    Ok(dir)
}

fn existing(dir: &File, name: &str) -> Result<Option<Vec<u8>>, String> {
    if !names(dir, 8)?.contains(name) {
        return Ok(None);
    }
    let file = open(dir, name)?;
    if file.metadata().map_err(io)?.mode() & 0o7777 != 0o600 {
        return Err(DRIFT.into());
    }
    read(&file, MAX_BYTES).map(Some)
}

// Never truncate or replace a competing or partially written record. A torn
// publication marker cannot validate, so inspection stays fenced after a crash.
fn publish(dir: &File, name: &str, bytes: &[u8]) -> Result<(), String> {
    if let Some(current) = existing(dir, name)? {
        if current != bytes {
            return Err(DRIFT.into());
        }
    } else {
        let mut out = File::from(
            openat(
                dir,
                name,
                FLAGS | OFlags::CREATE | OFlags::EXCL | OFlags::WRONLY,
                Mode::RUSR | Mode::WUSR,
            )
            .map_err(io)?,
        );
        out.write_all(bytes).map_err(io)?;
        out.sync_all().map_err(io)?;
        dir.sync_all().map_err(io)?;
        if existing(dir, name)?.as_deref() != Some(bytes) {
            return Err(DRIFT.into());
        }
    }
    Ok(())
}

pub(super) fn import(
    home: &Path,
    path: &Path,
    digest: &str,
    request: &str,
) -> Result<Value, String> {
    if path.starts_with(home) || home.starts_with(path) || request.is_empty() {
        return Err("Select a separate historical backup.".into());
    }
    let source_dir = directory(path)?;
    let file = open(&source_dir, MANIFEST)?;
    source_dir.try_lock().map_err(io)?;
    file.try_lock().map_err(io)?;
    let (source, bytes) = snapshot(path, &source_dir, &file, None)?;
    if source.digest()? != digest {
        return Err(DRIFT.into());
    }
    let dir = folder(home, digest, true)?;
    let home_id = identity(&directory(home)?.metadata().map_err(io)?);
    let destination = identity(&dir.metadata().map_err(io)?);
    let intent = Intent {
        version: 1,
        operation: sha(request.as_bytes()),
        home: home_id,
        destination,
        source,
    };
    let encoded = if let Some(current) = existing(&dir, "intent")? {
        let prior: Intent = serde_json::from_slice(&current).map_err(|_| DRIFT)?;
        if prior.source != intent.source
            || prior.home != home_id
            || prior.destination != destination
            || prior.version != 1
        {
            return Err(DRIFT.into());
        }
        current
    } else {
        if !names(&dir, 1)?.is_empty() {
            return Err(DRIFT.into());
        }
        serde_json::to_vec(&intent).map_err(io)?
    };
    if existing(&dir, "withdrawn")?.is_some() {
        return Err("This archive was withdrawn. The backup is retained.".into());
    }
    if existing(&dir, "published")?.is_some() {
        return inspect_archive(home, &dir, digest, None);
    }
    publish(&dir, "intent", &encoded)?;
    publish(&dir, MANIFEST, &bytes)?;
    let refreshed = directory(path)?;
    let (checked, _) = snapshot(path, &refreshed, &open(&refreshed, MANIFEST)?, None)?;
    if checked != intent.source
        || identity(&directory(home)?.metadata().map_err(io)?) != home_id
        || identity(
            &directory(&home.join("artifacts/legacy").join(digest))?
                .metadata()
                .map_err(io)?,
        ) != destination
    {
        return Err(DRIFT.into());
    }
    publish(&dir, "published", sha(&encoded).as_bytes())?;
    inspect_archive(home, &dir, digest, None)
}

pub(super) fn status(home: &Path, digest: &str, withdraw: Option<&str>) -> Result<Value, String> {
    let dir = folder(home, digest, false)?;
    inspect_archive(home, &dir, digest, withdraw)
}

fn inspect_archive(
    home: &Path,
    dir: &File,
    digest: &str,
    withdraw: Option<&str>,
) -> Result<Value, String> {
    let entries = names(dir, 5)?;
    if entries.iter().any(|n| {
        !matches!(
            n.as_str(),
            "intent" | "manifest.json" | "published" | "withdrawn"
        )
    }) {
        return Err(DRIFT.into());
    }
    let encoded = existing(dir, "intent")?.ok_or(DRIFT)?;
    let intent: Intent = serde_json::from_slice(&encoded).map_err(|_| DRIFT)?;
    if intent.version != 1
        || intent.home != identity(&directory(home)?.metadata().map_err(io)?)
        || intent.destination != identity(&dir.metadata().map_err(io)?)
        || intent.source.digest()? != digest
    {
        return Err(DRIFT.into());
    }
    let seal = sha(&encoded);
    if !entries.contains("published") && !entries.contains("withdrawn") && withdraw.is_none() {
        return Ok(
            json!({"digest":digest,"status":"incomplete","message":"Archive interrupted. Reinspect the original backup and confirm to finish."}),
        );
    }
    let bytes = existing(dir, MANIFEST)?.ok_or(DRIFT)?;
    if existing(dir, "published")?.as_deref() != Some(seal.as_bytes())
        || sha(&bytes) != intent.source.hash
    {
        return Err(DRIFT.into());
    }
    let marker = sha(format!("withdrawn:{seal}").as_bytes());
    if let Some(request) = withdraw {
        if request.is_empty() {
            return Err("Missing withdrawal request.".into());
        }
        publish(dir, "withdrawn", marker.as_bytes())?;
    }
    if let Some(value) = existing(dir, "withdrawn")? {
        if value != marker.as_bytes() {
            return Err(DRIFT.into());
        }
        Ok(
            json!({"digest":digest,"status":"withdrawn","message":"Archive withdrawn. The original and private backup are retained."}),
        )
    } else {
        Ok(
            json!({"digest":digest,"status":"archived","message":"Verified private archive. No live work, routes or messages were imported."}),
        )
    }
}
