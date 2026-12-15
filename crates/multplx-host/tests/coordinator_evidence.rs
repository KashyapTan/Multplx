//! Exercise the owner APIs in-process with disposable homes and local Git.
//! No provider, command runner, publication or external account is involved.

use multplx_host::{
    coordinator::{
        Tree,
        evidence::{Ledger, Submission},
    },
    projects::Projects,
    protocol::{BatchItem, Evidence, Target},
};
use serde_json::json;
use std::{
    path::{Path, PathBuf},
    process::Command,
};
use tempfile::TempDir;

struct Fixture {
    _temp: TempDir,
    home: PathBuf,
    root: Target,
    tree: Tree,
    projects: Projects,
    ledger: Ledger,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap().join("owner");
        std::fs::create_dir(&home).unwrap();
        let root = Target {
            conversation_id: "main".into(),
            home_id: "root".into(),
            owner_id: "owner".into(),
            task_id: "main".into(),
            epoch: 1,
            revision: 1,
            generation: 1,
            attempt_id: "a".into(),
            session_id: Some("s".into()),
            execution_id: "e".into(),
            turn_id: Some("t".into()),
        };
        Self {
            _temp: temp,
            home,
            tree: Tree::new(&root, 8, 1),
            root,
            projects: Projects::default(),
            ledger: Ledger::default(),
        }
    }

    fn child(
        &mut self,
        parent: &Target,
        role: &str,
        name: &str,
        project: Option<&str>,
        hold: u64,
    ) -> Target {
        let item = BatchItem {
            id: name.into(),
            name: name.into(),
            role: role.into(),
            provider: "controlled".into(),
            model: "small".into(),
            text: format!("accepted scope of {name}"),
            project_id: project.map(str::to_owned),
            hold_seconds: hold,
        };
        let mut target = self
            .tree
            .batch(parent, name, std::slice::from_ref(&item), 1)
            .unwrap()
            .remove(0);
        self.projects.bind(&self.home, &target, &item).unwrap();
        self.projects.prepare(&target).unwrap();
        target.execution_id = format!("execution-{name}");
        target.session_id = Some(format!("session-{name}"));
        target.turn_id = Some(format!("turn-{name}"));
        self.tree.update_target(&target).unwrap();
        target
    }

    fn worker(&mut self) -> Target {
        self.child(&self.root.clone(), "researcher", "worker", None, 0)
    }

    fn record(
        &mut self,
        actor: &Target,
        id: &str,
        submission: Submission,
    ) -> Result<Evidence, String> {
        let evidence = self
            .ledger
            .record(&self.tree, &self.projects, actor, id, submission)?;
        self.tree.record(actor, evidence.clone())?;
        Ok(evidence)
    }

    fn done(&mut self, actor: &Target, id: &str) -> Result<(), String> {
        self.ledger
            .verify_report(&self.tree, &self.projects, actor, id)?;
        self.tree
            .report(actor, "done", "done", "result ready", Some(id))?;
        Ok(())
    }

    fn project(&mut self) -> String {
        let source = self.home.with_file_name("borrowed");
        std::fs::create_dir(&source).unwrap();
        git(&source, &["init", "-b", "main", "--quiet"]);
        commit(&source, "base");
        self.projects.add(&self.home, &source).unwrap().id
    }
}

fn report() -> Submission {
    Submission {
        summary: "Research result".into(),
        artifact: Some("Source and findings".into()),
        commit: None,
        checks: vec![],
        limitations: "Bounded example".into(),
    }
}

fn git(path: &Path, args: &[&str]) -> String {
    let output = Command::new("/usr/bin/git")
        .current_dir(path)
        .env_clear()
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap().trim().to_string()
}

fn commit(path: &Path, message: &str) -> String {
    std::fs::write(path.join("readme.txt"), message).unwrap();
    git(path, &["add", "readme.txt"]);
    git(
        path,
        &[
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.invalid",
            "commit",
            "-qm",
            message,
        ],
    );
    git(path, &["rev-parse", "HEAD"])
}

#[test]
fn wrong_identity_or_missing_artifact_cannot_complete() {
    let mut f = Fixture::new();
    let actor = f.worker();
    let sibling = f.child(&f.root.clone(), "reviewer", "peer", None, 0);
    let mut empty = report();
    empty.artifact = None;
    assert!(f.record(&actor, "missing", empty).is_err());
    assert!(f.record(&f.root.clone(), "bad", report()).is_err());
    assert!(f.done(&actor, "fabricated").is_err());

    let evidence = f.record(&actor, "receipt", report()).unwrap();
    assert_eq!(evidence.target.as_ref(), Some(&actor));
    assert!(evidence.verified && evidence.path.is_none());
    assert!(f.ledger.read(&sibling, &evidence.id).is_err());
    assert!(f.done(&sibling, &evidence.id).is_err());
    assert!(
        f.ledger
            .verify_completion(&f.tree, &f.projects, &actor)
            .is_err()
    );

    for field in [
        "owner_id",
        "home_id",
        "task_id",
        "attempt_id",
        "conversation_id",
        "execution_id",
        "session_id",
        "turn_id",
        "generation",
        "epoch",
        "revision",
    ] {
        let mut forged = json!(actor);
        forged[field] = if forged[field].is_number() {
            json!(2)
        } else {
            json!("wrong")
        };
        let forged = serde_json::from_value(forged).unwrap();
        assert!(f.record(&forged, "other", report()).is_err(), "{field}");
        assert!(f.done(&forged, &evidence.id).is_err(), "{field}");
    }
    let mut next = actor.clone();
    next.turn_id = Some("next".into());
    f.tree.update_target(&next).unwrap();
    assert!(f.done(&next, &evidence.id).is_err());
    let fresh = f.record(&next, "fresh", report()).unwrap();
    f.done(&next, &fresh.id).unwrap();
}

#[test]
fn retained_history_is_readable_but_never_replaces_a_current_result() {
    let mut f = Fixture::new();
    let actor = f.worker();
    let first = f.record(&actor, "r1", report()).unwrap();
    let saved = serde_json::to_vec(&f.ledger).unwrap();
    f.ledger = serde_json::from_slice(&saved).unwrap();
    assert_eq!(
        f.ledger
            .record(&f.tree, &f.projects, &actor, "r1", report())
            .unwrap(),
        first
    );
    let mut changed = report();
    changed.artifact = Some("Corrected finding".into());
    assert!(f.record(&actor, "r1", changed.clone()).is_err());
    let new = f.record(&actor, "r2", changed).unwrap();
    assert!(f.done(&actor, &first.id).is_err());
    assert!(f.record(&actor, "r1", report()).is_err());
    f.done(&actor, &new.id).unwrap();

    let mut current = actor.clone();
    current.turn_id = None;
    current.epoch += 1;
    current.owner_id = "next-owner".into();
    f.tree.update_target(&current).unwrap();
    assert!(
        f.ledger
            .verify_completion(&f.tree, &f.projects, &actor)
            .is_err()
    );
    f.ledger
        .verify_completion(&f.tree, &f.projects, &current)
        .unwrap();
    let revised = f
        .tree
        .follow_up(&current, "follow-up", "new scope")
        .unwrap();
    assert!(
        f.ledger
            .read(&revised, &first.id)
            .unwrap()
            .contains("Source and findings")
    );
    assert!(
        f.ledger
            .read(&revised, &new.id)
            .unwrap()
            .contains("Corrected finding")
    );
    assert!(
        f.ledger
            .verify_completion(&f.tree, &f.projects, &revised)
            .is_err()
    );
    assert!(f.done(&revised, &new.id).is_err());
}

#[test]
fn decisions_require_correlated_reply_and_new_scope_evidence() {
    let mut f = Fixture::new();
    let actor = f.worker();
    let original = f.record(&actor, "early", report()).unwrap();
    f.tree.ask(&actor, "question", "Which option?").unwrap();
    assert!(f.done(&actor, &original.id).is_err());
    let message = f
        .tree
        .answer(&actor, "answer", "question", "option B")
        .unwrap();
    f.tree.submitted(&actor, &message.id).unwrap();
    assert!(f.done(&actor, &original.id).is_err());
    f.tree.reply(&actor, &message.id, "applied B").unwrap();
    assert!(f.done(&actor, &original.id).is_err());
    let revised = f.record(&actor, "corrected", report()).unwrap();
    f.done(&actor, &revised.id).unwrap();
}

#[test]
fn timed_completion_is_service_only_and_needs_its_retained_digest() {
    let mut f = Fixture::new();
    let actor = f.child(&f.root.clone(), "researcher", "timed", None, 1);
    assert!(f.record(&actor, "worker", report()).is_err());
    let evidence = f
        .ledger
        .record_hold(
            &f.tree,
            &f.projects,
            &actor,
            "clock",
            "Elapsed",
            "Measured interval",
        )
        .unwrap();
    f.tree.record(&actor, evidence.clone()).unwrap();
    assert!(f.done(&actor, &evidence.id).is_err());
    f.tree
        .finish_hold(&actor, "clock", "Elapsed", &evidence.id)
        .unwrap();
    f.ledger
        .verify_completion(&f.tree, &f.projects, &actor)
        .unwrap();
    let mut corrupted = json!(f.ledger);
    corrupted["records"][&evidence.id]["submission"]["artifact"] = json!("changed");
    let damaged: Ledger = serde_json::from_value(corrupted).unwrap();
    assert!(damaged.read(&actor, &evidence.id).is_err());
    assert!(
        damaged
            .verify_completion(&f.tree, &f.projects, &actor)
            .is_err()
    );
}

#[test]
fn only_typed_local_implementation_evidence_can_be_submitted() {
    for key in [
        "pr_url",
        "outcome",
        "review",
        "merged",
        "auto_merge",
        "merge_queue",
        "verified",
        "target",
        "path",
    ] {
        let mut forged = json!(report());
        forged[key] = json!(true);
        assert!(serde_json::from_value::<Submission>(forged).is_err());
    }
    let mut f = Fixture::new();
    let actor = f.worker();
    for value in ["", "\0", "\t", &"z".repeat(65537)] {
        let mut invalid = report();
        invalid.artifact = Some(value.into());
        assert!(f.record(&actor, "bad", invalid).is_err());
    }
    for value in ["unstructured", "other: run", "passed:", "unknown: a\nb"] {
        let mut invalid = report();
        invalid.checks = vec![value.into()];
        assert!(f.record(&actor, "bad", invalid).is_err());
    }
    assert!(
        f.ledger
            .record_hold(&f.tree, &f.projects, &actor, "bad", "timer", "fake")
            .is_err()
    );
}

#[test]
fn nested_results_recheck_actual_head_before_report_delivery_and_dependency_release() {
    let mut f = Fixture::new();
    let project = f.project();
    let parent = f.child(&f.root.clone(), "coordinator", "parent", Some(&project), 0);
    let worker = f.child(&parent, "implementer", "writer", Some(&project), 0);
    let next = f.child(&f.root.clone(), "reviewer", "next", None, 0);
    f.tree
        .schedule(&next, 1, std::slice::from_ref(&parent))
        .unwrap();
    let checkout = f.projects.checkout(&worker).unwrap().unwrap();
    assert_ne!(checkout.path, f.home.with_file_name("borrowed"));
    let one = commit(&checkout.path, "first change");
    let mut facts = Submission {
        summary: "Applied change".into(),
        commit: Some(checkout.head.clone()),
        artifact: None,
        checks: vec![
            "passed: cargo fmt".into(),
            "failed: cargo test".into(),
            "not-run: signed validation".into(),
            "unknown: background".into(),
        ],
        limitations: "Test failure retained".into(),
    };
    assert!(f.record(&worker, "old", facts.clone()).is_err());
    facts.commit = Some(one);
    assert!(
        f.record(
            &worker,
            "empty",
            Submission {
                checks: vec![],
                ..facts.clone()
            }
        )
        .is_err()
    );
    let first = f.record(&worker, "first", facts.clone()).unwrap();
    let latest = commit(&checkout.path, "second change");
    assert!(f.done(&worker, &first.id).is_err());
    facts.commit = Some(latest.clone());
    let result = f.record(&worker, "second", facts).unwrap();
    let text = f.ledger.read(&worker, &result.id).unwrap();
    for value in [
        &latest,
        &checkout.base,
        &checkout.branch,
        "failed: cargo test",
        "Test failure retained",
    ] {
        assert!(text.contains(value));
    }
    let retained = json!(f.ledger);
    let proof = &retained["records"][&result.id]["implementation"];
    assert_eq!(proof["outcome"], "evidence-updated");
    assert_eq!(proof["accepted_scope"], "accepted scope of writer");
    assert_eq!(proof["checks"][1]["outcome"], "failed");
    assert!(proof["review"].is_null() && proof["pr_url"].is_null());
    assert!(f.record(&parent, "early", report()).is_err());
    f.done(&worker, &result.id).unwrap();
    f.ledger
        .verify_completion(&f.tree, &f.projects, &worker)
        .unwrap();
    f.tree
        .deliver(&parent, &worker, "accept", "matches scope")
        .unwrap();
    let coordination = f.record(&parent, "summary", report()).unwrap();
    f.done(&parent, &coordination.id).unwrap();
    f.ledger
        .verify_completion(&f.tree, &f.projects, &parent)
        .unwrap();
    f.ledger
        .verify_dependencies(&f.tree, &f.projects, &next)
        .unwrap();
    commit(&checkout.path, "unreviewed");
    assert!(
        f.ledger
            .verify_completion(&f.tree, &f.projects, &worker)
            .is_err()
    );
    assert!(
        f.ledger
            .verify_completion(&f.tree, &f.projects, &parent)
            .is_err()
    );
    assert!(
        f.ledger
            .verify_dependencies(&f.tree, &f.projects, &next)
            .is_err()
    );
    assert_eq!(
        git(&f.home.with_file_name("borrowed"), &["rev-parse", "HEAD"]),
        checkout.base
    );
}

#[test]
fn a_pending_exit_or_revocation_blocks_an_otherwise_completed_dependency() {
    let mut f = Fixture::new();
    let actor = f.worker();
    let next = f.child(&f.root.clone(), "reviewer", "next", None, 0);
    f.tree
        .schedule(&next, 0, std::slice::from_ref(&actor))
        .unwrap();
    assert!(f.tree.admit(&actor, 10).unwrap());
    let result = f.record(&actor, "record", report()).unwrap();
    f.done(&actor, &result.id).unwrap();
    assert!(
        f.ledger
            .verify_dependencies(&f.tree, &f.projects, &next)
            .is_err()
    );
    f.tree.release(&actor).unwrap();
    f.ledger
        .verify_dependencies(&f.tree, &f.projects, &next)
        .unwrap();
    f.tree.revoke(&actor, &result.id).unwrap();
    assert!(
        f.ledger
            .verify_dependencies(&f.tree, &f.projects, &next)
            .is_err()
    );
    assert!(!f.tree.admit(&next, 12).unwrap());
    assert!(f.ledger.read(&actor, &result.id).is_ok());
}

#[test]
fn changed_children_and_cancelled_assignments_cannot_supply_late_results() {
    let mut f = Fixture::new();
    let parent = f.child(&f.root.clone(), "coordinator", "parent", None, 0);
    let child = f.child(&parent, "researcher", "child", None, 0);
    let original = f.record(&child, "record", report()).unwrap();
    f.done(&child, &original.id).unwrap();
    f.tree
        .deliver(&parent, &child, "delivered", "accepted")
        .unwrap();
    let summary = f.record(&parent, "summary", report()).unwrap();
    let reopened = f.tree.follow_up(&child, "follow-up", "new scope").unwrap();
    assert!(f.done(&parent, &summary.id).is_err());
    f.tree.cancel(&reopened).unwrap();
    assert!(f.record(&reopened, "late", report()).is_err());
    assert!(f.done(&parent, &summary.id).is_err());
}

#[test]
fn untrusted_text_does_not_open_files_or_grant_publication_rights() {
    let mut f = Fixture::new();
    let actor = f.worker();
    let secret = f.home.join("private.txt");
    std::fs::write(&secret, "Not in the artifact").unwrap();
    let mut supplied = report();
    supplied.artifact = Some(format!("Contents referenced at {}", secret.display()));
    let id = f.record(&actor, "inline", supplied).unwrap().id;
    let text = f.ledger.read(&actor, &id).unwrap();
    assert!(text.contains("Contents referenced at"));
    assert!(!text.contains("Not in the artifact"));
    let mut no_turn = actor;
    no_turn.turn_id = None;
    f.tree.update_target(&no_turn).unwrap();
    assert!(f.record(&no_turn, "idle", report()).is_err());
}

#[test]
fn fresh_worktree_means_the_provisioned_checkout_even_on_resume() {
    let mut f = Fixture::new();
    let project = f.project();
    let worker = f.child(&f.root.clone(), "implementer", "writer", Some(&project), 0);
    let checkout = f.projects.checkout(&worker).unwrap().unwrap();
    let mut snapshot: multplx_host::protocol::Snapshot = serde_json::from_value(json!({
        "owner_id":f.root.owner_id,"home_id":f.root.home_id,"cursor":1,"service":"foreground",
        "read_only":false,"observed_at_ms":1,"agents":[
            {"target":f.root,"role":"orchestrator","name":"Root","provider":"controlled","state":"idle"},
            {"target":worker,"role":"implementer","name":"Writer","parent_id":"main",
                "project_id":project,"provider":"controlled","state":"starting"}
        ],"projects":[],"providers":[],"questions":[],"evidence":[]
    })).unwrap();
    let request = "Create a fresh worktree from the project's current base.";
    for resume in [false, true] {
        let actor = &mut snapshot.agents[1].target;
        actor.session_id = resume.then(|| "resumed".into());
        actor.turn_id = None;
        actor.execution_id = format!("run-{resume}");
        let assigned = f.projects.prepare(actor).unwrap().unwrap();
        assert_eq!(assigned.path, checkout.path);
        let boot = multplx_host::tools::launch_instructions(
            &snapshot,
            &snapshot.agents[1].target,
            request,
            Some(&assigned),
        )
        .unwrap();
        assert!(boot.contains("fresh worktree is fulfilled by that allocation"));
        assert!(boot.contains(request) && boot.contains("git rev-parse HEAD"));
        assert!(boot.contains(&checkout.branch) && boot.contains(&checkout.base));
        assert!(!boot.contains(checkout.path.to_str().unwrap()));
        assert!(!boot.contains(&checkout.lease));
    }
    snapshot.agents[1].project_id = Some("unrelated".into());
    assert!(
        multplx_host::tools::launch_instructions(
            &snapshot,
            &snapshot.agents[1].target,
            request,
            Some(&checkout)
        )
        .is_err()
    );

    let sibling = f.home.with_file_name("accidental-sibling");
    git(
        &checkout.path,
        &[
            "worktree",
            "add",
            "-b",
            "sibling",
            sibling.to_str().unwrap(),
        ],
    );
    let other = commit(&sibling, "unassigned work");
    let mut facts = Submission {
        summary: "Checked the change".into(),
        commit: Some(other.clone()),
        artifact: None,
        checks: vec!["passed: git diff --check".into()],
        limitations: String::new(),
    };
    let error = f.record(&worker, "wrong", facts.clone()).unwrap_err();
    assert!(
        error.contains("assigned worktree")
            && error.contains("preserve both checkouts")
            && error.contains("report blocked")
    );
    assert!(f.tree.evidence().is_empty());
    assert_eq!(git(&sibling, &["rev-parse", "HEAD"]), other);
    assert_eq!(git(&checkout.path, &["rev-parse", "HEAD"]), checkout.base);
    let actual = commit(&checkout.path, "verified local change");
    git(&checkout.path, &["diff", "--check", &checkout.base]);
    facts.commit = Some(actual);
    let verified = f.record(&worker, "right", facts).unwrap();
    f.done(&worker, &verified.id).unwrap();
}
