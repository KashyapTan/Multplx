//! Settings and launch use the same filesystem catalogue. Discovery never
//! executes a skill, edits a provider root or follows arbitrary nested links.
use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::filesystem::{atomic_replace, read_bounded_regular};

mod import;
mod launch;
pub use import::{import, import_checked, import_with};
pub use launch::Projection;

const PROVIDERS: &[&str] = &["claude", "codex", "cursor", "pi"];
const PREFERENCES: &str = "config/skills.json";
const MAX_BYTES: usize = 1024 * 1024;
const MAX_ENTRIES: usize = 8192;
const NOTICE: &str = "Changes apply on next managed launch. Project skills apply in their own checkout. Provider menus, trust settings and existing sessions may differ.";

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Skill {
    pub id: String,
    pub name: String,
    pub description: String,
    pub path: PathBuf,
    pub source: &'static str,
    pub project: Option<PathBuf>,
    pub enabled: bool,
    pub available: bool,
    pub reason: String,
    pub aliases: BTreeSet<PathBuf>,
    pub native_providers: BTreeSet<&'static str>,
    pub providers: &'static [&'static str],
    pub explicit_only: bool,
    /// Present only for explicit desktop selection. The digest is taken
    /// from exactly the file whose metadata the user reviewed.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invocation: Option<String>,
    /// A private host may establish management authority for its own copy.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<String>,
    #[serde(skip)]
    native_disabled: bool,
    /// Match existing opt-outs only. Never advertise or project stale paths.
    #[serde(skip)]
    former_paths: Vec<PathBuf>,
}

#[derive(Serialize)]
pub struct Catalog {
    pub skills: Vec<Skill>,
    pub warnings: Vec<String>,
    pub notice: &'static str,
    #[serde(skip)]
    preferences: Preferences,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Preferences {
    disabled: BTreeSet<String>,
}

fn private_skill(path: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file() && meta.nlink() == 1)
}

fn optional_file(path: &Path) -> Result<Option<Vec<u8>>, String> {
    match fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Ok(meta) if meta.is_file() => read_bounded_regular(path, MAX_BYTES)
            .map(Some)
            .map_err(|e| e.to_string()),
        _ => Err(format!("Expected a regular file at {}", path.display())),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "kebab-case")]
struct Header {
    name: String,
    description: String,
    #[serde(default)]
    disable_model_invocation: bool,
    #[serde(skip)]
    digest: Option<String>,
}

fn header(path: &Path) -> Result<Header, String> {
    let bytes = optional_file(path)?.ok_or("Missing SKILL.md")?;
    let raw = std::str::from_utf8(&bytes).map_err(|_| "SKILL.md must be UTF-8")?;
    let mut lines = raw.trim_start_matches('\u{feff}').lines();
    if lines.next() != Some("---") {
        return Err("Missing YAML front matter".into());
    }
    let mut yaml = String::new();
    loop {
        let line = lines.next().ok_or("Unterminated YAML front matter")?;
        if line.trim_end() == "---" {
            break;
        }
        yaml.push_str(line);
        yaml.push('\n');
        if yaml.len() > 32 * 1024 {
            return Err("Front matter exceeds 32 KiB".into());
        }
    }
    let mut value: Header =
        serde_saphyr::from_str(&yaml).map_err(|_| "Expected YAML with a name and description")?;
    // Name becomes a single directory component on import and projection.
    if value.name.len() > 128
        || !value.name.starts_with(|c: char| c.is_alphanumeric())
        || !value
            .name
            .chars()
            .all(|c| c.is_alphanumeric() || "-_.".contains(c))
    {
        return Err("Invalid skill name".into());
    }
    value.description = value
        .description
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if value.description.is_empty()
        || value.description.len() > 4096
        || value.description.chars().any(char::is_control)
        || !lines.any(|line| !line.trim().is_empty())
    {
        return Err("Expected a nonempty description and instructions".into());
    }
    if bytes.len() <= 64 * 1024 && !bytes.contains(&0) {
        value.digest = Some(format!("{:x}", Sha256::digest(&bytes)));
    }
    Ok(value)
}

struct Scan {
    private: bool,
    catalog: Catalog,
    seen: BTreeMap<PathBuf, usize>,
    remaining: usize,
    origin: Option<PathBuf>,
}

impl Scan {
    fn root(
        &mut self,
        root: &Path,
        source: &'static str,
        project: Option<&Path>,
        providers: &'static [&'static str],
    ) {
        // App roots must be exact. A provider link or a checkout alias must
        // never import files from another profile or a different project.
        if self.private && root.canonicalize().is_ok_and(|path| path != root) {
            self.catalog
                .warnings
                .push("Skipped a linked skill directory".into());
            return;
        }
        let directory = match fs::read_dir(root) {
            Ok(entries) => entries,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && !root.is_symlink() => return,
            Err(_) => {
                self.catalog
                    .warnings
                    .push(format!("Cannot read {}", root.display()));
                return;
            }
        };
        let mut paths = directory
            .take(self.remaining)
            .flatten()
            .map(|e| e.path())
            .collect::<Vec<_>>();
        self.remaining -= paths.len();
        paths.sort();
        for folder in paths {
            let path = folder.join("SKILL.md");
            if !path.exists() && !path.is_symlink() {
                if folder.is_symlink() && !folder.exists() {
                    self.catalog
                        .warnings
                        .push(format!("Broken link at {}", folder.display()));
                }
                continue;
            }
            let Ok(canonical) = fs::canonicalize(&path) else {
                self.catalog
                    .warnings
                    .push(format!("Cannot resolve {}", path.display()));
                continue;
            };
            if self.private && (canonical != path || !private_skill(&canonical)) {
                self.catalog.warnings.push("Skipped a linked skill".into());
                continue;
            }
            if canonical.file_name().is_none_or(|n| n != "SKILL.md") {
                self.catalog
                    .warnings
                    .push("Skipped a link to a non-skill file".into());
                continue;
            }
            if [&path, &canonical]
                .iter()
                .any(|p| p.to_str().is_none_or(|s| s.chars().any(char::is_control)))
            {
                self.catalog
                    .warnings
                    .push("Skipped an invalid skill path".into());
                continue;
            }
            if project.is_some_and(|p| !canonical.starts_with(p)) {
                self.catalog
                    .warnings
                    .push("Skipped a skill link outside its checkout".into());
                continue;
            }
            if let Some(index) = self.seen.get(&canonical) {
                let existing = &mut self.catalog.skills[*index];
                existing.native_providers.extend(providers);
                if path != existing.path {
                    existing.aliases.insert(path);
                }
                continue;
            }
            let identity = if source == "builtin" {
                format!("builtin/{}", folder.file_name().unwrap().to_string_lossy())
            } else if let Some(project) = project {
                // Worktrees read only their actual revision. Preferences use
                // the registered checkout and relative source path.
                self.origin
                    .as_deref()
                    .unwrap_or(project)
                    .join(path.strip_prefix(project).unwrap())
                    .display()
                    .to_string()
            } else {
                canonical.display().to_string()
            };
            let id = format!("{:x}", Sha256::digest(identity));
            let parsed = header(&canonical);
            let invocation = parsed
                .as_ref()
                .ok()
                .filter(|_| {
                    self.private
                        && matches!(source, "custom" | "project")
                        && !self.catalog.preferences.disabled.contains(&id)
                })
                .and_then(|h| {
                    h.digest
                        .as_ref()
                        .map(|digest| format!("skill_{id}_{digest}_{}", h.name))
                });
            let (name, description, explicit_only, reason) = match parsed {
                Ok(h) => (
                    h.name,
                    h.description,
                    h.disable_model_invocation,
                    String::new(),
                ),
                Err(reason) => (
                    folder.file_name().unwrap().to_string_lossy().into_owned(),
                    String::new(),
                    false,
                    reason,
                ),
            };
            let available = reason.is_empty();
            self.seen
                .insert(canonical.clone(), self.catalog.skills.len());
            self.catalog.skills.push(Skill {
                enabled: available && !self.catalog.preferences.disabled.contains(&id),
                id,
                name,
                description,
                source,
                project: project.map(Path::to_owned),
                available,
                reason,
                explicit_only,
                invocation,
                revision: None,
                native_disabled: false,
                former_paths: Vec::new(),
                native_providers: providers.iter().copied().collect(),
                providers: if available { PROVIDERS } else { &[] },
                aliases: (path != canonical).then_some(path).into_iter().collect(),
                path: canonical,
            });
        }
    }

    fn local(&mut self, path: &Path, source: &'static str) {
        let project = (source == "project").then_some(path);
        self.root(
            &path.join(".agents/skills"),
            source,
            project,
            &["codex", "cursor", "pi"],
        );
        self.root(
            &path.join(".claude/skills"),
            source,
            project,
            &["claude", "cursor"],
        );
        self.root(&path.join(".cursor/skills"), source, project, &["cursor"]);
        self.root(&path.join(".codex/skills"), source, project, &["cursor"]);
        if !self.private {
            self.root(&path.join(".pi/skills"), source, project, &["pi"]);
        }
    }
}

fn env_path(key: &str) -> Option<PathBuf> {
    env::var_os(key)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
}

impl Catalog {
    pub fn primary(runtime: &Path, home: &Path) -> Result<Self, String> {
        if let Some(catalog) = Self::worker(runtime, home)? {
            return Ok(catalog);
        }
        let projects = env_path("MX_WORKSPACE_PROJECT_PATH")
            .into_iter()
            .collect::<Vec<_>>();
        Self::scoped(runtime, home, &projects, None)
    }

    pub fn worker(runtime: &Path, home: &Path) -> Result<Option<Self>, String> {
        if env::var_os("MX_TASK_ID").is_none() {
            return Ok(None);
        }
        let Some(value) = env::var_os("MX_SKILL_SCOPE") else {
            return Ok(None);
        };
        let (projects, origin): (Vec<PathBuf>, Option<PathBuf>) =
            serde_json::from_slice(value.as_encoded_bytes())
                .map_err(|_| "Invalid skill project scope")?;
        Self::scoped(runtime, home, &projects, origin).map(Some)
    }

    /// The root home owns preferences even for nested workers with private homes.
    pub fn discover(runtime: &Path, home: &Path, projects: &[PathBuf]) -> Result<Self, String> {
        Self::load(runtime, home, projects, None, false)
    }

    pub fn scoped(
        runtime: &Path,
        home: &Path,
        projects: &[PathBuf],
        origin: Option<PathBuf>,
    ) -> Result<Self, String> {
        Self::load(runtime, home, projects, origin, true)
    }

    fn load(
        runtime: &Path,
        home: &Path,
        projects: &[PathBuf],
        origin: Option<PathBuf>,
        assignment: bool,
    ) -> Result<Self, String> {
        let user = env_path("HOME");
        let mut globals = Vec::new();
        if let Some(user) = user {
            globals.push((
                user.join(".agents/skills"),
                "global",
                &["codex", "cursor", "pi"][..],
            ));
            for (source, key, default, providers) in [
                ("codex", "CODEX_HOME", ".codex", &["codex", "cursor"][..]),
                (
                    "claude",
                    "CLAUDE_CONFIG_DIR",
                    ".claude",
                    &["claude", "cursor"],
                ),
                ("cursor", "CURSOR_CONFIG_DIR", ".cursor", &["cursor"]),
                ("pi", "PI_CODING_AGENT_DIR", ".pi/agent", &["pi"]),
            ] {
                let root = env_path(key)
                    .unwrap_or_else(|| user.join(default))
                    .join("skills");
                if source == "codex" {
                    globals.push((root.join(".system"), source, &["codex"]));
                }
                globals.push((root, source, providers));
            }
        }
        globals.push((PathBuf::from("/etc/codex/skills"), "codex", &["codex"]));
        let mut catalog = Self::scan(runtime, home, projects, globals, origin.clone())?;
        catalog.respect_native(runtime, projects, origin.as_deref(), assignment);
        Ok(catalog)
    }

    /// App-owned profiles only. The desktop app does not inherit global
    /// configuration, environment overrides or the system-wide catalog.
    pub fn private(
        runtime: &Path,
        home: &Path,
        projects: &[PathBuf],
        profiles: &[(&'static str, PathBuf)],
    ) -> Result<Self, String> {
        let mut roots = Vec::new();
        for (provider, dir) in profiles {
            let providers = match *provider {
                "codex" => &["codex"][..],
                "claude" => &["claude"][..],
                "cursor" => &["cursor"][..],
                _ => return Err("Unsupported skill profile".into()),
            };
            let skills = dir.join("skills");
            if *provider == "codex" {
                roots.push((skills.join(".system"), *provider, providers));
            }
            roots.push((skills, *provider, providers));
        }
        Self::scan_sources(runtime, home, projects, roots, None, true)
    }

    fn scan(
        runtime: &Path,
        home: &Path,
        projects: &[PathBuf],
        globals: Vec<(PathBuf, &'static str, &'static [&'static str])>,
        origin: Option<PathBuf>,
    ) -> Result<Self, String> {
        Self::scan_sources(runtime, home, projects, globals, origin, false)
    }

    fn scan_sources(
        runtime: &Path,
        home: &Path,
        projects: &[PathBuf],
        globals: Vec<(PathBuf, &'static str, &'static [&'static str])>,
        origin: Option<PathBuf>,
        private: bool,
    ) -> Result<Self, String> {
        let preferences = optional_file(&home.join(PREFERENCES))?
            .map(|bytes| serde_json::from_slice(&bytes))
            .transpose()
            .map_err(|_| "Invalid config/skills.json. Settings were retained.")?
            .unwrap_or_default();
        let mut scan = Scan {
            private,
            catalog: Catalog {
                skills: vec![],
                warnings: vec![],
                notice: NOTICE,
                preferences,
            },
            seen: BTreeMap::new(),
            remaining: MAX_ENTRIES,
            origin,
        };
        if private {
            scan.root(&runtime.join(".agents/skills"), "builtin", None, &[]);
        } else {
            let assets = crate::paths::cli_runtime(runtime);
            scan.local(&assets, "builtin");
            if assets != runtime {
                // Only paths belonging to a discovered built-in had an old
                // source location. Never scan the developer checkout for it.
                for skill in &mut scan.catalog.skills {
                    skill.former_paths = std::iter::once(&skill.path)
                        .chain(&skill.aliases)
                        .filter_map(|path| path.strip_prefix(&assets).ok())
                        .map(|suffix| runtime.join(suffix))
                        .collect();
                }
            }
        }
        scan.root(&home.join("config/skills"), "custom", None, &[]);
        if !private && runtime != home {
            scan.local(home, "home");
        }
        for (root, source, providers) in globals {
            scan.root(&root, source, None, providers);
        }
        for project in projects {
            scan.local(project, "project");
        }
        if scan.remaining == 0 {
            scan.catalog
                .warnings
                .push("Skill scan reached the 8192 entry limit".into());
        }
        let mut catalog = scan.catalog;
        let mut names = BTreeMap::new();
        for skill in &catalog.skills {
            *names.entry(skill.name.clone()).or_insert(0) += 1;
        }
        for skill in &mut catalog.skills {
            if skill.available && names[&skill.name] > 1 {
                skill.reason = "Duplicate name. Select by path to avoid ambiguity.".into();
            }
        }
        Ok(catalog)
    }

    pub fn set_enabled(&mut self, home: &Path, id: &str, enabled: bool) -> Result<(), String> {
        let row = self
            .skills
            .iter_mut()
            .find(|s| s.id == id)
            .ok_or("Unknown skill. Refresh the list.")?;
        if !row.available {
            return Err(row.reason.clone());
        }
        if enabled {
            self.preferences.disabled.remove(id);
        } else {
            self.preferences.disabled.insert(id.to_owned());
        }
        let bytes = serde_json::to_vec_pretty(&self.preferences).map_err(|e| e.to_string())?;
        if bytes.len() > MAX_BYTES {
            return Err("Skill preferences exceed 1 MiB".into());
        }
        atomic_replace(home.join(PREFERENCES), &bytes, 0o600).map_err(|e| e.to_string())?;
        row.enabled = enabled;
        Ok(())
    }
}

#[cfg(test)]
mod tests;
