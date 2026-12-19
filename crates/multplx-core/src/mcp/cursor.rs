//! Older desktop builds stored inactive MCP definitions in the private
//! Cursor launch profile. Cursor can start them even when ACP specifies no
//! servers. Move only an intact file created by the desktop Settings writer.
use super::*;
use rustix::fs::{CWD, RenameFlags, renameat_with};

const REVIEW: &str = "The private Cursor MCP file changed. Review it before connecting Cursor.";

pub fn isolate_profile(receipt: &Path, source: &Path, destination: &Path) -> Result<()> {
    if read(source)?.is_none() && read(destination)?.is_none() {
        return Ok(());
    }
    let _guard = storage::lock(receipt)?;
    let before = read(receipt)?.ok_or(REVIEW)?;
    let mut records = decode(Some(&before))?;
    let old = profile(source);
    let new = profile(destination);
    let owned = records
        .iter_mut()
        .filter_map(|(name, r)| r.targets.get_mut(&Provider::Cursor).map(|o| (name, o)))
        .filter(|(_, owner)| owner.profile == old)
        .collect::<Vec<_>>();
    let original = read(source)?;
    // If the process died between rename and receipt publication, reverify
    // the displaced file in its new location before finishing the edit.
    if original.is_none() && owned.is_empty() {
        return Ok(());
    }
    let path = if original.is_some() {
        source
    } else {
        destination
    };
    let config = Config::load(Provider::Cursor, path)?;
    let bytes = config.before.ok_or(REVIEW)?;
    let value: Value = serde_json::from_slice(&bytes).map_err(|_| REVIEW)?;
    if value != json!({"mcpServers":config.entries})
        || config.entries.len() != owned.len()
        || (owned.is_empty() && bytes != b"{\n  \"mcpServers\": {}\n}\n")
    {
        return Err(REVIEW);
    }
    for (name, owner) in owned {
        if fingerprint(config.entries.get(name).ok_or(REVIEW)?) != owner.digest {
            return Err(REVIEW);
        }
        owner.profile.clone_from(&new);
    }
    if original.is_some() {
        if read(destination)?.is_some() || read(source)?.as_ref() != Some(&bytes) {
            return Err(REVIEW);
        }
        renameat_with(CWD, source, CWD, destination, RenameFlags::NOREPLACE).map_err(|_| REVIEW)?;
    }
    if read(destination)?.as_ref() != Some(&bytes) || read(source)?.is_some() {
        return Err(REVIEW);
    }
    storage::commit(vec![Change {
        path: receipt.into(),
        before: Some(before),
        after: serde_json::to_vec(&records).map_err(|_| REVIEW)?,
    }])
}
