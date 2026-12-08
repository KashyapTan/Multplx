//! Verify workspace routes against isolated foreground providers and backend responses.

use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

use multplx_core::process::{ProcessProbe, SystemProcessProbe};
use multplx_domain::lifecycle::spawn::task_temp_path_for_record;
use multplx_domain::lifecycle::subagent_model::{
    ArtifactKind, AssignmentRole, TaskRecord, WorkState, write_meta,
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
import os, pathlib, sys, tty
tty.setraw(0)
os.write(1, b'\x1b[?2004h')
path = pathlib.Path(sys.argv[1])
with path.open('wb', buffering=0) as output:
    while True:
        data = os.read(0, 8192)
        if not data: break
        output.write(data)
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
        command.arg("-S").arg(&self.socket).env_remove("TMUX");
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
        let process = SystemProcessProbe::default().identity(pid).unwrap();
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
import json, pathlib, sys
root = pathlib.Path(__file__).parent
trace = root / 'backend-calls.jsonl'
index = len(trace.read_text().splitlines())
with trace.open('a') as file:
    file.write(json.dumps(sys.argv[1:]) + '\n')
responses = json.loads((root / 'backend-responses.json').read_text())
assert index < len(responses), 'unexpected backend call'
print(json.dumps(responses[index]))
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
    let draft = "A literal multi-line draft\nAn attachment location with spaces and 'quotes'.";
    for (route, log) in [
        (&nested, &nested_log),
        (&coordinator, &coord_log),
        (&top, &top_log),
    ] {
        let result = f.send(route, draft);
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let receipt: Value = serde_json::from_slice(&result.stdout).unwrap();
        assert_eq!(receipt["task"], route["task"]);
        assert_eq!(receipt["attempt"], route["attempt"]);
        let input = fs::read(log).unwrap();
        assert_eq!(input, format!("\x1b[200~{draft}\x1b[201~\r").as_bytes());
    }
}
