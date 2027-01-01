//! Exact checkout selection, persistent project reservations and worktree review.
//! The host authenticates the live target. Only the stable assignment survives a
//! host restart or a new turn. Every Git effect uses the same domain owner.
pub mod changes;
pub(crate) mod review;

use crate::protocol::{BatchItem, Command, Project, ProjectGroup, Target};
use multplx_domain::{
    lifecycle::worktree::{Acquire, Allocation, Git, State, Store},
    project_registry::{ProjectBinding, inspect_checkout_with_git, validate_group_name},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Read,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};
type R<T> = Result<T, String>;

#[derive(Default, Debug, Clone, Serialize, Deserialize)]
pub struct Projects {
    sources: BTreeMap<String, Source>,
    groups: Vec<ProjectGroup>,
    assignments: BTreeMap<String, Assignment>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Source {
    git_identity: Option<(String, String)>,
    name: String,
    binding: ProjectBinding,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Assignment {
    home_id: String,
    task_id: String,
    attempt_id: String,
    generation: u64,
    reservation: Option<Box<Reservation>>,
    #[serde(default)]
    retired: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Reservation {
    git_identity: Option<(String, String)>,
    root: PathBuf,
    root_identity: (u64, u64),
    request: String,
    /// The original request names the branch. Each new attempt gets its own
    /// idempotent lease request, persisted before any Git handoff.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    handoff: Option<String>,
    source: ProjectBinding,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    review: Option<review::ReviewPin>,
    allocation: Option<Allocation>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct Checkout {
    pub git_identity: Option<(String, String)>,
    pub(crate) git_common: PathBuf,
    pub(crate) git_dir: PathBuf,
    pub path: PathBuf,
    pub lease: String,
    pub project_id: String,
    pub base: String,
    pub head: String,
    pub branch: String,
}

fn nonce() -> R<String> {
    let mut bytes = [0; 16];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|_| "Cannot reserve a unique project identity.")?;
    Ok(format!("{:032x}", u128::from_be_bytes(bytes)))
}

fn directory(path: &Path) -> R<(u64, u64)> {
    let meta = fs::symlink_metadata(path).map_err(
        |_| "Folder access is unavailable. Review access or locate the original folder.",
    )?;
    if !meta.is_dir() || fs::canonicalize(path).as_deref().ok() != Some(path) {
        return Err("The folder location changed. Locate the original folder.".into());
    }
    Ok((meta.dev(), meta.ino()))
}

#[cfg(target_os = "macos")]
fn trusted(path: &Path, requirement: &str) -> bool {
    use std::process::{Command, Stdio};
    fs::canonicalize(path).as_deref().ok() == Some(path)
        && path.is_file()
        && Command::new("/usr/bin/codesign")
            .env_clear()
            .args(["--verify", "--strict", "-R", &format!("={requirement}")])
            .arg(path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
}

#[cfg(target_os = "macos")]
fn bundled(contents: &Path) -> R<Git> {
    use sha2::{Digest, Sha256};
    const INVALID: &str =
        "The app's Git installation could not be verified. Repair the app before using projects.";
    let program = contents.join("Helpers/git");
    let support = contents.join("Resources/Git");
    let manifest = contents.join("Resources/RuntimeManifest.json");
    if !trusted(
        &program,
        r#"identifier "com.kashyaptan.multplx.git" or identifier "com.kashyaptan.multplx.dev.git" or identifier "com.kashyaptan.multplx.tests.git""#,
    ) || fs::canonicalize(&manifest).as_ref().ok() != Some(&manifest)
        || !manifest
            .metadata()
            .is_ok_and(|m| m.is_file() && m.len() <= 1024 * 1024)
        || directory(&support.join("share/git-core/templates")).is_err()
    {
        return Err(INVALID.into());
    }
    let value: serde_json::Value =
        serde_json::from_slice(&fs::read(manifest).map_err(|_| INVALID)?).map_err(|_| INVALID)?;
    let mut digest = Sha256::new();
    std::io::copy(
        &mut fs::File::open(&program).map_err(|_| INVALID)?,
        &mut digest,
    )
    .map_err(|_| INVALID)?;
    if value["files"]["Helpers/git"] != format!("{:x}", digest.finalize()) {
        return Err(INVALID.into());
    }
    Git::isolated(&program, Some(&support))
}

// Never execute the macOS /usr/bin/git shim, which can display an install dialog.
fn resolve_git() -> R<(Git, PathBuf)> {
    #[cfg(target_os = "macos")]
    {
        let exe = std::env::current_exe().map_err(|_| "Cannot locate the private host.")?;
        if let Some(contents) = exe.parent().and_then(Path::parent)
            && contents.ends_with("Contents")
            && contents.join("Helpers/git").symlink_metadata().is_ok()
        {
            return Ok((bundled(contents)?, contents.join("Helpers")));
        }
        for program in [
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        ]
        .map(Path::new)
        {
            if trusted(program, r#"anchor apple and identifier "com.apple.git""#) {
                return Ok((
                    Git::isolated(program, None)?,
                    program
                        .parent()
                        .ok_or("Invalid Git executable.")?
                        .to_owned(),
                ));
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    if Path::new("/usr/bin/git").is_file() {
        return Ok((
            Git::isolated(Path::new("/usr/bin/git"), None)?,
            "/usr/bin".into(),
        ));
    }
    Err(
        "No verified Git installation is available. Project-free conversations can still run."
            .into(),
    )
}

pub(crate) fn git() -> R<Git> {
    resolve_git().map(|(program, _)| program)
}

/// A provider's search path can use the same qualified Git as the worktree owner.
pub fn git_directory() -> R<PathBuf> {
    resolve_git().map(|(_, directory)| directory)
}

fn inspect(root: &Path, path: &Path, git: &Git) -> R<ProjectBinding> {
    let root = fs::canonicalize(root).map_err(|_| "The workspace is unavailable.")?;
    if !path.is_absolute()
        || path
            .to_str()
            .is_none_or(|s| s.chars().any(char::is_control))
    {
        return Err("Choose an absolute checkout folder.".into());
    }
    let selected = fs::canonicalize(path).map_err(|_| "Review access to the project folder.")?;
    if selected.starts_with(&root)
        || root.starts_with(&selected)
        || selected.components().any(|part| {
            part.as_os_str()
                .as_encoded_bytes()
                .starts_with(b".multplx-worktrees-")
        })
    {
        return Err(
            "Choose a user checkout outside the private workspace and managed worktrees.".into(),
        );
    }
    directory(&selected)?;
    let b = inspect_checkout_with_git(&selected, git)
        .map_err(|_| "Choose an accessible local Git checkout with an existing commit.")?;
    if b.canonical_path != selected
        || b.common_git_dir.starts_with(&root)
        || b.common_git_dir.to_str().is_none()
        || b.canonical_path.to_str().is_none()
    {
        return Err("Choose the exact Git checkout root.".into());
    }
    directory(&b.common_git_dir)?;
    Ok(b)
}

// Local filters and external monitors must never execute implicitly during setup.
pub(crate) fn local_only(git: &Git, path: &Path) -> R<()> {
    let keys = git
        .run(path, &["config", "--null", "--name-only", "--list"])
        .map_err(|_| "Cannot verify this checkout's Git settings.")?;
    if keys.split('\0').any(|key| {
        key.starts_with("filter.") || key == "core.worktree" || key == "extensions.worktreeconfig"
    }) {
        return Err("Review Git settings. External checkout filters and custom worktree configuration are unsupported.".into());
    }
    Ok(())
}

impl Source {
    fn project(&self) -> Project {
        Project {
            id: self.binding.checkout_id.clone(),
            name: self.name.clone(),
            path: self.binding.canonical_path.to_string_lossy().into_owned(),
        }
    }
    fn current(&self, git: &Git) -> R<ProjectBinding> {
        let b = &self.binding;
        let actual = inspect_checkout_with_git(&b.canonical_path, git)
            .map_err(|_| "Project unavailable. Review access or locate the original folder.")?;
        let mut expected = b.clone();
        expected
            .starting_revision
            .clone_from(&actual.starting_revision);
        if actual != expected {
            return Err("Checkout identity changed. Locate the original folder.".into());
        }
        local_only(git, &actual.canonical_path)?;
        Ok(actual)
    }
}

/// Keep both the number of readers and the number of simultaneous Git
/// processes bounded. Each group is joined in input order before proceeding.
/// Only the writer can create reservations, publish receipts or start work.
fn check_sources<'a>(sources: &[(&'a str, &Source)]) -> R<BTreeMap<&'a str, ProjectBinding>> {
    const READERS: usize = 5;
    let mut checked = BTreeMap::new();
    if sources.is_empty() {
        return Ok(checked);
    }
    let git = git()?;
    for group in sources.chunks(READERS) {
        let (&(first, source), rest) = group.split_first().expect("nonempty group");
        if rest.is_empty() {
            checked.insert(first, source.current(&git)?);
            continue;
        }
        std::thread::scope(|scope| -> R<()> {
            let mut pending = Vec::with_capacity(rest.len());
            let git = &git;
            for &(id, source) in rest {
                let job = std::thread::Builder::new()
                    .spawn_scoped(scope, move || source.current(git))
                    .map_err(|_| "Could not start project verification.")?;
                pending.push((id, job));
            }
            checked.insert(first, source.current(git)?);
            for (id, job) in pending {
                checked.insert(
                    id,
                    job.join()
                        .map_err(|_| "Project verification did not complete.")??,
                );
            }
            Ok(())
        })?;
    }
    Ok(checked)
}

impl Projects {
    pub(crate) fn bindings(&self) -> Vec<ProjectBinding> {
        self.sources.values().map(|s| s.binding.clone()).collect()
    }

    pub fn list(&self) -> Vec<Project> {
        self.sources.values().map(Source::project).collect()
    }

    pub fn groups(&self) -> Vec<ProjectGroup> {
        self.groups.clone()
    }

    fn source(&self, id: &str) -> R<&Source> {
        self.sources
            .get(id)
            .ok_or_else(|| "Unknown project. Select a checkout again.".into())
    }

    pub fn add(&mut self, root: &Path, path: &Path) -> R<Project> {
        let git = git()?;
        let binding = inspect(root, path, &git)?;
        local_only(&git, &binding.canonical_path)?;
        if let Some(source) = self.sources.get(&binding.checkout_id) {
            source.current(&git)?;
            return Ok(source.project());
        }
        if self
            .sources
            .values()
            .any(|s| s.binding.canonical_path == binding.canonical_path)
        {
            return Err(
                "This path now points to a different checkout. Locate the original first.".into(),
            );
        }
        let name = binding
            .canonical_path
            .file_name()
            .ok_or("A folder name is required.")?
            .to_string_lossy()
            .into_owned();
        let source = Source {
            name,
            binding,
            git_identity: None,
        };
        let project = source.project();
        self.sources.insert(project.id.clone(), source);
        Ok(project)
    }

    /// A future implementer's process environment only. Never writes Git
    /// configuration to the borrowed repository or the user's account.
    pub fn set_commit_identity(&mut self, project_id: &str, name: &str, email: &str) -> R<()> {
        let source = self.sources.get_mut(project_id).ok_or("Unknown project.")?;
        if name.is_empty() && email.is_empty() {
            source.git_identity = None;
            return Ok(());
        }
        if name.trim() != name
            || name.is_empty()
            || name.len() > 128
            || email.len() > 254
            || [name, email]
                .iter()
                .any(|s| s.contains(['<', '>']) || s.chars().any(char::is_control))
            || email.chars().any(char::is_whitespace)
            || !email
                .split_once('@')
                .is_some_and(|(a, b)| !a.is_empty() && !b.is_empty() && !b.contains('@'))
        {
            return Err("Enter a commit author name and email address or clear both.".into());
        }
        source.git_identity = Some((name.to_owned(), email.to_owned()));
        Ok(())
    }

    pub fn select(&self, id: &str) -> R<()> {
        self.source(id)?.current(&git()?)?;
        Ok(())
    }

    pub fn change_project(&mut self, root: &Path, command: &Command) -> R<String> {
        match command {
            Command::ReviewProject { project_id, .. } => {
                let source = self.source(project_id)?.current(&git()?)?;
                Ok(format!(
                    "Access verified at commit {}.",
                    source.starting_revision
                ))
            }
            Command::RenameProject {
                project_id, name, ..
            } => {
                if name.is_empty()
                    || name.trim() != name
                    || name.chars().count() > 80
                    || name.chars().any(char::is_control)
                {
                    return Err(
                        "Use a display name of 1 to 80 characters without surrounding spaces."
                            .into(),
                    );
                }
                self.sources
                    .get_mut(project_id)
                    .ok_or("Unknown project.")?
                    .name
                    .clone_from(name);
                Ok("Display name saved.".into())
            }
            Command::LocateProject {
                project_id, path, ..
            } => {
                let git = git()?;
                let binding = inspect(root, Path::new(path), &git)?;
                let previous = &self.source(project_id)?.binding;
                if binding.checkout_id != *project_id
                    || binding.common_git_identity != previous.common_git_identity
                    || self.sources.values().any(|s| {
                        s.binding.checkout_id != *project_id
                            && s.binding.canonical_path == binding.canonical_path
                    })
                {
                    return Err(
                        "Choose the original folder. A different checkout cannot replace this one."
                            .into(),
                    );
                }
                local_only(&git, &binding.canonical_path)?;
                self.sources
                    .get_mut(project_id)
                    .ok_or("Unknown project.")?
                    .binding = binding;
                Ok("Project location saved for new tasks. Existing assignments keep their recorded paths.".into())
            }
            _ => Err("Unsupported project operation.".into()),
        }
    }

    pub fn change_group(&mut self, command: &Command) -> R<()> {
        let validate = |name: &str| -> R<()> {
            validate_group_name(name)?;
            if self
                .groups
                .iter()
                .any(|g| g.name.to_lowercase() == name.to_lowercase())
            {
                return Err("A group with that name already exists.".into());
            }
            Ok(())
        };
        let index = |id: &str| {
            self.groups
                .iter()
                .position(|g| g.id == id)
                .ok_or("Unknown group.")
        };
        match command {
            Command::CreateGroup { name, .. } => {
                validate(name)?;
                self.groups.push(ProjectGroup {
                    id: nonce()?,
                    name: name.clone(),
                    project_ids: vec![],
                });
            }
            Command::RenameGroup { group_id, name, .. } => {
                let i = index(group_id)?;
                if self.groups[i].name.to_lowercase() == name.to_lowercase() {
                    validate_group_name(name)?;
                } else {
                    validate(name)?;
                }
                self.groups[i].name.clone_from(name);
            }
            Command::DeleteGroup { group_id, .. } => {
                self.groups.remove(index(group_id)?);
            }
            Command::SetGroupMember {
                group_id,
                project_id,
                member,
                ..
            } => {
                let i = index(group_id)?;
                let id = &self.source(project_id)?.binding.project_id;
                if *member {
                    if self.groups[i].project_ids.iter().any(|other| {
                        self.sources
                            .get(other)
                            .is_some_and(|s| s.binding.project_id == *id)
                    }) {
                        return Err("A checkout of this repository is already in the group.".into());
                    }
                    self.select(project_id)?;
                    self.groups[i].project_ids.push(project_id.clone());
                } else {
                    let ids = &mut self.groups[i].project_ids;
                    let n = ids
                        .iter()
                        .position(|id| id == project_id)
                        .ok_or("This checkout is not in the group.")?;
                    ids.remove(n);
                }
            }
            _ => return Err("Unsupported group operation.".into()),
        }
        Ok(())
    }

    /// Freeze repository and base before host acceptance. No allocation here.
    pub fn bind(&mut self, root: &Path, target: &Target, item: &BatchItem) -> R<()> {
        self.bind_batch(
            root,
            std::slice::from_ref(target),
            std::slice::from_ref(item),
        )
    }

    /// One immutable checkout snapshot per distinct ID, scoped only to this
    /// admission. No Git process or binding survives as a validation cache.
    pub(crate) fn bind_batch(
        &mut self,
        root: &Path,
        targets: &[Target],
        items: &[BatchItem],
    ) -> R<()> {
        if targets.len() != items.len() {
            return Err("Incomplete project batch.".into());
        }
        let mut conversations = BTreeSet::new();
        let mut seen = BTreeSet::new();
        let mut sources = Vec::new();
        for (target, item) in targets.iter().zip(items) {
            if target.task_id != item.id
                || target.task_id == "main"
                || target.home_id.is_empty()
                || target.conversation_id.is_empty()
                || target.conversation_id == "main"
                || target.attempt_id.is_empty()
                || target.generation == 0
                || self.assignments.contains_key(&target.conversation_id)
                || !conversations.insert(&target.conversation_id)
            {
                return Err("Expected a fresh, matching worker assignment.".into());
            }
            if let Some(id) = item.project_id.as_deref() {
                if seen.insert(id) {
                    sources.push((id, self.source(id)?));
                }
            } else if item.role == "implementer" {
                return Err("Implementation requires a project and starting commit.".into());
            }
        }
        let checked = check_sources(&sources)?;
        let mut staged = BTreeMap::new();
        for (target, item) in targets.iter().zip(items) {
            let source = item.project_id.as_deref().map(|id| checked[id].clone());
            let binding = self.binding(root, target, source, item.role == "implementer")?;
            staged.insert(target.conversation_id.clone(), binding);
        }
        self.assignments.extend(staged);
        Ok(())
    }

    /// Direct workers pin a checkout like delegated workers, but have no
    /// assignment brief. Scratch-only chats still own an explicit binding.
    pub(crate) fn bind_worker_thread(
        &mut self,
        root: &Path,
        target: &Target,
        project_id: Option<&str>,
    ) -> R<()> {
        if !target.is_worker_thread() || self.assignments.contains_key(&target.conversation_id) {
            return Err("Expected a fresh worker thread.".into());
        }
        let source = project_id
            .map(|id| self.source(id)?.current(&git()?))
            .transpose()?;
        let binding = self.binding(root, target, source, true)?;
        self.assignments
            .insert(target.conversation_id.clone(), binding);
        Ok(())
    }

    fn binding(
        &self,
        root: &Path,
        target: &Target,
        source: Option<ProjectBinding>,
        include_identity: bool,
    ) -> R<Assignment> {
        let reservation = if let Some(source) = source {
            let root = fs::canonicalize(root).map_err(|_| "Workspace unavailable.")?;
            if source.canonical_path.starts_with(&root) || root.starts_with(&source.canonical_path)
            {
                return Err("Project conflicts with the private workspace.".into());
            }
            Some(Box::new(Reservation {
                git_identity: if include_identity {
                    self.source(&source.checkout_id)?.git_identity.clone()
                } else {
                    None
                },
                root_identity: directory(&root)?,
                root,
                source,
                request: nonce()?,
                handoff: None,
                review: None,
                allocation: None,
            }))
        } else {
            None
        };
        Ok(Assignment {
            home_id: target.home_id.clone(),
            task_id: target.task_id.clone(),
            attempt_id: target.attempt_id.clone(),
            generation: target.generation,
            reservation,
            retired: false,
        })
    }

    pub(crate) fn bound_project(&self, target: &Target) -> R<Option<&str>> {
        Ok(self
            .reservation(target)?
            .map(|plan| plan.source.checkout_id.as_str()))
    }

    fn assignment(&self, target: &Target) -> R<&Assignment> {
        self.assignments
            .get(&target.conversation_id)
            .filter(|a| {
                a.home_id == target.home_id
                    && a.task_id == target.task_id
                    && a.attempt_id == target.attempt_id
                    && a.generation == target.generation
            })
            .ok_or_else(|| {
                "Project assignment changed or missing. Retain the original worktree.".into()
            })
    }

    fn reservation(&self, target: &Target) -> R<Option<&Reservation>> {
        if target.is_main() {
            return Ok(None);
        }
        let assignment = self.assignment(target)?;
        if assignment.retired {
            return Err("This assignment is retired.".into());
        }
        Ok(assignment.reservation.as_deref())
    }

    /// Stage only the new binding. The old lease remains historical until
    /// prepare reconciles the saved intent for the exact successor.
    pub(crate) fn transfer(&mut self, old: &Target, new: &Target) -> R<()> {
        if old.home_id != new.home_id
            || old.conversation_id != new.conversation_id
            || old.task_id != new.task_id
            || old.owner_id != new.owner_id
            || old.epoch != new.epoch
            || old.revision != new.revision
            || old.generation.checked_add(1) != Some(new.generation)
            || old.attempt_id == new.attempt_id
            || new.attempt_id.is_empty()
            || new.turn_id.is_some()
            || new.session_id.is_some()
        {
            return Err("Transfer requires a fresh attempt for this exact assignment.".into());
        }
        self.reservation(old)?;
        let mut next = self.assignment(old)?.clone();
        if let Some(plan) = next.reservation.as_mut() {
            let active = plan
                .allocation
                .as_ref()
                .ok_or("Resolve the outstanding worktree allocation first.")?;
            if active.binding.task_id != old.task_id || active.binding.attempt_id != old.attempt_id
            {
                return Err("Worktree transfer is still pending or the lease changed.".into());
            }
            let git = git()?;
            let store = plan.store(&git)?;
            plan.check(&git, &store, active)?;
            store.verify_launch_allocation(&active.binding, &plan.root)?;
            plan.handoff = Some(nonce()?);
        }
        next.attempt_id.clone_from(&new.attempt_id);
        next.generation = new.generation;
        self.assignments.insert(old.conversation_id.clone(), next);
        Ok(())
    }

    /// Called after the reservation is durable. A crash between Git and host
    /// commit replays the same acquisition request and checks its exact receipt.
    pub fn prepare(&mut self, target: &Target) -> R<Option<Checkout>> {
        self.prepare_with_side_chats(target, &[])
    }

    pub(crate) fn prepare_with_side_chats(
        &mut self,
        target: &Target,
        borrowers: &[crate::owner::ProcessProof],
    ) -> R<Option<Checkout>> {
        let Some(plan) = self.reservation(target)? else {
            return Ok(None);
        };
        let git = git()?;
        let store = plan.store(&git)?;
        let active = if let Some(allocation) = &plan.allocation {
            if let Some(request) = &plan.handoff
                && request != &allocation.request_id
            {
                store.rebind_same_task(
                    &allocation.binding,
                    &plan.root,
                    request,
                    &target.task_id,
                    &target.attempt_id,
                )?
            } else {
                allocation.clone()
            }
        } else {
            let request = Acquire {
                request_id: &plan.request,
                owner_home: &plan.root,
                project: &plan.source,
                task_id: &target.task_id,
                attempt_id: &target.attempt_id,
                persistent: true,
            };
            store.acquire(&request, None).map_err(|_| {
                "Cannot reserve the assigned worktree. Review folder access or retry this same assignment."
            })?
        };
        plan.verify(&store, &active)?;
        store
            .verify_launch_with_borrowers(&active.binding, &plan.root, |pids| {
                plan.allocation.as_ref() == Some(&active)
                    && crate::owner::owns_occupants(borrowers, pids)
            })
            .map_err(
                |_| "Worktree occupied or ownership uncertain. Review the original allocation.",
            )?;
        let path = Path::new(&active.binding.path);
        local_only(&git, path)?;
        if plan.allocation.is_none() {
            let head = head(&git, path)?;
            if head != plan.source.starting_revision || !clean(&git, path)? {
                return Err("The unfinished worktree has changed. Retained for review.".into());
            }
            let branch = git
                .run(path, &["branch", "--show-current"])
                .map_err(|_| "Cannot inspect the worktree branch.")?;
            if branch.is_empty() {
                git.run(path, &["switch", "--no-track", "-c", &plan.branch(), &head])
                    .map_err(|_| "Unable to create the task branch. Existing work retained.")?;
            }
        }
        let checkout = plan.check(&git, &store, &active)?;
        self.assignments
            .get_mut(&target.conversation_id)
            .and_then(|a| a.reservation.as_mut())
            .ok_or("Unknown assignment.")?
            .allocation = Some(active);
        Ok(Some(checkout))
    }

    /// Merge just this worker's completed asynchronous seed into fresh host state.
    pub fn adopt(&mut self, target: &Target, prepared: &Self) -> R<()> {
        self.reservation(target)?;
        let mut current = self.assignment(target)?.clone();
        let result = prepared.assignment(target)?;
        if let Some(plan) = current.reservation.as_mut()
            && (plan.allocation.is_none()
                || plan.handoff.as_ref().is_some_and(|request| {
                    plan.allocation
                        .as_ref()
                        .is_some_and(|old| &old.request_id != request)
                }))
        {
            let active = result
                .reservation
                .as_ref()
                .and_then(|r| r.allocation.clone())
                .ok_or("No completed allocation to adopt.")?;
            if let Some(old) = &plan.allocation
                && (active.rebind_from.as_ref() != Some(&old.binding)
                    || Some(&active.request_id) != plan.handoff.as_ref()
                    || active.binding.attempt_id != target.attempt_id
                    || active.binding.task_id != target.task_id)
            {
                return Err("Worktree lease changed before adoption.".into());
            }
            plan.allocation = Some(active);
        }
        if current != *result {
            return Err("Reservation changed before adoption. Retained for review.".into());
        }
        self.assignments
            .insert(target.conversation_id.clone(), current);
        Ok(())
    }

    pub fn checkout(&self, target: &Target) -> R<Option<Checkout>> {
        self.checkout_with(target, git)
    }

    fn checkout_with(
        &self,
        target: &Target,
        resolve: impl FnOnce() -> R<Git>,
    ) -> R<Option<Checkout>> {
        let Some(plan) = self.reservation(target)? else {
            return Ok(None);
        };
        let active = plan
            .allocation
            .as_ref()
            .ok_or("Worktree setup has not completed.")?;
        let git = resolve()?;
        plan.check(&git, &plan.store(&git)?, active).map(Some)
    }

    /// Read-only local review. Never run repository-supplied diff drivers,
    /// text converters or shell commands. Untracked files are listed by name.
    pub fn read_work(&self, target: &Target) -> R<(String, bool)> {
        if let Ok(assignment) = self.assignment(target)
            && assignment.retired
        {
            let plan = assignment
                .reservation
                .as_ref()
                .ok_or("No assigned worktree.")?;
            let archived = plan.allocation.as_ref().ok_or("No worktree was created.")?;
            let path = plan.recovery(archived)?;
            return Ok((
                format!(
                    "{}\nBranch {}\nBase {}\n\nRetired worktree kept on disk. Reveal the recovery folder to inspect all files, including ignored files.\n{}",
                    path.display(),
                    plan.branch(),
                    plan.source.starting_revision,
                    path.display()
                ),
                false,
            ));
        }
        let checkout = self
            .checkout(target)?
            .ok_or("This agent has no assigned worktree.")?;
        let git = git()?;
        let path = &checkout.path;
        let status = git
            .run(
                path,
                &[
                    "status",
                    "--porcelain=v1",
                    "--untracked-files=normal",
                    "--ignore-submodules=all",
                ],
            )
            .map_err(|_| "Cannot read local worktree status.")?;
        let diff = git
            .run(
                path,
                &[
                    "diff",
                    "--no-ext-diff",
                    "--no-textconv",
                    "--no-color",
                    "--ignore-submodules=all",
                    &checkout.base,
                    "--",
                ],
            )
            .map_err(|_| "Cannot display a bounded UTF-8 diff. Review the worktree in Finder.")?;
        if self.checkout(target)?.as_ref() != Some(&checkout) {
            return Err(
                "The checkout changed while reading. Review the current work again.".into(),
            );
        }
        let mut text = format!(
            "{}\nBranch {}\nBase {}\nHEAD {}\n\nWorking tree\n{}\n\nTracked changes from base\n{}",
            path.display(),
            checkout.branch,
            checkout.base,
            checkout.head,
            if status.is_empty() {
                "Clean (submodules excluded)"
            } else {
                &status
            },
            if diff.is_empty() {
                "No tracked changes (submodules excluded)"
            } else {
                &diff
            }
        );
        // Keep the JSON-safe worst case, including escaping, below one frame.
        const LIMIT: usize = 128 * 1024;
        let truncated = text.len() > LIMIT;
        if truncated {
            text.truncate(text.floor_char_boundary(LIMIT));
        }
        Ok((text, truncated))
    }

    pub(crate) fn unallocated(&self, target: &Target) -> R<bool> {
        Ok(self.reservation(target)?.is_some_and(|reservation| {
            reservation.allocation.is_none()
                && reservation.handoff.is_none()
                && reservation.review.is_none()
        }))
    }

    /// Before a direct worker's first checkout, only the frozen registration
    /// can supply draft skill policy. Callers still validate the live source.
    pub(crate) fn pending_worker_skills(&self, target: &Target, project: Option<&str>) -> R<bool> {
        if !target.is_worker_thread() || !self.unallocated(target)? {
            return Ok(false);
        }
        let plan = self.reservation(target)?.ok_or("Missing worker project.")?;
        if project != Some(plan.source.checkout_id.as_str())
            || self
                .source(&plan.source.checkout_id)?
                .binding
                .canonical_path
                != plan.source.canonical_path
        {
            return Err("Select the original project again.".into());
        }
        Ok(true)
    }

    pub(crate) fn assigned(&self, target: &Target) -> bool {
        matches!(self.reservation(target), Ok(Some(_)))
    }

    pub fn retained(&self, target: &Target) -> bool {
        if self.assignment(target).is_ok_and(|a| a.retired) {
            return false;
        }
        match self.reservation(target) {
            Ok(None) => false,
            Ok(Some(plan)) if plan.allocation.is_none() => plan.unused().is_err(),
            _ => true,
        }
    }

    /// Review the exact reservation without moving or retiring anything.
    /// Execute still has to re-acquire and verify the worktree under lock.
    pub(crate) fn check_retirement(&self, target: &Target) -> R<()> {
        let Some(plan) = self.reservation(target)? else {
            return Ok(());
        };
        let Some(active) = &plan.allocation else {
            return plan.unused();
        };
        plan.verify_retirement_owner(active, target)?;
        plan.store(&git()?)?
            .check_retirement(active, &plan.root, &plan.branch())
    }

    /// App Retire only, after the host has fenced the execution and staged
    /// the tree transition. Keep the original assignment and recovery receipt.
    pub(crate) fn retire(&mut self, target: &Target) -> R<String> {
        self.reservation(target)?;
        let assignment = self
            .assignments
            .get_mut(&target.conversation_id)
            .ok_or("Unknown assignment.")?;
        let message = match assignment.reservation.as_mut() {
            None => "Agent retired.".to_owned(),
            Some(plan) => {
                if let Some(active) = &plan.allocation {
                    plan.verify_retirement_owner(active, target)?;
                    let archived = plan.store(&git()?)?.retire_unchanged(
                        active,
                        &plan.root,
                        &plan.branch(),
                    )?;
                    let recovery = plan.recovery(&archived)?;
                    plan.allocation = Some(archived);
                    format!(
                        "Agent retired. Branch and files kept on disk at {}.",
                        recovery.display()
                    )
                } else {
                    plan.unused()?;
                    "Agent retired. No worktree was created.".to_owned()
                }
            }
        };
        assignment.retired = true;
        Ok(message)
    }

    /// A review does not dispose of a standing agent's lease, remove files,
    /// infer remote landing or transfer the assignment to another task.
    pub fn cleanup(&self, target: &Target) -> R<String> {
        if let Some(plan) = self.reservation(target)?
            && plan.allocation.is_none()
        {
            plan.unused()?;
            return Ok("No worktree has been created. Only a project reservation exists.".into());
        }
        let Some(checked) = self.checkout(target)? else {
            return Ok("No assigned worktree.".into());
        };
        let reason = if !clean(&git()?, &checked.path)? {
            "Modified, untracked or ignored files are present."
        } else if checked.head != checked.base {
            "Local commits have no verified landing evidence."
        } else {
            "No local changes found. This standing assignment keeps the worktree for reuse. Retiring the agent moves the worktree to a recovery folder and keeps all files on disk."
        };
        Ok(format!(
            "Worktree retained at {}. {reason}",
            checked.path.display()
        ))
    }
}

impl Reservation {
    fn recovery(&self, archived: &Allocation) -> R<PathBuf> {
        let observation = self.store(&git()?)?.observe(&archived.binding)?;
        if archived.state != State::Archived
            || observation.error.is_some()
            || observation.allocation.as_ref() != Some(archived)
            || archived.owner_home != self.root
            || archived.project != self.source
            || archived.request_id != *self.handoff.as_ref().unwrap_or(&self.request)
        {
            return Err("Recovery folder identity changed. Files retained.".into());
        }
        Ok(observation.path)
    }

    fn verify_retirement_owner(&self, active: &Allocation, target: &Target) -> R<()> {
        if active.binding.task_id != target.task_id
            || active.binding.attempt_id != target.attempt_id
            || active.request_id != *self.handoff.as_ref().unwrap_or(&self.request)
        {
            return Err("Worktree transfer or ownership unresolved. Checkout retained.".into());
        }
        Ok(())
    }

    fn unused(&self) -> R<()> {
        self.store(&git()?)?
            .verify_unused_request(&self.root, &self.request)
    }

    fn store(&self, git: &Git) -> R<Store> {
        if directory(&self.root)? != self.root_identity {
            return Err("The owning workspace was replaced. Worktree retained.".into());
        }
        let store = Store::with_git(&self.source, git.clone())
            .map_err(|_| "Project location or base changed. Restore the original checkout.")?;
        local_only(git, &self.source.canonical_path)?;
        Ok(store)
    }

    fn branch(&self) -> String {
        format!("multplx/{}", self.request)
    }

    fn verify(&self, store: &Store, allocation: &Allocation) -> R<()> {
        let observation = store
            .observe(&allocation.binding)
            .map_err(|_| "Cannot verify the worktree lease. Retained for review.")?;
        if observation.error.is_some()
            || observation.allocation.as_ref() != Some(allocation)
            || allocation.owner_home != self.root
            || allocation.state != State::Active
            || allocation.project != self.source
            || allocation.request_id != self.handoff.as_ref().unwrap_or(&self.request).as_str()
            || !allocation.binding.persistent
        {
            return Err("Worktree identity or lease changed. Retained for review.".into());
        }
        Ok(())
    }

    fn check(&self, git: &Git, store: &Store, allocation: &Allocation) -> R<Checkout> {
        self.verify(store, allocation)?;
        let path = Path::new(&allocation.binding.path);
        local_only(git, path)?;
        let branch = self.branch();
        let base = self.source.starting_revision.clone();
        let head = head(git, path)?;
        if git.run(path, &["symbolic-ref", "--quiet", "HEAD"]).ok()
            != Some(format!("refs/heads/{branch}"))
            || git
                .run(path, &["merge-base", "--is-ancestor", &base, &head])
                .is_err()
        {
            return Err("The task branch or history changed. Preserve this worktree and review its original base.".into());
        }
        Ok(Checkout {
            git_common: self.source.common_git_dir.clone(),
            git_dir: PathBuf::from(
                git.run(path, &["rev-parse", "--absolute-git-dir"])
                    .map_err(|_| "Cannot verify the linked worktree metadata.")?,
            ),
            git_identity: self.git_identity.clone(),
            path: path.into(),
            lease: allocation.binding.lease_id.clone(),
            project_id: self.source.checkout_id.clone(),
            base,
            head,
            branch,
        })
    }
}

fn head(git: &Git, path: &Path) -> R<String> {
    git.run(path, &["rev-parse", "--verify", "HEAD^{commit}"])
        .map_err(|_| "Cannot verify the task commit.".into())
}

fn clean(git: &Git, path: &Path) -> R<bool> {
    git.run(
        path,
        &[
            "status",
            "--porcelain=v1",
            "--untracked-files=all",
            "--ignored",
            "--ignore-submodules=none",
        ],
    )
    .map(|status| status.is_empty())
    .map_err(|_| "Cannot verify worktree contents. Retained for review.".into())
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::symlink;

    #[test]
    fn packaged_tool_requires_matching_signature_layout_and_digest() {
        // Exercise only the verifier with an ad hoc signed stand-in, never
        // execute it or mistake this for release-signing proof.
        let temp = tempfile::tempdir().unwrap();
        let contents = temp.path().canonicalize().unwrap().join("Contents");
        let helpers = contents.join("Helpers");
        fs::create_dir_all(&helpers).unwrap();
        fs::create_dir_all(contents.join("Resources/Git/share/git-core/templates")).unwrap();
        let tool = helpers.join("git");
        let manifest = contents.join("Resources/RuntimeManifest.json");
        fs::copy(std::env::current_exe().unwrap(), &tool).unwrap();
        assert!(bundled(&contents).is_err());
        let status = std::process::Command::new("/usr/bin/codesign")
            .env_clear()
            .args([
                "--force",
                "--sign",
                "-",
                "--identifier",
                "com.kashyaptan.multplx.tests.git",
            ])
            .arg(&tool)
            .status()
            .unwrap();
        assert!(status.success());
        let digest = format!("{:x}", Sha256::digest(fs::read(&tool).unwrap()));
        let write = |hash: &str| {
            fs::write(
                &manifest,
                serde_json::json!({"files":{"Helpers/git":hash}}).to_string(),
            )
            .unwrap()
        };
        write("stale");
        assert!(bundled(&contents).is_err());
        write(&digest);
        bundled(&contents).unwrap();
        let other = helpers.join("another");
        fs::rename(&tool, &other).unwrap();
        symlink(other, &tool).unwrap();
        assert!(bundled(&contents).is_err());
    }
}
