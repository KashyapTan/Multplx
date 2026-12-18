//! Passive hints. Never invoke a candidate or trust this version as proof.
//! The registry independently verifies the private copy before publication.
use super::{LIMIT, Release, checked_file};
use crate::providers::version;
use std::{io::Read, os::unix::fs::MetadataExt, path::Path};

fn regular(path: &Path, executable: bool) -> Option<()> {
    let meta = checked_file(path).ok()?.metadata().ok()?;
    ((1..=LIMIT).contains(&meta.len()) && (!executable || meta.mode() & 0o111 != 0)).then_some(())
}

impl Release {
    pub(in crate::providers::registry) fn hint(id: &str, source: &Path) -> Option<String> {
        regular(source, true)?;
        let dir = source.parent()?;
        let name = source.file_name()?.to_str()?;
        let version = match id {
            "codex" if source.ends_with("bin/codex") => {
                let root = dir.parent()?;
                let manifest = checked_file(&root.join("codex-package.json")).ok()?;
                let mut data = Vec::new();
                manifest.take(4097).read_to_end(&mut data).ok()?;
                if data.len() > 4096 {
                    return None;
                }
                let json: serde_json::Value = serde_json::from_slice(&data).ok()?;
                if json["layoutVersion"] != 1
                    || json["target"] != "aarch64-apple-darwin"
                    || json["variant"] != "codex"
                    || json["entrypoint"] != "bin/codex"
                {
                    return None;
                }
                json["version"].as_str()?.to_owned()
            }
            "claude" if name == "claude" => dir.file_name()?.to_str()?.to_owned(),
            "claude" if dir.ends_with("versions") => name.to_owned(),
            "cursor" if name == "cursor-agent" => {
                regular(&dir.join("node"), true)?;
                regular(&dir.join("index.js"), false)?;
                regular(&dir.join("cursor-agent-worker-sea"), true)?;
                dir.file_name()?.to_str()?.to_owned()
            }
            _ => return None,
        };
        version::recognized(id, &version).then_some(version)
    }
}
