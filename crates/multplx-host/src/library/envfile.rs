//! Reviewed stdio dotenv references. Discovery resolves a display path without
//! opening it. A fresh, exact opt-in pins one file to one catalog revision.
//! Only the verified launch definition receives its transient values.
use super::{Candidate, LibraryChoice, LibraryResult, Payload, Record, Server, discovery, mcp};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path};
use zeroize::Zeroizing;

#[cfg(test)]
mod tests;

pub(super) const CHANGED: &str = "The environment file changed or is unavailable. Check the file, then review and approve it again.";
const PATH: &str = "Set envFile to a local file path without parent steps, shell expressions or hidden characters. Use a project definition for workspace paths.";
const ACCESS: &str = "Choose a regular environment file you own, up to 128 KiB, without links or group and public write access.";
const FORMAT: &str = "Use one KEY=value per setting in the environment file. Check quotes, duplicate names, expansions and value lengths.";
const MAX: u64 = 128 * 1024;

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Reference {
    pub path: String,
    pub external: bool,
}

pub(super) fn review(
    item: &mut Candidate,
    entry: &Value,
    home: Option<&Path>,
    project: Option<&Path>,
    warnings: &mut Vec<String>,
) -> LibraryResult<()> {
    let home = home.ok_or(PATH)?;
    let base = project.unwrap_or(home);
    let raw = match (entry.get("envFile"), entry.get("env_file")) {
        (Some(value), None) | (None, Some(value)) => value.as_str().ok_or(PATH)?,
        _ => return Err("Choose only one envFile or env_file setting.".into()),
    };
    let path = if let Some(rest) = raw.strip_prefix("${workspaceFolder}/") {
        project.ok_or(PATH)?.join(rest)
    } else if let Some(rest) = raw
        .strip_prefix("${userHome}/")
        .or_else(|| raw.strip_prefix("~/"))
    {
        home.join(rest)
    } else {
        base.join(raw)
    };
    let text = path.to_str().ok_or(PATH)?;
    if raw.is_empty() || raw == "." || raw.trim() != raw || raw.ends_with('/') || raw.ends_with("/.")
        || raw.contains("//") || text.len() > 1024 || !path.is_absolute()
        || path.components().any(|p| p == Component::ParentDir)
        || text.contains(['$', '`', '\\', '?', '#', '=', ':'])
        || text.chars().any(|c| c.is_control() || matches!(c, '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}'))
    {
        return Err(PATH.into());
    }
    // Normalize ./ segments lexically. Do not resolve links, consult an
    // environment variable, stat the target, or guess an alternative file.
    let normalized = path.components().collect::<std::path::PathBuf>();
    item.env_file = Some(Reference {
        path: normalized.to_str().ok_or(PATH)?.into(),
        external: !normalized.starts_with(base),
    });
    warnings.push("This server receives all settings from the selected environment file. Explicit env settings take precedence.".into());
    Ok(())
}

#[derive(Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Identity {
    device: u64,
    inode: u64,
    ctime: i64,
    nanos: i64,
    size: u64,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Pin {
    identity: Identity,
    digest: String,
}

fn identity(file: &File) -> LibraryResult<Identity> {
    let meta = file.metadata().map_err(|_| ACCESS)?;
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.mode() & 0o022 != 0
        || meta.len() > MAX
        || meta.uid() != rustix::process::geteuid().as_raw()
    {
        return Err(ACCESS.into());
    }
    Ok(Identity {
        device: meta.dev(),
        inode: meta.ino(),
        ctime: meta.ctime(),
        nanos: meta.ctime_nsec(),
        size: meta.len(),
    })
}

impl Reference {
    fn open(&self) -> LibraryResult<(File, Identity)> {
        let file = discovery::open(Path::new(&self.path), false).map_err(|_| ACCESS)?;
        let id = identity(&file)?;
        Ok((file, id))
    }

    fn read(&self, expected: Option<&Pin>, server: &mut Server) -> LibraryResult<Pin> {
        let (mut file, before) = self.open()?;
        if expected.is_some_and(|pin| pin.identity != before) {
            return Err(CHANGED.into());
        }
        let mut text = Zeroizing::new(String::new());
        file.by_ref()
            .take(MAX + 1)
            .read_to_string(&mut text)
            .map_err(|_| FORMAT)?;
        let digest = format!("{:x}", Sha256::digest(text.as_bytes()));
        if text.len() as u64 != before.size
            || identity(&file)? != before
            || self.open()?.1 != before
            || expected.is_some_and(|pin| pin.digest != digest)
        {
            return Err(CHANGED.into());
        }
        merge(server, &text)?;
        Ok(Pin {
            identity: before,
            digest,
        })
    }
}

pub(super) fn approve(candidate: &Candidate, choice: &LibraryChoice) -> LibraryResult<Option<Pin>> {
    if !choice.enabled {
        return Ok(None);
    }
    match (&candidate.env_file, choice.approve_env_file.as_deref()) {
        (None, None) => Ok(None),
        (Some(file), Some(path)) if path == file.path => {
            let mut server = candidate.server().ok_or(PATH)?.clone();
            file.read(None, &mut server).map(Some)
        }
        _ => Err("Confirm this server’s exact environment file before enabling it.".into()),
    }
}

/// Include the observed replacement in the new review revision. A second
/// file swap between re-scan and confirmation invalidates that review too.
#[derive(Serialize)]
pub(super) struct Change(Option<Identity>);

pub(super) fn change(record: &Record) -> Option<Change> {
    match (&record.copy.env_file, &record.env_file) {
        (None, None) => None,
        (Some(file), Some(pin)) => {
            let now = file.open().ok().map(|(_, id)| id);
            (now.as_ref() != Some(&pin.identity)).then_some(Change(now))
        }
        _ => Some(Change(None)),
    }
}

pub(super) fn bind(record: &Record, live: &mut Candidate) -> LibraryResult<()> {
    match (&live.env_file, &record.env_file, &mut live.payload) {
        (None, None, _) => Ok(()),
        (Some(file), Some(pin), Some(Payload::Mcp(server))) => file
            .read(Some(pin), server)
            .map(drop)
            .map_err(|_| CHANGED.into()),
        _ => Err(CHANGED.into()),
    }
}

fn merge(server: &mut Server, text: &str) -> LibraryResult<()> {
    let Server::Stdio {
        env,
        literals,
        automatic,
        ..
    } = server
    else {
        return Err(PATH.into());
    };
    let mut seen = std::collections::BTreeSet::new();
    let mut rest = text.strip_prefix('\u{feff}').unwrap_or(text);
    while !rest.trim_start().is_empty() {
        rest = rest.trim_start();
        if rest.starts_with('#') {
            rest = rest.split_once('\n').map_or("", |(_, rest)| rest);
            continue;
        }
        let line = rest.split('\n').next().unwrap_or_default();
        let (key, _) = line.split_once('=').ok_or(FORMAT)?;
        let name = key
            .strip_prefix("export ")
            .or_else(|| key.strip_prefix("export\t"))
            .unwrap_or(key)
            .trim();
        if !seen.insert(name) || seen.len() > 64 {
            return Err(FORMAT.into());
        }
        rest = rest[key.len() + 1..].trim_start_matches([' ', '\t']);
        let (value, tail) = value(rest)?;
        rest = tail;
        if value.len() > 8192 || value.contains('\0') {
            return Err(FORMAT.into());
        }
        // Never override an explicit value or a named credential mapping.
        if !env.contains_key(name) {
            let reference = format!("@{name}");
            literals.insert(reference.clone(), value);
            env.insert(name.into(), reference);
            *automatic = true;
        }
    }
    // Apply the same key protections and combined limit as ordinary env.
    mcp::validate(server)
}

// Quoted strings may span lines. Dollar signs inside single quotes are
// literal. Never source the file or evaluate shell or host substitutions.
fn value(input: &str) -> LibraryResult<(String, &str)> {
    let line = |s: &'_ str| s.find('\n').unwrap_or(s.len());
    let (value, rest) = if let Some(quote @ ('\'' | '"')) = input.chars().next() {
        let quoted = &input[1..];
        let mut escaped = false;
        let end = quoted
            .find(|c| {
                let closes = c == quote && !escaped;
                escaped = c == '\\' && !escaped;
                closes
            })
            .ok_or(FORMAT)?;
        let tail = &quoted[end + 1..];
        let suffix = tail[..line(tail)].trim();
        if !suffix.is_empty() && !suffix.starts_with('#') {
            return Err(FORMAT.into());
        }
        let content = &quoted[..end];
        let rest = &tail[line(tail)..];
        if quote == '\'' {
            return Ok((content.into(), rest));
        }
        (content.replace("\\n", "\n").replace("\\r", "\r"), rest)
    } else {
        let (raw, rest) = input.split_at(line(input));
        (
            raw.split('#').next().unwrap_or_default().trim().to_owned(),
            rest,
        )
    };
    if value.contains("${") || value.contains("$(") || value.contains('`') {
        return Err(FORMAT.into());
    }
    Ok((value, rest))
}
