use multplx_host::{
    projects::Projects,
    protocol::{BatchItem, Command, Target},
};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command as Process,
};
use tempfile::TempDir;

fn git(path: &Path, args: &[&str]) -> String {
    #[cfg(target_os = "macos")]
    let binary = [
        "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
    ]
    .into_iter()
    .find(|p| Path::new(p).is_file())
    .unwrap();
    #[cfg(not(target_os = "macos"))]
    let binary = "/usr/bin/git";
    let output = Process::new(binary)
        .arg("-C")
        .arg(path)
        .args(args)
        .env_clear()
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap().trim().into()
}

fn worker(name: &str) -> Target {
    Target {
        home_id: format!("home-{name}"),
        owner_id: "root1".into(),
        epoch: 1,
        conversation_id: name.into(),
        task_id: "same-task".into(),
        attempt_id: "attempt-1".into(),
        generation: 1,
        revision: 1,
        execution_id: "exec-1".into(),
        session_id: None,
        turn_id: None,
    }
}

fn item(project_id: Option<String>) -> BatchItem {
    BatchItem {
        id: "same-task".into(),
        name: "Test".into(),
        role: "implementer".into(),
        text: "Scoped work".into(),
        provider: "codex".into(),
        model: "test".into(),
        project_id,
        hold_seconds: 0,
    }
}

fn repo(path: &Path) {
    fs::create_dir(path).unwrap();
    git(path, &["init", "-b", "main"]);
    git(path, &["config", "user.name", "Test"]);
    git(path, &["config", "user.email", "test@example.invalid"]);
    fs::write(path.join("tracked"), "base").unwrap();
    fs::write(path.join(".gitignore"), "ignored\n").unwrap();
    git(path, &["add", "."]);
    git(path, &["commit", "-m", "Base"]);
}

struct Fixture {
    _temp: TempDir,
    root: PathBuf,
    repo: PathBuf,
    projects: Projects,
    target: Target,
    task: BatchItem,
}
impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let parent = temp.path().canonicalize().unwrap();
        let root = parent.join("private");
        let source = parent.join("My checkout");
        fs::create_dir(&root).unwrap();
        repo(&source);
        let mut projects = Projects::default();
        let id = projects.add(&root, &source).unwrap().id;
        let target = worker("worker-1");
        let task = item(Some(id));
        projects.bind(&root, &target, &task).unwrap();
        Self {
            _temp: temp,
            root,
            repo: source,
            projects,
            target,
            task,
        }
    }
}

#[test]
fn project_free_research_omits_git_and_never_falls_back_to_cwd() {
    let root = tempfile::tempdir().unwrap();
    let mut projects = Projects::default();
    let target = worker("research");
    let mut task = item(None);
    assert!(projects.bind(root.path(), &target, &task).is_err());
    task.role = "researcher".into();
    projects.bind(root.path(), &target, &task).unwrap();
    assert!(projects.prepare(&target).unwrap().is_none());
    assert!(projects.checkout(&target).unwrap().is_none());
    assert!(!projects.retained(&target));
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 0);
    assert!(projects.bind(root.path(), &target, &task).is_err());
    let main = Target {
        task_id: "main".into(),
        ..worker("main")
    };
    assert!(projects.prepare(&main).unwrap().is_none());
    assert!(projects.checkout(&worker("unknown")).is_err());
}

#[test]
fn base_is_pinned_per_assignment_and_borrowed_changes_never_move() {
    let Fixture {
        mut projects,
        repo,
        root,
        target,
        task,
        _temp,
    } = Fixture::new();
    let old = git(&repo, &["rev-parse", "HEAD"]);
    fs::write(repo.join("tracked"), "next").unwrap();
    git(&repo, &["commit", "-am", "Next"]);
    let next = git(&repo, &["rev-parse", "HEAD"]);
    fs::write(repo.join("tracked"), "unsaved").unwrap();
    let other = worker("worker-2");
    projects.bind(&root, &other, &task).unwrap();
    let mut staged = projects.clone();
    let first = staged.prepare(&target).unwrap().unwrap();
    assert_eq!(first.head, old);
    assert_eq!(first.base, old);
    assert_ne!(first.path, repo);
    assert_eq!(
        fs::read_to_string(first.path.join("tracked")).unwrap(),
        "base"
    );
    assert_eq!(
        git(&first.path, &["branch", "--show-current"]),
        first.branch
    );
    assert!(projects.checkout(&target).is_err());
    let second = projects.prepare(&other).unwrap().unwrap();
    projects.adopt(&target, &staged).unwrap();
    assert_eq!(second.base, next);
    assert_ne!(first.path, second.path);
    assert_ne!(first.lease, second.lease);
    assert_eq!(projects.checkout(&other).unwrap().unwrap(), second);
    assert_eq!(projects.checkout(&target).unwrap().unwrap(), first);
    assert_eq!(git(&repo, &["branch", "--show-current"]), "main");
    assert_eq!(fs::read_to_string(repo.join("tracked")).unwrap(), "unsaved");
}

#[test]
fn crash_before_adoption_reuses_exact_allocation_and_rejects_replaced_owners() {
    let Fixture {
        mut projects,
        target,
        root,
        _temp,
        ..
    } = Fixture::new();
    let durable = serde_json::to_vec(&projects).unwrap();
    let checkout = projects.prepare(&target).unwrap().unwrap();
    let mut recovered: Projects = serde_json::from_slice(&durable).unwrap();
    let current = Target {
        epoch: 2,
        owner_id: "restarted".into(),
        revision: 2,
        execution_id: "new".into(),
        ..target.clone()
    };
    assert_eq!(recovered.prepare(&current).unwrap().unwrap(), checkout);
    for stale in [
        Target {
            generation: 2,
            ..current.clone()
        },
        Target {
            home_id: "other".into(),
            ..current.clone()
        },
        Target {
            task_id: "other".into(),
            ..current.clone()
        },
        Target {
            attempt_id: "new".into(),
            ..current.clone()
        },
    ] {
        assert!(recovered.prepare(&stale).is_err());
        assert!(recovered.cleanup(&stale).is_err());
        assert!(recovered.retained(&stale));
    }
    fs::rename(&root, root.with_file_name("previous")).unwrap();
    fs::create_dir(&root).unwrap();
    assert!(recovered.prepare(&current).is_err());
    assert!(recovered.checkout(&current).is_err());
    assert!(checkout.path.is_dir());
}

#[test]
fn dirty_ignored_and_unlanded_work_survives_cleanup_and_recovery() {
    let Fixture {
        mut projects,
        target,
        _temp,
        ..
    } = Fixture::new();
    let mut recovered = projects.clone();
    let checkout = projects.prepare(&target).unwrap().unwrap();
    assert!(projects.cleanup(&target).unwrap().contains("standing"));
    fs::write(checkout.path.join("ignored"), "private").unwrap();
    assert!(recovered.prepare(&target).is_err());
    assert!(projects.cleanup(&target).unwrap().contains("ignored"));
    assert_eq!(
        fs::read_to_string(checkout.path.join("ignored")).unwrap(),
        "private"
    );
    fs::remove_file(checkout.path.join("ignored")).unwrap();
    fs::write(checkout.path.join("tracked"), "work").unwrap();
    assert!(projects.cleanup(&target).unwrap().contains("Modified"));
    git(&checkout.path, &["commit", "-am", "Unlanded"]);
    let head = projects.checkout(&target).unwrap().unwrap().head;
    assert_ne!(head, checkout.base);
    assert!(projects.cleanup(&target).unwrap().contains("landing"));
    assert_eq!(git(&checkout.path, &["rev-parse", "HEAD"]), head);
    assert!(projects.retained(&target));
    git(&checkout.path, &["switch", "-c", "another-branch"]);
    assert!(projects.checkout(&target).is_err());
    assert!(projects.cleanup(&target).is_err());
    assert!(checkout.path.is_dir());
}

#[test]
fn verifies_folder_consent_and_repairs_only_original_checkout_identity() {
    let Fixture {
        mut projects,
        root,
        repo: source,
        target,
        task,
        _temp,
    } = Fixture::new();
    let id = task.project_id.clone().unwrap();
    let main = Target {
        task_id: "main".into(),
        ..worker("main")
    };
    let cmd = |p: &Path| Command::LocateProject {
        target: main.clone(),
        project_id: id.clone(),
        path: p.display().to_string(),
    };
    projects
        .change_project(
            &root,
            &Command::RenameProject {
                target: main.clone(),
                project_id: id.clone(),
                name: "Design".into(),
            },
        )
        .unwrap();
    assert_eq!(projects.add(&root, &source).unwrap().name, "Design");
    let moved = source.with_file_name("Moved");
    fs::rename(&source, &moved).unwrap();
    repo(&source);
    assert!(projects.select(&id).is_err());
    assert!(projects.add(&root, &source).is_err());
    assert!(projects.change_project(&root, &cmd(&source)).is_err());
    projects.change_project(&root, &cmd(&moved)).unwrap();
    projects
        .change_project(
            &root,
            &Command::ReviewProject {
                target: main,
                project_id: id.clone(),
            },
        )
        .unwrap();
    projects.select(&id).unwrap();
    assert!(projects.prepare(&target).is_err());
    assert_eq!(projects.list()[0].id, id);
    let sub = moved.join("sub");
    fs::create_dir(&sub).unwrap();
    for invalid in [&root, &sub, Path::new("relative")] {
        assert!(projects.add(&root, invalid).is_err());
    }
    let unborn = source.with_file_name("unborn");
    fs::create_dir(&unborn).unwrap();
    git(&unborn, &["init"]);
    assert!(projects.add(&root, &unborn).is_err());
}

#[test]
fn groups_use_checkout_ids_and_reject_duplicate_linked_sources() {
    let Fixture {
        mut projects,
        root,
        repo,
        task,
        _temp,
        ..
    } = Fixture::new();
    let target = Target {
        task_id: "main".into(),
        ..worker("main")
    };
    let checkout = repo.with_file_name("linked");
    git(
        &repo,
        &[
            "worktree",
            "add",
            "--detach",
            checkout.to_str().unwrap(),
            "HEAD",
        ],
    );
    let other = projects.add(&root, &checkout).unwrap().id;
    let first = task.project_id.unwrap();
    assert_ne!(other, first);
    projects
        .change_group(&Command::CreateGroup {
            target: target.clone(),
            name: "Suite".into(),
        })
        .unwrap();
    assert!(
        projects
            .change_group(&Command::CreateGroup {
                target: target.clone(),
                name: "suite".into()
            })
            .is_err()
    );
    let group_id = projects.groups()[0].id.clone();
    let membership = |project_id: &str, member: bool| Command::SetGroupMember {
        target: target.clone(),
        group_id: group_id.clone(),
        project_id: project_id.into(),
        member,
    };
    projects.change_group(&membership(&first, true)).unwrap();
    assert!(projects.change_group(&membership(&other, true)).is_err());
    projects.change_group(&membership(&first, false)).unwrap();
    projects.change_group(&membership(&other, true)).unwrap();
    projects
        .change_group(&Command::RenameGroup {
            target: target.clone(),
            group_id: group_id.clone(),
            name: "Renamed".into(),
        })
        .unwrap();
    assert_eq!(projects.groups()[0].project_ids, vec![other]);
    projects
        .change_group(&Command::DeleteGroup { target, group_id })
        .unwrap();
    assert!(projects.groups().is_empty());
    assert_eq!(projects.list().len(), 2);
}

#[test]
fn unsafe_checkout_filters_and_replaced_worktree_are_retained() {
    let Fixture {
        mut projects,
        target,
        repo,
        _temp,
        ..
    } = Fixture::new();
    git(&repo, &["config", "filter.custom.smudge", "never-run"]);
    assert!(projects.prepare(&target).is_err());
    git(&repo, &["config", "--unset", "filter.custom.smudge"]);
    let checkout = projects.prepare(&target).unwrap().unwrap();
    let backup = checkout.path.with_file_name("preserved");
    fs::rename(&checkout.path, &backup).unwrap();
    fs::create_dir(&checkout.path).unwrap();
    fs::write(checkout.path.join("unrelated"), "keep").unwrap();
    assert!(projects.prepare(&target).is_err());
    assert!(projects.checkout(&target).is_err());
    assert!(projects.cleanup(&target).is_err());
    assert!(backup.join("tracked").exists());
    assert!(checkout.path.join("unrelated").exists());
}

#[test]
fn local_commit_author_and_diff_are_scoped_to_future_assignments() {
    let Fixture {
        mut projects,
        target,
        task,
        root,
        repo,
        _temp,
    } = Fixture::new();
    let id = task.project_id.as_deref().unwrap();
    assert!(
        projects
            .set_commit_identity(id, "bad\nauthor", "x@example.invalid")
            .is_err()
    );
    assert!(projects.set_commit_identity(id, "Name", "invalid").is_err());
    projects
        .set_commit_identity(id, "App author", "app@example.invalid")
        .unwrap();
    let other = worker("writer");
    projects.bind(&root, &other, &task).unwrap();
    projects.set_commit_identity(id, "", "").unwrap();
    assert!(
        projects
            .prepare(&target)
            .unwrap()
            .unwrap()
            .git_identity
            .is_none()
    );
    let checkout = projects.prepare(&other).unwrap().unwrap();
    let (name, email) = checkout.git_identity.as_ref().unwrap();
    assert_eq!(name, "App author");
    assert_eq!(email, "app@example.invalid");
    assert_eq!(git(&repo, &["config", "user.name"]), "Test");
    let path = &checkout.path;
    fs::write(path.join("tracked"), "first change\n").unwrap();
    let output = Process::new(multplx_host::projects::git_directory().unwrap().join("git"))
        .arg("-C")
        .arg(path)
        .args(["commit", "-am", "Local work"])
        .env_clear()
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_AUTHOR_NAME", name)
        .env("GIT_COMMITTER_NAME", name)
        .env("GIT_AUTHOR_EMAIL", email)
        .env("GIT_COMMITTER_EMAIL", email)
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(
        git(path, &["log", "-1", "--format=%an %ae"]),
        "App author app@example.invalid"
    );
    fs::write(path.join("untracked.txt"), "private untracked content").unwrap();
    let (text, truncated) = projects.read_work(&other).unwrap();
    assert!(!truncated);
    assert_eq!(text.lines().next(), path.to_str());
    assert!(text.contains(&checkout.branch));
    assert!(text.contains("+first change"));
    assert!(text.contains("?? untracked.txt"));
    assert!(!text.contains("private untracked content"));
    fs::write(path.join("tracked"), "実".repeat(65536)).unwrap();
    let (text, truncated) = projects.read_work(&other).unwrap();
    assert!(truncated && text.len() <= 128 * 1024);
}

#[test]
fn checkout_hooks_are_disabled_and_occupied_worktrees_block_restart() {
    let Fixture {
        mut projects,
        repo,
        target,
        _temp,
        ..
    } = Fixture::new();
    let hooks = repo.join(".git/hooks");
    fs::create_dir_all(&hooks).unwrap();
    std::os::unix::fs::symlink("/usr/bin/false", hooks.join("post-checkout")).unwrap();
    let checkout = projects.prepare(&target).unwrap().unwrap();
    let occupied = fs::File::open(checkout.path.join("tracked")).unwrap();
    assert!(projects.prepare(&target).is_err());
    assert_eq!(projects.checkout(&target).unwrap().unwrap(), checkout);
    drop(occupied);
    assert_eq!(projects.prepare(&target).unwrap().unwrap(), checkout);
}

#[test]
fn mismatched_preparation_cannot_overwrite_a_new_assignment() {
    let Fixture {
        mut projects,
        root,
        repo,
        target,
        task,
        _temp,
    } = Fixture::new();
    let mut replacement = Projects::default();
    replacement.add(&root, &repo).unwrap();
    replacement.bind(&root, &target, &task).unwrap();
    let allocated = projects.prepare(&target).unwrap().unwrap();
    assert!(replacement.adopt(&target, &projects).is_err());
    assert!(replacement.checkout(&target).is_err());
    assert_ne!(
        replacement.prepare(&target).unwrap().unwrap().lease,
        allocated.lease
    );
    assert_eq!(projects.checkout(&target).unwrap().unwrap(), allocated);
}
