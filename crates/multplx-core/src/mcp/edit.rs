//! Direct desktop review of an owned definition. Check every target before
//! exposing any fields or preparing a single atomic replacement.
use super::*;

const STALE: &str = "This server or its profile changed. Refresh and review the original settings.";
const CONFLICT: &str =
    "A selected profile already defines this server. Existing entries are preserved.";

struct Definition {
    body: Value,
    configs: BTreeMap<Provider, Config>,
}

impl Definition {
    fn load(
        registry: &Registry,
        paths: &BTreeMap<Provider, PathBuf>,
        name: &str,
        revision: &str,
    ) -> Result<Self> {
        let record = registry
            .get(name)
            .filter(|r| r.revision == revision)
            .ok_or(STALE)?;
        let mut configs = BTreeMap::new();
        let mut body = json!({
            "name":name, "transport":record.transport,
            "targets":record.targets.keys().collect::<Vec<_>>()
        });
        for (&provider, owner) in &record.targets {
            let path = paths.get(&provider).ok_or(STALE)?;
            let config = Config::load(provider, path)?;
            let entry = config.entries.get(name).ok_or(STALE)?;
            if profile(path) != owner.profile || fingerprint(entry) != owner.digest {
                return Err(STALE);
            }
            if configs.is_empty() {
                for field in ["url", "command", "args"] {
                    if let Some(value) = entry.get(field) {
                        body[field] = value.clone();
                    }
                }
            }
            configs.insert(provider, config);
        }
        let add: Add = serde_json::from_value(body.clone()).map_err(|_| STALE)?;
        add.validate()?;
        for (&provider, config) in &configs {
            if add.entry(provider) != config.entries[name] {
                return Err(STALE);
            }
        }
        Ok(Self { body, configs })
    }
}

/// Never return unowned provider fields. Editing does not require the old
/// executable to still be installed or grant access to its replacement.
pub fn read_owned(
    receipt: &Path,
    paths: &BTreeMap<Provider, PathBuf>,
    name: &str,
    revision: &str,
) -> Result<Value> {
    let registry = decode(read(receipt)?.as_deref())?;
    let mut definition = Definition::load(&registry, paths, name, revision)?.body;
    definition["revision"] = json!(revision);
    Ok(definition)
}

pub fn edit_owned(
    receipt: &Path,
    paths: &BTreeMap<Provider, PathBuf>,
    name: &str,
    revision: &str,
    body: &Value,
) -> Result<()> {
    if body.to_string().len() > 65536 {
        return Err("MCP request exceeds 64 KiB.");
    }
    let add: Add = serde_json::from_value(body.clone()).map_err(|_| "Invalid MCP edit request.")?;
    add.validate()?;
    if add.name != name {
        return Err(STALE);
    }

    let _guard = storage::lock(receipt)?;
    let before = read(receipt)?;
    let mut registry = decode(before.as_deref())?;
    let mut original = Definition::load(&registry, paths, name, revision)?;
    let mut changes = vec![];
    let mut targets = BTreeMap::new();
    for &provider in &add.targets {
        let path = paths
            .get(&provider)
            .ok_or("Unsupported provider profile.")?;
        let owned = original.configs.remove(&provider);
        let mut config = match owned {
            Some(config) => config,
            None => Config::load(provider, path)?,
        };
        if config.entries.keys().any(|existing| {
            key(existing) == key(name)
                && (existing != name || !registry[name].targets.contains_key(&provider))
        }) {
            return Err(CONFLICT);
        }
        let entry = add.entry(provider);
        targets.insert(
            provider,
            Ownership {
                profile: profile(path),
                digest: fingerprint(&entry),
            },
        );
        changes.push(config.edit(name, Some(entry))?);
    }
    for (_, mut config) in original.configs {
        changes.push(config.edit(name, None)?);
    }
    registry.insert(
        name.into(),
        Receipt {
            revision: codex::revision()?,
            codex_approval: None,
            transport: add.transport,
            targets,
        },
    );
    changes.push(Change {
        path: receipt.into(),
        before,
        after: serde_json::to_vec(&registry).map_err(|_| "Cannot encode ownership record.")?,
    });
    storage::commit(changes)
}
