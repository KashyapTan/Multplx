//! Read-only inspection of reviewed skill bundles. Only an approved provider
//! execution may request a temporary working copy, outside provider search paths.
mod delivery;
mod links;
mod privacy;
mod viewer;
use super::{Approved, Candidate, Payload, Skill, discovery};
pub(crate) use delivery::{Bundles, Delivery, attachment, read, selected};
use multplx_core::mcp::visible;
pub(crate) use privacy::{private_file, private_header, sensitive, sensitive_arguments};
use rustix::fs::Dir;
use serde::{Deserialize, de::IgnoredAny};
use sha2::{Digest, Sha256};
use std::fs::File;
use std::{collections::BTreeMap, io::Read, os::unix::fs::MetadataExt, path::Path};
pub(crate) use viewer::{preview_document, preview_folder};

#[cfg(test)]
mod tests;

const TOTAL_BYTES: u64 = 16 * 1024 * 1024;
const BUNDLE_BYTES: u64 = 2 * 1024 * 1024;
const DOC_BYTES: u64 = 64 * 1024;
const DOC: &str = "SKILL.md";
const POLICY: &str = "agents/openai.yaml";
const UNSAFE: &str =
    "Use a readable folder of regular text files without links or shared write access.";
const LIMIT: &str = "Keep SKILL.md within 64 KiB and the skill within 2 MiB of text, 16 MiB total, 512 entries and 16 folder levels.";
const BINARY: &str = "Use UTF-8 files or non-executable image, font, PDF or office document assets. Keep native programs outside the skill.";
const RESTRICTED: &str =
    "Remove hidden settings, plugin manifests and automatic hooks. Helpers can be kept in scripts.";
const HEADER: &str =
    "Use valid YAML frontmatter with a name and description, followed by instructions.";
pub(crate) const PRIVACY: &str = "Keep credentials and .env files outside the skill. Replace embedded values with environment variable or Keychain references. Use placeholders in .env.example, then rescan.";
const UNAVAILABLE: &str = "This skill or reference is unavailable for this request.";

type Check<T> = Result<T, &'static str>;

#[derive(Deserialize)]
#[serde(rename_all = "kebab-case")]
struct Header {
    name: String,
    description: String,
    #[serde(default)]
    disable_model_invocation: bool,
    user_invocable: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    #[serde(rename = "interface")]
    _interface: Option<IgnoredAny>,
    policy: Option<Policy>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Policy {
    allow_implicit_invocation: bool,
}

fn safe_component(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && !matches!(name, "." | "..")
        && name
            .chars()
            .all(|c| c.is_alphanumeric() || "._- @()".contains(c))
        && !sensitive(name)
}

fn inline_text(path: &str) -> bool {
    matches!(path, DOC | POLICY | "LICENSE" | "NOTICE")
        || matches!(
            path.rsplit_once('.')
                .map(|(_, ext)| ext.to_ascii_lowercase())
                .as_deref(),
            Some("txt" | "md" | "markdown" | "csv" | "tsv" | "rst")
        )
}

// Opaque resources are never instructions. Recognize common document and
// media signatures independently of an untrusted file extension. Never unpack.
fn asset(path: &str, bytes: &[u8]) -> bool {
    [
        b"\x89PNG\r\n\x1a\n".as_slice(),
        b"\xff\xd8\xff",
        b"GIF87a",
        b"GIF89a",
        b"%PDF-",
        b"wOFF",
        b"wOF2",
        b"OTTO",
        b"\x00\x01\x00\x00",
    ]
    .iter()
    .any(|prefix| bytes.starts_with(prefix))
        || (bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP"))
        || (bytes.starts_with(b"PK\x03\x04")
            && matches!(
                path.to_ascii_lowercase().rsplit('.').next(),
                Some(
                    "docx"
                        | "dotx"
                        | "xlsx"
                        | "xltx"
                        | "pptx"
                        | "potx"
                        | "odt"
                        | "ods"
                        | "odp"
                        | "ott"
                        | "ots"
                        | "otp"
                )
            ))
}

struct Bundle {
    inspecting: Option<String>,
    links: BTreeMap<String, String>,
    assets: BTreeMap<String, String>,
    asset_bytes: BTreeMap<String, Vec<u8>>,
    total: u64,
    files: BTreeMap<String, String>,
    executable: Vec<String>,
    entries: usize,
    remaining: u64,
}

impl Bundle {
    fn empty() -> Self {
        Self {
            inspecting: None,
            links: BTreeMap::new(),
            total: TOTAL_BYTES,
            assets: BTreeMap::new(),
            asset_bytes: BTreeMap::new(),
            files: BTreeMap::new(),
            entries: 512,
            executable: Vec::new(),
            remaining: BUNDLE_BYTES,
        }
    }

    fn resource(&mut self, key: String, bytes: Vec<u8>) {
        self.assets
            .insert(key.clone(), format!("{:x}", Sha256::digest(&bytes)));
        self.asset_bytes.insert(key, bytes);
    }

    fn collect(&mut self, root: &File, prefix: &str, depth: usize) -> Check<()> {
        if depth > 16 {
            return Err(LIMIT);
        }
        let dir = discovery::open_relative(root, Path::new(prefix), true).map_err(|_| UNSAFE)?;
        for entry in Dir::read_from(&dir).map_err(|_| UNSAFE)? {
            let entry = entry.map_err(|_| UNSAFE)?;
            let name = entry.file_name().to_str().map_err(|_| UNSAFE)?;
            if matches!(name, "." | "..") {
                continue;
            }
            self.entries = self.entries.checked_sub(1).ok_or(LIMIT)?;
            if matches!(name, ".DS_Store" | "__pycache__" | ".gitignore") {
                continue;
            }
            self.inspecting = None;
            if private_file(name) {
                return Err(PRIVACY);
            }
            let lower = name.to_ascii_lowercase();
            if !safe_component(name)
                || (name.starts_with('.')
                    && !matches!(
                        lower.as_str(),
                        ".env.example" | ".env.template" | ".env.sample"
                    ))
                || matches!(
                    lower.as_str(),
                    "hooks" | "plugins" | "plugin.json" | "hooks.json"
                )
            {
                return Err(RESTRICTED);
            }
            let key = format!("{prefix}{name}");
            if key.len() > 256 {
                return Err(UNSAFE);
            }
            if let Some(target) = links::target(&dir, name, &key)? {
                self.links.insert(key, target);
                continue;
            }
            self.inspecting = Some(key.clone());
            let path = Path::new(&key);
            if discovery::open_relative(root, path, true).is_ok() {
                self.collect(root, &format!("{key}/"), depth + 1)?;
                continue;
            }
            let file = discovery::open_relative(root, path, false).map_err(|_| UNSAFE)?;
            let meta = file.metadata().map_err(|_| UNSAFE)?;
            if meta.mode() & 0o7000 != 0 {
                return Err(UNSAFE);
            }
            if meta.mode() & 0o111 != 0 {
                self.executable.push(key.clone());
            }
            if meta.len() > self.total || (key == DOC && meta.len() > DOC_BYTES) {
                return Err(LIMIT);
            }
            let mut bytes = Vec::new();
            file.take(meta.len() + 1)
                .read_to_end(&mut bytes)
                .map_err(|_| UNSAFE)?;
            if bytes.len() as u64 != meta.len() {
                return Err(UNSAFE);
            }
            self.total -= meta.len();
            if asset(&key, &bytes) {
                if meta.mode() & 0o111 != 0 || matches!(key.as_str(), DOC | POLICY) {
                    return Err(BINARY);
                }
                if sensitive(&String::from_utf8_lossy(&bytes)) {
                    return Err(PRIVACY);
                }
                self.resource(key, bytes);
                continue;
            }
            self.remaining = self.remaining.checked_sub(meta.len()).ok_or(LIMIT)?;
            let text = String::from_utf8(bytes).map_err(|_| BINARY)?;
            if text
                .chars()
                .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
            {
                return Err(BINARY);
            }
            let helper = !matches!(key.as_str(), DOC | POLICY)
                && (meta.mode() & 0o111 != 0
                    || key.starts_with("scripts/")
                    || text.trim_start().starts_with("#!")
                    || (!inline_text(&key) && !lower.ends_with(".sql")));
            if privacy::check(&text, helper) {
                return Err(PRIVACY);
            }
            if inline_text(&key) && text.contains("!`") {
                return Err(RESTRICTED);
            }
            // Store only digests of helper code and opaque resources in
            // the catalog, never their source, paths to secrets or outputs.
            if helper {
                self.resource(key, text.into_bytes());
            } else if self.files.insert(key, text).is_some() {
                return Err(UNSAFE);
            }
        }
        Ok(())
    }

    fn parse(mut self, item: &mut Candidate) -> Check<()> {
        item.detail = "Check SKILL.md and its frontmatter.".into();
        let raw = self.files.remove(DOC).ok_or("Missing SKILL.md.")?;
        let mut lines = raw.trim_start_matches('\u{feff}').lines();
        if lines.next() != Some("---") {
            return Err(HEADER);
        }
        let mut yaml = String::new();
        loop {
            let line = lines.next().ok_or(HEADER)?;
            if line.trim_end() == "---" {
                break;
            }
            yaml.push_str(line);
            yaml.push('\n');
            if yaml.len() > 32 * 1024 {
                return Err(HEADER);
            }
        }
        let keys: BTreeMap<String, IgnoredAny> =
            serde_saphyr::from_str(&yaml).map_err(|_| HEADER)?;
        let mut extended = false;
        for key in keys.keys() {
            match key.as_str() {
                "name"
                | "description"
                | "disable-model-invocation"
                | "user-invocable"
                | "metadata"
                | "license"
                | "argument-hint" => (),
                "hooks" => {
                    return Err(
                        "Remove automatic hooks. Use a helper script with provider approval instead.",
                    );
                }
                "allowed-tools" | "disallowed-tools" | "tools" | "permissions" => {
                    return Err(
                        "Tool rules cannot be transferred. Keep the skill in its original provider or remove these rules from a separate copy.",
                    );
                }
                "paths" | "context" | "agent" | "model" | "shell" => {
                    return Err(
                        "This skill requires a specific execution context. Use its original provider or remove that setting from a separate copy.",
                    );
                }
                _ => extended = true,
            }
        }
        let header: Header = serde_saphyr::from_str(&yaml).map_err(|_| HEADER)?;
        let summary = header
            .description
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        let instructions = lines.collect::<Vec<_>>().join("\n");
        if !visible(&header.name)
            || !header.name.starts_with(|c: char| c.is_ascii_alphanumeric())
            || summary.is_empty()
            || summary.len() > 4096
            || summary.chars().any(char::is_control)
            || instructions.trim().is_empty()
        {
            return Err(HEADER);
        }
        if sensitive(&header.name) || sensitive(&summary)
            || summary.chars().any(|c| matches!(c, '\u{061c}' | '\u{200e}' | '\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
        {
            return Err(PRIVACY);
        }
        item.name = header.name;
        item.summary = if summary.contains("/Users/") || summary.contains("/home/") {
            "Description hidden for privacy.".into()
        } else {
            summary
        };
        item.manual = header.disable_model_invocation;
        if header.user_invocable == Some(false) {
            return Err(
                "This skill does not allow user invocation. Leave it in the original provider.",
            );
        }
        let policy = self.files.remove(POLICY);
        if let Some(policy) = &policy {
            let config: Config = serde_saphyr::from_str(policy).map_err(
                |_| "Check policy and tool dependencies in agents/openai.yaml. Keep provider-specific rules with the original provider.",
            )?;
            item.manual |= config.policy.is_some_and(|p| !p.allow_implicit_invocation);
        }
        let bundled = !self.links.is_empty()
            || extended
            || !self.assets.is_empty()
            || !self.executable.is_empty()
            || self.files.keys().any(|key| !inline_text(key))
            || self.remaining < BUNDLE_BYTES - DOC_BYTES;
        let files = self
            .files
            .keys()
            .chain(self.assets.keys())
            .map(|path| {
                if self.executable.contains(path) {
                    format!("{path} (executable)")
                } else {
                    path.clone()
                }
            })
            .collect::<Vec<_>>();
        if files.iter().map(|s| s.len() + 4).sum::<usize>() > 56 * 1024 {
            return Err(
                "Shorten the bundled filenames or split these references into smaller skills.",
            );
        }
        item.detail = if files.is_empty() {
            "SKILL.md instructions only".into()
        } else {
            format!("SKILL.md · References · {}", files.join(", "))
        };
        if extended {
            item.warnings.push("Additional frontmatter is kept as metadata. It does not change the destination’s settings.".into());
        }
        if !self.links.is_empty() {
            item.warnings.push(format!("{} internal file link(s) will be materialized from the reviewed files in this skill.", self.links.len()));
        }
        let scripts = files
            .iter()
            .filter(|s| s.starts_with("scripts/") || s.ends_with(" (executable)"))
            .count();
        let sql = files
            .iter()
            .filter(|s| s.to_ascii_lowercase().ends_with(".sql"))
            .count();
        if scripts > 0 || sql > 0 {
            item.warnings.push(format!("Review {scripts} script or executable file(s) and {sql} SQL reference(s). Verify any external dependencies and credential references in the source before enabling."));
        }
        if bundled && !files.is_empty() {
            item.warnings.push("Files are copied to a temporary folder at use. Import never runs helpers. Provider permissions still apply.".into());
        }
        item.payload = Some(Payload::Skill(Skill {
            policy,
            assets: self.assets,
            asset_bytes: self.asset_bytes,
            instructions,
            references: self.files,
            executable: self.executable,
            preview_document: (!bundled).then(|| raw.clone()),
            document: bundled.then_some(raw),
        }));
        Ok(())
    }
}

pub(crate) fn inspect(dir: &Path) -> Candidate {
    match discovery::open(dir, true) {
        Ok(pinned) => inspect_at(dir, &pinned),
        Err(_) => Candidate {
            blocked: Some(UNSAFE.into()),
            ..Default::default()
        },
    }
}

pub(crate) fn inspect_at(dir: &Path, pinned: &File) -> Candidate {
    let mut item = Candidate {
        kind: "skill".into(),
        name: dir
            .file_name()
            .and_then(|name| name.to_str())
            .filter(|name| visible(name) && !sensitive(name))
            .unwrap_or("Hidden skill")
            .into(),
        ..Default::default()
    };
    let mut bundle = Bundle::empty();
    let result = bundle
        .collect(pinned, "", 0)
        .inspect_err(|reason| {
            if let Some(path) = &bundle.inspecting {
                if *reason == PRIVACY {
                    item.recovery_file = Some(path.clone());
                }
                item.detail = format!("Check {path} in the source skill folder.");
            }
        })
        .and_then(|()| {
            bundle.materialize_links()?;
            bundle.executable.sort_unstable();
            // Keep prior fingerprints byte-for-byte for plain text imports.
            item.fingerprint = if !bundle.links.is_empty() {
                super::digest(&(
                    &bundle.files,
                    &bundle.executable,
                    &bundle.assets,
                    &bundle.links,
                ))
            } else if bundle.executable.is_empty() && bundle.assets.is_empty() {
                super::digest(&bundle.files)
            } else {
                super::digest(&(&bundle.files, &bundle.executable, &bundle.assets))
            }
            .map_err(|_| UNSAFE)?;
            bundle.parse(&mut item)
        });
    item.blocked = result.err().map(str::to_owned);
    item
}

pub(crate) fn invocation(id: &str, revision: &str, name: &str) -> String {
    format!("skill_{id}_{revision}_{name}")
}

/// If a Codex policy is present,
/// never hint a manual skill during launch, even when parsing fails.
fn explicit_policy(dir: &Path) -> bool {
    let file = match discovery::open(&dir.join(POLICY), false) {
        Ok(file) => file,
        Err(error) => return error.kind() != std::io::ErrorKind::NotFound,
    };
    let mut text = String::new();
    if file.take(65537).read_to_string(&mut text).is_err() || text.len() > 65536 {
        return true;
    }
    match serde_saphyr::from_str::<Config>(&text) {
        Ok(config) => config
            .policy
            .is_some_and(|policy| !policy.allow_implicit_invocation),
        Err(_) => true,
    }
}

/// A registered project's files already appear in the older Skills tab.
/// Once reviewed, do not offer the same origin via an unscoped legacy token
/// (including a stale draft) or re-advertise its name on worker launch.
pub(crate) fn apply_legacy_policy(
    root: &Path,
    rows: &mut Vec<multplx_core::skills::Skill>,
    registered: Option<&Path>,
    recipient: Option<&Path>,
) {
    let mut policies = BTreeMap::new();
    rows.retain_mut(|row| {
        if !matches!(row.source, "custom" | "project") {
            return true;
        }
        let Some(dir) = row.path.parent() else {
            return false;
        };
        row.explicit_only |= explicit_policy(dir);
        if row.source == "custom" {
            // A personal, manually added copy also respects project opt-outs.
            let mut candidate = Candidate {
                source: "shared".into(),
                name: row.name.clone(),
                ..Default::default()
            };
            for base in [registered, recipient].into_iter().flatten() {
                let policy = policies
                    .entry(base.to_owned())
                    .or_insert_with(|| discovery::project_skill_policy(base));
                policy.skill(dir, &mut candidate);
                if candidate.disabled || candidate.blocked.is_some() {
                    return false;
                }
                row.explicit_only |= candidate.manual;
            }
        }
        true
    });
    if !rows.iter().any(|row| row.source == "project") {
        return;
    }
    let catalog = super::disk::load(root);
    rows.retain_mut(|row| {
        if row.source != "project" {
            return true;
        }
        let (Ok(catalog), Some(checkout), Some(dir)) =
            (&catalog, row.project.as_deref(), row.path.parent())
        else {
            return false;
        };
        let Some(name) = dir.file_name().and_then(|n| n.to_str()) else {
            return false;
        };
        let Some(relative) = dir.parent().and_then(|p| p.strip_prefix(checkout).ok()) else {
            return false;
        };
        let project = registered.unwrap_or(checkout);
        let mut candidate = Candidate {
            source: match relative.to_str() {
                Some(".codex/skills") => "codex",
                Some(".cursor/skills") => "cursor",
                Some(".claude/skills") => "claude",
                _ => "shared",
            }
            .into(),
            name: row.name.clone(),
            ..Default::default()
        };
        for base in [project, checkout] {
            let policy = policies
                .entry(base.to_owned())
                .or_insert_with(|| discovery::project_skill_policy(base));
            policy.skill(&base.join(relative).join(name), &mut candidate);
            if candidate.disabled || candidate.blocked.is_some() {
                return false;
            }
            row.explicit_only |= candidate.manual;
            if checkout == project {
                break;
            }
        }
        let id = discovery::origin(&project.join(relative), name, Some(project));
        !catalog
            .saved
            .values()
            .any(|r| r.copy.project && r.copy.kind == "skill" && r.copy.origin == id)
    });
}
