//! A controlled provider exercises the authenticated tool entry point.
//! The project, linked checkouts, commits and diff are real, local and disposable.
use super::*;
use std::{fs, process::Command as Git};

fn git(path: &Path, args: &[&str]) -> String {
    let result = Git::new(crate::projects::git_directory().unwrap().join("git"))
        .env_clear()
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .current_dir(path)
        .args(args)
        .output()
        .unwrap();
    assert!(result.status.success(), "{args:?} {:?}", result.stderr);
    String::from_utf8(result.stdout)
        .unwrap()
        .trim_end()
        .to_owned()
}

fn review_flow(later: bool, unchanged: bool) {
    let (tmp, mut host, main) = fixture();
    let source = tmp.path().join("source");
    fs::create_dir(&source).unwrap();
    git(&source, &["init", "-b", "main"]);
    git(&source, &["config", "user.name", "Fixture"]);
    git(&source, &["config", "user.email", "test@example.invalid"]);
    fs::write(source.join("seed"), "base").unwrap();
    fs::write(source.join(".gitignore"), "build/").unwrap();
    git(&source, &["add", "seed", ".gitignore"]);
    git(&source, &["commit", "-m", "Seed"]);
    let mut state = host.store.state().clone();
    let project = state.projects.add(&host.home, &source).unwrap().id;
    host.store.commit(state).unwrap();
    let review = |edge: Value| json!({"id":"check","role":"reviewer","name":"Check","text":"Check edge cases and readiness","depends_on":[edge]});
    let mut items = vec![
        json!({"id":"writer","role":"implementer","project_id":project,
        "name":"Writer","text":"Implement the helper if needed"}),
    ];
    if !later {
        items.push(review(json!("writer")));
    }
    call(
        &mut host,
        &main,
        "assign",
        "mx_delegate",
        json!({"items":items}),
    );
    let child = |host: &Host, id: &str| {
        host.store
            .state()
            .tree
            .children(&main)
            .unwrap()
            .into_iter()
            .find(|t| t.task_id == id)
            .unwrap()
    };
    let writer = child(&host, "writer");
    let worker = start(&mut host, writer);
    let mut state = host.store.state().clone();
    let work = state.projects.prepare(&worker).unwrap().unwrap();
    host.store.commit(state).unwrap();
    let evidence = |summary: &str| {
        json!({"summary":summary,"commit":git(&work.path,&["rev-parse","HEAD"]),
        "checks":["passed: git diff --check"]})
    };
    assert!(
        host.call(
            &worker,
            "empty",
            "mx_record_evidence",
            evidence("Implemented")
        )
        .is_err()
    );
    if !unchanged {
        fs::write(work.path.join("helper"), "result").unwrap();
        for i in 0..30 {
            fs::write(work.path.join(format!("other{i}")), "file").unwrap();
        }
        git(&work.path, &["add", "."]);
        git(&work.path, &["commit", "-m", "Result"]);
    }
    git(&work.path, &["diff", "--check", &work.base]);
    let full = git(&work.path, &["rev-parse", "HEAD"]);
    let mut facts = evidence("Implemented");
    if unchanged {
        facts = evidence("[no-change] Existing behavior verified.");
        if !later {
            facts = evidence("Verified behavior");
            facts["no_change_reason"] = json!("Le résultat demandé existe déjà.");
        }
    }
    {
        let draft = work.path.join("draft");
        fs::write(&draft, "pending").unwrap();
        assert!(
            host.call(&worker, "dirty", "mx_record_evidence", facts.clone())
                .is_err()
        );
        fs::remove_file(draft).unwrap();
    }
    let proof = call(&mut host, &worker, "record", "mx_record_evidence", facts);
    {
        fs::write(work.path.join("seed"), "edited").unwrap();
        let state = host.store.state();
        assert!(
            state
                .ledger
                .verify_report(
                    &state.tree,
                    &state.projects,
                    &worker,
                    proof["evidence_id"].as_str().unwrap()
                )
                .is_err()
        );
        fs::write(work.path.join("seed"), "base").unwrap();
    }
    call(
        &mut host,
        &worker,
        "finish",
        "mx_report_status",
        json!({"status":"done","text":"Ready","evidence_id":proof["evidence_id"]}),
    );
    let completed = settle(&mut host, &worker);
    {
        fs::write(work.path.join("pending"), "late change").unwrap();
        let state = host.store.state();
        assert!(
            state
                .ledger
                .verify_completion(&state.tree, &state.projects, &completed)
                .is_err()
        );
        if !later {
            assert!(
                state
                    .ledger
                    .verify_dependencies(&state.tree, &state.projects, &child(&host, "check"))
                    .is_err()
            );
        }
        fs::remove_file(work.path.join("pending")).unwrap();
    }
    if later {
        let token = binding(&mut host, &main, "latest", "writer");
        let next = json!({"items":[review(token.clone())]});
        assert!(
            host.call(&main, "too-early", "mx_delegate", next.clone())
                .is_err()
        );
        assert_eq!(host.store.state().tree.children(&main).unwrap().len(), 1);
        call(
            &mut host,
            &main,
            "verify",
            "mx_deliver",
            json!({"binding":token,"text":"Accepted"}),
        );
        replay(&mut host, &main, "follow-up", "mx_delegate", next);
    }
    let reviewer = child(&host, "check");
    let mut state = host.store.state().clone();
    assert_eq!(
        state
            .tree
            .item(&reviewer)
            .unwrap()
            .unwrap()
            .project_id
            .as_ref(),
        Some(&project)
    );
    state
        .ledger
        .verify_dependencies(&state.tree, &state.projects, &reviewer)
        .unwrap();
    let pin = state
        .ledger
        .review_pin(&state.tree, &reviewer)
        .unwrap()
        .unwrap();
    assert_eq!(proof["evidence_id"], pin.evidence);
    assert_eq!(pin.commit, full);
    assert_eq!(pin.base, work.base);
    if later && unchanged {
        let mut used = state.projects.clone();
        let previous = used.prepare(&reviewer).unwrap().unwrap();
        fs::write(previous.path.join("saved"), "prior work").unwrap();
        assert!(used.pin_review(&reviewer, Some(pin.clone())).is_err());
        assert!(previous.path.join("saved").exists());
        // An older checkout without a saved pin cannot support a new
        // acceptance, even if its HEAD happens to match an unchanged result.
        fs::remove_file(previous.path.join("saved")).unwrap();
        state.projects = used;
        host.store.commit(state).unwrap();
        let old = start(&mut host, reviewer);
        assert!(
            host.call(
                &old,
                "old-review",
                "mx_record_evidence",
                json!({"summary":"Reviewed","artifact":"Older result"})
            )
            .is_err()
        );
        return;
    }
    state
        .projects
        .pin_review(&reviewer, Some(pin.clone()))
        .unwrap();
    let mut prepared = state.projects.clone();
    let checkout = prepared.prepare(&reviewer).unwrap().unwrap();
    state.projects.adopt(&reviewer, &prepared).unwrap();
    assert_eq!(checkout.head, full);
    assert_ne!(checkout.path, work.path);
    assert_eq!(checkout.path.join("helper").exists(), !unchanged);
    assert!(!source.join("helper").exists());
    let context = pin.instructions(&checkout).unwrap();
    assert!(
        context.contains(&full) && context.contains(&work.base) && context.contains(&pin.evidence)
    );
    if unchanged {
        assert!(context.contains("\"unchanged_head\":true"));
    } else {
        assert!(context.contains("helper") && context.contains("\"path_list_incomplete\":true"));
    }
    fs::create_dir(checkout.path.join("build")).unwrap();
    fs::write(checkout.path.join("build/test.log"), "passed").unwrap();
    let mut restored: State = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    restored
        .projects
        .pin_review(&reviewer, Some(pin.clone()))
        .unwrap();
    let resumed = restored.projects.prepare(&reviewer).unwrap().unwrap();
    assert_eq!(resumed.path, checkout.path);
    restored
        .projects
        .check_review(&reviewer, Some(&pin), Some(&resumed))
        .unwrap();
    restored.check_submission_workspace(&reviewer).unwrap();
    host.store.commit(restored.clone()).unwrap();
    let active = start(&mut host, reviewer.clone());
    let report = json!({"summary":"Reviewed","artifact":"Result confirmed"});
    call(
        &mut host,
        &active,
        "review-proof",
        "mx_record_evidence",
        report.clone(),
    );
    fs::write(resumed.path.join("draft"), "retain").unwrap();
    assert!(restored.check_submission_workspace(&reviewer).is_err());
    assert!(
        host.call(
            &active,
            "dirty-review",
            "mx_record_evidence",
            report.clone()
        )
        .is_err()
    );
    assert!(
        restored
            .projects
            .check_review(&reviewer, Some(&pin), Some(&resumed))
            .is_err()
    );
    assert!(resumed.path.join("draft").is_file());
    git(&resumed.path, &["add", "draft"]);
    git(&resumed.path, &["commit", "-m", "Unrelated"]);
    assert!(restored.check_submission_workspace(&reviewer).is_err());
    assert!(
        host.call(&active, "moved-review", "mx_record_evidence", report)
            .is_err()
    );
    restored
        .tree
        .revoke(&child(&host, "writer"), &pin.evidence)
        .unwrap();
    assert!(
        restored
            .ledger
            .review_pin(&restored.tree, &reviewer)
            .is_err()
    );
}

#[test]
fn same_batch_review_uses_the_verified_commit() {
    review_flow(false, false);
}
#[test]
fn follow_up_review_requires_an_accepted_binding() {
    review_flow(true, false);
}
#[test]
fn unchanged_review_is_explicit() {
    review_flow(false, true);
}
#[test]
fn existing_checkout_is_never_retargeted() {
    review_flow(true, true);
}
