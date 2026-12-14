use super::*;
use multplx_domain::lifecycle::{
    home_seed::HomeAllocation, migration::MigrationMarker, subagent_model,
};
use multplx_domain::project_registry::ProjectCatalog;
use rustix::fs::{AtFlags, FileType, statat};
use std::collections::{BTreeMap, VecDeque};
use std::path::PathBuf;

type Routes = BTreeMap<String, (PathBuf, Option<(u64, u64)>)>;

type PendingHome = (PathBuf, Option<String>, Option<(u64, u64)>);

struct Inventory<'a> {
    view: &'a mut Preview,
    hash: Sha256,
    bytes: usize,
    remaining: usize,
    seen: BTreeSet<(u64, u64)>,
    pending: VecDeque<PendingHome>,
}

pub(super) fn scan(path: &Path, view: &mut Preview) -> Result<(), String> {
    let root = directory(path)?;
    if names(&root, MAX_ENTRIES)? == BTreeSet::from(["manifest.json".into()]) {
        return archive::preview(path, &root, view);
    }
    view.block("Earlier writers, approvals and pending sends cannot be excluded. This workspace stays read-only. Select an isolated migration backup folder to archive its history.");
    let mut scan = Inventory {
        view,
        hash: Sha256::new(),
        bytes: 64 << 20,
        remaining: MAX_ENTRIES,
        seen: BTreeSet::new(),
        pending: VecDeque::from([(path.to_owned(), None, None)]),
    };
    while let Some((home, id, expected)) = scan.pending.pop_front() {
        if scan.seen.len() >= 4096 {
            scan.view
                .block("Home inventory incomplete. Inspect smaller collections.");
            break;
        }
        if let Err(reason) = scan.home(&home, id.as_deref(), expected) {
            scan.view.block(format!("{} — {reason}", home.display()));
        }
    }
    scan.view.digest = format!("{:x}", scan.hash.finalize());
    Ok(())
}

fn member(dir: &File, name: &str) -> Result<File, String> {
    let stat = statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(io)?;
    let kind = FileType::from_raw_mode(stat.st_mode);
    if !matches!(kind, FileType::Directory | FileType::RegularFile) {
        return Err(format!("Skipped unsafe link or special record {name}."));
    }
    let file = File::from(openat(dir, name, FLAGS, Mode::empty()).map_err(io)?);
    let meta = file.metadata().map_err(io)?;
    if meta.uid() != geteuid().as_raw()
        || meta.mode() & 0o022 != 0
        || (!meta.is_file() && !meta.is_dir())
    {
        return Err(format!("Foreign or insecure record {name}."));
    }
    Ok(file)
}

fn route(
    routes: &mut Routes,
    id: &str,
    home: &Path,
    expected: Option<(u64, u64)>,
) -> Result<(), String> {
    if id.is_empty() || id.contains('/') || !home.is_absolute() {
        return Err("Invalid standing agent route.".into());
    }
    let current = routes
        .entry(id.into())
        .or_insert_with(|| (home.to_owned(), expected));
    if current.0 != home || (expected.is_some() && current.1.is_some() && current.1 != expected) {
        return Err(format!("Conflicting routes for {id}."));
    }
    current.1 = current.1.or(expected);
    Ok(())
}

fn checkout(path: &Path, expected: &str, view: &mut Preview) {
    let observed = directory(path)
        .and_then(|dir| dir.metadata().map_err(io))
        .map(|meta| {
            let created = meta
                .created()
                .ok()
                .and_then(|v| v.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_nanos());
            format!("{}:{}:{created:?}", meta.dev(), meta.ino())
        })
        .unwrap_or_else(|_| "unavailable".into());
    if observed != expected {
        view.block(format!("Checkout or disk changed at {}. Expected {expected}, observed {observed}. Locate the original before registering a new checkout.",path.display()));
    }
}

impl Inventory<'_> {
    fn observe(&mut self, path: &Path, meta: &Metadata, bytes: &[u8]) {
        let name = path.as_os_str().as_encoded_bytes();
        self.hash.update((name.len() as u64).to_be_bytes());
        self.hash.update(name);
        self.hash.update(meta.dev().to_be_bytes());
        self.hash.update(meta.ino().to_be_bytes());
        self.hash.update(meta.mode().to_be_bytes());
        self.hash.update(Sha256::digest(bytes));
    }

    fn home(
        &mut self,
        path: &Path,
        id: Option<&str>,
        expected: Option<(u64, u64)>,
    ) -> Result<(), String> {
        let dir = directory(path)?;
        let meta = dir.metadata().map_err(io)?;
        let actual = identity(&meta);
        if !self.seen.insert(actual) {
            return Err("Repeated home identity or ownership cycle.".into());
        }
        if let Some(expected) = expected
            && actual != expected
        {
            return Err(format!(
                "Changed disk or folder identity. Expected {expected:?}, observed {actual:?}. No automatic rebind."
            ));
        }
        let names = names(&dir, self.remaining)?;
        self.remaining -= names.len();
        if let Some(id) = id {
            let mut verified = false;
            for marker in [".mx-agent-home", ".mx-daemon-home"] {
                if names.contains(marker) {
                    let file = member(&dir, marker)?;
                    let bytes = read(&file, 4096)?;
                    if std::str::from_utf8(&bytes).map_err(io)?.trim() != id {
                        return Err("Child marker conflicts with its recorded parent route.".into());
                    }
                    self.observe(&path.join(marker), &file.metadata().map_err(io)?, &bytes);
                    verified = true;
                }
            }
            if !verified {
                return Err("Missing child ownership marker.".into());
            }
        }
        if !names.contains("state") {
            return Err("No earlier workspace state folder. Locate the original.".into());
        }
        self.observe(path, &meta, &[]);
        self.view.homes += 1;
        self.view.note(format!(
            "{} · device {} · inode {}",
            path.display(),
            actual.0,
            actual.1
        ));
        let mut routes = Routes::new();
        for name in ["state", "data", "config"] {
            if !names.contains(name) {
                continue;
            }
            let folder = member(&dir, name)?;
            self.folder(&folder, path, Path::new(name), &mut routes, 0)?;
        }
        for (child, (path, expected)) in routes {
            self.pending.push_back((path, Some(child), expected));
        }
        Ok(())
    }

    fn folder(
        &mut self,
        dir: &File,
        home: &Path,
        prefix: &Path,
        routes: &mut Routes,
        depth: usize,
    ) -> Result<(), String> {
        if depth > 24 {
            return Err("Record nesting is too deep. Inspection incomplete.".into());
        }
        let entries = names(dir, self.remaining)?;
        self.remaining -= entries.len();
        let has_catalog = entries.contains("projects.json");
        for name in entries {
            let relative = prefix.join(&name);
            let path = home.join(&relative);
            let result = (|| {
                let file = member(dir, &name)?;
                let meta = file.metadata().map_err(io)?;
                if meta.is_dir() {
                    self.observe(&path, &meta, &[]);
                    return self.folder(&file, home, &relative, routes, depth + 1);
                }
                let bytes = read(&file, self.bytes.min(MAX_BYTES))?;
                self.bytes -= bytes.len();
                self.observe(&path, &meta, &bytes);
                self.view.files += 1;
                self.record(home, &relative, &bytes, routes, has_catalog)
            })();
            if let Err(reason) = result {
                self.view.block(format!("{} — {reason}", path.display()));
            }
        }
        Ok(())
    }

    fn record(
        &mut self,
        home: &Path,
        path: &Path,
        bytes: &[u8],
        routes: &mut Routes,
        has_catalog: bool,
    ) -> Result<(), String> {
        let relative = path.to_str().ok_or("Non-UTF8 record path")?;
        let text = || std::str::from_utf8(bytes).map_err(io);
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or("Invalid record name")?;
        let lower = relative.to_ascii_lowercase();
        if [
            "approval",
            "question",
            "answer",
            "decision",
            "permission",
            "gate",
            "queue",
            "send",
            "outbox",
            "inbox",
            "wake",
            "pending",
            "lock",
            "session",
            "claim",
            "reservation",
        ]
        .iter()
        .any(|token| lower.contains(token))
        {
            self.view.block(format!("{} — verify outstanding decisions, owners or submissions. Nothing will be replayed.",home.join(path).display()));
        }
        match relative {
            "state/.home-schema-version" => {
                let marker: MigrationMarker = serde_json::from_slice(bytes).map_err(io)?;
                if marker.schema_version != 1 || marker.task_writer_version != 2 {
                    return Err("Unsupported home schema.".into());
                }
                self.view.note(format!(
                    "Prior migration {} · backup {}",
                    marker.operation_id, marker.backup_manifest
                ));
            }
            "state/.task-writer-version" if text()?.trim() != "2" => {
                return Err("Unsupported writer version.".into());
            }
            "data/agents.md" | "data/daemons.md" => {
                for row in text()?.lines().filter(|line| line.starts_with("- ")) {
                    let id = row.split_whitespace().nth(1).ok_or("Missing agent ID.")?;
                    let path = row
                        .split_once("(home: ")
                        .and_then(|(_, tail)| tail.split_once(';'))
                        .ok_or("Incomplete home registry.")?
                        .0;
                    route(routes, id, Path::new(path), None)?;
                }
            }
            "data/projects.md" if !has_catalog => {
                for line in text()?.lines().filter_map(|line| line.strip_prefix("- ")) {
                    let name = line
                        .split_whitespace()
                        .next()
                        .ok_or("Missing project name.")?;
                    self.view.projects += 1;
                    self.view.note(format!(
                        "Legacy project {name} · checkout ownership unverified"
                    ));
                }
            }
            "data/projects.json" => {
                let catalog: ProjectCatalog = serde_json::from_slice(bytes).map_err(io)?;
                catalog
                    .validate()
                    .map_err(|_| "Unsupported or conflicting project registry.")?;
                self.view.projects += catalog.projects.len();
                for project in catalog.projects {
                    for binding in project.checkouts {
                        self.view.note(format!("{} · {:?} · {} · Git {} · dirty and ignored files unverified, retained in place",project.display_name,binding.ownership,binding.canonical_path.display(),binding.common_git_dir.display()));
                        checkout(
                            &binding.canonical_path,
                            &binding.checkout_identity,
                            self.view,
                        );
                        checkout(
                            &binding.common_git_dir,
                            &project.common_git_identity,
                            self.view,
                        );
                    }
                }
            }
            _ if relative.starts_with("data/.home-allocation-") && name.ends_with(".json") => {
                let allocation: HomeAllocation = serde_json::from_slice(bytes).map_err(io)?;
                let binding = allocation.binding;
                if allocation.version != 1
                    || binding.owner_home != home
                    || name != format!(".home-allocation-{}.json", binding.id)
                {
                    return Err("Unverified home lease or changed owner path.".into());
                }
                self.view.note(format!(
                    "{} · lease {} · generation {} · {}",
                    binding.id, binding.lease_id, binding.generation, allocation.state
                ));
                route(
                    routes,
                    &binding.id,
                    &binding.path,
                    allocation.directory_identity,
                )?;
            }
            _ if relative.starts_with("state/.migration-backups/") && name == "manifest.json" => {
                let identity = identity(&directory(home)?.metadata().map_err(io)?);
                archive::validate(bytes, Some(identity), None)?;
                self.view.note(format!(
                    "Earlier backup folder · {}",
                    home.join(path).parent().unwrap().display()
                ));
            }
            _ if path.parent() == Some(Path::new("state")) && name.ends_with(".meta") => {
                let id = name.strip_suffix(".meta").unwrap();
                self.view.tasks += 1;
                let task = subagent_model::read_meta(id, text()?)
                    .map_err(|_| "Malformed or unsupported task metadata.")?;
                self.view.note(format!("Task {id} · {:?} · {:?} · attempt {:?} · brief {:?} · {} prior attempts · {} retained executions",task.role,task.schedule.state,task.attempt,task.accepted_brief_revision,task.prior_attempts.len(),task.retained_executions.len()));
                if task.schedule.decisions.iter().any(|d| d.answer.is_none()) {
                    self.view.block(format!("{id} has an unanswered decision."))
                }
                if let Some(path) = task.persistent_home.or_else(|| {
                    (task.legacy_unknown && task.persistent)
                        .then_some(task.owner_home)
                        .flatten()
                }) {
                    route(routes, id, Path::new(&path), None)?;
                }
                if task.allocation.is_some() {
                    self.view.note(format!(
                        "{id} retains its worktree allocation. No checkout will move."
                    ))
                }
            }
            _ if relative.starts_with("state/") => self
                .view
                .note(format!("Retained historical record · {relative}")),
            _ => {}
        }
        Ok(())
    }
}
