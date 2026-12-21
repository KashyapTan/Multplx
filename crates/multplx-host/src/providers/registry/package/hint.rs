//! Passive hints. Never invoke a candidate or trust this version as proof.
//! The registry independently verifies the installed executable before publication.
use super::{LIMIT, Release, checked_file};
use crate::providers::version;
use std::{io::Read, os::unix::fs::MetadataExt, path::Path};

fn regular(path: &Path, executable: bool) -> Option<()> {
    let meta = checked_file(path).ok()?.metadata().ok()?;
    ((1..=LIMIT).contains(&meta.len()) && (!executable || meta.mode() & 0o111 != 0)).then_some(())
}

// A standalone Claude binary can be installed without a versioned
// directory. Recognize the arm64 Mach-O executable and its embedded
// bundle identifier without invoking codesign or running the candidate.
// Neither is trusted until the signature and version checks.
fn standalone_claude(path: &Path) -> Option<String> {
    let mut header = Vec::new();
    checked_file(path)
        .ok()?
        .take(64 * 1024)
        .read_to_end(&mut header)
        .ok()?;
    let identifier = b"<string>com.anthropic.claude-code</string>";
    (header.starts_with(&[0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0x00, 0x00, 0x01])
        && header.get(12..16) == Some(&[2, 0, 0, 0])
        && header.windows(identifier.len()).any(|s| s == identifier))
    .then(|| "unversioned".into())
}

impl Release {
    pub(in crate::providers::registry) fn hint(id: &str, source: &Path) -> Option<String> {
        regular(source, true)?;
        let dir = source.parent()?;
        let name = source.file_name()?.to_str()?;
        let version = match id {
            "codex"
                if !source.ends_with("bin/codex")
                    || !dir.parent()?.join("codex-package.json").try_exists().ok()? =>
            {
                let mut header = [0; 16];
                checked_file(source).ok()?.read_exact(&mut header).ok()?;
                return (header.starts_with(&[0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1])
                    && header[12..] == [2, 0, 0, 0])
                .then(|| "unversioned".into());
            }
            "codex" => {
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
            "claude" if name == "claude" => {
                let parent = dir.file_name()?.to_str()?;
                if !version::recognized("claude", parent) {
                    return standalone_claude(source);
                }
                parent.to_owned()
            }
            "claude" if dir.ends_with("versions") => name.to_owned(),
            "cursor" if name == "cursor-agent" => {
                regular(&dir.join("node"), true)?;
                regular(&dir.join("index.js"), false)?;
                regular(&dir.join("cursor-agent-worker-sea"), true)?;
                // Homebrew keeps the archive's dist-package directory.
                // Only the version label moves up a level.
                let release = if dir.ends_with("dist-package") {
                    dir.parent()?
                } else {
                    dir
                };
                release.file_name()?.to_str()?.to_owned()
            }
            "claude" => return standalone_claude(source),
            _ => return None,
        };
        version::recognized(id, &version).then_some(version)
    }
}
