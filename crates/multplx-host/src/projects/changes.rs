//! A foreground, read-only inspection. Clients choose a comparison and an
//! opaque row ID, never a path, revision, remote URL or Git option.
use super::*;
use sha2::{Digest, Sha256};
use std::time::Instant;

#[derive(Debug, Copy, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Comparison {
    Status,
    Working,
    Commits,
    Combined,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Changes {
    pub project_id: String,
    pub comparison: Comparison,
    pub branch: String,
    pub head: String,
    pub base: Option<String>,
    pub origin: Option<String>,
    pub staged: usize,
    pub unstaged: usize,
    pub conflicts: usize,
    pub untracked: usize,
    pub names: Vec<String>,
    pub tracked: usize,
    pub binary: usize,
    pub additions: u64,
    pub deletions: u64,
    pub files: Vec<File>,
    pub patch: Option<String>,
    pub truncated: bool,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct File {
    pub id: String,
    pub path: String,
    pub previous: Option<String>,
    pub additions: Option<u64>,
    pub deletions: Option<u64>,
}

// Allow room for JSON escaping, IDs and metadata inside the host's 1 MiB frame.
const PATH_LIMIT: usize = 24 * 1024;
const ROW_LIMIT: usize = 250;
const PATCH_LIMIT: usize = 64 * 1024;
const INVALID: &str =
    "Incomplete or unsupported Git output. Refresh or review the checkout locally.";
const MOVED: &str = "The checkout or file list changed. Refresh Changes and select a file again.";

#[derive(PartialEq, Eq)]
struct Location {
    path: PathBuf,
    branch: String,
    head: String,
    base: Option<String>,
    lease: Option<String>,
}

impl Projects {
    pub(crate) fn read_changes(
        &self,
        target: &Target,
        main: bool,
        project_id: String,
        comparison: Comparison,
        file: Option<String>,
    ) -> R<Changes> {
        let deadline = Instant::now() + std::time::Duration::from_secs(8);
        let git = git()?.with_deadline(deadline);
        let verify = || -> R<Location> {
            if main {
                let source = self.sources.get(&project_id).ok_or(MOVED)?.current(&git)?;
                let path = source.canonical_path;
                let branch = git
                    .run(&path, &["branch", "--show-current"])
                    .map_err(|_| INVALID)?;
                Ok(Location {
                    path,
                    branch,
                    head: source.starting_revision,
                    base: None,
                    lease: None,
                })
            } else {
                let tree = self
                    .checkout_with(target, || Ok(git.clone()))?
                    .filter(|tree| tree.project_id == project_id)
                    .ok_or("No managed checkout is available for this assignment.")?;
                Ok(Location {
                    path: tree.path,
                    branch: tree.branch,
                    head: tree.head,
                    base: Some(tree.base),
                    lease: Some(tree.lease),
                })
            }
        };
        let result = (|| {
            let location = verify()?;
            let result = location.read(&git, comparison, file.as_deref(), &project_id)?;
            if verify()? != location {
                return Err(MOVED.to_owned());
            }
            Ok(result)
        })();
        if Instant::now() >= deadline {
            return Err("Git inspection timed out. Try a smaller comparison or review the checkout locally.".into());
        }
        result
    }
}

// Do not expose raw remote URLs, embedded credentials or arbitrary remote helpers.
fn repository(raw: &str) -> Option<String> {
    let (host, path) = if let Some(rest) = raw.strip_prefix("git@") {
        rest.split_once(':')?
    } else {
        raw.strip_prefix("https://")
            .or_else(|| raw.strip_prefix("ssh://git@"))?
            .split_once('/')?
    };
    let path = path.strip_suffix('/').unwrap_or(path);
    let (owner, name) = path.strip_suffix(".git").unwrap_or(path).split_once('/')?;
    let valid = |s: &str, extra: &[u8]| {
        !s.is_empty()
            && !matches!(s, "." | "..")
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || extra.contains(&b))
    };
    if host.len() > 253
        || owner.len() > 100
        || name.len() > 100
        || !valid(host, b"-.")
        || !valid(owner, b"-")
        || !valid(name, b"._-")
    {
        return None;
    }
    Some(format!("{host}/{owner}/{name}").to_ascii_lowercase())
}

impl Location {
    fn read(
        &self,
        git: &Git,
        comparison: Comparison,
        selected: Option<&str>,
        project_id: &str,
    ) -> R<Changes> {
        let origin = git
            .run(&self.path, &["config", "--get-all", "remote.origin.url"])
            .ok()
            .as_deref()
            .and_then(repository);
        let mut data = Changes {
            project_id: project_id.into(),
            comparison,
            branch: self.branch.clone(),
            head: self.head.clone(),
            base: self.base.clone(),
            origin,
            staged: 0,
            unstaged: 0,
            conflicts: 0,
            untracked: 0,
            names: vec![],
            tracked: 0,
            binary: 0,
            additions: 0,
            deletions: 0,
            files: vec![],
            patch: None,
            truncated: false,
        };
        let status = || {
            git.run(
                &self.path,
                &[
                    "status",
                    "--porcelain=v1",
                    "-z",
                    "--untracked-files=all",
                    "--ignore-submodules=all",
                ],
            )
            .map_err(|_| INVALID)
        };
        let before = status()?;
        data.status(&before)?;
        if comparison != Comparison::Status {
            if comparison != Comparison::Commits && data.conflicts != 0 {
                return Err(
                    "Working changes include unresolved conflicts. Review them locally.".into(),
                );
            }
            let mut args = vec![
                "--literal-pathspecs",
                "diff",
                "--no-ext-diff",
                "--no-textconv",
                "--no-color",
                "--ignore-submodules=all",
                "--no-relative",
                "--find-renames",
                "-l500",
                "--numstat",
                "-z",
            ];
            let start = if comparison == Comparison::Working {
                &self.head
            } else {
                self.base
                    .as_ref()
                    .ok_or("This checkout has no assigned base.")?
            };
            args.push(start);
            if comparison == Comparison::Commits {
                args.push(&self.head);
            }
            args.push("--");
            let stats = git.run(&self.path, &args).map_err(|_| INVALID)?;
            // IDs also change if HEAD, the lease, comparison or numstat changes.
            let mut hash = Sha256::new();
            hash.update(
                serde_json::to_vec(&(
                    project_id,
                    &self.lease,
                    &self.head,
                    &self.base,
                    &self.branch,
                    comparison,
                ))
                .map_err(|_| INVALID)?,
            );
            hash.update(stats.as_bytes());
            data.rows(&stats, hash)?;
            if let Some(id) = selected {
                let row = data
                    .files
                    .iter()
                    .find(|f| f.id == id && f.additions.is_some())
                    .ok_or(MOVED)?;
                args.insert(2, "--patch");
                args.extend(row.previous.as_deref());
                args.push(&row.path);
                let output = git.run(&self.path, &args).map_err(
                    |_| "Patch unavailable, too large or not UTF-8. Inspect it locally.",
                )?;
                // The literal pathspec can still match a directory after a rename.
                // Show only one matching row from the very same diff as the patch.
                let (stats, patch) = output.split_once("\0\0diff --git ").ok_or(MOVED)?;
                if stats != row.record() {
                    return Err(MOVED.into());
                }
                data.truncated = patch.len() > PATCH_LIMIT;
                let prefix = &patch[..patch.floor_char_boundary(PATCH_LIMIT)];
                data.patch = Some(format!("diff --git {prefix}"));
            }
            if status()? != before {
                return Err(MOVED.into());
            }
        } else if selected.is_some() {
            return Err(MOVED.into());
        }
        Ok(data)
    }
}

impl File {
    fn record(&self) -> String {
        let rename = self
            .previous
            .as_ref()
            .map(|old| format!("\0{old}\0"))
            .unwrap_or_default();
        format!(
            "{}\t{}\t{rename}{}",
            self.additions.unwrap_or_default(),
            self.deletions.unwrap_or_default(),
            self.path
        )
    }
}

impl Changes {
    fn status(&mut self, text: &str) -> R<()> {
        let mut bytes = 0;
        let mut fields = text.split_terminator('\0');
        while let Some(row) = fields.next() {
            let [x, y, b' ', ..] = row.as_bytes() else {
                return Err(INVALID.into());
            };
            if let Some(path) = row.strip_prefix("?? ") {
                self.untracked += 1;
                bytes += row.len();
                if self.comparison != Comparison::Status
                    && self.names.len() < ROW_LIMIT
                    && bytes <= PATH_LIMIT
                {
                    self.names.push(path.to_owned());
                }
            } else if *x == b'U' || *y == b'U' || row.starts_with("AA ") || row.starts_with("DD ") {
                self.conflicts += 1;
            } else {
                self.staged += usize::from(*x != b' ');
                self.unstaged += usize::from(*y != b' ');
                if [x, y].iter().any(|c| matches!(c, b'R' | b'C')) {
                    fields.next().ok_or(INVALID)?;
                }
            }
        }
        Ok(())
    }

    fn rows(&mut self, stats: &str, hash: Sha256) -> R<()> {
        let mut fields = stats.split_terminator('\0');
        let mut bytes = 0;
        while let Some(row) = fields.next() {
            let mut parts = row.splitn(3, '\t');
            let added = parts.next().ok_or(INVALID)?;
            let removed = parts.next().ok_or(INVALID)?;
            let mut path = parts.next().ok_or(INVALID)?;
            let previous = if path.is_empty() {
                let old = fields.next().ok_or(INVALID)?;
                path = fields.next().ok_or(INVALID)?;
                Some(old)
            } else {
                None
            };
            let (additions, deletions) = if (added, removed) == ("-", "-") {
                self.binary += 1;
                (None, None)
            } else {
                let plus = added.parse().map_err(|_| INVALID)?;
                let minus = removed.parse().map_err(|_| INVALID)?;
                self.additions = self.additions.checked_add(plus).ok_or(INVALID)?;
                self.deletions = self.deletions.checked_add(minus).ok_or(INVALID)?;
                (Some(plus), Some(minus))
            };
            self.tracked += 1;
            bytes += path.len() + previous.map_or(0, str::len);
            if self.files.len() < ROW_LIMIT && bytes <= PATH_LIMIT {
                let id = format!(
                    "{:x}",
                    hash.clone()
                        .chain_update(self.tracked.to_be_bytes())
                        .finalize()
                );
                self.files.push(File {
                    id,
                    path: path.into(),
                    previous: previous.map(Into::into),
                    additions,
                    deletions,
                });
            }
        }
        Ok(())
    }
}

#[test]
fn widget_changes_never_passes_through_raw_origins() {
    for good in [
        "https://github.com/Test/Repo.git",
        "git@github.com:Test/Repo",
        "ssh://git@github.com/Test/Repo",
    ] {
        assert_eq!(repository(good).as_deref(), Some("github.com/test/repo"));
    }
    for bad in [
        "https://token@github.com/Test/Repo",
        "https://github.com/Test/Repo?secret",
        "https://github.com/Test/Repo\nother",
        "file:///tmp",
        "https://github.com/../Repo",
        "https://github.com/Test/Repo/extra",
    ] {
        assert!(repository(bad).is_none());
    }
}

#[test]
fn widget_changes_expired_budget_stops_before_git_runs() {
    let deadline = Instant::now() - std::time::Duration::from_secs(1);
    let git = git().unwrap().with_deadline(deadline);
    assert_eq!(
        git.clone().run(Path::new("/"), &["--version"]).unwrap_err(),
        "Git inspection timed out"
    );
    assert!(
        inspect_checkout_with_git(Path::new("/"), &git)
            .unwrap_err()
            .contains("Git inspection timed out")
    );
}
