//! Read-only inventory. The only environment values consulted here locate
//! profile roots. Scanning never probes a server or invokes a provider.
mod files;
mod links;
mod plugins;
mod policy;
mod servers;
#[cfg(test)]
mod tests;

use super::{Candidate, Scan, local, skills};
pub(crate) use files::open;
pub(super) use files::open_relative;
use multplx_core::mcp::visible;
use policy::Policy;
use serde_json::Value;
pub(super) use servers::candidate as server_candidate;
pub(crate) use servers::sensitive as sensitive_server_argument;
use sha2::{Digest, Sha256};
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

const MAX_ITEMS: usize = 256;
const MAX_BYTES: usize = 16 * 1024 * 1024;
const LIMIT: &str = "The library scan reached its size limit. Some items were skipped.";

#[derive(Default, serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Overrides {
    codex: Option<PathBuf>,
    claude: Option<PathBuf>,
    cursor: Option<PathBuf>,
}

impl Overrides {
    fn for_home(home: &Path) -> Self {
        // Never read the operator's profiles while scanning a fixture home.
        if std::env::home_dir().as_deref() != Some(home)
            || cfg!(test)
            || cfg!(feature = "host-fixtures")
        {
            return Self::default();
        }
        std::env::var("MULTPLX_DISCOVERY_PROFILES")
            .ok()
            .filter(|s| s.len() < 8192)
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }
}

struct Root {
    source: &'static str,
    dir: PathBuf,
    project: bool,
    custom: bool,
}

impl Root {
    fn standard(base: &Path, project: bool) -> Vec<Self> {
        [
            ("codex", ".codex"),
            ("claude", ".claude"),
            ("cursor", ".cursor"),
            ("shared", ".agents"),
        ]
        .into_iter()
        .map(|(source, folder)| Self {
            source,
            dir: base.join(folder),
            project,
            custom: false,
        })
        .collect()
    }

    fn settings(&self) -> Vec<PathBuf> {
        match self.source {
            "codex" => vec![self.dir.join("config.toml")],
            "claude" => vec![
                self.dir.join("settings.json"),
                self.dir.join("settings.local.json"),
            ],
            "cursor" => vec![self.dir.join("cli-config.json")],
            _ => vec![],
        }
    }

    fn files(&self, home: &Path) -> Vec<PathBuf> {
        let mut paths = self.settings();
        match self.source {
            "claude" => paths.push(if self.project {
                self.dir.with_file_name(".mcp.json")
            } else if self.custom {
                self.dir.join(".claude.json")
            } else {
                home.join(".claude.json")
            }),
            "cursor" => paths.push(self.dir.join("mcp.json")),
            _ => (),
        }
        paths
    }
}

/// The policy is shared across a provider's standard and custom profiles.
/// Reuse discovery's root checks and watch only that provider's known files.
pub(super) fn supervised_files(home: &Path, item: &Candidate) -> Vec<PathBuf> {
    supervised_paths(home, &item.source, Overrides::for_home(home))
}

fn supervised_paths(home: &Path, source: &str, overrides: Overrides) -> Vec<PathBuf> {
    let mut roots = Root::standard(home, false);
    Inventory::new(home, None, None).extend_profiles(&mut roots, overrides);
    roots
        .iter()
        .filter(|root| root.source == source)
        .flat_map(|root| root.files(home))
        .collect()
}

/// Existing project-skill guidance may run before an import. Limit that path
/// to the selected project's own policy files, without inspecting profiles.
pub(super) fn project_skill_policy(project: &Path) -> Policy {
    let mut policy = Policy::default();
    for root in Root::standard(project, true) {
        for path in root.settings() {
            match files::config(&path) {
                Ok(data) => policy.load(root.source, &path, project, &data),
                Err(e) if e.kind() == ErrorKind::NotFound => (),
                Err(_) => policy.unreadable(root.source),
            }
        }
    }
    policy
}

struct Document {
    source: &'static str,
    path: PathBuf,
    data: Value,
    project: bool,
    custom: bool,
}

type Include<'a> = dyn Fn(&str, &str, &str, bool) -> bool + 'a;

struct Inventory<'a> {
    watched: Option<&'a mut super::integrations::Inputs>,
    include: Option<&'a Include<'a>>,
    checkout: Option<&'a Path>,
    home: &'a Path,
    project: Option<&'a Path>,
    selected: Option<&'a [&'a Candidate]>,
    scan: Scan,
    bytes: usize,
    started: std::time::Instant,
}

pub(crate) fn scan(user_home: &Path, project: Option<&Path>) -> Scan {
    Inventory::new(user_home, project, None).read(Overrides::for_home(user_home))
}

/// Only public names and provenance. Never resolve commands, secrets,
/// skill bundles or executable pins to display a provider configuration.
pub(super) fn mcp_metadata(
    home: &Path,
    project: Option<&Path>,
    inputs: &mut super::integrations::Inputs,
) -> Scan {
    let mut inventory = Inventory::new(home, project, None);
    inventory.watched = Some(inputs);
    inventory.read(Overrides::for_home(home))
}

pub(crate) fn review(user_home: &Path, project: Option<&Path>, include: &Include<'_>) -> Scan {
    let mut inventory = Inventory::new(user_home, project, None);
    inventory.include = Some(include);
    inventory.read(Overrides::for_home(user_home))
}

pub(crate) fn refresh(user_home: &Path, project: Option<&Path>, selected: &[&Candidate]) -> Scan {
    refresh_in_checkout(user_home, project, None, selected)
}

pub(crate) fn refresh_in_checkout(
    user_home: &Path,
    project: Option<&Path>,
    checkout: Option<&Path>,
    selected: &[&Candidate],
) -> Scan {
    let mut scan = if selected.iter().all(|item| item.source == local::SOURCE) {
        Scan::default()
    } else {
        let mut inventory = Inventory::new(user_home, project, Some(selected));
        inventory.checkout = checkout.filter(|path| Some(*path) != project);
        inventory.read(Overrides::for_home(user_home))
    };
    local::refresh(selected, &mut scan);
    scan
}

// Only the local desktop review receives the path. Reject ambiguous or
// credential-looking names, including a malicious project directory name.
fn display_path(path: &Path) -> Option<String> {
    let text = path.to_str()?;
    (text.len() <= 1024 && !skills::sensitive(text)
        && !text.contains(['?', '#', '='])
        && !text.chars().any(|c| c.is_control() ||
            matches!(c, '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}')))
        .then(|| text.to_owned())
}

pub(super) fn origin(file: &Path, key: &str, project: Option<&Path>) -> String {
    let mut hash = Sha256::new();
    hash.update(file.as_os_str().as_encoded_bytes());
    hash.update([0]);
    hash.update(key.as_bytes());
    if let Some(root) = project {
        hash.update([0]);
        hash.update(root.as_os_str().as_encoded_bytes());
    }
    format!("{:x}", hash.finalize())
}

impl<'a> Inventory<'a> {
    fn new(
        home: &'a Path,
        project: Option<&'a Path>,
        selected: Option<&'a [&'a Candidate]>,
    ) -> Self {
        Self {
            home,
            project,
            selected,
            include: None,
            watched: None,
            checkout: None,
            scan: Scan::default(),
            bytes: 0,
            started: std::time::Instant::now(),
        }
    }

    fn extend_profiles(&mut self, roots: &mut Vec<Root>, overrides: Overrides) {
        // A custom directory never replaces, or changes the identity of,
        // a standard profile. A checkout cannot become a personal root.
        for (source, dir) in [
            ("codex", overrides.codex),
            ("claude", overrides.claude),
            ("cursor", overrides.cursor),
        ] {
            let Some(dir) = dir else {
                continue;
            };
            if roots.iter().any(|r| r.dir == dir && !r.project) {
                continue;
            }
            if self.project.is_some_and(|p| dir.starts_with(p))
                || self.checkout.is_some_and(|p| dir.starts_with(p))
                || !dir.starts_with(self.home)
                || dir == self.home
                || dir.file_name().and_then(|s| s.to_str()).is_none_or(|name| {
                    [".codex", ".claude", ".cursor", ".agents"]
                        .iter()
                        .any(|folder| name.eq_ignore_ascii_case(folder))
                })
                || !open(&dir, true)
                    .and_then(|file| file.metadata())
                    .is_ok_and(|meta| meta.uid() == rustix::process::geteuid().as_raw())
            {
                self.warn(&format!("Skipped an unsafe custom {source} profile. Use a private folder under your home directory."));
                continue;
            }
            roots.push(Root {
                source,
                dir,
                project: false,
                custom: true,
            });
        }
    }

    fn read(mut self, overrides: Overrides) -> Scan {
        if open(self.home, true).is_err() {
            self.warn("Cannot verify the user profile folder.");
            return self.scan;
        }
        let mut roots = Root::standard(self.home, false);
        if let Some(project) = self.project {
            if open(project, true).is_err() || self.home.starts_with(project) {
                self.warn("Cannot verify the selected project folder.");
                return self.scan;
            }
            roots.extend(Root::standard(project, true));
        }
        if let Some(checkout) = self.checkout
            && (open(checkout, true).is_err()
                || self.home.starts_with(checkout)
                || checkout.to_str().is_none())
        {
            self.warn("Cannot verify the assigned checkout.");
            return self.scan;
        }
        self.extend_profiles(&mut roots, overrides);

        let mut personal = Policy::default();
        let mut local = Policy::default();
        let mut documents = vec![];
        for root in &roots {
            self.load(root, &mut personal, &mut local, &mut documents);
        }
        // Worktrees may narrow a grant, never supply the reviewed payload.
        // Do not enumerate worktree skill directories or resolve commands there.
        if let Some(checkout) = self.checkout {
            for root in Root::standard(checkout, true) {
                for path in root.files(self.home) {
                    match files::config(&path) {
                        Ok(data) => local.worktree(root.source, &path, self.home, &data),
                        Err(e) if e.kind() == ErrorKind::NotFound => (),
                        Err(_) => local.unreadable(root.source),
                    }
                }
            }
        }
        // Project opt-outs also constrain personal tools in this project.
        // Recheck them even when the saved selection contains no project rows.
        for document in documents {
            if self.wants(document.source, "mcp", document.project) {
                self.servers(document, &personal, &local, None);
            }
        }
        for root in &roots {
            if self.wants(root.source, "skill", root.project) {
                self.skills(root, &roots, &personal, &local, None, "skills");
                if !root.project {
                    match root.source {
                        "codex" => {
                            self.skills(root, &roots, &personal, &local, None, "skills/.system")
                        }
                        "cursor" => {
                            self.skills(root, &roots, &personal, &local, None, "skills-cursor")
                        }
                        _ => (),
                    }
                }
            }
        }
        for root in &roots {
            if root.source != "shared"
                && (self.wants(root.source, "skill", root.project)
                    || self.wants(root.source, "mcp", root.project))
            {
                self.plugins(root, &roots, &personal, &local);
            }
        }
        self.scan
    }

    fn wants(&self, source: &str, kind: &str, project: bool) -> bool {
        if self.watched.is_some() {
            return kind == "mcp" && project == self.project.is_some();
        }
        self.selected.is_none_or(|rows| {
            rows.iter()
                .any(|i| i.source == source && i.kind == kind && i.project == project)
        })
    }

    fn selected(&self, source: &str, origin: &str, kind: &str, project: bool) -> bool {
        if let Some(include) = self.include {
            return include(source, origin, kind, project);
        }
        self.selected.is_none_or(|rows| {
            rows.iter()
                .any(|i| i.source == source && i.origin == origin)
        })
    }

    fn watch(&mut self, path: &Path, directory: bool) {
        if let Some(watched) = &mut self.watched {
            watched.add(path, directory);
        }
    }

    fn load(
        &mut self,
        root: &Root,
        personal: &mut Policy,
        local: &mut Policy,
        documents: &mut Vec<Document>,
    ) {
        let Root {
            source,
            project,
            custom,
            ..
        } = *root;
        if self
            .selected
            .is_some_and(|rows| !rows.iter().any(|i| i.kind == "skill" || i.source == source))
        {
            return;
        }
        for path in root.files(self.home) {
            self.watch(&path, false);
            let policy = if project { &mut *local } else { &mut *personal };
            let mut data = match files::config(&path) {
                Ok(value) => value,
                Err(error) if error.kind() == ErrorKind::NotFound => continue,
                Err(_) => {
                    policy.unreadable(source);
                    self.warn(&format!(
                        "Skipped an unsafe, oversized or invalid {source} settings file."
                    ));
                    continue;
                }
            };
            policy.load(source, &path, self.home, &data);
            if !project
                && path.ends_with(".claude.json")
                && let Some(projects) = data.get_mut("projects")
            {
                for (scope, worker) in [(self.project, false), (self.checkout, true)] {
                    let Some(key) = scope.and_then(Path::to_str) else {
                        continue;
                    };
                    if !projects.is_object() || projects.get(key).is_some_and(|v| !v.is_object()) {
                        local.unreadable(source);
                        self.warn("The private Claude project settings could not be verified.");
                    } else if let Some(value) = projects.get_mut(key) {
                        if worker {
                            local.worktree(source, &path, self.home, value);
                        } else {
                            local.load(source, &path, self.home, value);
                            documents.push(Document {
                                source,
                                path: path.clone(),
                                data: value.take(),
                                project: true,
                                custom,
                            });
                        }
                    }
                }
            }
            if matches!(
                path.file_name().and_then(|s| s.to_str()),
                Some(
                    "config.toml"
                        | ".claude.json"
                        | ".mcp.json"
                        | "mcp.json"
                        | "settings.json"
                        | "settings.local.json"
                        | "cli-config.json"
                )
            ) {
                documents.push(Document {
                    source,
                    path,
                    data,
                    project,
                    custom,
                });
            }
        }
    }

    fn servers(
        &mut self,
        doc: Document,
        personal: &Policy,
        local: &Policy,
        plugin: Option<&plugins::Plugin>,
    ) {
        let project = doc.project;
        let key = if doc.source == "codex"
            && (plugin.is_none() || doc.data.get("mcp_servers").is_some())
        {
            "mcp_servers"
        } else {
            "mcpServers"
        };
        let Some(value) = doc.data.get(key) else {
            return;
        };
        let Some(entries) = value.as_object() else {
            self.warn(&format!("The {} server list is invalid.", doc.source));
            return;
        };
        for (name, entry) in entries {
            if self.full() {
                break;
            }
            let id = origin(&doc.path, name, self.project.filter(|_| project));
            if !self.selected(doc.source, &id, "mcp", project) {
                continue;
            }
            if !visible(name) || name.starts_with(['.', '-']) || name.len() > 64 {
                self.warn("Skipped a server with an unsafe or unsupported name.");
                continue;
            }
            let disabled = personal.server_disabled(doc.source, name)
                || local.server_disabled(doc.source, name)
                || local.worker_denies(doc.source, name, entry);
            let restricted =
                personal.server_restricted(doc.source) || local.server_restricted(doc.source);
            if let Some(inputs) = &self.watched {
                let mut item = Candidate {
                    source: doc.source.into(),
                    kind: "mcp".into(),
                    project,
                    origin: id,
                    configuration: Some(multplx_core::mcp::ConfigurationPreview::from_entry(entry)),
                    name: name.into(),
                    disabled: disabled || entry["enabled"] == false || entry["disabled"] == true,
                    ..Candidate::default()
                };
                if let Some(plugin) = plugin {
                    plugin.bind(&mut item, personal, local);
                }
                // Passive metadata carries only the observed file stamp,
                // distinct from the full fingerprint used for reviews.
                item.fingerprint = inputs.revision(&doc.path, &item.origin);
                self.push(item, doc.custom);
                continue;
            }
            let expanded;
            let entry = if let Some(plugin) = plugin {
                expanded = plugin.expand(entry);
                &expanded
            } else {
                entry
            };
            let mut item = servers::candidate_at(
                doc.source,
                name,
                entry,
                disabled,
                restricted,
                Some(self.home),
                self.project.filter(|_| project),
            );
            item.source_path = display_path(&doc.path);
            if let Some(plugin) = plugin {
                plugin.bind(&mut item, personal, local);
            }
            item.project = project;
            item.origin = id;
            if project && doc.path.ends_with(".claude.json") {
                item.warnings
                    .push("From your private Claude settings for this project.".into());
            }
            self.push(item, doc.custom);
        }
    }

    fn skills(
        &mut self,
        profile: &Root,
        roots: &[Root],
        personal: &Policy,
        local: &Policy,
        plugin: Option<&plugins::Plugin>,
        folder: &str,
    ) {
        let source = profile.source;
        let project = profile.project;
        let root = &profile.dir.join(folder);
        let folder = match self.skill_dir(root, project) {
            Ok(Some(folder)) => folder,
            Ok(None) => return,
            Err(reason) => {
                self.warn(&format!("Skipped the {source} skills folder. {reason}"));
                return;
            }
        };
        let Ok(names) = files::names(&folder.file) else {
            self.warn(&format!(
                "Check the size and permissions of the {source} skills folder."
            ));
            return;
        };
        for name in names {
            if self.full() {
                break;
            }
            let id = origin(root, &name, self.project.filter(|_| project));
            if !self.selected(source, &id, "skill", project) {
                continue;
            }
            let dir = root.join(&name);
            let skill = match self.skill_dir(&dir, project) {
                Ok(Some(skill)) => skill,
                Ok(None) => continue,
                Err(reason) => {
                    self.warn(&format!("Skipped a {source} skill. {reason}"));
                    continue;
                }
            };
            match open_relative(&skill.file, Path::new("SKILL.md"), false) {
                Ok(_) => (),
                Err(e) if e.kind() == ErrorKind::NotFound && !skill.linked() => continue,
                Err(_) => {
                    self.warn(&format!(
                        "Check that each {source} skill contains a readable, regular SKILL.md file."
                    ));
                    continue;
                }
            }
            let mut item = skills::inspect_at(skill.target(), &skill.file);
            if skill.linked()
                && !self
                    .skill_dir(&dir, project)
                    .is_ok_and(|now| now.is_some_and(|now| skill.matches(&now)))
            {
                self.warn(links::CHANGED);
                continue;
            }
            // Reveal the affected member through the reviewed alias only.
            // No credential contents or resolved link target leave the host.
            let member = item.recovery_file.as_deref().unwrap_or("SKILL.md");
            item.source_path = display_path(&dir.join(member));
            item.source = source.into();
            item.origin = id;
            item.project = project;
            item.bundle_digest = Some(item.fingerprint.clone());
            skill.bind(&mut item);
            skill.policy(personal, &mut item, self, roots);
            let manual = item.manual;
            skill.policy(local, &mut item, self, roots);
            if !project && !manual && item.manual && item.blocked.is_none() {
                item.blocked =
                    Some("This project restricts the personal skill to manual use.".into());
                item.payload = None;
            }
            if let Some(plugin) = plugin {
                plugin.bind(&mut item, personal, local);
            }
            self.push(item, profile.custom);
        }
    }

    fn full(&mut self) -> bool {
        if self.scan.items.len() >= MAX_ITEMS
            || self.bytes >= MAX_BYTES
            || self.started.elapsed().as_secs() >= 6
        {
            self.warn(LIMIT);
            true
        } else {
            false
        }
    }

    fn push(&mut self, mut item: Candidate, custom: bool) {
        if custom {
            item.warnings.push("From a custom profile folder.".into());
        }
        // Only the one-item invocation refresh needs transient asset bytes.
        // Bulk scans and reviews keep the file manifest and its digests.
        if self.selected.is_none_or(|rows| rows.len() != 1)
            && let Some(super::Payload::Skill(skill)) = &mut item.payload
        {
            skill.asset_bytes.clear();
        }
        self.bytes += serde_json::to_vec(&item).map_or(MAX_BYTES, |v| v.len());
        if self.bytes > MAX_BYTES {
            self.warn(LIMIT);
        } else {
            self.scan.items.push(item);
        }
    }

    fn warn(&mut self, reason: &str) {
        if !self.scan.warnings.iter().any(|s| s == reason) {
            self.scan.warnings.push(reason.to_owned());
        }
    }
}
