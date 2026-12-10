use std::fs;
use std::path::Path;
use std::process::{Command, Output};

use multplx_domain::lifecycle::subagent_model::{
    Acknowledgement, ArtifactKind, AssignmentRole, MessageEnvelope, TaskRecord, write_meta,
};

fn run(command: &mut Command) -> Output {
    command.output().expect("run mx")
}

fn mx(home: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_mx"));
    command
        .env("MX_HOME", home)
        .env("MX_ROOT_OVERRIDE", home)
        .env("MX_STATE_OVERRIDE", home.join("state"))
        .env("MX_REPORT_STATE_OVERRIDE", home.join("state"))
        .env("MX_NUDGE", "0");
    command
}

fn canonical_task(home: &Path, id: &str) -> TaskRecord {
    fs::create_dir_all(home.join("state")).expect("state");
    let root = format!("root-home:{}", home.display());
    let mut record = TaskRecord::new(
        id.into(),
        AssignmentRole::Implementer,
        ArtifactKind::Implementation,
        false,
        root.clone(),
        root,
        home.to_string_lossy().into_owned(),
    );
    record.owner_state = Some(home.join("state").to_string_lossy().into_owned());
    record.parent_state = record.owner_state.clone();
    let text = write_meta("kind=delivery\n", &record).expect("canonical metadata");
    fs::write(home.join("state").join(format!("{id}.meta")), text).expect("metadata");
    record
}

fn write_task(home: &Path, record: &TaskRecord) {
    fs::create_dir_all(home.join("state")).expect("state");
    fs::write(
        home.join("state").join(format!("{}.meta", record.task_id)),
        write_meta("", record).expect("canonical metadata"),
    )
    .expect("metadata");
}

fn watcher_checkpoint(home: &Path) -> Output {
    let source_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    run(mx(home)
        .env("MX_RUST_SOURCE_ROOT", source_root)
        .env("MX_RUST_BIN", env!("CARGO_BIN_EXE_mx"))
        .env("MX_POLL", "0.05")
        .env("MX_SIGNAL_GRACE", "0")
        .env("MX_CHECK_INTERVAL", "999999")
        .env("MX_HEARTBEAT", "999999")
        .args(["supervision", "mx-watch-checkpoint.sh", "--seconds", "1"]))
}

fn watcher_checkpoint_until(home: &Path, description: &str, progressed: impl Fn() -> bool) {
    const MAX_CHECKPOINTS: usize = 5;
    let mut last = None;
    for _ in 0..MAX_CHECKPOINTS {
        let output = watcher_checkpoint(home);
        assert!(
            matches!(output.status.code(), Some(0 | 124)),
            "watcher checkpoint status={:?}\nstdout={}\nstderr={}",
            output.status.code(),
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        last = Some(output);
        if progressed() {
            return;
        }
    }
    let output = last.expect("at least one bounded watcher checkpoint ran");
    panic!(
        "watcher did not {description} after {MAX_CHECKPOINTS} bounded checkpoints\nstdout={}\nstderr={}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn canonical_terminal_report_freezes_parent_outcome_in_same_transition_evidence() {
    let temp = tempfile::tempdir().expect("tempdir");
    let home = temp.path().join("home");
    let record = canonical_task(&home, "worker");
    let attempt = record.attempt.as_ref().expect("attempt");
    let result = run(mx(&home)
        .env("MX_TASK_ID", "worker")
        .env("MX_ATTEMPT_ID", &attempt.id)
        .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
        .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
        .args([
            "supervision",
            "mx-report",
            "--id",
            "worker",
            "--state",
            "done",
            "--message",
            "implementation ready",
            "--message-id",
            "phase05-report",
            "--correlation-id",
            "phase05-correlation",
        ]));
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let evidence: serde_json::Value = serde_json::from_slice(
        &fs::read(home.join("state/evidence/worker-phase05-report.json")).expect("evidence"),
    )
    .expect("evidence JSON");
    assert_eq!(evidence["accepted"], true);
    assert_eq!(
        evidence["parent_outcome"]["event"]["message_id"],
        "phase05-report"
    );
    assert_eq!(evidence["parent_outcome"]["route"]["attempt_generation"], 1);
    assert!(
        home.join("state/parent-outbox/phase05-report.json")
            .is_file()
    );
    for _ in 0..2 {
        let relay = run(mx(&home).args(["parent-channel", "relay", "--limit", "8"]));
        assert!(
            relay.status.success(),
            "{}",
            String::from_utf8_lossy(&relay.stderr)
        );
    }
    let inspect = run(mx(&home).args(["parent-channel", "inspect"]));
    let health: serde_json::Value =
        serde_json::from_slice(&inspect.stdout).expect("parent channel health");
    assert_eq!(health["pending_inbox"], 0);
    assert_eq!(health["pending_outbox"], 0);
}

#[test]
fn parent_channel_cli_enforces_help_relay_bounds_and_answer_grammar() {
    let temp = tempfile::tempdir().expect("tempdir");
    let home = temp.path().join("home");
    canonical_task(&home, "grammar-worker");

    let help = run(mx(&home).args(["parent-channel", "--help"]));
    assert!(help.status.success());
    let help_text = String::from_utf8_lossy(&help.stdout);
    assert!(help_text.contains("mx parent-channel inspect"));
    assert!(help_text.contains("relay [--limit <count>]"));
    assert!(help_text.contains("--workflow-revision <id>"));

    for limit in ["1", "1024"] {
        let accepted = run(mx(&home).args(["parent-channel", "relay", "--limit", limit]));
        assert!(
            accepted.status.success(),
            "limit {limit}: {}",
            String::from_utf8_lossy(&accepted.stderr)
        );
    }
    for limit in ["0", "1025", "many"] {
        let rejected = run(mx(&home).args(["parent-channel", "relay", "--limit", limit]));
        assert_eq!(rejected.status.code(), Some(2));
        assert!(
            String::from_utf8_lossy(&rejected.stderr)
                .contains("--limit must be an integer from 1 through 1024")
        );
    }

    let extra_inspect = run(mx(&home).args(["parent-channel", "inspect", "unexpected"]));
    assert_eq!(extra_inspect.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&extra_inspect.stderr).contains("Usage:"));

    let missing_answer = run(mx(&home).args([
        "parent-channel",
        "answer",
        "--task",
        "grammar-worker",
        "--question",
        "choice",
    ]));
    assert_eq!(missing_answer.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&missing_answer.stderr).contains("Usage:"));

    let invalid_revision = run(mx(&home).args([
        "parent-channel",
        "answer",
        "--task",
        "grammar-worker",
        "--question",
        "choice",
        "--brief-revision",
        "not-a-number",
        "--answer-id",
        "answer-one",
        "--answer",
        "Use A",
    ]));
    assert_eq!(invalid_revision.status.code(), Some(2));

    let unknown_answer = run(mx(&home).args([
        "parent-channel",
        "answer",
        "--task",
        "grammar-worker",
        "--question",
        "choice",
        "--brief-revision",
        "1",
        "--answer-id",
        "answer-one",
        "--answer",
        "Use A",
        "--destination",
        "foreign",
    ]));
    assert_eq!(unknown_answer.status.code(), Some(2));
    assert!(
        String::from_utf8_lossy(&unknown_answer.stderr)
            .contains("unknown parent-channel answer option '--destination'")
    );
}

#[test]
fn report_cli_covers_explicit_identity_question_and_retry_conflicts() {
    let temp = tempfile::tempdir().expect("tempdir");
    let home = temp.path().join("home");
    let record = canonical_task(&home, "report-worker");
    let attempt = record.attempt.as_ref().expect("attempt");
    let bound = |command: &mut Command| {
        command
            .env("MX_TASK_ID", "report-worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string());
    };

    let mut explicit = mx(&home);
    bound(&mut explicit);
    let accepted = run(explicit.args([
        "supervision",
        "mx-report",
        "--id",
        "report-worker",
        "--state",
        "blocked",
        "--message",
        "explicit identity report",
        "--attempt-id",
        &attempt.id,
        "--generation",
        "1",
        "--brief-revision",
        "1",
        "--message-id",
        "explicit-report",
        "--correlation-id",
        "explicit-correlation",
        "--artifact",
        "artifacts/result.json",
    ]));
    assert!(
        accepted.status.success(),
        "{}",
        String::from_utf8_lossy(&accepted.stderr)
    );
    let evidence: serde_json::Value = serde_json::from_slice(
        &fs::read(home.join("state/evidence/report-worker-explicit-report.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(evidence["envelope"]["artifact"], "artifacts/result.json");
    assert_eq!(
        evidence["envelope"]["correlation_id"],
        "explicit-correlation"
    );

    let mut conflict = mx(&home);
    bound(&mut conflict);
    let conflict = run(conflict.args([
        "supervision",
        "mx-report",
        "--id",
        "report-worker",
        "--state",
        "blocked",
        "--message",
        "changed retry payload",
        "--message-id",
        "explicit-report",
    ]));
    assert_eq!(conflict.status.code(), Some(3));
    assert!(
        String::from_utf8_lossy(&conflict.stderr)
            .contains("message identity reused with different evidence")
    );

    for args in [
        vec![
            "--id",
            "report-worker",
            "--state",
            "needs-decision",
            "--message",
            "Choose one",
        ],
        vec![
            "--id",
            "report-worker",
            "--state",
            "working",
            "--message",
            "progress",
            "--workflow-revision",
            "flow-1",
        ],
        vec![
            "--id",
            "report-worker",
            "--state",
            "needs-decision",
            "--message",
            "Choose one",
            "--key",
            "bad/key",
        ],
        vec![
            "--id",
            "report-worker",
            "--state",
            "done",
            "--message",
            "done",
            "--message-id",
            "bad/id",
        ],
    ] {
        let mut command = mx(&home);
        bound(&mut command);
        let mut full = vec!["supervision", "mx-report"];
        full.extend(args);
        let rejected = run(command.args(full));
        assert_eq!(
            rejected.status.code(),
            Some(2),
            "{}",
            String::from_utf8_lossy(&rejected.stderr)
        );
    }

    let mut mismatch = mx(&home);
    bound(&mut mismatch);
    let mismatch = run(mismatch.args([
        "supervision",
        "mx-report",
        "--id",
        "another-task",
        "--state",
        "done",
        "--message",
        "wrong binding",
    ]));
    assert_eq!(mismatch.status.code(), Some(3));
    assert!(String::from_utf8_lossy(&mismatch.stderr).contains("task binding mismatch"));
}

#[test]
fn report_retry_faults_fail_closed_with_retained_evidence() {
    let temp = tempfile::tempdir().expect("tempdir");
    let home = temp.path().join("home");
    let record = canonical_task(&home, "fault-worker");
    let attempt = record.attempt.as_ref().expect("attempt");
    let report = |message_id: &str| {
        let mut command = mx(&home);
        command
            .env("MX_TASK_ID", "fault-worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
            .args([
                "supervision",
                "mx-report",
                "--id",
                "fault-worker",
                "--state",
                "done",
                "--message",
                "retained result",
                "--message-id",
                message_id,
            ]);
        run(&mut command)
    };

    assert!(report("bad-evidence").status.success());
    fs::write(
        home.join("state/evidence/fault-worker-bad-evidence.json"),
        b"not json",
    )
    .unwrap();
    let retry = report("bad-evidence");
    assert_eq!(retry.status.code(), Some(3));
    assert!(String::from_utf8_lossy(&retry.stderr).contains("corrupt retained evidence"));

    assert!(report("bad-parent-outcome").status.success());
    let evidence_path = home.join("state/evidence/fault-worker-bad-parent-outcome.json");
    let mut evidence: serde_json::Value =
        serde_json::from_slice(&fs::read(&evidence_path).unwrap()).unwrap();
    evidence["parent_outcome"] = serde_json::json!({"invalid": true});
    fs::write(&evidence_path, serde_json::to_vec(&evidence).unwrap()).unwrap();
    let retry = report("bad-parent-outcome");
    assert_eq!(retry.status.code(), Some(3));
    assert!(String::from_utf8_lossy(&retry.stderr).contains("corrupt retained parent outcome"));

    assert!(report("bad-operation").status.success());
    fs::write(
        home.join("state/.transitions/report-fault-worker-bad-operation.json"),
        b"not json",
    )
    .unwrap();
    let retry = report("bad-operation");
    assert_eq!(retry.status.code(), Some(3));
    assert!(String::from_utf8_lossy(&retry.stderr).contains("corrupt report operation"));
}

#[test]
fn accepted_decision_transport_retries_only_with_the_exact_owner_token() {
    use std::os::unix::fs::PermissionsExt;

    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let mut worker = canonical_task(&home, "worker");
    worker.runtime.endpoint = Some("session:0".into());
    fs::write(
        home.join("state/worker.meta"),
        write_meta("kind=delivery\nbackend=tmux\nwindow=session:0\n", &worker).unwrap(),
    )
    .unwrap();
    // The decision resolver must use the exact bound task ID even when a
    // different task also matches the interactive mx- prefix convention.
    canonical_task(&home, "mx-worker");
    let attempt = worker.attempt.unwrap();
    let report = |args: &[&str]| {
        run(mx(&home)
            .env("MX_TASK_ID", "worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
            .args(["supervision", "mx-report", "--id", "worker"])
            .args(args))
    };
    assert!(
        report(&[
            "--state",
            "needs-decision",
            "--key",
            "format",
            "--message",
            "Which format?",
            "--message-id",
            "question",
        ])
        .status
        .success()
    );

    let tmux = temp.path().join("tmux");
    let ready = temp.path().join("ready");
    let fail = temp.path().join("fail-submit");
    let staged = temp.path().join("staged");
    let received = temp.path().join("received");
    fs::write(
        &tmux,
        r#"#!/bin/sh
case "$1:$4" in
  display-message:session:0)
    test -f "$DECISION_READY" || exit 1
    printf 'session:worker:0:%%17\n'
    ;;
  display-message:%17)
    if [ "$5" = '#{pane_id}' ]; then printf '%%17\n'; else exit 1; fi
    ;;
  send-keys:-l)
    test "$3" = %17 || exit 2
    printf '%s\n' "$5" > "$DECISION_STAGED"
    ;;
  send-keys:Enter)
    test "$3" = %17 || exit 2
    test ! -f "$DECISION_FAIL" || exit 1
    cat "$DECISION_STAGED" >> "$DECISION_RECEIVED"
    rm "$DECISION_STAGED"
    ;;
  *) exit 1 ;;
esac
"#,
    )
    .unwrap();
    fs::set_permissions(&tmux, fs::Permissions::from_mode(0o700)).unwrap();
    let channel = |args: &[&str]| {
        run(mx(&home)
            .env("MX_TMUX_BIN", &tmux)
            .env("DECISION_READY", &ready)
            .env("DECISION_FAIL", &fail)
            .env("DECISION_STAGED", &staged)
            .env("DECISION_RECEIVED", &received)
            .arg("parent-channel")
            .args(args))
    };
    let inspect = || {
        let inspected = run(mx(&home).args(["task-model", "inspect", "worker", "--compact"]));
        assert!(
            inspected.status.success(),
            "{}",
            String::from_utf8_lossy(&inspected.stderr)
        );
        serde_json::from_slice::<serde_json::Value>(&inspected.stdout).unwrap()
    };
    let answer = channel(&[
        "answer",
        "--task",
        "worker",
        "--question",
        "format",
        "--brief-revision",
        "1",
        "--answer-id",
        "chosen-format",
        "--answer",
        "JSON",
    ]);
    assert!(
        answer.status.success(),
        "{}",
        String::from_utf8_lossy(&answer.stderr)
    );
    assert!(channel(&["relay"]).status.success());
    assert_eq!(inspect()["human_answer_deliveries"][0]["state"], "pending");
    assert!(!staged.exists());

    fs::write(&ready, []).unwrap();
    fs::write(&fail, []).unwrap();
    assert!(!channel(&["relay"]).status.success());
    assert!(staged.is_file());
    assert!(!received.exists());
    let inspected = inspect();
    let delivery = &inspected["human_answer_deliveries"][0];
    assert_eq!(delivery["state"], "uncertain");
    let token = delivery["submission_token"].as_str().unwrap();
    let correlation = delivery["correlation_id"].as_str().unwrap();
    let envelope = home.join(format!("state/message-outbox/reply-{correlation}.json"));
    let read_envelope =
        || serde_json::from_slice::<serde_json::Value>(&fs::read(&envelope).unwrap()).unwrap();
    assert_eq!(read_envelope()["acknowledgement"], "pending");
    assert!(channel(&["relay"]).status.success());
    assert!(!received.exists());

    assert!(
        !channel(&[
            "recover-answer",
            "worker",
            "chosen-format",
            "--retry-unsent",
            "wrong"
        ])
        .status
        .success()
    );
    fs::remove_file(&staged).unwrap();
    fs::remove_file(&fail).unwrap();
    assert!(
        channel(&[
            "recover-answer",
            "worker",
            "chosen-format",
            "--retry-unsent",
            token
        ])
        .status
        .success()
    );
    assert!(channel(&["relay"]).status.success());
    assert_eq!(
        inspect()["human_answer_deliveries"][0]["state"],
        "submitted"
    );
    assert_eq!(read_envelope()["acknowledgement"], "delivered");
    let text = fs::read_to_string(&received).unwrap();
    assert_eq!(text.lines().count(), 1);
    assert!(text.contains(correlation));
    assert!(text.ends_with("JSON\n"));
    assert!(
        report(&[
            "--state",
            "working",
            "--reply-disposition",
            "acknowledged",
            "--correlation-id",
            correlation,
            "--message",
            "Decision received",
            "--message-id",
            "worker-receipt",
        ])
        .status
        .success()
    );
    assert!(channel(&["relay"]).status.success());
    assert_eq!(
        inspect()["human_answer_deliveries"][0]["state"],
        "acknowledged"
    );
    assert_eq!(read_envelope()["acknowledgement"], "acknowledged");
    assert_eq!(fs::read_to_string(received).unwrap(), text);
}

#[test]
fn needs_decision_report_records_revision_bound_question_and_answer() {
    let temp = tempfile::tempdir().expect("tempdir");
    let home = temp.path().join("home");
    let record = canonical_task(&home, "decision-worker");
    let attempt = record.attempt.as_ref().expect("attempt");
    let reported = run(mx(&home)
        .env("MX_TASK_ID", "decision-worker")
        .env("MX_ATTEMPT_ID", &attempt.id)
        .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
        .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
        .args([
            "supervision",
            "mx-report",
            "--id",
            "decision-worker",
            "--state",
            "needs-decision",
            "--message",
            "Which API should this use?",
            "--key",
            "api-choice",
            "--workflow-revision",
            "flow-7",
            "--message-id",
            "decision-report",
        ]));
    assert!(
        reported.status.success(),
        "{}",
        String::from_utf8_lossy(&reported.stderr)
    );
    let text = fs::read_to_string(home.join("state/decision-worker.meta")).expect("metadata");
    let waiting = multplx_domain::lifecycle::subagent_model::read_meta("decision-worker", &text)
        .expect("canonical task");
    assert_eq!(waiting.schedule.decisions.len(), 1);
    assert_eq!(waiting.schedule.decisions[0].id, "api-choice");
    assert_eq!(
        waiting.schedule.decisions[0].workflow_revision.as_deref(),
        Some("flow-7")
    );

    let resolved = run(mx(&home)
        .env("MX_TASK_ID", "decision-worker")
        .env("MX_ATTEMPT_ID", &attempt.id)
        .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
        .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
        .args([
            "supervision",
            "mx-report",
            "--state",
            "resolved",
            "--key",
            "api-choice",
            "--message",
            "Parent conveyed a choice",
            "--message-id",
            "resolved-before-answer",
        ]));
    assert!(resolved.status.success());
    let unresolved: serde_json::Value = serde_json::from_slice(&resolved.stdout).unwrap();
    assert_eq!(unresolved["pending_human_decisions"][0]["id"], "api-choice");
    assert_eq!(
        unresolved["decision_owner_state"],
        home.join("state").display().to_string()
    );
    assert!(String::from_utf8_lossy(&resolved.stderr).contains("mx parent-channel answer"));
    let answer = |answer_id: &str, text: &str| {
        run(mx(&home).args([
            "parent-channel",
            "answer",
            "--task",
            "decision-worker",
            "--question",
            "api-choice",
            "--brief-revision",
            "1",
            "--workflow-revision",
            "flow-7",
            "--answer-id",
            answer_id,
            "--answer",
            text,
        ]))
    };
    let answered = answer("answer-one", "Use API A");
    assert!(
        answered.status.success(),
        "{}",
        String::from_utf8_lossy(&answered.stderr)
    );
    let answer_record: serde_json::Value =
        serde_json::from_slice(&answered.stdout).expect("answer result");
    assert_eq!(answer_record["disposition"], "accepted");
    let text = fs::read_to_string(home.join("state/decision-worker.meta")).expect("metadata");
    let updated = multplx_domain::lifecycle::subagent_model::read_meta("decision-worker", &text)
        .expect("canonical task");
    assert_eq!(
        updated.schedule.decisions[0].answer.as_deref(),
        Some("Use API A")
    );
    assert!(
        fs::read_to_string(home.join("state/.wake-queue"))
            .expect("answer wake")
            .contains("human-answers/decision-worker/answer-one.json")
    );

    let accepted_path = home.join("state/human-answers/decision-worker/answer-one.json");
    let accepted_bytes = fs::read(&accepted_path).expect("accepted answer record");
    let wake_before_retry = fs::read(home.join("state/.wake-queue")).expect("wake queue");
    let receipt = fs::read_dir(home.join("state/.transitions"))
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("human-answer-v2-")
        })
        .expect("answer transition");
    let mut unfinished: serde_json::Value =
        serde_json::from_slice(&fs::read(&receipt).expect("answer transition")).unwrap();
    // Recreate the pre-commit bytes. The watcher only updates the active
    // intent's notification marker after the accepted transition commits.
    let operation = receipt.file_stem().unwrap().to_str().unwrap();
    let writes = multplx_core::filesystem::read_transition_writes(&home.join("state"), operation)
        .expect("answer writes");
    let intent = &writes[0];
    assert!(intent.path.starts_with("human-answer-pending"));
    fs::write(home.join("state").join(&intent.path), &intent.after).unwrap();
    unfinished["committed"] = false.into();
    fs::write(&receipt, serde_json::to_vec(&unfinished).unwrap()).unwrap();

    let retried = answer("answer-one", "Use API A");
    assert!(
        retried.status.success(),
        "{}",
        String::from_utf8_lossy(&retried.stderr)
    );
    let retried_record: serde_json::Value =
        serde_json::from_slice(&retried.stdout).expect("retried answer");
    assert_eq!(retried_record["disposition"], "accepted");
    let recovered_receipt: serde_json::Value =
        serde_json::from_slice(&fs::read(&receipt).unwrap()).unwrap();
    assert_eq!(recovered_receipt["committed"], true);
    assert_eq!(fs::read(&accepted_path).unwrap(), accepted_bytes);
    assert_eq!(
        fs::read(home.join("state/.wake-queue")).unwrap(),
        wake_before_retry,
        "an exact retry must not duplicate the actionable wake"
    );

    let conflicting_retry = answer("answer-one", "Use API B");
    assert_eq!(conflicting_retry.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&conflicting_retry.stderr)
            .contains("human answer identity conflicts with retained history")
    );
    assert_eq!(fs::read(&accepted_path).unwrap(), accepted_bytes);

    let historical = answer("answer-two", "Use API B");
    assert!(
        historical.status.success(),
        "{}",
        String::from_utf8_lossy(&historical.stderr)
    );
    let historical_record: serde_json::Value =
        serde_json::from_slice(&historical.stdout).expect("historical answer");
    assert_eq!(historical_record["disposition"], "historical");
    assert_eq!(
        historical_record["reason"],
        "question already has a different answer"
    );
    let historical_path = home.join("state/human-answers/decision-worker/answer-two.json");
    let historical_bytes = fs::read(&historical_path).expect("historical answer record");
    let historical_retry = answer("answer-two", "Use API B");
    assert!(historical_retry.status.success());
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&historical_retry.stdout).unwrap(),
        historical_record
    );
    let historical_conflict = answer("answer-two", "Use API C");
    assert_eq!(historical_conflict.status.code(), Some(1));
    assert_eq!(fs::read(&historical_path).unwrap(), historical_bytes);

    fs::write(&historical_path, b"{corrupt-answer").unwrap();
    let corrupt_retry = answer("answer-two", "Use API B");
    assert_eq!(corrupt_retry.status.code(), Some(1));
    fs::remove_file(&receipt).unwrap();
    let missing_receipt = answer("answer-one", "Use API A");
    assert_eq!(missing_receipt.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&missing_receipt.stderr)
            .contains("accepted human answer is missing its canonical transition receipt")
    );
    assert_eq!(fs::read(&accepted_path).unwrap(), accepted_bytes);
    let preserved = multplx_domain::lifecycle::subagent_model::read_meta(
        "decision-worker",
        &fs::read_to_string(home.join("state/decision-worker.meta")).unwrap(),
    )
    .unwrap();
    assert_eq!(
        preserved.schedule.decisions[0].answer.as_deref(),
        Some("Use API A")
    );
}

#[test]
fn canonical_daemon_report_derives_owner_and_rejects_arbitrary_status_path() {
    let temp = tempfile::tempdir().expect("tempdir");
    let home = temp.path().join("home");
    let record = canonical_task(&home, "worker");
    let attempt = record.attempt.as_ref().expect("attempt");
    let bound = |command: &mut Command| {
        command
            .env("MX_TASK_ID", "worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string());
    };
    let help = run(mx(&home).args(["daemon-report", "--help"]));
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("Report a correlated result"));

    let mut short = mx(&home);
    bound(&mut short);
    let short = run(short.args(["daemon-report", "done"]));
    assert_eq!(short.status.code(), Some(2));

    let mut bad_correlation = mx(&home);
    bound(&mut bad_correlation);
    let bad_correlation =
        run(bad_correlation.args(["daemon-report", "done", "too-short", "invalid correlation"]));
    assert_eq!(bad_correlation.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&bad_correlation.stderr)
            .contains("corr_id must be 16 hex characters")
    );
    let mut wrong = mx(&home);
    bound(&mut wrong);
    let wrong_status = temp.path().join("foreign/state/worker.status");
    fs::create_dir_all(wrong_status.parent().expect("foreign parent")).expect("foreign state");
    let rejected = run(wrong.args([
        "daemon-report",
        wrong_status.to_str().expect("path"),
        "done",
        "0123456789abcdef",
        "foreign",
    ]));
    assert!(!rejected.status.success());
    assert!(!wrong_status.exists());
    assert!(String::from_utf8_lossy(&rejected.stderr).contains("validated task owner"));

    let mut preferred = mx(&home);
    bound(&mut preferred);
    let accepted =
        run(preferred.args(["daemon-report", "done", "0123456789abcdef", "local outcome"]));
    assert!(
        accepted.status.success(),
        "{}",
        String::from_utf8_lossy(&accepted.stderr)
    );
    assert!(
        fs::read_to_string(home.join("state/worker.status"))
            .expect("status")
            .contains("done: [corr=0123456789abcdef] local outcome (via-helper)")
    );

    let mut documented = mx(&home);
    bound(&mut documented);
    let documented = run(documented.args([
        "daemon-report",
        "--doc",
        "done",
        "fedcba9876543210",
        "artifacts/report.md",
        "documented outcome",
    ]));
    assert!(
        documented.status.success(),
        "{}",
        String::from_utf8_lossy(&documented.stderr)
    );
    let evidence = fs::read_dir(home.join("state/evidence"))
        .unwrap()
        .filter_map(Result::ok)
        .filter_map(|entry| fs::read(entry.path()).ok())
        .filter_map(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .find(|value| value["envelope"]["correlation_id"] == "fedcba9876543210")
        .expect("document report evidence");
    assert_eq!(evidence["envelope"]["artifact"], "artifacts/report.md");

    let mut decision = mx(&home);
    bound(&mut decision);
    let decision = run(decision.args([
        "daemon-report",
        "needs-decision",
        "1111111111111111",
        "Choose the compatibility behavior",
    ]));
    assert!(
        decision.status.success(),
        "{}",
        String::from_utf8_lossy(&decision.stderr)
    );
    let updated = multplx_domain::lifecycle::subagent_model::read_meta(
        "worker",
        &fs::read_to_string(home.join("state/worker.meta")).unwrap(),
    )
    .unwrap();
    assert!(
        updated
            .schedule
            .decisions
            .iter()
            .any(|item| item.id == "1111111111111111")
    );

    let mut missing_report_state = mx(&home);
    bound(&mut missing_report_state);
    let missing_report_state = run(missing_report_state
        .env_remove("MX_REPORT_STATE_OVERRIDE")
        .args(["daemon-report", "done", "2222222222222222", "missing route"]));
    assert_eq!(missing_report_state.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&missing_report_state.stderr)
            .contains("canonical parent report requires its bound report-state directory")
    );

    let legacy_status = temp.path().join("legacy/legacy.status");
    let legacy = run(mx(&home).env_remove("MX_TASK_ID").args([
        "daemon-report",
        legacy_status.to_str().unwrap(),
        "done",
        "3333333333333333",
        "legacy result",
    ]));
    assert!(legacy.status.success());
    assert!(
        fs::read_to_string(&legacy_status)
            .unwrap()
            .contains("legacy result")
    );

    fs::write(home.join("state/worker.meta"), b"schema_version=invalid\n").unwrap();
    let mut invalid_identity = mx(&home);
    bound(&mut invalid_identity);
    let invalid_identity = run(invalid_identity.args([
        "daemon-report",
        "done",
        "4444444444444444",
        "invalid identity",
    ]));
    assert_eq!(invalid_identity.status.code(), Some(1));
    assert!(
        String::from_utf8_lossy(&invalid_identity.stderr).contains("invalid bound report identity")
    );
}

#[test]
fn idle_watcher_hands_off_retained_and_live_nested_wakes_by_event() {
    use multplx_core::process::{ProcessProbe, SystemProcessProbe};
    use multplx_core::wake::{WakeDisposition, WakeDispositionKind, WakeQueue};
    use multplx_domain::lifecycle::parent_channel::{record_outcome, relay};
    use std::time::SystemTime;

    let temp = tempfile::tempdir().expect("tempdir");
    let root = temp.path().join("root");
    let coordinator_home = temp.path().join("coordinator");
    let worker_home = temp.path().join("worker");
    for home in [&root, &coordinator_home, &worker_home] {
        for directory in ["state", "data", "config"] {
            fs::create_dir_all(home.join(directory)).unwrap();
        }
    }
    let root_id = format!("root-home:{}", root.display());
    let mut coordinator = TaskRecord::new(
        "coordinator".into(),
        AssignmentRole::SubOrchestrator,
        ArtifactKind::Coordination,
        true,
        root_id.clone(),
        root_id.clone(),
        coordinator_home.to_string_lossy().into_owned(),
    );
    coordinator.owner_state = Some(
        coordinator_home
            .join("state")
            .to_string_lossy()
            .into_owned(),
    );
    coordinator.parent_home = Some(root.to_string_lossy().into_owned());
    coordinator.parent_state = Some(root.join("state").to_string_lossy().into_owned());
    write_task(&coordinator_home, &coordinator);

    let mut worker = TaskRecord::new(
        "worker".into(),
        AssignmentRole::Implementer,
        ArtifactKind::Implementation,
        false,
        "coordinator".into(),
        root_id,
        worker_home.to_string_lossy().into_owned(),
    );
    worker.owner_state = Some(worker_home.join("state").to_string_lossy().into_owned());
    worker.parent_home = Some(coordinator_home.to_string_lossy().into_owned());
    worker.parent_state = Some(
        coordinator_home
            .join("state")
            .to_string_lossy()
            .into_owned(),
    );
    write_task(&worker_home, &worker);
    let worker_state = worker_home.join("state");
    let root_state = root.join("state");
    let queue = WakeQueue::new(&root_state);
    let processes = SystemProcessProbe::default();
    let owner = processes.identity(std::process::id()).unwrap();
    fs::write(root_state.join(".lock"), owner.pid.to_string()).unwrap();

    let event = MessageEnvelope {
        schema_version: multplx_domain::lifecycle::subagent_model::SCHEMA_VERSION,
        message_id: "watcher-relay".into(),
        task_id: worker.task_id.clone(),
        task_home: worker.owner_home.clone(),
        parent_home: worker.parent_home.clone(),
        attempt: worker.attempt.clone(),
        parent_id: worker.parent_id.clone(),
        sender: worker.task_id.clone(),
        recipient: "coordinator".into(),
        brief_revision: worker
            .attempt
            .as_ref()
            .map(|attempt| attempt.brief_revision),
        kind: "needs-decision".into(),
        correlation_id: "watcher-relay-correlation".into(),
        created_at: "2026-09-15T00:00:00Z".into(),
        summary: "which format should the report use?".into(),
        artifact: None,
        acknowledgement: Acknowledgement::Pending,
        automatic_wake: None,
    };
    record_outcome(&worker_state, &event).unwrap();

    let first_hop_file = "watcher-relay-hop-0-repair-0.json";
    let second_hop_file = "watcher-relay-hop-1-repair-0.json";
    let message_file = "watcher-relay.json";
    watcher_checkpoint_until(
        &worker_home,
        "deliver the worker outcome to its coordinator",
        || {
            coordinator_home
                .join("state/parent-inbox")
                .join(first_hop_file)
                .is_file()
        },
    );
    watcher_checkpoint_until(&coordinator_home, "accept the worker outcome", || {
        coordinator_home
            .join("state/parent-receipts")
            .join(format!("parent-inbox-{first_hop_file}"))
            .is_file()
    });
    watcher_checkpoint_until(&coordinator_home, "forward the outcome to the root", || {
        root.join("state/parent-inbox")
            .join(second_hop_file)
            .is_file()
    });
    // Simulate a prior owner having ingested the exact wake before a watcher
    // restarted. The local status scan has no file to announce.
    relay(&root_state, 64).unwrap();
    assert!(
        root_state
            .join("message-outbox")
            .join(message_file)
            .is_file()
    );
    assert_eq!(
        multplx_domain::operational_input::read_message_envelope(&root_state, "watcher-relay")
            .unwrap(),
        event
    );
    let retained = queue
        .claim_available(&owner, SystemTime::now(), 8, &processes)
        .unwrap();
    assert_eq!(retained.len(), 1);
    assert!(!root_state.join("worker.status").exists());

    let receipt_path = root_state.join(".relayed-wake-handoffs");
    fs::create_dir(&receipt_path).unwrap();
    let failed = watcher_checkpoint(&root);
    assert_eq!(failed.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&failed.stderr).contains("cannot hand off relayed wake"));
    assert_eq!(queue.observe_pending_items().unwrap(), retained);
    fs::remove_dir(&receipt_path).unwrap();

    let check_handoff = |items: &[multplx_core::wake::WakeInboxItem]| {
        let output = watcher_checkpoint(&root);
        assert!(output.status.success(), "{output:?}");
        let text = String::from_utf8_lossy(&output.stdout);
        let reason = text
            .lines()
            .find(|line| line.starts_with("signal: relayed parent outcomes"))
            .expect("canonical handoff reason");
        for item in items {
            assert!(reason.contains(&item.event_id), "{text}");
        }
    };
    check_handoff(&retained);
    assert_eq!(queue.observe_pending_items().unwrap(), retained);
    assert_eq!(watcher_checkpoint(&root).status.code(), Some(124));

    // A fresh receiver may replay unfinished work even after a handoff to
    // the old session. Later parks for that receiver are still quiet.
    let mut replacement = Command::new("sleep").arg("15").spawn().unwrap();
    fs::write(root_state.join(".lock"), replacement.id().to_string()).unwrap();
    check_handoff(&retained);
    assert_eq!(watcher_checkpoint(&root).status.code(), Some(124));
    replacement.kill().unwrap();
    replacement.wait().unwrap();

    let acknowledge = |items: &[multplx_core::wake::WakeInboxItem]| {
        for item in items {
            queue
                .record_disposition(
                    &item.event_id,
                    &owner,
                    WakeDisposition {
                        kind: WakeDispositionKind::Handled,
                        recorded_at: 1,
                        detail: "fixture handled the current nested report".into(),
                        condition: None,
                        resume_trigger: None,
                        recheck_after_epoch: None,
                        follow_up_id: None,
                    },
                    &processes,
                )
                .unwrap();
            queue
                .acknowledge(&item.event_id, &owner, SystemTime::now(), &processes)
                .unwrap();
        }
    };
    acknowledge(&retained);

    let report = worker_home.join("report.md");
    fs::write(&report, "# Fixture result\n").unwrap();
    let completion = MessageEnvelope {
        message_id: "watcher-burst-done".into(),
        kind: "done".into(),
        summary: "nested report completed".into(),
        artifact: Some(report.to_string_lossy().into_owned()),
        ..event.clone()
    };
    let resolution = MessageEnvelope {
        message_id: "watcher-burst-resolved".into(),
        kind: "resolved".into(),
        summary: "Markdown selected".into(),
        ..event.clone()
    };
    let relay_burst = || {
        for item in [&completion, &resolution] {
            record_outcome(&worker_state, item).unwrap();
            record_outcome(&worker_state, item).unwrap();
        }
        relay(&worker_state, 64).unwrap();
        relay(&coordinator_home.join("state"), 64).unwrap();
        relay(&coordinator_home.join("state"), 64).unwrap();
    };
    relay_burst();
    fs::write(root_state.join(".lock"), owner.pid.to_string()).unwrap();
    let output = watcher_checkpoint(&root);
    assert!(output.status.success(), "{output:?}");
    let claimed = queue
        .claim_available(&owner, SystemTime::now(), 8, &processes)
        .unwrap();
    assert_eq!(claimed.len(), 2);
    let text = String::from_utf8_lossy(&output.stdout);
    assert_eq!(text.matches("signal: relayed parent outcomes").count(), 1);
    assert!(claimed.iter().all(|item| text.contains(&item.event_id)));
    assert!(!root_state.join("worker.status").exists());
    let quiet = watcher_checkpoint(&root);
    assert_eq!(quiet.status.code(), Some(124), "{quiet:?}");
    acknowledge(&claimed);
    relay_burst();
    relay(&root_state, 64).unwrap();
    assert!(queue.observe_pending_items().unwrap().is_empty());
    assert_eq!(watcher_checkpoint(&root).status.code(), Some(124));

    // An attempt can be replaced after its root wake was durable. Historical
    // wakes remain available for explicit disposition without opening a turn.
    let historical = MessageEnvelope {
        message_id: "watcher-historical".into(),
        ..event
    };
    record_outcome(&worker_state, &historical).unwrap();
    relay(&worker_state, 64).unwrap();
    relay(&coordinator_home.join("state"), 64).unwrap();
    relay(&coordinator_home.join("state"), 64).unwrap();
    relay(&root_state, 64).unwrap();
    assert_eq!(queue.observe_pending_items().unwrap().len(), 1);
    let old_attempt = worker.attempt.as_ref().unwrap().id.clone();
    worker.replace_attempt(&old_attempt, true).unwrap();
    write_task(&worker_home, &worker);
    let quiet = watcher_checkpoint(&root);
    assert_eq!(quiet.status.code(), Some(124), "{quiet:?}");
    assert_eq!(queue.observe_pending_items().unwrap().len(), 1);
}

#[test]
fn multiple_parent_requests_require_explicit_binding_and_settle_independently() {
    use multplx_domain::lifecycle::pending_reply::{self, ReplyBinding};
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let mut record = canonical_task(&home, "worker");
    record.artifact = ArtifactKind::Report;
    write_task(&home, &record);
    let state = home.join("state");
    let attempt = record.attempt.as_ref().unwrap();
    let create = |message_id: &str| {
        let correlation = pending_reply::create_bound(
            &home,
            &state,
            "worker",
            "request",
            &ReplyBinding {
                message_id: Some(message_id),
                parent_task_id: record.parent_id.as_deref(),
                recipient_task_id: Some("worker"),
                recipient_home: Some(&home),
                attempt_id: Some(&attempt.id),
                attempt_generation: Some(attempt.generation),
                brief_revision: Some(attempt.brief_revision),
            },
        )
        .unwrap();
        pending_reply::confirm_delivery(&state, &correlation).unwrap();
        correlation
    };
    let first = create("first-request");
    let second = create("second-request");
    let third = create("third-request");
    let report = |args: &[&str]| {
        run(mx(&home)
            .env("MX_TASK_ID", "worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
            .args(["supervision", "mx-report"])
            .args(args))
    };
    let missing = report(&[
        "--state",
        "blocked",
        "--message",
        &format!("corr={first}; needs input"),
    ]);
    assert_eq!(missing.status.code(), Some(2));
    let error = String::from_utf8_lossy(&missing.stderr);
    assert!(error.contains(&format!("--correlation-id {first}")));
    assert!(error.contains(&format!("--correlation-id {second}")));
    assert!(!state.join("worker.status").exists());
    let args = [
        "--state",
        "needs-decision",
        "--key",
        "choice",
        "--message",
        "choose an option",
        "--correlation-id",
        &first,
        "--message-id",
        "first-answer",
    ];
    let answered = report(&args);
    assert!(
        answered.status.success(),
        "{}",
        String::from_utf8_lossy(&answered.stderr)
    );
    let receipt: serde_json::Value = serde_json::from_slice(&answered.stdout).unwrap();
    assert_eq!(receipt["correlation_id"], first);
    assert_eq!(receipt["completion_proven"], false);
    let mut remaining = vec![second.clone(), third.clone()];
    remaining.sort();
    assert_eq!(
        pending_reply::outstanding(&state, "worker").unwrap(),
        remaining
    );
    let retry = report(&args);
    assert!(
        retry.status.success(),
        "{}",
        String::from_utf8_lossy(&retry.stderr)
    );
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&retry.stdout).unwrap()["replayed"],
        true
    );
    let artifact = home.join("result.md");
    fs::write(&artifact, "verified report").unwrap();
    let done = report(&[
        "--state",
        "done",
        "--message",
        "result ready",
        "--correlation-id",
        &second,
        "--artifact",
        artifact.to_str().unwrap(),
        "--message-id",
        "second-answer",
    ]);
    assert!(
        done.status.success(),
        "{}",
        String::from_utf8_lossy(&done.stderr)
    );
    let receipt: serde_json::Value = serde_json::from_slice(&done.stdout).unwrap();
    assert_eq!(receipt["completion_proven"], true);
    assert_eq!(
        pending_reply::outstanding(&state, "worker").unwrap(),
        vec![third.clone()]
    );
    assert_eq!(receipt["outstanding_requests"], serde_json::json!([third]));
    let mut next = record.clone();
    next.revise_assignment(
        attempt.brief_revision,
        record.role,
        "new scope".into(),
        vec!["new criterion".into()],
        vec![],
        "new request".into(),
    )
    .unwrap();
    write_task(&home, &next);
    let stale = report(&[
        "--state",
        "needs-decision",
        "--key",
        "stale-choice",
        "--message",
        "old question",
        "--correlation-id",
        &second,
        "--message-id",
        "stale-answer",
    ]);
    assert_eq!(stale.status.code(), Some(3));
    let current = multplx_domain::lifecycle::subagent_model::read_meta(
        "worker",
        &fs::read_to_string(state.join("worker.meta")).unwrap(),
    )
    .unwrap();
    assert!(
        !current
            .schedule
            .decisions
            .iter()
            .any(|question| question.id == "stale-choice")
    );
}

#[test]
fn mcp_reports_use_nested_parent_owner_with_structured_question_retry_and_artifact() {
    use std::io::Write;
    use std::process::Stdio;
    let temp = tempfile::tempdir().unwrap();
    let coordinator = temp.path().join("coordinator");
    let worker = temp.path().join("worker");
    fs::create_dir_all(worker.join("state")).unwrap();
    let root_id = format!("root-home:{}", coordinator.display());
    let coordinator_record = TaskRecord::new(
        "coordinator".into(),
        AssignmentRole::SubOrchestrator,
        ArtifactKind::Coordination,
        true,
        root_id.clone(),
        root_id,
        coordinator.to_string_lossy().into_owned(),
    );
    write_task(&coordinator, &coordinator_record);
    let mut record = canonical_task(&coordinator, "worker");
    record.artifact = ArtifactKind::Report;
    record.owner_home = Some(worker.to_string_lossy().into_owned());
    record.parent_id = Some("coordinator".into());
    write_task(&coordinator, &record);
    let attempt = record.attempt.as_ref().unwrap();
    let call = |arguments: serde_json::Value| {
        let mut child = mx(&worker)
            .env("MX_REPORT_STATE_OVERRIDE", coordinator.join("state"))
            .env("MX_TASK_ID", "worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
            .arg("report-mcp")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        writeln!(child.stdin.take().unwrap(), "{}", serde_json::json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"report_status","arguments":arguments}})).unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()
    };
    let question = serde_json::json!({"state":"needs-decision","key":"format-choice","message":"Which output format?","correlation_id":"0123456789abcdef","message_id":"mcp-question"});
    let response = call(question.clone());
    assert_ne!(response["result"]["isError"], true, "{response}");
    assert_eq!(
        response["result"]["structuredContent"]["correlation_id"],
        "0123456789abcdef"
    );
    assert_eq!(
        call(question)["result"]["structuredContent"]["replayed"],
        true
    );
    let answer = run(mx(&coordinator).args([
        "parent-channel",
        "answer",
        "--task",
        "worker",
        "--question",
        "format-choice",
        "--brief-revision",
        "1",
        "--answer-id",
        "format-answer",
        "--answer",
        "Markdown",
    ]));
    assert!(
        answer.status.success(),
        "{}",
        String::from_utf8_lossy(&answer.stderr)
    );
    let resolved = call(
        serde_json::json!({"state":"resolved","key":"format-choice","message":"Using Markdown","correlation_id":"0123456789abcdef","message_id":"mcp-resolved"}),
    );
    assert_eq!(resolved["result"]["structuredContent"]["accepted"], true);
    let artifact = worker.join("result.md");
    fs::write(&artifact, "report result").unwrap();
    let done_args = serde_json::json!({"state":"done","message":"Report ready","artifact":artifact,"correlation_id":"0123456789abcdef","message_id":"mcp-done"});
    assert_eq!(
        call(done_args.clone())["result"]["structuredContent"]["completion_proven"],
        true
    );
    assert_eq!(
        call(
            serde_json::json!({"state":"failed","message":"result needs correction","message_id":"mcp-renewed"})
        )["result"]["structuredContent"]["accepted"],
        true
    );
    let retry = call(done_args);
    assert_eq!(retry["result"]["structuredContent"]["replayed"], true);
    assert_eq!(
        retry["result"]["structuredContent"]["completion_proven"],
        false
    );
    assert_eq!(
        retry["result"]["structuredContent"]["accepted_completion_proven"],
        true
    );
    let current = multplx_domain::lifecycle::subagent_model::read_meta(
        "worker",
        &fs::read_to_string(coordinator.join("state/worker.meta")).unwrap(),
    )
    .unwrap();
    assert_ne!(
        current.schedule.state,
        multplx_domain::lifecycle::subagent_model::WorkState::Completed
    );
    assert!(!worker.join("state/worker.status").exists());
    let unknown =
        call(serde_json::json!({"state":"done","message":"cannot redirect","task_id":"another"}));
    assert_eq!(unknown["error"]["code"], -32602);
    let mut revised = current.clone();
    revised
        .revise_assignment(
            1,
            revised.role,
            "revised scope".into(),
            vec!["criterion".into()],
            vec![],
            "parent change".into(),
        )
        .unwrap();
    write_task(&coordinator, &revised);
    assert_eq!(
        call(
            serde_json::json!({"state":"working","message":"old binding","message_id":"mcp-old-revision"})
        )["result"]["isError"],
        true
    );
    let accepted = call(
        serde_json::json!({"state":"working","message":"read revision two","message_id":"mcp-current-revision","attempt_id":attempt.id,"generation":attempt.generation,"brief_revision":2}),
    );
    assert_eq!(
        accepted["result"]["structuredContent"]["accepted"], true,
        "{accepted}"
    );
    // A per-call override does not silently mutate the MCP process environment.
    assert_eq!(
        call(
            serde_json::json!({"state":"working","message":"still old process","message_id":"mcp-still-old"})
        )["result"]["isError"],
        true
    );
    revised
        .revise_assignment(
            2,
            revised.role,
            "third scope".into(),
            vec!["criterion".into()],
            vec![],
            "second change".into(),
        )
        .unwrap();
    write_task(&coordinator, &revised);
    assert_eq!(
        call(
            serde_json::json!({"state":"working","message":"delayed revision two","message_id":"mcp-delayed","attempt_id":attempt.id,"generation":attempt.generation,"brief_revision":2})
        )["result"]["isError"],
        true
    );
}

#[test]
fn information_answers_settle_requests_without_completing_or_reopening_task() {
    use multplx_domain::lifecycle::pending_reply::{self, ReplyBinding};
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let mut record = canonical_task(&home, "worker");
    record.artifact = ArtifactKind::Report;
    write_task(&home, &record);
    let state = home.join("state");
    let attempt = record.attempt.as_ref().unwrap();
    let create = |id| {
        let corr = pending_reply::create_bound(
            &home,
            &state,
            "worker",
            "information request",
            &ReplyBinding {
                message_id: Some(id),
                parent_task_id: record.parent_id.as_deref(),
                recipient_task_id: Some("worker"),
                recipient_home: Some(&home),
                attempt_id: Some(&attempt.id),
                attempt_generation: Some(attempt.generation),
                brief_revision: Some(attempt.brief_revision),
            },
        )
        .unwrap();
        pending_reply::confirm_delivery(&state, &corr).unwrap();
        corr
    };
    let first = create("info-one");
    let second = create("info-two");
    let report = |args: &[&str]| {
        run(mx(&home)
            .env("MX_TASK_ID", "worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
            .args(["supervision", "mx-report"])
            .args(args))
    };
    let working = report(&[
        "--state",
        "working",
        "--message",
        "received",
        "--correlation-id",
        &first,
    ]);
    assert!(working.status.success());
    assert_eq!(
        pending_reply::outstanding(&state, "worker").unwrap().len(),
        2
    );
    let acknowledge = report(&[
        "--state",
        "working",
        "--message",
        "received",
        "--correlation-id",
        &first,
        "--reply-disposition",
        "acknowledged",
    ]);
    assert!(acknowledge.status.success());
    assert_eq!(
        pending_reply::outstanding(&state, "worker").unwrap().len(),
        2
    );
    let args = [
        "--state",
        "working",
        "--message",
        "PATH applied",
        "--correlation-id",
        &first,
        "--reply-disposition",
        "answered",
        "--message-id",
        "info-answer",
    ];
    let answer = report(&args);
    assert!(
        answer.status.success(),
        "{}",
        String::from_utf8_lossy(&answer.stderr)
    );
    let receipt: serde_json::Value = serde_json::from_slice(&answer.stdout).unwrap();
    assert_eq!(receipt["completion_proven"], false);
    assert_eq!(
        pending_reply::outstanding(&state, "worker").unwrap(),
        vec![second.clone()]
    );
    assert!(report(&args).status.success());
    let changed = report(&[
        "--state",
        "working",
        "--message",
        "PATH applied",
        "--correlation-id",
        &first,
        "--reply-disposition",
        "acknowledged",
        "--message-id",
        "info-answer",
    ]);
    assert_eq!(changed.status.code(), Some(3));
    let wrong = report(&[
        "--state",
        "working",
        "--message",
        "answer",
        "--correlation-id",
        "0123456789abcdef",
        "--reply-disposition",
        "answered",
    ]);
    assert_eq!(wrong.status.code(), Some(3));
    assert!(
        report(&[
            "--state",
            "working",
            "--message",
            "integration verified",
            "--correlation-id",
            &second,
            "--reply-disposition",
            "answered"
        ])
        .status
        .success()
    );
    let artifact = home.join("result.md");
    fs::write(&artifact, "report").unwrap();
    let done = report(&[
        "--state",
        "done",
        "--message",
        "ready",
        "--artifact",
        artifact.to_str().unwrap(),
    ]);
    assert!(
        done.status.success(),
        "{}",
        String::from_utf8_lossy(&done.stderr)
    );
    let receipt: serde_json::Value = serde_json::from_slice(&done.stdout).unwrap();
    assert_eq!(receipt["completion_proven"], true);
    let third = create("after-completion");
    let answer = report(&[
        "--state",
        "working",
        "--message",
        "information answered",
        "--correlation-id",
        &third,
        "--reply-disposition",
        "answered",
    ]);
    assert!(answer.status.success());
    let receipt: serde_json::Value = serde_json::from_slice(&answer.stdout).unwrap();
    assert_eq!(receipt["completion_proven"], true);
    let mut next = record.clone();
    next.revise_assignment(
        attempt.brief_revision,
        record.role,
        "new scope".into(),
        vec!["criterion".into()],
        vec![],
        "reason".into(),
    )
    .unwrap();
    write_task(&home, &next);
    assert_eq!(
        report(&[
            "--state",
            "working",
            "--message",
            "old answer",
            "--correlation-id",
            &third,
            "--reply-disposition",
            "answered"
        ])
        .status
        .code(),
        Some(3)
    );
}

#[test]
fn parent_recovery_outcomes_preserve_provenance_and_never_complete_or_answer() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("home");
    let mut record = canonical_task(&home, "worker");
    let attempt = record.attempt.as_ref().unwrap().clone();
    record
        .schedule
        .decisions
        .push(multplx_domain::lifecycle::subagent_model::HumanDecision {
            id: "choice".into(),
            task_id: "worker".into(),
            brief_revision: 1,
            workflow_revision: None,
            attempt: None,
            question: "choose".into(),
            answer: None,
        });
    record.schedule.state = multplx_domain::lifecycle::subagent_model::WorkState::WaitingHuman;
    record.schedule.waiting_condition = Some("choice".into());
    write_task(&home, &record);
    let artifact = home.join("launch-error.txt");
    fs::write(&artifact, "provider rejected model before execution").unwrap();
    let args = [
        "task-model",
        "outcome",
        "worker",
        "--outcome-id",
        "launch-failed",
        "--attempt-id",
        &attempt.id,
        "--generation",
        "1",
        "--expected-revision",
        "1",
        "--state",
        "failed",
        "--message",
        "launch rejected",
        "--artifact",
        artifact.to_str().unwrap(),
    ];
    let outcome = run(mx(&home).env_remove("MX_TASK_ID").args(args));
    assert!(
        outcome.status.success(),
        "{}",
        String::from_utf8_lossy(&outcome.stderr)
    );
    let receipt: serde_json::Value = serde_json::from_slice(&outcome.stdout).unwrap();
    assert_eq!(receipt["actor"], format!("root-home:{}", home.display()));
    assert_eq!(receipt["completion_proven"], false);
    assert_eq!(receipt["endpoint_stopped"], false);
    let original_status = fs::read(home.join("state/worker.status")).unwrap();
    let retry = run(mx(&home).env_remove("MX_TASK_ID").args(args));
    assert!(retry.status.success());
    assert_eq!(
        fs::read(home.join("state/worker.status")).unwrap(),
        original_status
    );
    let current = multplx_domain::lifecycle::subagent_model::read_meta(
        "worker",
        &fs::read_to_string(home.join("state/worker.meta")).unwrap(),
    )
    .unwrap();
    assert_eq!(current.schedule, record.schedule);
    assert_eq!(current.attempt, record.attempt);
    assert!(current.delivery.history.is_empty());
    let foreign = temp.path().join("foreign");
    fs::create_dir_all(&foreign).unwrap();
    assert!(
        !run(mx(&home)
            .env("MX_HOME", &foreign)
            .env_remove("MX_TASK_ID")
            .args(args))
        .status
        .success()
    );
    assert!(
        !run(mx(&home).env("MX_TASK_ID", "worker").args(args))
            .status
            .success()
    );
    let mut changed = args.to_vec();
    let state_index = changed.iter().position(|arg| *arg == "--state").unwrap() + 1;
    changed[state_index] = "done";
    assert!(
        !run(mx(&home).env_remove("MX_TASK_ID").args(&changed))
            .status
            .success()
    );
    changed[state_index] = "blocked";
    assert!(
        !run(mx(&home).env_remove("MX_TASK_ID").args(&changed))
            .status
            .success()
    );
    record
        .revise_assignment(
            1,
            record.role,
            "new scope".into(),
            vec!["criteria".into()],
            vec![],
            "change".into(),
        )
        .unwrap();
    write_task(&home, &record);
    assert!(
        !run(mx(&home).env_remove("MX_TASK_ID").args(args))
            .status
            .success()
    );
}

#[test]
fn parent_outcome_partial_recovery_and_replay_preserve_later_worker_report() {
    for progress in 0..=3 {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().join("home");
        let mut record = canonical_task(&home, "worker");
        record.artifact = ArtifactKind::Report;
        record.schedule.state = multplx_domain::lifecycle::subagent_model::WorkState::Completed;
        write_task(&home, &record);
        let attempt = record.attempt.as_ref().unwrap();
        let artifact = home.join("failure.txt");
        fs::write(&artifact, "launch failed").unwrap();
        let args = [
            "task-model",
            "outcome",
            "worker",
            "--outcome-id",
            "recovery",
            "--attempt-id",
            &attempt.id,
            "--generation",
            "1",
            "--expected-revision",
            "1",
            "--state",
            "paused",
            "--message",
            "pre-execution pause",
            "--artifact",
            artifact.to_str().unwrap(),
        ];
        let outcome = || run(mx(&home).env_remove("MX_TASK_ID").args(args));
        let first = outcome();
        assert!(
            first.status.success(),
            "{}",
            String::from_utf8_lossy(&first.stderr)
        );
        let state = home.join("state");
        let receipt_path = state.join(".transitions/parent-task-outcome-worker-recovery.json");
        let mut receipt: serde_json::Value =
            serde_json::from_slice(&fs::read(&receipt_path).unwrap()).unwrap();
        // Reconstruct each durable crash boundary using its real frozen intent.
        let writes: Vec<multplx_core::filesystem::TransitionWrite> =
            serde_json::from_value(receipt["writes"].clone()).unwrap();
        for (index, write) in writes.iter().enumerate() {
            if index >= progress {
                match &write.before {
                    Some(bytes) => fs::write(state.join(&write.path), bytes).unwrap(),
                    None => {
                        let _ = fs::remove_file(state.join(&write.path));
                    }
                }
            }
        }
        receipt["committed"] = serde_json::json!(false);
        receipt["progress"] = serde_json::json!(progress);
        fs::write(&receipt_path, serde_json::to_vec(&receipt).unwrap()).unwrap();
        let recovered = outcome();
        assert!(
            recovered.status.success(),
            "progress={progress}: {}",
            String::from_utf8_lossy(&recovered.stderr)
        );
        let recovered_record = multplx_domain::lifecycle::subagent_model::read_meta(
            "worker",
            &fs::read_to_string(state.join("worker.meta")).unwrap(),
        )
        .unwrap();
        assert_eq!(
            recovered_record.schedule.state,
            multplx_domain::lifecycle::subagent_model::WorkState::WaitingExternal
        );
        let report = run(mx(&home)
            .env("MX_TASK_ID", "worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", "1")
            .env("MX_BRIEF_REVISION", "1")
            .args([
                "supervision",
                "mx-report",
                "--state",
                "working",
                "--message",
                "worker resumed",
                "--message-id",
                "resumed",
            ]));
        assert!(
            report.status.success(),
            "{}",
            String::from_utf8_lossy(&report.stderr)
        );
        let new_status = fs::read(state.join("worker.status")).unwrap();
        let new_meta = fs::read(state.join("worker.meta")).unwrap();
        assert!(outcome().status.success());
        assert_eq!(fs::read(state.join("worker.status")).unwrap(), new_status);
        assert_eq!(fs::read(state.join("worker.meta")).unwrap(), new_meta);
    }
}

#[test]
fn nested_parent_outcome_uses_recorded_authority_and_runtime_home() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("root");
    let runtime = temp.path().join("coordinator-runtime");
    fs::create_dir_all(runtime.join("state")).unwrap();
    let mut parent = canonical_task(&root, "coordinator");
    parent.persistent_home = Some(runtime.to_string_lossy().into_owned());
    write_task(&root, &parent);
    let mut child = canonical_task(&runtime, "child");
    child.parent_id = Some("coordinator".into());
    child.root_id = parent.root_id.clone();
    child.parent_home = Some(root.to_string_lossy().into_owned());
    child.parent_state = Some(root.join("state").to_string_lossy().into_owned());
    write_task(&runtime, &child);
    let attempt = child.attempt.as_ref().unwrap();
    let parent_attempt = parent.attempt.as_ref().unwrap();
    let artifact = runtime.join("failure.txt");
    fs::write(&artifact, "child launch failed").unwrap();
    let args = [
        "task-model",
        "outcome",
        "child",
        "--outcome-id",
        "child-failed",
        "--attempt-id",
        &attempt.id,
        "--generation",
        "1",
        "--expected-revision",
        "1",
        "--state",
        "blocked",
        "--message",
        "child launch failure",
        "--artifact",
        artifact.to_str().unwrap(),
    ];
    let call = |revision| {
        run(mx(&runtime)
            .env("MX_TASK_ID", "coordinator")
            .env("MX_ATTEMPT_ID", &parent_attempt.id)
            .env("MX_ATTEMPT_GENERATION", "1")
            .env("MX_BRIEF_REVISION", revision)
            .args(args))
    };
    assert!(!call("2").status.success());
    let valid = call("1");
    assert!(
        valid.status.success(),
        "{}",
        String::from_utf8_lossy(&valid.stderr)
    );
    let receipt: serde_json::Value = serde_json::from_slice(&valid.stdout).unwrap();
    assert_eq!(receipt["actor"], "coordinator");
    assert_eq!(receipt["completion_proven"], false);
    assert!(!root.join("state/child.status").exists());
}

#[test]
fn canonical_progress_burst_is_durable_quiet_and_retry_stable() {
    let temp = tempfile::tempdir().expect("tempdir");
    let home = temp.path().join("home");
    let record = canonical_task(&home, "quiet-worker");
    let attempt = record.attempt.as_ref().expect("attempt");
    let report = |id: &str, state: &str, correlation: Option<&str>| {
        let mut command = mx(&home);
        command
            .env("MX_TASK_ID", "quiet-worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
            .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
            .args([
                "supervision",
                "mx-report",
                "--state",
                state,
                "--message",
                "same summary",
                "--message-id",
                id,
            ]);
        if let Some(correlation) = correlation {
            command.args(["--correlation-id", correlation]);
        }
        let result = run(&mut command);
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    };
    let notifications = || {
        fs::read_to_string(home.join("state/.wake-queue"))
            .unwrap_or_default()
            .lines()
            .count()
    };
    report("start", "working", None);
    assert_eq!(notifications(), 1);
    for index in 0..24 {
        report(&format!("progress-{index}"), "working", None);
    }
    assert_eq!(notifications(), 1);
    assert_eq!(
        fs::read_to_string(home.join("state/quiet-worker.status"))
            .unwrap()
            .lines()
            .count(),
        25
    );
    for index in 0..24 {
        let id = format!("progress-{index}");
        let evidence: serde_json::Value = serde_json::from_slice(
            &fs::read(home.join(format!("state/evidence/quiet-worker-{id}.json"))).unwrap(),
        )
        .unwrap();
        assert_eq!(evidence["accepted"], true);
        assert_eq!(evidence["envelope"]["automatic_wake"], false);
        assert!(
            home.join(format!("state/message-outbox/{id}.json"))
                .is_file()
        );
    }
    report("progress-0", "working", None);
    assert_eq!(notifications(), 1);
    for _ in 0..3 {
        let result = watcher_checkpoint(&home);
        assert!(
            matches!(result.status.code(), Some(0 | 124)),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert_eq!(
            notifications(),
            1,
            "status scan/restart reintroduced routine progress"
        );
    }
    report("answer", "working", Some("requested-answer"));
    assert_eq!(notifications(), 2);
    report("complete", "done", None);
    assert_eq!(notifications(), 3);
    report("complete", "done", None);
    assert_eq!(notifications(), 3);
    for _ in 0..2 {
        let relay = run(mx(&home).args(["parent-channel", "relay", "--limit", "64"]));
        assert!(
            relay.status.success(),
            "{}",
            String::from_utf8_lossy(&relay.stderr)
        );
    }
    assert_eq!(
        notifications(),
        3,
        "nested/root relay duplicated canonical notifications"
    );
    for _ in 0..3 {
        let source_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let result = run(mx(&home)
            .env("MX_RUST_SOURCE_ROOT", source_root)
            .env("MX_RUST_BIN", env!("CARGO_BIN_EXE_mx"))
            .env("MX_POLL", "0.05")
            .env("MX_SIGNAL_GRACE", "0")
            .env("MX_HEARTBEAT", "0")
            .env("MX_HEARTBEAT_MAX", "0")
            .args(["supervision", "mx-watch-checkpoint.sh", "--seconds", "1"]));
        assert!(
            matches!(result.status.code(), Some(0 | 124)),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert_eq!(
            notifications(),
            3,
            "heartbeat regenerated a canonical terminal notification"
        );
    }
}
