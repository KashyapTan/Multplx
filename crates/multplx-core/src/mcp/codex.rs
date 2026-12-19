//! Explicit app approvals, independent of the vendor profile. A receipt
//! authenticates the precise config and a separate executable fingerprint.
//! Only launch preparation and a direct, user-requested review may inspect
//! the accepted transport. Regular inventory never exposes arguments.
use super::*;
use std::os::unix::fs::MetadataExt;

const CHANGED: &str = "The saved server or executable changed. Refresh and review it again.";
const UNSAFE: &str = "Choose an original, executable file without links or shared write access.";
const LEGACY: &str = "Codex configuration contains an unverified server. Review the original profile before continuing.";

pub(super) fn revision() -> Result<String> {
    let mut seed = [0; 16];
    getrandom::fill(&mut seed).map_err(|_| "Cannot assign an MCP revision.")?;
    Ok(format!("{:032x}", u128::from_be_bytes(seed)))
}

/// Fingerprint a validated server entry again immediately before provider launch.
/// HTTP entries have no executable and use the marker `http`.
pub fn pin(entry: &Value) -> Result<String> {
    let Some(command) = entry.get("command") else {
        return Ok("http".into());
    };
    let path = Path::new(command.as_str().ok_or(UNSAFE)?);
    if !path.is_absolute() || path.canonicalize().map_err(|_| UNSAFE)? != path {
        return Err(UNSAFE);
    }
    let meta = path.symlink_metadata().map_err(|_| UNSAFE)?;
    if !meta.is_file() || meta.mode() & 0o111 == 0 || meta.mode() & 0o022 != 0 || meta.nlink() != 1
    {
        return Err(UNSAFE);
    }
    let bytes =
        crate::filesystem::read_bounded_regular(path, 128 * 1024 * 1024).map_err(|_| UNSAFE)?;
    Ok(format!("{:x}", Sha256::digest(bytes)))
}

pub fn add_enabled(
    body: &Value,
    receipt: &Path,
    paths: &BTreeMap<Provider, PathBuf>,
) -> Result<Value> {
    let add: Add = serde_json::from_value(body.clone()).map_err(|_| "Invalid MCP add request.")?;
    add.validate()?;
    if !add.targets.contains(&Provider::Codex) {
        return Err("Select Codex before enabling this server.");
    }
    let approval = pin(&add.entry(Provider::Codex))?;
    apply(
        Action::Add,
        body.to_string().as_bytes(),
        receipt,
        paths,
        Some(approval),
    )
}

fn verified<'a>(
    path: &Path,
    config: &'a Config,
    name: &str,
    record: &Receipt,
) -> Result<&'a Value> {
    let owner = record.targets.get(&Provider::Codex).ok_or(CHANGED)?;
    let entry = config.entries.get(name).ok_or(CHANGED)?;
    if owner.profile != profile(path) || owner.digest != fingerprint(entry) {
        return Err(CHANGED);
    }
    let add = Add {
        name: name.into(),
        targets: vec![Provider::Codex],
        transport: record.transport.clone(),
        command: entry["command"].as_str().map(String::from),
        args: entry
            .get("args")
            .map(|v| serde_json::from_value(v.clone()))
            .transpose()
            .map_err(|_| CHANGED)?
            .unwrap_or_default(),
        url: entry["url"].as_str().map(String::from),
    };
    add.validate()?;
    if add.entry(Provider::Codex) != *entry {
        return Err(CHANGED);
    }
    Ok(entry)
}

/// The review token expires if either the server definition or the actual
/// executable changes while the user is deciding.
pub fn review(receipt: &Path, path: &Path, name: &str, id: &str) -> Result<Value> {
    let registry = decode(read(receipt)?.as_deref())?;
    let record = registry
        .get(name)
        .filter(|r| r.revision == id)
        .ok_or(CHANGED)?;
    let config = Config::load(Provider::Codex, path)?;
    let mut entry = verified(path, &config, name, record)?.clone();
    let current = pin(&entry)?;
    entry["revision"] = json!(format!("{id}.{current}"));
    if current != "http" {
        entry["executable_sha256"] = json!(current);
    }
    Ok(entry)
}

pub fn set_enabled(receipt: &Path, path: &Path, name: &str, id: &str, enabled: bool) -> Result<()> {
    let _guard = storage::lock(receipt)?;
    let before = read(receipt)?;
    let mut records = decode(before.as_deref())?;
    let record = records
        .get_mut(name)
        .filter(|r| r.targets.contains_key(&Provider::Codex))
        .ok_or(CHANGED)?;
    let new = if enabled {
        let (reviewed, approved) = id.split_once('.').ok_or(CHANGED)?;
        if reviewed != record.revision {
            return Err(CHANGED);
        }
        let config = Config::load(Provider::Codex, path)?;
        let current = pin(verified(path, &config, name, record)?)?;
        if approved != current {
            return Err(CHANGED);
        }
        Some(current)
    } else {
        if id != record.revision {
            return Err(CHANGED);
        }
        None
    };
    record.codex_approval = new;
    record.revision = revision()?;
    let after = serde_json::to_vec(&records).map_err(|_| CHANGED)?;
    storage::commit(vec![Change {
        path: receipt.into(),
        before,
        after,
    }])
}

/// A native approval reserves the name and definition even if the executable
/// temporarily disappears. Discovery never opens an executable to check this.
pub fn reserved(receipt: &Path, path: &Path) -> Result<BTreeMap<String, Value>> {
    let records = decode(read(receipt)?.as_deref())?;
    let mut approvals = BTreeMap::new();
    if records
        .values()
        .any(|record| record.codex_approval.is_some())
    {
        let config = Config::load(Provider::Codex, path)?;
        for (name, record) in records {
            if record.codex_approval.is_some() {
                let entry = verified(path, &config, &name, &record)?;
                approvals.insert(name, entry.clone());
            }
        }
    }
    Ok(approvals)
}

pub struct Enabled {
    pub name: String,
    pub revision: String,
    pub entry: Value,
    pub executable_sha256: Option<String>,
}

pub fn enabled(receipt: &Path, path: &Path) -> Result<Vec<Enabled>> {
    let records = decode(read(receipt)?.as_deref())?;
    let config = Config::load(Provider::Codex, path)?;
    let mut entries = Vec::new();
    for (name, record) in records {
        let Some(approved) = record.codex_approval.as_ref() else {
            continue;
        };
        let Ok(entry) = verified(path, &config, &name, &record) else {
            continue;
        };
        if pin(entry).as_ref() != Ok(approved) {
            continue;
        }
        entries.push(Enabled {
            name,
            revision: record.revision,
            entry: entry.clone(),
            executable_sha256: (approved != "http").then(|| approved.clone()),
        });
    }
    Ok(entries)
}

/// Old desktop builds placed their own servers in the profile Codex reads
/// implicitly. Move only entries whose original receipt still matches. Keep
/// unrelated options, comments, and all unowned or changed settings intact.
pub fn isolate_profile(receipt: &Path, source: &Path, destination: &Path) -> Result<()> {
    let mut old = Config::load(Provider::Codex, source)?;
    if old.entries.is_empty() {
        return Ok(());
    }
    if read(destination)?.is_some() {
        return Err(LEGACY);
    }
    let _guard = storage::lock(receipt)?;
    let before = read(receipt)?;
    let mut records = decode(before.as_deref())?;
    for name in old.entries.keys() {
        let record = records.get_mut(name).ok_or(LEGACY)?;
        verified(source, &old, name, record).map_err(|_| LEGACY)?;
        record
            .targets
            .get_mut(&Provider::Codex)
            .ok_or(LEGACY)?
            .profile = profile(destination);
        record.codex_approval = None;
    }
    let private = toml_edit::ser::to_document(&json!({"mcp_servers":old.entries}))
        .map_err(|_| LEGACY)?
        .to_string();
    let old_change = old.clear_codex_servers()?;
    storage::commit(vec![
        Change {
            path: destination.into(),
            before: None,
            after: private.into_bytes(),
        },
        old_change,
        Change {
            path: receipt.into(),
            before,
            after: serde_json::to_vec(&records).map_err(|_| LEGACY)?,
        },
    ])
}
