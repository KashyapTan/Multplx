use super::*;

fn git(path: &Path, args: &[&str]) -> String {
    let output = std::process::Command::new("/usr/bin/git")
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

fn command(host: &mut Host, id: &str, command: Command) {
    host.handle(&Request {
        v: VERSION,
        id: id.into(),
        command,
    })
    .unwrap_or_else(|err| panic!("{id} {}", err.1));
}

fn child(host: &Host, task: &str) -> Target {
    host.store
        .state()
        .chats
        .values()
        .find(|c| c.agent.target.task_id == task)
        .unwrap()
        .agent
        .target
        .clone()
}

fn proposal(host: &mut Host, main: &Target, id: &str) -> Value {
    let view = call(host, main, id, "mx_inspect", json!({}));
    view["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["task"] == "review")
        .unwrap()["review_repair"]
        .clone()
}

// A failed implementation, its untouched queued review, and no valid proof.
// Synthetic provider boundaries only. Git, store, queue, tools and evidence
// verification use their real owners in an isolated temporary home.
fn failed() -> (TempDir, Host, Target, std::path::PathBuf) {
    let (tmp, mut host, main) = fixture();
    let source = tmp.path().join("borrowed");
    std::fs::create_dir(&source).unwrap();
    git(&source, &["init", "-b", "main", "--quiet"]);
    commit(&source, "base");
    let mut state = host.store.state().clone();
    let project = state.projects.add(&host.home, &source).unwrap().id;
    host.store.commit(state).unwrap();
    call(
        &mut host,
        &main,
        "batch",
        "mx_delegate",
        json!({"items":[
            {"id":"code","name":"Code","role":"implementer","project_id":project,"text":"Implement"},
            {"id":"review","name":"Review","role":"reviewer","project_id":project,"text":"Review result","priority":17,"depends_on":["code"]}
        ]}),
    );
    let first = child(&host, "code");
    let worker = start(&mut host, first);
    let mut state = host.store.state().clone();
    let path = state.projects.prepare(&worker).unwrap().unwrap().path;
    host.store.commit(state).unwrap();
    let question = call(
        &mut host,
        &worker,
        "ask",
        "mx_ask",
        json!({"text":"How should missing status be counted?"}),
    );
    let idle = settle(&mut host, &worker);
    command(
        &mut host,
        "answer",
        Command::Answer {
            target: idle.clone(),
            question_id: question["question_id"].as_str().unwrap().into(),
            text: "Count missing as unknown".into(),
        },
    );
    let worker = start(&mut host, idle);
    let mut state = host.store.state().clone();
    let answer = state.chats[&worker.conversation_id]
        .queue
        .active()
        .unwrap()
        .message
        .id
        .clone();
    state.tree.submitted(&worker, &answer).unwrap();
    host.store.commit(state).unwrap();
    call(
        &mut host,
        &worker,
        "reply",
        "mx_reply",
        json!({"answer_message_id":answer,"text":"Count missing as unknown"}),
    );
    let outside = commit(&source, "outside");
    assert!(matches!(
        host.call(
            &worker,
            "wrong",
            "mx_record_evidence",
            json!({
                "summary":"Outside checkout","commit":outside,"checks":["passed: git diff --check"]
            })
        ), Err(Fault(_,reason)) if reason.contains("HEAD")
    ));
    call(
        &mut host,
        &worker,
        "failure",
        "mx_report_status",
        json!({
            "status":"failed","text":"Commit outside assigned checkout"
        }),
    );
    let idle = settle(&mut host, &worker);
    assert_eq!(host.store.state().tree.state(&idle).unwrap(), "failed");
    assert!(proposal(&mut host, &main, "before").is_null());
    (tmp, host, main, path)
}

fn correct(host: &mut Host, main: &Target, path: &Path) -> Value {
    let original = child(host, "code");
    let token = binding(host, main, "fresh", "code");
    replay(
        host,
        main,
        "revise",
        "mx_revise",
        json!({
            "binding":token,"text":"Count missing as unknown. Implement and verify in your assigned checkout."
        }),
    );
    let revised = child(host, "code");
    assert_eq!(
        revised,
        Target {
            revision: 2,
            ..original
        }
    );
    let worker = start(host, revised);
    assert_eq!(
        host.store
            .state()
            .projects
            .checkout(&worker)
            .unwrap()
            .unwrap()
            .path,
        path
    );
    let head = commit(path, "correct");
    git(path, &["diff", "--check", "HEAD^", "HEAD"]);
    let proof = call(
        host,
        &worker,
        "proof",
        "mx_record_evidence",
        json!({
            "summary":"Correct checkout","commit":head,"checks":["passed: git diff --check HEAD^ HEAD"]
        }),
    );
    call(
        host,
        &worker,
        "done",
        "mx_report_status",
        json!({
            "status":"done","text":"Correction complete","evidence_id":proof["evidence_id"]
        }),
    );
    assert!(proposal(host, main, "pending").is_null());
    settle(host, &worker);
    let review = child(host, "review");
    let tree = &host.store.state().tree;
    assert_eq!(tree.state(&review).unwrap(), "blocked");
    assert_eq!(
        tree.dependencies(&review).unwrap_err(),
        "superseded dependency"
    );
    let repair = proposal(host, main, "ready");
    assert!(
        repair["instruction"]
            .as_str()
            .unwrap()
            .contains("mx_revise")
    );
    let args = &repair["arguments"];
    assert_eq!(args.as_object().unwrap().len(), 2);
    assert_eq!(args["binding"].as_str().unwrap().len(), 64);
    assert!(
        args["text"]
            .as_str()
            .unwrap()
            .contains(proof["evidence_id"].as_str().unwrap())
    );
    args.clone()
}

#[test]
fn corrected_result_survives_quit_repin_replay_and_explicit_resume() {
    let (_tmp, mut host, main, path) = failed();
    let idle = settle(&mut host, &main);
    command(&mut host, "quit", Command::Quit { target: idle });
    let home = host.home.clone();
    drop(host);
    let mut host = Host::open(&home).unwrap();
    command(&mut host, "again", Command::Hello);
    let idle = child(&host, "main");
    command(
        &mut host,
        "resume-main",
        Command::Resume {
            target: idle.clone(),
            account: None,
        },
    );
    let main = start(&mut host, idle);
    let review = child(&host, "review");
    let queued = host.store.state().chats[&review.conversation_id]
        .queue
        .clone();
    assert!(queued.paused());
    let args = correct(&mut host, &main, &path);
    assert!(
        host.call(&main, "wrong-route", "mx_send", args.clone())
            .is_err()
    );
    let receipt = replay(&mut host, &main, "repair", "mx_revise", args.clone());
    assert_eq!(receipt["paused"], true);
    assert_eq!(host.store.state().tree.questions()[0].status, "answered");
    let state = host.store.state();
    assert_eq!(
        state.tree.dependencies(&review).unwrap(),
        vec![child(&host, "code")]
    );
    assert_eq!(
        state.tree.task(&review).unwrap().unwrap().schedule.priority,
        17
    );
    assert_eq!(state.chats[&review.conversation_id].queue, queued);
    assert!(state.projects.unallocated(&review).unwrap());
    assert!(!queued.ready());
    assert!(proposal(&mut host, &main, "after").is_null());
    assert!(
        host.call(&main, "again", "mx_revise", args.clone())
            .is_err()
    );
    command(
        &mut host,
        "resume-review",
        Command::Resume {
            target: review.clone(),
            account: None,
        },
    );
    // The repaired edge must reach the corrected checkout, not the
    // original project base or the earlier unverified outside work.
    let mut state = host.store.state().clone();
    let pin = state
        .ledger
        .review_pin(&state.tree, &review)
        .unwrap()
        .unwrap();
    assert_eq!(pin.commit, git(&path, &["rev-parse", "HEAD"]));
    state.projects.pin_review(&review, Some(pin)).unwrap();
    assert!(!state.projects.unallocated(&review).unwrap());
    let checked = state.projects.prepare(&review).unwrap().unwrap();
    assert_eq!(
        std::fs::read_to_string(checked.path.join("readme.txt")).unwrap(),
        "correct"
    );
    state.check_submission_workspace(&review).unwrap();
    host.store.commit(state).unwrap();
    let started = start(&mut host, review);
    assert_eq!(
        host.store.state().chats[&started.conversation_id]
            .queue
            .active()
            .unwrap()
            .message
            .text,
        "Review result"
    );
    // Even after the queue empties and ordinary revision becomes possible,
    // an expired repair can never replace the accepted review brief.
    let idle = settle(&mut host, &started);
    assert_eq!(host.store.state().tree.state(&idle).unwrap(), "idle");
    assert!(host.call(&main, "late", "mx_revise", args).is_err());
    assert_eq!(child(&host, "review"), idle);
}

#[test]
fn stale_arguments_and_moved_head_rollback_the_entire_repair() {
    let (_tmp, mut host, main, path) = failed();
    let args = correct(&mut host, &main, &path);
    let review = child(&host, "review");
    let cursor = host.store.cursor();
    let queued = host.store.state().chats[&review.conversation_id]
        .queue
        .clone();
    for (key, value) in [
        ("text", json!("Use another result")),
        ("binding", json!(format!("review:{}", "f".repeat(57)))),
        ("binding", json!("f".repeat(64))),
        ("allow", json!(true)),
    ] {
        let mut wrong = args.clone();
        wrong[key] = value;
        assert!(
            host.call(&main, "repair", "mx_revise", wrong).is_err(),
            "{key}"
        );
        assert_eq!(host.store.cursor(), cursor);
    }
    commit(&path, "changed after proof");
    assert!(matches!(host.call(&main, "repair", "mx_revise", args),
        Err(Fault(_, reason)) if reason.contains("HEAD")));
    assert_eq!(host.store.cursor(), cursor);
    let state = host.store.state();
    assert_eq!(state.tree.state(&review).unwrap(), "blocked");
    assert_eq!(
        state.tree.pinned_dependencies(&review).unwrap()[0].revision,
        1
    );
    assert_eq!(state.chats[&review.conversation_id].queue, queued);
}

#[test]
fn a_late_user_message_or_changed_review_blocks_repair() {
    let (_tmp, mut host, main, path) = failed();
    let args = correct(&mut host, &main, &path);
    let review = child(&host, "review");
    let implementation = child(&host, "code");
    let id = host
        .store
        .state()
        .tree
        .completion(&implementation)
        .unwrap()
        .unwrap();
    let mut allocated = host.store.state().clone();
    allocated.projects.prepare(&review).unwrap().unwrap();
    assert!(
        allocated
            .repin_review(&main, &review, &implementation, 1, id)
            .is_err()
    );
    let mut revised = host.store.state().clone();
    let new = revised
        .tree
        .revise(&main, &review, "change", "Review a different result")
        .unwrap();
    revised.chat(&review).unwrap().agent.target = new.clone();
    assert!(
        revised
            .repin_review(&main, &new, &implementation, 1, id)
            .is_err()
    );

    command(
        &mut host,
        "user",
        Command::Send {
            chat_reference_ids: vec![],
            target: review.clone(),
            text: "Wait for my changes".into(),
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    );
    let queue = host.store.state().chats[&review.conversation_id]
        .queue
        .clone();
    assert_eq!(queue.items().len(), 2);
    assert!(proposal(&mut host, &main, "after-user").is_null());
    let cursor = host.store.cursor();
    assert!(host.call(&main, "repair", "mx_revise", args).is_err());
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(
        host.store.state().chats[&review.conversation_id].queue,
        queue
    );
}
