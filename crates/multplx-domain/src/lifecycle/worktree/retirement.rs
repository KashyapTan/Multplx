//! Dedicated retirement of a standing native assignment. The app authenticates
//! the lifecycle transition. The repository owner independently verifies its
//! exact receipt. No remote, publication heuristic or implicit CLI release.
use super::*;
use std::os::unix::fs::DirBuilderExt;

const RETIRING: &str = "Native assignment retirement at its unchanged base";
const UNKNOWN: &str = "Worktree ownership or contents are uncertain. Checkout retained.";

fn absent(path: &Path) -> bool {
    matches!(fs::symlink_metadata(path), Err(err) if err.kind() == std::io::ErrorKind::NotFound)
}

impl Store {
    /// A host image can predate Git preparation. Check the same deterministic
    /// key as acquire, without creating a store, lease or worktree during review.
    pub fn verify_unused_request(&self, home: &Path, request: &str) -> Result<()> {
        let id = key(&format!("{}:{request}", home.display()));
        let path = self.paths.join(&id);
        if !absent(&self.record_path(&id)?) || !absent(&path) || self.inventory()?.contains(&path) {
            return Err("Worktree setup was interrupted. Retain the allocation and retry the same assignment.".into());
        }
        Ok(())
    }

    // Preserve the original lease binding and handoff chain. Only a
    // successfully archived receipt changes the location exposed by observe.
    fn recovery_path(&self, active: &Allocation) -> PathBuf {
        self.paths
            .with_extension("recovery")
            .join(&active.binding.allocation_id)
    }

    pub(super) fn observed_path(&self, allocation: &Allocation) -> PathBuf {
        if allocation.state == State::Archived {
            self.recovery_path(allocation)
        } else {
            PathBuf::from(&allocation.binding.path)
        }
    }

    /// App-only transition. Git moves the entire directory including ignored
    /// files. Never unlink, copy across volumes or delete the recovery copy.
    pub fn retire_unchanged(
        &self,
        active: &Allocation,
        home: &Path,
        branch: &str,
    ) -> Result<Allocation> {
        self.archive(active, home, branch, || {}, None)
    }

    /// Validate an app proposal against the live worktree and lease without
    /// saving any state, creating a recovery directory or moving files.
    pub fn check_retirement(&self, active: &Allocation, home: &Path, branch: &str) -> Result<()> {
        self.archive_worktree(active, home, branch, || {}, None, true)
            .map(|_| ())
    }

    pub(super) fn archive(
        &self,
        active: &Allocation,
        home: &Path,
        branch: &str,
        before_move: impl FnOnce(),
        fault: Option<Fault>,
    ) -> Result<Allocation> {
        self.archive_worktree(active, home, branch, before_move, fault, false)
    }

    fn archive_worktree(
        &self,
        active: &Allocation,
        home: &Path,
        branch: &str,
        before_move: impl FnOnce(),
        fault: Option<Fault>,
        preview: bool,
    ) -> Result<Allocation> {
        if self.git.program.is_none()
            || !active.binding.persistent
            || active.state != State::Active
            || active.owner_home != home
            || active.project != self.project
            || !branch.starts_with("multplx/")
        {
            return Err(UNKNOWN.into());
        }
        let _operation = self.operation()?;
        let mut current = self.token(&active.binding)?;
        let mut expected = active.clone();
        if matches!(current.state, State::Archiving | State::Archived) {
            expected.state = current.state.clone();
            expected.reason = Some(RETIRING.into());
        }
        if current != expected {
            return Err(UNKNOWN.into());
        }
        let source = Path::new(&active.binding.path);
        let dest = self.recovery_path(active);
        let parent = dest.parent().ok_or(UNKNOWN)?;
        let pending = current.state != State::Active;
        let moved = pending && absent(source) && !absent(&dest);
        if !moved {
            if current.state == State::Archived
                || !absent(&dest)
                || self.inventory()?.contains(&dest)
            {
                return Err(UNKNOWN.into());
            }
            self.verify_worktree(&current, false)?;
            self.verify_unchanged(source, branch)?;
            occupants(source)?;
            if absent(parent) {
                if preview {
                    return Ok(current);
                }
                fs::DirBuilder::new()
                    .mode(0o700)
                    .create(parent)
                    .map_err(|_| UNKNOWN)?;
            }
        }
        let dir = fs::symlink_metadata(parent).map_err(|_| UNKNOWN)?;
        if !dir.is_dir()
            || dir.mode() & 0o077 != 0
            || dir.uid() != rustix::process::geteuid().as_raw()
            || fs::canonicalize(parent).as_deref().ok() != Some(parent)
            || Some(dir.dev()) != active.directory_identity.map(|id| id.0)
        {
            return Err(
                "A private recovery folder on the same volume is required. Worktree retained."
                    .into(),
            );
        }
        if preview && !moved {
            return Ok(current);
        }
        let same_directory = || {
            fs::symlink_metadata(parent).is_ok_and(|now| {
                now.is_dir()
                    && now.dev() == dir.dev()
                    && now.ino() == dir.ino()
                    && now.uid() == dir.uid()
                    && now.mode() & 0o077 == 0
            })
        };
        if !moved {
            current.state = State::Archiving;
            current.reason = Some(RETIRING.into());
            self.save(&current)?;
            self.verify_worktree(&current, false)?;
            self.verify_unchanged(source, branch)?;
            occupants(source)?;
            before_move();
            let original = fs::symlink_metadata(source).map_err(|_| UNKNOWN)?;
            if !same_directory()
                || !absent(&dest)
                || !original.is_dir()
                || active.directory_identity != Some((original.dev(), original.ino()))
            {
                return Err(UNKNOWN.into());
            }
            self.git.run(&self.project.canonical_path, &["worktree", "move", "--", &active.binding.path, text(&dest)?])
                .map_err(|_| format!("Git could not confirm the move. Keep both locations and retry retirement. Recovery path {}", dest.display()))?;
            if fault == Some(Fault::AfterGit) {
                return Err("injected after Git move".into());
            }
        }
        // Reconcile the rename-before-save window without following a
        // replacement or repairing an ambiguous Git registration.
        current.state = State::Archived;
        if !same_directory() || !absent(source) || self.inventory()?.iter().any(|p| p == source) {
            return Err(UNKNOWN.into());
        }
        self.verify_worktree(&current, false).map_err(|_| {
            format!(
                "Git recovery is unconfirmed. Files retained at {}.",
                dest.display()
            )
        })?;
        self.verify_private_metadata(
            &dest,
            &PathBuf::from(self.git.run(&dest, &["rev-parse", "--absolute-git-dir"])?),
        )?;
        if self
            .git
            .run(&dest, &["symbolic-ref", "--quiet", "HEAD"])
            .ok()
            != Some(format!("refs/heads/{branch}"))
        {
            return Err(format!(
                "The branch changed during recovery. Files kept at {}.",
                dest.display()
            ));
        }
        if !preview && expected.state != State::Archived {
            self.save(&current)?;
        }
        Ok(current)
    }

    fn verify_unchanged(&self, path: &Path, branch: &str) -> Result<()> {
        let git = |args: &[&str]| self.git.run(path, args).map_err(|_| UNKNOWN.to_string());
        if git(&["symbolic-ref", "--quiet", "HEAD"])? != format!("refs/heads/{branch}") {
            return Err("The assigned branch changed. Worktree retained.".into());
        }
        if git(&["rev-parse", "HEAD"])? != self.project.starting_revision
            || git(&["reflog", "show", "--format=%H", "HEAD"])?
                .lines()
                .any(|id| id != self.project.starting_revision)
        {
            return Err(
                "Local commits have no verified landing evidence. Worktree and branch retained."
                    .into(),
            );
        }
        if !git(&[
            "status",
            "--porcelain=v1",
            "--untracked-files=all",
            "--ignored",
            "--ignore-submodules=none",
        ])?
        .is_empty()
        {
            return Err(
                "Modified, untracked or ignored files are present. Worktree retained.".into(),
            );
        }
        // Status can hide assume-unchanged, sparse and submodule entries.
        let index = git(&["ls-files", "-v", "--stage", "-z"])?;
        let mut files = Vec::new();
        for line in index.split_terminator('\0') {
            let (fields, name) = line.split_once('\t').ok_or(UNKNOWN)?;
            let fields = fields.split(' ').collect::<Vec<_>>();
            match fields.as_slice() {
                ["H", "100644" | "100755", id, "0"] => files.push((name, *id)),
                ["H", "120000", _, "0"] if path.join(name).is_symlink() => (),
                _ => {
                    return Err(
                        "Hidden index entries or submodules require review. Worktree retained."
                            .into(),
                    );
                }
            }
        }
        // A clean status can mask local bytes (for example CRLF conversion).
        // Hash without filters, without writing objects, and fail on any doubt.
        for chunk in files.chunks(128) {
            let mut args = vec!["hash-object", "--no-filters", "--"];
            for (name, _) in chunk {
                if !fs::symlink_metadata(path.join(name)).is_ok_and(|m| m.is_file()) {
                    return Err(UNKNOWN.into());
                }
                args.push(name);
            }
            if git(&args)?.lines().ne(chunk.iter().map(|(_, hash)| *hash)) {
                return Err("Local file bytes differ from Git. Worktree retained.".into());
            }
        }
        let admin = PathBuf::from(git(&["rev-parse", "--absolute-git-dir"])?);
        self.verify_private_metadata(path, &admin)
    }

    fn verify_private_metadata(&self, path: &Path, admin: &Path) -> Result<()> {
        if !fs::symlink_metadata(path.join(".git")).is_ok_and(|m| m.is_file())
            || fs::read_to_string(path.join(".git"))
                .map_err(|_| UNKNOWN)?
                .trim_end()
                != format!("gitdir: {}", admin.display())
            || admin.parent() != Some(self.project.common_git_dir.join("worktrees").as_path())
            || fs::canonicalize(admin).as_deref().ok() != Some(admin)
            || fs::read_to_string(admin.join("gitdir"))
                .map_err(|_| UNKNOWN)?
                .trim_end()
                != text(&path.join(".git"))?
        {
            return Err(UNKNOWN.into());
        }
        // Git removes private metadata too. Preserve in-progress operations,
        // private refs, worktree locks and any unrecognised content.
        for entry in fs::read_dir(admin).map_err(|_| UNKNOWN)? {
            let entry = entry.map_err(|_| UNKNOWN)?;
            let kind = entry.file_type().map_err(|_| UNKNOWN)?;
            let known = match entry.file_name().to_str() {
                Some("HEAD" | "commondir" | "gitdir" | "index") => kind.is_file(),
                Some("ORIG_HEAD") => {
                    kind.is_file()
                        && fs::read_to_string(entry.path())
                            .map_err(|_| UNKNOWN)?
                            .trim_end()
                            == self.project.starting_revision
                }
                Some("refs") => {
                    kind.is_dir()
                        && fs::read_dir(entry.path())
                            .map_err(|_| UNKNOWN)?
                            .next()
                            .is_none()
                }
                Some("logs") => {
                    kind.is_dir()
                        && fs::read_dir(entry.path()).map_err(|_| UNKNOWN)?.all(|e| {
                            e.is_ok_and(|item| {
                                item.file_name() == "HEAD"
                                    && item.file_type().is_ok_and(|t| t.is_file())
                            })
                        })
                }
                _ => false,
            };
            if !known {
                return Err(
                    "Private Git data or a worktree lock requires review. Worktree retained."
                        .into(),
                );
            }
        }
        Ok(())
    }
}
