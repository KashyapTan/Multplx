use super::*;
use std::path::{Path, PathBuf};

fn git(path: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new(crate::projects::git_directory().unwrap().join("git"))
        .args(args)
        .current_dir(path)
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
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

fn managed() -> (TempDir, Host, Target, PathBuf) {
    let tmp = TempDir::new().unwrap();
    let source = tmp.path().canonicalize().unwrap().join("borrowed repo");
    fs::create_dir(&source).unwrap();
    git(&source, &["init", "-b", "main"]);
    git(&source, &["config", "user.name", "Test"]);
    git(&source, &["config", "user.email", "test@example.invalid"]);
    fs::write(source.join("tracked"), "base").unwrap();
    fs::write(source.join(".gitignore"), "private\n").unwrap();
    git(&source, &["add", "."]);
    git(&source, &["commit", "-m", "base"]);
    fs::write(source.join("tracked"), "borrowed changes").unwrap();
    let mut host = open(&tmp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let mut task = item("dev", "implementer");
    task.project_id = Some(state.projects.add(&host.home, &source).unwrap().id);
    let target = state
        .batch(&host.home, &main, "batch", &[task])
        .unwrap()
        .remove(0);
    host.store.commit(state).unwrap();
    (tmp, host, target, source)
}

fn retire(target: &Target) -> Request {
    request(
        "retire",
        Command::Retire {
            target: target.clone(),
        },
    )
}

fn cancel(host: &mut Host, target: &Target) {
    host.handle(&request(
        &format!("cancel-{}", target.task_id),
        Command::Cancel {
            target: target.clone(),
        },
    ))
    .unwrap_or_else(|f| panic!("{}", f.1));
}

#[test]
fn never_launched_retirement_leaves_repository_untouched() {
    let (_tmp, mut host, target, source) = managed();
    let before = git(&source, &["worktree", "list", "--porcelain"]);
    assert!(host.handle(&retire(&target)).is_err());
    cancel(&mut host, &target);
    let state = host.store.state();
    assert!(!state.projects.retained(&target));
    assert!(state.cleanup(&target).unwrap().contains("No worktree"));
    host.handle(&retire(&target))
        .unwrap_or_else(|f| panic!("{}", f.1));
    assert!(!source.join(".git/multplx-worktrees").exists());
    assert_eq!(before, git(&source, &["worktree", "list", "--porcelain"]));
}

#[test]
fn clean_retirement_keeps_branch_and_replays_receipt_after_restart() {
    let (tmp, mut host, target, source) = managed();
    let mut state = host.store.state().clone();
    let checkout = state.projects.prepare(&target).unwrap().unwrap();
    assert_eq!(
        state.projects.prepare(&target).unwrap(),
        Some(checkout.clone())
    );
    host.store.commit(state).unwrap();
    cancel(&mut host, &target);
    assert!(
        host.store
            .state()
            .cleanup(&target)
            .unwrap()
            .contains("standing")
    );
    assert!(checkout.path.is_dir());
    let req = retire(&target);
    host.handle(&req).unwrap_or_else(|f| panic!("{}", f.1));
    assert!(!checkout.path.exists());
    assert_eq!(
        git(&source, &["rev-parse", &checkout.branch]),
        checkout.head
    );
    assert_eq!(
        fs::read_to_string(source.join("tracked")).unwrap(),
        "borrowed changes"
    );
    drop(host);
    let mut host = open(&tmp);
    host.handle(&req).unwrap_or_else(|f| panic!("{}", f.1));
    let state = host.store.state();
    let current = &state.chats[&target.conversation_id].agent.target;
    assert_eq!(state.tree.state(current).unwrap(), "retired");
    assert!(!state.projects.retained(current));
    let (review, _) = state.projects.read_work(current).unwrap();
    let recovery = Path::new(review.lines().next().unwrap());
    assert!(review.contains("kept on disk"));
    assert_eq!(fs::read(recovery.join("tracked")).unwrap(), b"base");
    assert_eq!(
        git(recovery, &["branch", "--show-current"]),
        checkout.branch
    );
    assert!(state.projects.clone().prepare(current).is_err());
}

fn prepared(host: &mut Host, target: &Target) -> crate::projects::Checkout {
    let mut state = host.store.state().clone();
    let checkout = state.projects.prepare(target).unwrap().unwrap();
    host.store.commit(state).unwrap();
    checkout
}

fn refused(host: &mut Host, target: &Target, reason: &str) {
    let Err(fault) = host.handle(&retire(target)) else {
        panic!("unexpected retirement")
    };
    assert!(fault.1.contains(reason), "{}", fault.1);
    assert!(host.store.state().projects.retained(target));
    assert!(
        !host.store.state().chats[&target.conversation_id]
            .agent
            .archived
    );
}

#[test]
fn interrupted_preparation_is_not_an_unused_reservation() {
    let (_tmp, mut host, target, _) = managed();
    let checkout = host
        .store
        .state()
        .projects
        .clone()
        .prepare(&target)
        .unwrap()
        .unwrap();
    assert!(
        host.store
            .state()
            .projects
            .cleanup(&target)
            .unwrap_err()
            .contains("interrupted")
    );
    cancel(&mut host, &target);
    refused(&mut host, &target, "interrupted");
    assert!(checkout.path.is_dir());
    assert_eq!(prepared(&mut host, &target), checkout);
}

#[test]
fn retirement_rechecks_pending_dependencies_and_stale_targets() {
    let (_tmp, mut host, target, _) = managed();
    let checkout = prepared(&mut host, &target);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let review = state
        .batch(&host.home, &main, "review", &[item("check", "reviewer")])
        .unwrap()
        .remove(0);
    state
        .tree
        .schedule(&review, 1, std::slice::from_ref(&target))
        .unwrap();
    host.store.commit(state).unwrap();
    cancel(&mut host, &target);
    refused(&mut host, &target, "depends");
    cancel(&mut host, &review);
    let mut stale = target.clone();
    stale.epoch += 1;
    assert!(host.handle(&retire(&stale)).is_err());
    assert!(checkout.path.is_dir());
    host.handle(&retire(&target))
        .unwrap_or_else(|f| panic!("{}", f.1));
    assert!(!checkout.path.exists());
}

#[test]
fn retirement_protects_hidden_changes_live_handles_and_unpublished_commits() {
    let (_tmp, mut host, target, _) = managed();
    let checkout = prepared(&mut host, &target);
    let path = &checkout.path;
    cancel(&mut host, &target);
    for name in ["untracked", "private"] {
        fs::write(path.join(name), "only copy").unwrap();
        refused(&mut host, &target, "ignored");
        assert_eq!(fs::read_to_string(path.join(name)).unwrap(), "only copy");
        fs::remove_file(path.join(name)).unwrap();
    }
    let held = fs::File::open(path.join("tracked")).unwrap();
    refused(&mut host, &target, "occupants");
    drop(held);
    git(path, &["update-index", "--assume-unchanged", "tracked"]);
    fs::write(path.join("tracked"), "implementation").unwrap();
    assert!(git(path, &["status", "--porcelain"]).is_empty());
    refused(&mut host, &target, "Hidden");
    git(path, &["update-index", "--no-assume-unchanged", "tracked"]);
    refused(&mut host, &target, "Modified");
    git(path, &["commit", "-am", "implementation"]);
    let head = git(path, &["rev-parse", "HEAD"]);
    refused(&mut host, &target, "landing");
    assert_eq!(git(path, &["rev-parse", "HEAD"]), head);
    assert_eq!(
        fs::read_to_string(path.join("tracked")).unwrap(),
        "implementation"
    );
    assert_ne!(head, checkout.base);
}

#[test]
fn archived_receipt_reconciles_crash_before_host_commit_and_refuses_path_replacement() {
    let (tmp, mut host, target, _) = managed();
    let checkout = prepared(&mut host, &target);
    cancel(&mut host, &target);
    let mut unsaved = host.store.state().clone();
    host.retire(&mut unsaved, &target)
        .unwrap_or_else(|f| panic!("{}", f.1));
    assert!(!checkout.path.exists());
    drop(host);
    let mut host = open(&tmp);
    let current = host.store.state().chats[&target.conversation_id]
        .agent
        .target
        .clone();
    fs::create_dir(&checkout.path).unwrap();
    let content = checkout.path.join("unknown");
    fs::write(&content, b"keep").unwrap();
    refused(&mut host, &current, "uncertain");
    assert_eq!(fs::read(&content).unwrap(), b"keep");
    fs::rename(&checkout.path, checkout.path.with_extension("preserved")).unwrap();
    host.handle(&retire(&current))
        .unwrap_or_else(|f| panic!("{}", f.1));
    assert!(!checkout.path.exists());
}

#[test]
fn delivered_results_survive_retirement_and_are_not_publication_proof() {
    use crate::coordinator::evidence::Submission;
    for change in [false, true] {
        let (_tmp, mut host, target, _) = managed();
        let checkout = prepared(&mut host, &target);
        if change {
            fs::write(checkout.path.join("tracked"), "new work").unwrap();
            git(&checkout.path, &["commit", "-am", "unpublished work"]);
        }
        let commit = git(&checkout.path, &["rev-parse", "HEAD"]);
        let mut state = host.store.state().clone();
        let main = state.chats[MAIN].agent.target.clone();
        let actor = Target {
            turn_id: Some("fixture-turn".into()),
            session_id: Some("fixture-session".into()),
            ..target.clone()
        };
        // Model a verified report and settlement without starting a provider.
        state.chat(&target).unwrap().retain_cancelled_routes();
        state.tree.update_target(&actor).unwrap();
        let proof = state
            .ledger
            .record(
                &state.tree,
                &state.projects,
                &actor,
                "artifact",
                Submission {
                    summary: if change {
                        "reviewed"
                    } else {
                        "[no-change] Existing behavior verified."
                    }
                    .into(),
                    artifact: None,
                    commit: Some(commit.clone()),
                    checks: vec!["passed: local comparison".into()],
                    limitations: "local".into(),
                },
            )
            .unwrap();
        let evidence_id = proof.id.clone();
        state.tree.record(&actor, proof).unwrap();
        state
            .ledger
            .verify_report(&state.tree, &state.projects, &actor, &evidence_id)
            .unwrap();
        state
            .tree
            .report(&actor, "done", "done", "ready", Some(&evidence_id))
            .unwrap();
        state.tree.update_target(&target).unwrap();
        state
            .ledger
            .verify_completion(&state.tree, &state.projects, &target)
            .unwrap();
        state
            .tree
            .deliver(&main, &target, "result", "reviewed")
            .unwrap();
        host.store.commit(state).unwrap();
        if change {
            refused(&mut host, &target, "landing");
            assert!(checkout.path.is_dir());
        } else {
            host.handle(&retire(&target))
                .unwrap_or_else(|f| panic!("{}", f.1));
            assert!(!checkout.path.exists());
        }
        assert!(
            host.store
                .state()
                .ledger
                .read(&target, &evidence_id)
                .unwrap()
                .contains(&commit)
        );
    }
}

#[test]
fn widget_changes_keeps_assignment_commits_separate_from_work_and_borrowed_files() {
    use crate::projects::changes::Comparison::*;
    let (_tmp, mut host, target, source) = managed();
    let checkout = prepared(&mut host, &target);
    let tree = &checkout.path;
    let state = host.store.state();
    let main = state.chats[MAIN].agent.target.clone();
    let borrowed = state
        .projects
        .read_changes(&main, true, checkout.project_id.clone(), Working, None)
        .unwrap();
    assert_eq!((borrowed.unstaged, borrowed.tracked), (1, 1));
    assert!(borrowed.base.is_none());
    assert!(
        state
            .projects
            .read_changes(&main, true, checkout.project_id.clone(), Commits, None)
            .is_err()
    );
    assert!(
        state
            .projects
            .read_changes(&target, false, "other".into(), Status, None)
            .is_err()
    );
    assert!(
        host.handle(&request(
            "mismatch",
            Command::ReadChanges {
                target: main.clone(),
                project_id: checkout.project_id.clone(),
                comparison: Working,
                file: None,
            }
        ))
        .is_err()
    );
    let state = host.store.state();
    let read = |comparison, file| {
        state.projects.read_changes(
            &target,
            false,
            checkout.project_id.clone(),
            comparison,
            file,
        )
    };
    git(tree, &["mv", "tracked", "renamed\nfile"]);
    fs::write(tree.join("bytes"), [0, 1, 2]).unwrap();
    git(tree, &["add", "bytes"]);
    git(tree, &["commit", "-m", "Rename"]);
    let status = read(Status, None).unwrap();
    assert_eq!(
        (status.staged, status.unstaged, status.untracked),
        (0, 0, 0)
    );
    let committed = read(Commits, None).unwrap();
    assert_eq!(
        (committed.tracked, committed.binary, committed.additions),
        (2, 1, 0)
    );
    let rename = committed
        .files
        .iter()
        .find(|f| f.previous.is_some())
        .unwrap();
    assert_eq!(rename.path, "renamed\nfile");
    let patch = read(Commits, Some(rename.id.clone()))
        .unwrap()
        .patch
        .unwrap();
    assert!(patch.contains("rename from tracked"));
    assert!(read(Working, Some(rename.id.clone())).is_err());
    fs::write(tree.join("renamed\nfile"), "changed\nagain\n").unwrap();
    fs::write(tree.join("unknown"), "do not show").unwrap();
    fs::write(tree.join("private"), "ignored").unwrap();
    let working = read(Working, None).unwrap();
    assert_eq!(
        (working.tracked, working.additions, working.deletions),
        (1, 2, 1)
    );
    assert_eq!(working.names, ["unknown"]);
    let combined = read(Combined, None).unwrap();
    assert_eq!(combined.head, committed.head);
    assert_ne!(combined.head, checkout.head);
    assert_eq!(combined.base.as_ref(), Some(&checkout.head));
    assert_eq!(combined.binary, 1);
    assert_eq!(
        fs::read_to_string(source.join("tracked")).unwrap(),
        "borrowed changes"
    );
    fs::write(tree.join("renamed\nfile"), "hello\n".repeat(20_000)).unwrap();
    assert!(read(Working, Some(working.files[0].id.clone())).is_err());
    let large = read(Working, None).unwrap();
    let partial = read(Working, Some(large.files[0].id.clone())).unwrap();
    assert!(partial.truncated);
    assert_eq!(partial.additions, 20_000);
    assert!(!partial.patch.as_ref().unwrap().contains("do not show"));
    for i in 0..300 {
        fs::write(tree.join(format!("file-{i}")), "more\n").unwrap();
    }
    git(tree, &["add", "."]);
    let many = read(Working, None).unwrap();
    assert_eq!(many.tracked, 302);
    assert_eq!(many.additions, 20_301);
    assert!(many.files.len() < many.tracked);
    let frame = Frame::new(Reply::Changes {
        id: "read".into(),
        changes: Box::new(many),
    });
    assert!(frame.encode().is_ok());
    git(tree, &["config", "filter.local.clean", "false"]);
    assert!(read(Status, None).is_err());
}

mod changes;

#[test]
fn retirement_preflight_checks_the_worktree_without_moving_or_releasing_it() {
    let (_tmp, mut host, target, _) = managed();
    let checkout = prepared(&mut host, &target);
    cancel(&mut host, &target);
    let args = [(
        "conversation_id".to_owned(),
        serde_json::json!(target.conversation_id),
    )]
    .into();
    let cursor = host.store.cursor();
    assert!(host.effect("preview", "retire", &args).is_ok());
    assert!(checkout.path.is_dir());
    let local = checkout.path.join("private");
    fs::write(&local, "only copy").unwrap();
    let reason = host.effect("approval", "retire", &args).unwrap_err();
    assert!(reason.contains("worktree") && reason.contains("hide"));
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(fs::read_to_string(local).unwrap(), "only copy");
    assert!(host.store.state().projects.retained(&target));
    assert_eq!(host.store.state().tree.state(&target).unwrap(), "cancelled");
}
