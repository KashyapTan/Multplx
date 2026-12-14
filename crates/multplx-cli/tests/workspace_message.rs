//! Verify workspace routes against isolated foreground providers and backend responses.

use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

use multplx_core::process::SystemProcessProbe;
use multplx_domain::lifecycle::spawn::task_temp_path_for_record;
use multplx_domain::lifecycle::subagent_model::{
    ArtifactKind, AssignmentRole, TaskRecord, WorkState, read_meta, write_meta,
};
use serde_json::{Value, json};

struct Fixture {
    _temp: tempfile::TempDir,
    root: PathBuf,
    state: PathBuf,
    nested: PathBuf,
    socket: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(temp.path()).unwrap();
        let state = root.join("state");
        let nested = root.join("nested");
        let socket = root.join("server.sock");
        fs::create_dir_all(nested.join("state")).unwrap();
        fs::create_dir(&state).unwrap();
        let provider = root.join("codex");
        fs::write(
            &provider,
            r#"#!/usr/bin/env python3
import os, pathlib, select, sys, textwrap, tty
tty.setraw(0)
os.write(1, b'\x1b[?2004h')
path = pathlib.Path(sys.argv[1])
mode_file = path.with_suffix('.mode')
draft = b''
previous = None
def render(mode, width):
    rule = '─' * (width - 1)
    if mode == 'modal':
        rows = ['Run this command?', '› 1. Approve', '  2. Cancel', 'Enter to confirm · Esc to cancel']
        y, x = 2, 2
    else:
        text = draft.decode('utf-8', 'replace')
        if mode == 'draft': text = 'Unsent human draft'
        if mode == 'collapse' and text: text = '[Pasted text #1]'
        contents = textwrap.wrap(text, max(1, width - 6)) or ['']
        rows = [rule, '› ' + contents[0], *contents[1:], rule, '← for agents · ? for shortcuts']
        y, x = len(contents) + 1, (2 if len(contents) == 1 else 0) + len(contents[-1])
    display = '\x1b[2J\x1b[H' + '\r\n'.join(rows) + f'\x1b[{y};{x+1}H'
    os.write(1, display.encode())
with path.open('wb', buffering=0) as output:
    while True:
        mode = mode_file.read_text() if mode_file.exists() else ''
        width = os.get_terminal_size(1).columns
        current = (mode, width, draft)
        if current != previous:
            render(mode, width)
            previous = current
        if not select.select([0], [], [], .04)[0]: continue
        data = os.read(0, 8192)
        if not data: break
        output.write(data)
        if b'\r' in data or b'\x15' in data:
            draft = b''
        else:
            draft += data.replace(b'\x1b[200~', b'').replace(b'\x1b[201~', b'')
"#,
        )
        .unwrap();
        fs::set_permissions(provider, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(state.join("workspace-connection.json"), json!({
            "schema":"mx-workspace-connection.v1", "backend":"tmux", "home":root, "tmux_socket":socket
        }).to_string()).unwrap();
        Self {
            _temp: temp,
            root,
            state,
            nested,
            socket,
        }
    }

    fn tmux(&self) -> Command {
        let mut command = Command::new("tmux");
        command
            .arg("-S")
            .arg(&self.socket)
            .args(["-f", "/dev/null"])
            .env_remove("TMUX");
        command
    }

    fn start(&self, session: &str, window: &str, new_session: bool) -> (u32, PathBuf) {
        let output = self.root.join(format!("{session}-{window}.log"));
        let mut command = self.tmux();
        command.current_dir(&self.root);
        if new_session {
            command.args(["new-session", "-d", "-s", session]);
        } else {
            command.args(["new-window", "-d", "-t", session]);
        }
        let result = command
            .args(["-n", window, "./codex"])
            .arg(&output)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let deadline = Instant::now() + Duration::from_secs(3);
        while !output.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(output.exists(), "the isolated provider never became ready");
        let result = self
            .tmux()
            .args([
                "display-message",
                "-p",
                "-t",
                &format!("{session}:{window}"),
                "#{pane_pid}",
            ])
            .output()
            .unwrap();
        (
            String::from_utf8_lossy(&result.stdout)
                .trim()
                .parse()
                .unwrap(),
            output,
        )
    }

    fn task(
        &self,
        home: &Path,
        id: &str,
        backend_endpoint: (&str, &str),
        pid: u32,
        coordinator: bool,
    ) -> Value {
        let (backend, endpoint) = backend_endpoint;
        let root_id = format!("root-home:{}", self.root.display());
        let state = home.join("state");
        let parent_id = if home == self.root {
            root_id.clone()
        } else {
            "coordinator".into()
        };
        let mut task = TaskRecord::new(
            id.into(),
            if coordinator {
                AssignmentRole::SubOrchestrator
            } else {
                AssignmentRole::Researcher
            },
            if coordinator {
                ArtifactKind::Coordination
            } else {
                ArtifactKind::Report
            },
            coordinator,
            parent_id,
            root_id,
            home.to_str().unwrap().into(),
        );
        task.parent_home = Some(self.root.to_str().unwrap().into());
        task.parent_state = Some(self.state.to_str().unwrap().into());
        if coordinator {
            task.persistent_home = self.nested.to_str().map(str::to_owned);
        }
        task.runtime.provider = backend.into();
        task.runtime.endpoint = Some(endpoint.into());
        task.schedule.state = WorkState::Running;
        let directory = self.root.join(
            task_temp_path_for_record(&task)
                .unwrap()
                .file_name()
                .unwrap(),
        );
        fs::create_dir(&directory).unwrap();
        let launch =
            json!({"task":id,"attempt":task.attempt,"brief_revision":1,"endpoint":endpoint})
                .to_string();
        let process = SystemProcessProbe::default().launch_identity(pid).unwrap();
        fs::write(
            directory.join("launch-started"),
            format!("{launch}\n{pid}\n"),
        )
        .unwrap();
        fs::write(
            directory.join("launch-process.json"),
            json!({"launch":launch,"process":process}).to_string(),
        )
        .unwrap();
        let raw = format!(
            "window={endpoint}\nbackend={backend}\nharness=codex\ntasktmp={}\n",
            directory.display()
        );
        fs::write(
            state.join(format!("{id}.meta")),
            write_meta(&raw, &task).unwrap(),
        )
        .unwrap();
        json!({"task":id, "owner_home":home, "owner_state":state, "attempt":task.attempt.as_ref().unwrap().id,
            "generation":1,"revision":1,"backend":backend,"endpoint":endpoint})
    }

    fn decision_command(&self, route: &Value) -> Command {
        let wrapper = self.root.join("isolated-tmux");
        if !wrapper.exists() {
            fs::write(
                &wrapper,
                r#"#!/bin/sh
if [ "$1" = -S ]; then exec tmux "$@"; fi
exec tmux -S "$ANSWER_TMUX_SOCKET" "$@"
"#,
            )
            .unwrap();
            fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let mut command = Command::new(env!("CARGO_BIN_EXE_mx"));
        command
            .env("MX_ROOT_OVERRIDE", &self.root)
            .env("MX_HOME", route["owner_home"].as_str().unwrap())
            .env("MX_STATE_OVERRIDE", route["owner_state"].as_str().unwrap())
            .env(
                "MX_REPORT_STATE_OVERRIDE",
                route["owner_state"].as_str().unwrap(),
            )
            .env("MX_NUDGE", "0")
            .env("MX_TMUX_BIN", wrapper)
            .env("ANSWER_TMUX_SOCKET", &self.socket)
            .env("MX_REAL_CODEX", self.root.join("codex"))
            .env_remove("MX_SHIM_DIR")
            .env_remove("TMUX");
        command
    }

    fn decision_report(&self, route: &Value, args: &[&str]) -> Output {
        self.decision_command(route)
            .env("MX_TASK_ID", route["task"].as_str().unwrap())
            .env("MX_ATTEMPT_ID", route["attempt"].as_str().unwrap())
            .env("MX_ATTEMPT_GENERATION", route["generation"].to_string())
            .env("MX_BRIEF_REVISION", route["revision"].to_string())
            .args([
                "supervision",
                "mx-report",
                "--id",
                route["task"].as_str().unwrap(),
            ])
            .args(args)
            .output()
            .unwrap()
    }

    fn record_decision(&self, route: &Value, key: &str, answer: &str) -> Value {
        receipt(self.decision_report(
            route,
            &[
                "--state",
                "needs-decision",
                "--key",
                key,
                "--message",
                "Which format?",
                "--message-id",
                &format!("question-{key}"),
            ],
        ));
        receipt(
            self.decision_command(route)
                .args([
                    "parent-channel",
                    "answer",
                    "--task",
                    route["task"].as_str().unwrap(),
                    "--question",
                    key,
                    "--brief-revision",
                    &route["revision"].to_string(),
                    "--answer-id",
                    key,
                    "--answer",
                    answer,
                ])
                .output()
                .unwrap(),
        )
    }

    fn decision_view(&self, route: &Value, key: &str) -> Value {
        let task = receipt(
            self.decision_command(route)
                .args([
                    "task-model",
                    "inspect",
                    route["task"].as_str().unwrap(),
                    "--compact",
                ])
                .output()
                .unwrap(),
        );
        task["human_answer_deliveries"]
            .as_array()
            .unwrap()
            .iter()
            .find(|delivery| delivery["question_id"] == key)
            .unwrap()
            .clone()
    }

    fn send(&self, route: &Value, text: &str) -> Output {
        self.request("--workspace-task", json!({"route":route,"text":text}))
    }

    fn console(&self, route: &Value, harness: &str) -> Output {
        self.request(
            "--workspace-console",
            json!({"route":route,"harness":harness}),
        )
    }

    fn request(&self, command: &str, payload: Value) -> Output {
        let mut child = self.command(command);
        child
            .env_remove("MX_HERDR_BIN")
            .env_remove("MX_BACKEND_CMUX_BIN");
        request_output(child, payload)
    }

    fn command(&self, command: &str) -> Command {
        let mut child = Command::new(env!("CARGO_BIN_EXE_mx"));
        child
            .args(["send", command])
            .arg(&self.root)
            .env_remove("DEEP_REVIEW_GATE")
            .env_remove("MX_TASK_ID")
            .env_remove("MX_TMUX_BIN")
            .env_remove("TMUX")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        child
    }
}

fn request_output(mut command: Command, payload: Value) -> Output {
    let mut child = command.spawn().unwrap();
    let written = child
        .stdin
        .take()
        .unwrap()
        .write_all(payload.to_string().as_bytes());
    let outcome = child.wait_with_output().unwrap();
    if let Err(error) = written {
        assert_eq!(error.kind(), std::io::ErrorKind::BrokenPipe);
        assert!(!outcome.status.success());
    }
    outcome
}

fn terminal_tools_available() -> bool {
    ["tmux", "python3"]
        .iter()
        .all(|program| Command::new(program).arg("-V").output().is_ok())
}

struct BackendFixture {
    executable: PathBuf,
    calls: PathBuf,
    responses: PathBuf,
}

impl BackendFixture {
    fn new(root: &Path) -> Self {
        let backend = Self {
            executable: root.join("fixture-backend"),
            calls: root.join("backend-calls.jsonl"),
            responses: root.join("backend-responses.json"),
        };
        fs::write(
            &backend.executable,
            r#"#!/usr/bin/env python3
import json, pathlib, sys, textwrap
root = pathlib.Path(__file__).parent
trace = root / 'backend-calls.jsonl'
index = len(trace.read_text().splitlines())
with trace.open('a') as file:
    file.write(json.dumps(sys.argv[1:]) + '\n')
responses = json.loads((root / 'backend-responses.json').read_text())
assert index < len(responses), 'unexpected backend call'
response = responses[index]
if response == 'render answer':
    calls = [json.loads(line) for line in trace.read_text().splitlines()]
    sent = next(call for call in reversed(calls) if 'send-text' in call)
    message = sent[sent.index('send-text') + 2]
    limit = 80
    body = textwrap.wrap(message, limit - 4)
    print('\n'.join(['─'*limit, '› '+body[0], *body[1:], '─'*limit, '? for shortcuts']))
elif isinstance(response, str):
    print(response)
else:
    print(json.dumps(response))
"#,
        )
        .unwrap();
        fs::set_permissions(&backend.executable, fs::Permissions::from_mode(0o700)).unwrap();
        backend
    }

    fn console(
        &self,
        workspace: &Fixture,
        route: &Value,
        focus_owner: Option<&Value>,
        responses: &[Value],
    ) -> (Output, Vec<Value>) {
        fs::write(&self.calls, "").unwrap();
        fs::write(&self.responses, serde_json::to_vec(responses).unwrap()).unwrap();
        let mut command = workspace.command("--workspace-console");
        command
            .env("MX_HERDR_BIN", &self.executable)
            .env("MX_BACKEND_CMUX_BIN", &self.executable);
        let outcome = request_output(
            command,
            json!({"route":route,"harness":"codex","focus_owner":focus_owner}),
        );
        let calls = fs::read_to_string(&self.calls)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        (outcome, calls)
    }
}

fn receipt(output: Output) -> Value {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn refusal(output: Output, reason: &str) {
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success(), "unexpected success: {output:?}");
    assert!(stderr.contains(reason), "expected {reason:?} in {stderr:?}");
    assert!(
        output.stdout.is_empty(),
        "failure returned a routing receipt"
    );
}

#[test]
fn workspace_console_binds_herdr_terminal_to_the_exact_pane_and_foreground_process() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (pid, input) = workspace.start("workspace-herdr", "worker", true);
    let (decoy, decoy_input) = workspace.start("workspace-herdr", "decoy", false);
    let backend = BackendFixture::new(&workspace.root);
    let route = workspace.task(
        &workspace.root,
        "worker",
        ("herdr", "isolated-session:w2:p3"),
        pid,
        false,
    );
    let process =
        |pane, shell_pid| json!({"result":{"process_info":{"pane_id":pane,"shell_pid":shell_pid}}});
    let pane = |pane, terminal| json!({"result":{"pane":{"pane_id":pane,"terminal_id":terminal}}});
    let process_query = json!([
        "pane",
        "process-info",
        "--pane",
        "w2:p3",
        "--session",
        "isolated-session"
    ]);
    let pane_query = json!(["pane", "get", "w2:p3", "--session", "isolated-session"]);
    let (outcome, calls) = backend.console(
        &workspace,
        &route,
        None,
        &[process("w2:p3", pid), pane("w2:p3", "term_aabbcc")],
    );
    let binding = receipt(outcome);
    assert_eq!(binding["owner"]["pid"], pid);
    assert_eq!(
        binding["binding"],
        json!({"session":"isolated-session","pane":"w2:p3","terminal":"term_aabbcc"})
    );
    assert_eq!(calls, [process_query.clone(), pane_query.clone()]);

    let (outcome, calls) = backend.console(&workspace, &route, Some(&binding["owner"]), &[]);
    refusal(
        outcome,
        "focus is only available for external terminal surfaces",
    );
    assert!(calls.is_empty(), "Herdr focus request touched the backend");

    for (response, reason) in [
        (process("w0:p1", pid), "process-info names a different pane"),
        (
            process("w2:p3", decoy),
            "no longer contains the launched agent process",
        ),
        (process("w2:p3", 1), "pane shell process is unavailable"),
    ] {
        let (outcome, calls) = backend.console(&workspace, &route, None, &[response]);
        refusal(outcome, reason);
        assert_eq!(calls.as_slice(), std::slice::from_ref(&process_query));
    }
    for (response, reason) in [
        (
            pane("w0:p1", "term_aabbcc"),
            "Herdr returned a different pane",
        ),
        (
            pane("w2:p3", "not-a-terminal"),
            "does not expose an exact direct-attach terminal",
        ),
    ] {
        let (outcome, calls) =
            backend.console(&workspace, &route, None, &[process("w2:p3", pid), response]);
        refusal(outcome, reason);
        assert_eq!(calls, [process_query.clone(), pane_query.clone()]);
    }
    let malformed = workspace.task(
        &workspace.root,
        "malformed",
        ("herdr", "unqualified"),
        pid,
        false,
    );
    let (outcome, calls) = backend.console(&workspace, &malformed, None, &[]);
    refusal(outcome, "selected Herdr endpoint is malformed");
    assert!(calls.is_empty(), "malformed endpoint touched the backend");
    assert!(fs::read(input).unwrap().is_empty());
    assert!(fs::read(decoy_input).unwrap().is_empty());
}

#[test]
fn workspace_console_focuses_only_the_verified_cmux_surface_for_the_same_process_lifetime() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (pid, input) = workspace.start("workspace-cmux", "worker", true);
    let backend = BackendFixture::new(&workspace.root);
    let route = workspace.task(
        &workspace.root,
        "worker",
        ("cmux", "window-id:surface-id"),
        pid,
        false,
    );
    let inventory = json!({"panes":[{"surface_ids":["surface-id", "decoy-id"]}]});
    let missing = json!({"panes":[{"surface_ids":["decoy-id"]}]});
    let list = json!([
        "list-panes",
        "--workspace",
        "window-id",
        "--json",
        "--id-format",
        "uuids"
    ]);
    let select = json!(["select-workspace", "--workspace", "window-id"]);
    let focus = json!([
        "focus-panel",
        "--workspace",
        "window-id",
        "--panel",
        "surface-id"
    ]);
    let (outcome, calls) =
        backend.console(&workspace, &route, None, std::slice::from_ref(&inventory));
    let verified = receipt(outcome);
    assert_eq!(
        verified["binding"],
        json!({"surface":"window-id:surface-id"})
    );
    assert_eq!(verified["owner"]["pid"], pid);
    assert_eq!(
        calls.as_slice(),
        std::slice::from_ref(&list),
        "checking a surface changed workspace focus"
    );

    let mut stale = verified["owner"].clone();
    stale["marker"] = json!("different pid lifetime");
    let (outcome, calls) = backend.console(&workspace, &route, Some(&stale), &[]);
    refusal(outcome, "selected agent's terminal owner changed");
    assert!(calls.is_empty(), "stale focus request touched cmux");

    let (outcome, calls) = backend.console(
        &workspace,
        &route,
        Some(&verified["owner"]),
        &[inventory.clone(), json!({}), inventory.clone(), json!({})],
    );
    assert_eq!(receipt(outcome), verified);
    assert_eq!(calls, [list.clone(), select.clone(), list.clone(), focus]);

    let (outcome, calls) = backend.console(
        &workspace,
        &route,
        Some(&verified["owner"]),
        std::slice::from_ref(&missing),
    );
    refusal(outcome, "cmux target is absent");
    assert_eq!(calls.as_slice(), std::slice::from_ref(&list));
    let (outcome, calls) = backend.console(
        &workspace,
        &route,
        Some(&verified["owner"]),
        &[inventory, json!({}), missing],
    );
    refusal(outcome, "cmux target changed before focus");
    assert_eq!(
        calls,
        [list.clone(), select, list],
        "a stale surface retargeted focus"
    );
    assert!(fs::read(input).unwrap().is_empty());
}

#[test]
fn workspace_console_refuses_ambiguous_records_and_changed_launch_receipts() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (pid, input) = workspace.start("workspace-refusal", "worker", true);
    let route = workspace.task(
        &workspace.root,
        "worker",
        ("tmux", "workspace-refusal:worker"),
        pid,
        false,
    );
    let meta = workspace.state.join("worker.meta");
    let original = fs::read_to_string(&meta).unwrap();
    let launch_dir = original
        .lines()
        .find_map(|line| line.strip_prefix("tasktmp="))
        .map(PathBuf::from)
        .unwrap();
    for (metadata, reason) in [
        (
            format!("{original}harness=codex\n"),
            "duplicate task metadata field: harness",
        ),
        (
            original.replace("harness=codex\n", ""),
            "task has no unambiguous supported provider",
        ),
        (
            original.replace(
                "window=workspace-refusal:worker\n",
                "window=workspace-refusal:decoy\n",
            ),
            "legacy and canonical endpoint conflict",
        ),
    ] {
        fs::write(&meta, metadata).unwrap();
        refusal(workspace.console(&route, "codex"), reason);
    }
    fs::write(&meta, original).unwrap();

    let launch_started = launch_dir.join("launch-started");
    let original = fs::read_to_string(&launch_started).unwrap();
    for (record, reason) in [
        (
            format!("{original}extra\n"),
            "task launch receipt is ambiguous",
        ),
        (
            original.replace("workspace-refusal:worker", "workspace-refusal:decoy"),
            "launcher receipt belongs to a different task attempt, brief or endpoint",
        ),
        (
            original.replace(&format!("\n{pid}\n"), "\n1\n"),
            "task launcher PID missing",
        ),
    ] {
        fs::write(&launch_started, record).unwrap();
        refusal(workspace.console(&route, "codex"), reason);
    }
    fs::write(&launch_started, original).unwrap();

    let launch_process = launch_dir.join("launch-process.json");
    let mut owner: Value = serde_json::from_slice(&fs::read(&launch_process).unwrap()).unwrap();
    owner["process"]["marker"] = json!("stale process lifetime");
    fs::write(launch_process, owner.to_string()).unwrap();
    refusal(
        workspace.console(&route, "codex"),
        "selected agent process was replaced or has exited",
    );
    assert!(fs::read(input).unwrap().is_empty());
}

#[test]
fn workspace_requests_refuse_gate_and_malformed_input_before_touching_task_state() {
    let workspace = Fixture::new();
    let mut gate = workspace.command("--workspace-console");
    gate.env("DEEP_REVIEW_GATE", "1");
    refusal(
        request_output(gate, json!({})),
        "deep-review agent must not drive Multplx lifecycle",
    );
    refusal(
        workspace.request(
            "--workspace-console",
            json!({"route":null,"harness":"codex"}),
        ),
        "invalid type",
    );
    let route = json!({
        "task":"worker","owner_home":workspace.root,"owner_state":workspace.state,
        "attempt":"attempt-worker","generation":1,"revision":1,
        "backend":"tmux","endpoint":"workspace:worker"
    });
    for text in ["", "   ", "\u{1b}[A"] {
        refusal(
            workspace.send(&route, text),
            "unsupported control characters",
        );
    }
    let mut outside = route.clone();
    outside["owner_state"] = json!("state");
    refusal(
        workspace.console(&outside, "codex"),
        "missing a canonical home or state directory",
    );
    assert_eq!(
        fs::read_dir(&workspace.state).unwrap().count(),
        1,
        "a refused request touched task state"
    );
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.tmux().arg("kill-server").output();
    }
}

#[test]
fn workspace_chat_targets_exact_managed_pane_and_rejects_reused_task_ids() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let f = Fixture::new();
    let (top_pid, top_log) = f.start("workspace-chat-top", "mx-worker", true);
    let (coord_pid, coord_log) = f.start("workspace-chat-top", "mx-coordinator", false);
    let (nested_pid, nested_log) = f.start("workspace-chat-nested", "mx-worker", true);
    let top = f.task(
        &f.root,
        "worker",
        ("tmux", "workspace-chat-top:mx-worker"),
        top_pid,
        false,
    );
    let coordinator = f.task(
        &f.root,
        "coordinator",
        ("tmux", "workspace-chat-top:mx-coordinator"),
        coord_pid,
        true,
    );
    let nested = f.task(
        &f.nested,
        "worker",
        ("tmux", "workspace-chat-nested:mx-worker"),
        nested_pid,
        false,
    );

    for key in [
        "attempt",
        "generation",
        "revision",
        "endpoint",
        "owner_state",
    ] {
        let mut stale = nested.clone();
        stale[key] = if key == "generation" || key == "revision" {
            json!(2)
        } else {
            top[key].clone()
        };
        let result = f.send(&stale, "do not deliver");
        assert!(
            !result.status.success(),
            "stale {key} retargeted the message"
        );
        let result = f.console(&stale, "codex");
        assert!(!result.status.success(), "stale {key} opened a terminal");
    }
    for log in [&top_log, &coord_log, &nested_log] {
        assert!(fs::read(log).unwrap().is_empty());
    }
    for (route, pid) in [
        (&nested, nested_pid),
        (&coordinator, coord_pid),
        (&top, top_pid),
    ] {
        assert!(
            !f.console(route, "claude").status.success(),
            "provider mismatch opened a terminal"
        );
        let result = f.console(route, "codex");
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let receipt: Value = serde_json::from_slice(&result.stdout).unwrap();
        assert_eq!(receipt["schema"], "mx-workspace-console.v1");
        assert_eq!(receipt["task"], route["task"]);
        assert_eq!(receipt["owner"]["pid"], pid);
        assert_eq!(receipt["binding"]["socket"], f.socket.to_str().unwrap());
        let pane = f
            .tmux()
            .args([
                "display-message",
                "-p",
                "-t",
                route["endpoint"].as_str().unwrap(),
                "#{pane_id}",
            ])
            .output()
            .unwrap();
        assert_eq!(
            receipt["binding"]["pane"],
            String::from_utf8_lossy(&pane.stdout).trim()
        );
    }
    // The workers have the same task ID but different owners. Interleave two
    // turns and check every pane, including those already verified on turn one.
    let recipients = [
        ("nested worker", &nested, &nested_log),
        ("coordinator", &coordinator, &coord_log),
        ("top worker", &top, &top_log),
    ];
    let mut expected = recipients.map(|_| String::new());
    for turn in 1..=2 {
        for (index, (name, route, _)) in recipients.iter().enumerate() {
            let draft =
                format!("{name} turn {turn}\nAn attachment location with spaces and 'quotes'.");
            let result = receipt(f.send(route, &draft));
            assert_eq!(result["schema"], "mx-workspace-send.v1");
            assert_eq!(result["task"], route["task"]);
            assert_eq!(result["attempt"], route["attempt"]);
            expected[index].push_str(&format!("\x1b[200~{draft}\x1b[201~\r"));
            for ((pane, _, log), text) in recipients.iter().zip(&expected) {
                assert_eq!(
                    fs::read(log).unwrap(),
                    text.as_bytes(),
                    "unexpected bytes in {pane} after sending to {name} on turn {turn}"
                );
            }
        }
    }
}

#[test]
fn accepted_answer_targets_the_bound_tmux_worker_even_when_a_split_is_selected() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (worker, worker_input) = workspace.start("answer-tmux", "worker", true);
    let endpoint = "answer-tmux:worker";
    let old_pane = workspace
        .tmux()
        .args(["display-message", "-p", "-t", endpoint, "#{pane_id}"])
        .output()
        .unwrap();
    let old_pane = std::str::from_utf8(&old_pane.stdout).unwrap().trim();
    let split_input = workspace.root.join("split.log");
    let split = workspace
        .tmux()
        .current_dir(&workspace.root)
        .args(["split-window", "-t", endpoint, "./codex"])
        .arg(&split_input)
        .output()
        .unwrap();
    assert!(
        split.status.success(),
        "{}",
        String::from_utf8_lossy(&split.stderr)
    );
    let deadline = Instant::now() + Duration::from_secs(3);
    while !split_input.exists() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    let selected = workspace
        .tmux()
        .args(["display-message", "-p", "-t", endpoint, "#{pane_pid}"])
        .output()
        .unwrap();
    assert_ne!(
        std::str::from_utf8(&selected.stdout).unwrap().trim(),
        worker.to_string()
    );
    let route = workspace.task(&workspace.root, "worker", ("tmux", endpoint), worker, false);

    let accepted = workspace.record_decision(&route, "format", "JSON");
    let token = accepted["delivery"]["correlation_id"].as_str().unwrap();
    receipt(
        workspace
            .decision_command(&route)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap(),
    );
    let wire = fs::read_to_string(&worker_input).unwrap();
    assert!(
        wire.starts_with(&format!("\u{1b}[200~[mx-from-parent]\u{2063}corr={token} ")),
        "{wire}"
    );
    assert_eq!(wire.matches("Accepted human decision").count(), 1);
    assert!(wire.ends_with("JSON\u{1b}[201~\r"), "{wire:?}");
    assert!(fs::read(&split_input).unwrap().is_empty());
    receipt(workspace.decision_report(
        &route,
        &[
            "--state",
            "working",
            "--correlation-id",
            token,
            "--reply-disposition",
            "acknowledged",
            "--message",
            "Decision received",
            "--message-id",
            "answer-receipt",
        ],
    ));
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "acknowledged"
    );

    let meta = workspace.state.join("worker.meta");
    let raw = fs::read_to_string(&meta).unwrap();
    let mut worker_task = read_meta("worker", &raw).unwrap();
    worker_task
        .revise_assignment(
            1,
            AssignmentRole::Researcher,
            "Revise output".into(),
            vec![],
            vec![],
            "fixture revision".into(),
        )
        .unwrap();
    fs::write(meta, write_meta(&raw, &worker_task).unwrap()).unwrap();
    let mut revised = route.clone();
    revised["revision"] = json!(2);
    let accepted = workspace.record_decision(&revised, "revised-format", "YAML");
    let revised_token = accepted["delivery"]["correlation_id"].as_str().unwrap();
    receipt(
        workspace
            .decision_command(&revised)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap(),
    );
    assert!(
        fs::read_to_string(&worker_input)
            .unwrap()
            .ends_with("YAML\u{1b}[201~\r")
    );
    receipt(workspace.decision_report(
        &revised,
        &[
            "--state",
            "working",
            "--correlation-id",
            revised_token,
            "--reply-disposition",
            "acknowledged",
            "--message",
            "Revised decision received",
            "--message-id",
            "revised-answer-receipt",
        ],
    ));
    assert_eq!(
        workspace.decision_view(&revised, "revised-format")["state"],
        "acknowledged"
    );

    workspace.record_decision(&revised, "second-format", "TOML");
    assert!(
        workspace
            .tmux()
            .args(["kill-pane", "-t", old_pane])
            .status()
            .unwrap()
            .success()
    );
    receipt(
        workspace
            .decision_command(&route)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap(),
    );
    assert_eq!(
        workspace.decision_view(&revised, "second-format")["state"],
        "pending"
    );
    assert!(fs::read(split_input).unwrap().is_empty());
}

#[test]
fn accepted_answer_rechecks_the_herdr_worker_before_enter_and_preserves_uncertainty() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (worker, _) = workspace.start("answer-herdr", "worker", true);
    let (other, other_input) = workspace.start("answer-herdr", "decoy", false);
    let route = workspace.task(
        &workspace.root,
        "worker",
        ("herdr", "session:w1:p1"),
        worker,
        false,
    );
    let backend = BackendFixture::new(&workspace.root);
    let process = |pid| json!({"result":{"process_info":{"pane_id":"w1:p1","shell_pid":pid}}});
    let native = |status| json!({"result":{"agent":{"agent_status":status}}});
    let empty = || {
        let rule = "─".repeat(80);
        json!(format!("{rule}\n›\n{rule}\n? for shortcuts"))
    };
    let run = |args: &[&str]| {
        workspace
            .decision_command(&route)
            .env("MX_HERDR_BIN", &backend.executable)
            .arg("parent-channel")
            .args(args)
            .output()
            .unwrap()
    };
    let setup = |responses: &[Value]| {
        fs::write(&backend.calls, "").unwrap();
        fs::write(&backend.responses, serde_json::to_vec(responses).unwrap()).unwrap();
    };
    let calls = || fs::read_to_string(&backend.calls).unwrap();
    let accepted = workspace.record_decision(&route, "format", "JSON");
    let correlation = accepted["delivery"]["correlation_id"].as_str().unwrap();

    // An endpoint for the wrong pane process has no authority even to paste.
    setup(&[process(other)]);
    receipt(run(&["relay"]));
    assert!(!calls().contains("send-text"));
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "pending"
    );

    // The pane was verified for paste, then replacement invalidated Enter.
    setup(&[
        process(worker),
        native("idle"),
        empty(),
        process(worker),
        native("idle"),
        empty(),
        json!({}),
        native("idle"),
        process(other),
    ]);
    refusal(
        run(&["relay"]),
        "Herdr pane could not be verified for input",
    );
    assert_eq!(calls().matches("send-text").count(), 1);
    assert!(!calls().contains("send-keys"));
    let pending = workspace.decision_view(&route, "format");
    assert_eq!(pending["state"], "uncertain");
    let token = pending["submission_token"].as_str().unwrap();
    setup(&[]);
    receipt(run(&["relay"]));
    assert!(calls().is_empty());

    // The fixture observed no Enter and no staged input remains before retry.
    refusal(
        run(&[
            "recover-answer",
            "worker",
            "format",
            "--retry-unsent",
            "wrong",
        ]),
        "no longer uncertain",
    );
    receipt(run(&[
        "recover-answer",
        "worker",
        "format",
        "--retry-unsent",
        token,
    ]));
    setup(&[
        process(worker),
        native("idle"),
        empty(),
        process(worker),
        native("idle"),
        empty(),
        json!({}),
        native("idle"),
        process(worker),
        native("idle"),
        json!("render answer"),
        json!({}),
        native("working"),
    ]);
    let outcome = run(&["relay"]);
    assert!(
        outcome.status.success(),
        "{}\n{}",
        String::from_utf8_lossy(&outcome.stderr),
        calls()
    );
    assert_eq!(calls().matches("send-keys").count(), 1);
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "submitted"
    );
    receipt(workspace.decision_report(
        &route,
        &[
            "--state",
            "working",
            "--correlation-id",
            correlation,
            "--reply-disposition",
            "acknowledged",
            "--message",
            "Decision received",
            "--message-id",
            "herdr-answer-receipt",
        ],
    ));
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "acknowledged"
    );
    assert!(fs::read(other_input).unwrap().is_empty());
}

#[test]
fn accepted_answer_never_sends_enter_to_a_tmux_respawn_after_paste() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (worker, _) = workspace.start("answer-replaced", "worker", true);
    let endpoint = "answer-replaced:worker";
    let route = workspace.task(&workspace.root, "worker", ("tmux", endpoint), worker, false);
    workspace.record_decision(&route, "format", "JSON");
    let replacement = workspace.root.join("replacement.log");
    let wrapper = workspace.root.join("replace-after-paste");
    fs::write(
        &wrapper,
        r#"#!/bin/sh
if [ "$1" = -S ]; then shift 2; fi
if [ "$1" = paste-buffer ]; then
    tmux -S "$ANSWER_TMUX_SOCKET" "$@" || exit $?
    exec tmux -S "$ANSWER_TMUX_SOCKET" respawn-pane -k -t "$6" "$MX_REAL_CODEX" "$REPLACEMENT_LOG"
fi
exec tmux -S "$ANSWER_TMUX_SOCKET" "$@"
"#,
    )
    .unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
    refusal(
        workspace
            .decision_command(&route)
            .env("MX_TMUX_BIN", wrapper)
            .env("REPLACEMENT_LOG", &replacement)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap(),
        "selected pane could not be verified before Enter",
    );
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "uncertain"
    );
    let deadline = Instant::now() + Duration::from_secs(3);
    while !replacement.exists() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    receipt(
        workspace
            .decision_command(&route)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap(),
    );
    assert!(fs::read(replacement).unwrap().is_empty());
}

#[test]
fn accepted_answer_preserves_drafts_and_modals_and_does_not_enter_a_collapsed_paste() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (worker, input) = workspace.start("answer-composer", "worker", true);
    let endpoint = "answer-composer:worker";
    let route = workspace.task(&workspace.root, "worker", ("tmux", endpoint), worker, false);
    workspace.record_decision(&route, "format", "Markdown");
    let relay = || {
        workspace
            .decision_command(&route)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap()
    };
    let mode = input.with_extension("mode");
    let show = |value, visible: &str| {
        fs::write(&mode, value).unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            let capture = workspace
                .tmux()
                .args(["capture-pane", "-p", "-t", endpoint])
                .output()
                .unwrap();
            if String::from_utf8_lossy(&capture.stdout).contains(visible) {
                break;
            }
            assert!(Instant::now() < deadline, "fixture did not render {value}");
            std::thread::sleep(Duration::from_millis(20));
        }
    };
    for (mode, visible) in [
        ("draft", "Unsent human draft"),
        ("modal", "Enter to confirm"),
    ] {
        show(mode, visible);
        receipt(relay());
        assert!(fs::read(&input).unwrap().is_empty());
        assert_eq!(
            workspace.decision_view(&route, "format")["state"],
            "pending"
        );
    }
    show("collapse", "? for shortcuts");
    refusal(relay(), "selected pane could not be verified before Enter");
    let wire = fs::read_to_string(&input).unwrap();
    assert_eq!(wire.matches("Accepted human decision").count(), 1);
    assert!(!wire.contains('\r'));
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "uncertain"
    );
}

#[test]
fn accepted_answer_stays_pending_when_the_composer_cannot_verify_its_length() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (worker, input) = workspace.start("answer-length", "worker", true);
    let route = workspace.task(
        &workspace.root,
        "worker",
        ("tmux", "answer-length:worker"),
        worker,
        false,
    );
    let accepted =
        workspace.record_decision(&route, "format", &"Long accepted answer. ".repeat(40));
    receipt(
        workspace
            .decision_command(&route)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap(),
    );
    assert!(fs::read(input).unwrap().is_empty());
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "pending"
    );
    let correlation = accepted["delivery"]["correlation_id"].as_str().unwrap();
    refusal(
        workspace
            .decision_command(&route)
            .args([
                "parent-channel",
                "recover-answer",
                "worker",
                "format",
                "--retry-unsent",
                correlation,
            ])
            .output()
            .unwrap(),
        "pending with this correlation",
    );
    let disposition = receipt(
        workspace
            .decision_command(&route)
            .args([
                "parent-channel",
                "recover-answer",
                "worker",
                "format",
                "--abandon",
                correlation,
            ])
            .output()
            .unwrap(),
    );
    assert_eq!(disposition["state"], "abandoned");
}

#[test]
fn accepted_answer_stays_pending_without_cmux_process_binding() {
    if !terminal_tools_available() {
        eprintln!("isolated terminal fixture needs tmux and python3");
        return;
    }
    let workspace = Fixture::new();
    let (worker, input) = workspace.start("answer-cmux", "worker", true);
    let route = workspace.task(
        &workspace.root,
        "worker",
        ("cmux", "window-id:surface-id"),
        worker,
        false,
    );
    let backend = BackendFixture::new(&workspace.root);
    fs::write(&backend.calls, "").unwrap();
    fs::write(&backend.responses, "[]").unwrap();
    workspace.record_decision(&route, "format", "JSON");
    receipt(
        workspace
            .decision_command(&route)
            .env("MX_BACKEND_CMUX_BIN", &backend.executable)
            .args(["parent-channel", "relay"])
            .output()
            .unwrap(),
    );
    assert_eq!(
        workspace.decision_view(&route, "format")["state"],
        "pending"
    );
    assert!(fs::read(backend.calls).unwrap().is_empty());
    assert!(fs::read(input).unwrap().is_empty());
}

#[test]
fn primary_submit_requires_live_identity_visible_input_and_new_terminal_echo() {
    use multplx_core::process::ProcessProbe;
    if !terminal_tools_available() {
        eprintln!("isolated primary input fixture needs tmux and python3");
        return;
    }
    for (harness, name) in [("claude", "claude"), ("cursor", "cursor-agent")] {
        let f = Fixture::new();
        let executable = f.root.join(name);
        // A real foreground tty with the styled rows and caret locations from
        // the provider probes. Change the session between paste and Enter on cue.
        fs::write(&executable,r#"#!/usr/bin/env python3
import os,pathlib,sys,tty
tty.setraw(0)
os.write(1,b'\x1b[?2004h')
cursor='cursor' in sys.argv[0]
fill='\x1b[48;2;21;21;21m'+' '*78+'\x1b[49m'
rule='─'*80
echo=''
def draw(draft):
    if cursor:
        editor='→ '+draft+'\x1b[7m \x1b[0m' if draft else '\x1b[2m→ \x1b[0;7mP\x1b[0;2mlan, search, build anything\x1b[0m'
        rows=[echo,fill,editor,fill,'GPT-5','~/work']
        x,y=1,7
    else:
        rows=[echo,rule,'❯\xa0'+draft+'\x1b[7m \x1b[0m',rule,'auto mode on (shift+tab to cycle)']
        x,y=3+len(draft),3
    os.write(1,('\x1b[2J\x1b[H'+'\r\n'.join(rows)+f'\x1b[{y};{x}H').encode())
draw('')
with open('typed','wb',buffering=0) as log:
    draft=''
    while True:
        data=os.read(0,8192)
        if not data:break
        log.write(data)
        if b'\r' in data:
            if draft!='No echo':echo=('' if cursor else '❯ ')+draft
            draft=''
        elif b'\x15' in data:draft=''
        else:
            draft += data.replace(b'\x1b[200~',b'').replace(b'\x1b[201~',b'').decode()
        if draft=='Rotate session':
            path=next(pathlib.Path('state').glob('.chat-activity-*.json'))
            path.write_text(path.read_text().replace('session-a','session-b'))
        draw('[Pasted text #1]' if draft=='Collapse' else draft)
"#).unwrap();
        fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
        let result = f
            .tmux()
            .current_dir(&f.root)
            .args([
                "new-session",
                "-d",
                "-s",
                "primary",
                "-x",
                "80",
                "-y",
                "20",
                &format!("./{name}"),
                "fixture",
            ])
            .output()
            .unwrap();
        assert!(result.status.success(), "{result:?}");
        let log = f.root.join("typed");
        let deadline = Instant::now() + Duration::from_secs(4);
        while !log.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        let info = f
            .tmux()
            .args(["display-message", "-p", "#{pane_pid} #{pane_id}"])
            .output()
            .unwrap();
        let info = String::from_utf8(info.stdout).unwrap();
        let (pid, pane) = info.trim().split_once(' ').unwrap();
        let pid = pid.parse::<u32>().unwrap();
        let marker = SystemProcessProbe::default().identity(pid).unwrap().marker;
        let started = marker
            .split_once(" cmdline-hex=")
            .map(|(start, _)| start.to_string())
            .unwrap_or_else(|| {
                marker
                    .split_whitespace()
                    .take(5)
                    .collect::<Vec<_>>()
                    .join(" ")
            });
        let owner = json!({"pid":pid,"started":started});
        let connection = f.state.join("workspace-connection.json");
        let route = json!({"schema":"mx-workspace-connection.v1","owner":owner,"caller_cwd":f.root,"harness":harness,"home":f.root,"state":f.state,"backend":"tmux","target":"primary","pane":pane,"tmux_socket":f.socket});
        fs::write(&connection, route.to_string()).unwrap();
        fs::write(f.state.join(".lock"), pid.to_string()).unwrap();
        let activity_file = f.state.join(format!(".chat-activity-{harness}.json"));
        let mut activity = json!({"schema":"mx-chat-activity.v1","provider":harness,"home":f.root,"owner":owner,"sessionID":"session-a"});
        if harness == "claude" {
            activity["transcriptPath"] = json!(f.root.join("session-a.jsonl"));
        }
        fs::write(&activity_file, activity.to_string()).unwrap();
        let payload = |text: &str| json!({"provider":harness,"session_id":"session-a","generation":format!("{pid}:{started}"),"text":text});
        let command = || {
            let mut cmd = f.command("--workspace-primary");
            cmd.env("MX_HOME", &f.root)
                .env_remove("MX_STATE_OVERRIDE")
                .env_remove("MX_REPORT_STATE_OVERRIDE");
            cmd
        };
        let send = |text: &str| receipt(request_output(command(), payload(text)));
        for text in [
            "/clear",
            "!echo",
            "line\ntwo",
            "[Pasted text #1]",
            "\x1b[201~",
            "  /quit",
            &"x".repeat(80),
        ] {
            assert_eq!(send(text)["status"], "manual");
        }
        for field in ["session_id", "generation", "provider"] {
            let mut stale = payload("ignored");
            stale[field] = json!("stale");
            refusal(request_output(command(), stale), "session changed");
        }
        let mut old = route.clone();
        old["backend"] = json!("herdr");
        fs::write(&connection, old.to_string()).unwrap();
        assert_eq!(send("Use the console")["status"], "manual");
        old["backend"] = json!("tmux");
        old["pane"] = json!("%1;send-keys");
        fs::write(&connection, old.to_string()).unwrap();
        refusal(request_output(command(), payload("invalid pane")), "pane");
        old["pane"] = json!(pane);
        old["target"] = json!("stale");
        fs::write(&connection, old.to_string()).unwrap();
        refusal(request_output(command(), payload("ignored")), "pane");
        fs::write(&connection, route.to_string()).unwrap();
        if harness == "claude" {
            let mut wrong = activity.clone();
            wrong["transcriptPath"] = json!("/tmp/foreign.jsonl");
            fs::write(&activity_file, wrong.to_string()).unwrap();
            refusal(
                request_output(command(), payload("foreign")),
                "session changed",
            );
            fs::write(&activity_file, activity.to_string()).unwrap();
        }
        fs::write(f.state.join(".lock"), "1").unwrap();
        refusal(
            request_output(command(), payload("stale lock")),
            "session changed",
        );
        fs::write(f.state.join(".lock"), pid.to_string()).unwrap();
        // Loading the private tmux buffer succeeded, but the session changed
        // before paste. No keystroke or success acknowledgement is allowed.
        let wrapper = f.root.join("tmux-wrapper");
        fs::write(
            &wrapper,
            r#"#!/bin/sh
if [ "$3" = load-buffer ]; then printf '{}' > "$FIXTURE_ACTIVITY"; fi
exec tmux "$@"
"#,
        )
        .unwrap();
        fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o700)).unwrap();
        let mut interrupted = command();
        interrupted
            .env("MX_TMUX_BIN", &wrapper)
            .env("FIXTURE_ACTIVITY", &activity_file);
        refusal(
            request_output(interrupted, payload("Interrupt")),
            "session changed",
        );
        fs::write(&activity_file, activity.to_string()).unwrap();
        let mut worker = command();
        worker.env("MX_TASK_ID", "worker");
        refusal(
            request_output(worker, payload("ignored")),
            "session changed",
        );
        assert_eq!(fs::read(&log).unwrap(), b"");
        let receipt = send("Literal $(echo hello)");
        assert_eq!(receipt["schema"], "mx-workspace-primary-send.v1");
        assert_eq!(receipt["provider"], harness);
        assert_eq!(receipt["status"], "submitted", "{harness}");
        assert_eq!(send("No echo")["status"], "uncertain");
        assert_eq!(send("Collapse")["status"], "uncertain");
        let before = fs::read(&log).unwrap();
        assert_eq!(send("Never replace a draft")["status"], "manual");
        assert_eq!(fs::read(&log).unwrap(), before);
        assert!(
            f.tmux()
                .args(["send-keys", "C-u"])
                .status()
                .unwrap()
                .success()
        );
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline
            && String::from_utf8_lossy(
                &f.tmux()
                    .args(["capture-pane", "-p"])
                    .output()
                    .unwrap()
                    .stdout,
            )
            .contains("[Pasted text")
        {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(send("Rotate session")["status"], "uncertain");
        assert_eq!(fs::read(&log).unwrap(),b"\x1b[200~Literal $(echo hello)\x1b[201~\r\x1b[200~No echo\x1b[201~\r\x1b[200~Collapse\x1b[201~\x15\x1b[200~Rotate session\x1b[201~");
    }
}
