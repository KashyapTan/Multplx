//! Dispatch literal chat input across real, isolated tmux panes.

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

    fn task(&self, home: &Path, id: &str, endpoint: &str, pid: u32, coordinator: bool) -> Value {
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
        task.runtime.provider = "tmux".into();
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
            "window={endpoint}\nharness=codex\ntasktmp={}\n",
            directory.display()
        );
        fs::write(
            state.join(format!("{id}.meta")),
            write_meta(&raw, &task).unwrap(),
        )
        .unwrap();
        json!({"task":id, "owner_home":home, "owner_state":state, "attempt":task.attempt.as_ref().unwrap().id,
            "generation":1,"revision":1,"backend":"tmux","endpoint":endpoint})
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
        let mut child = Command::new(env!("CARGO_BIN_EXE_mx"))
            .args(["send", command])
            .arg(&self.root)
            .env_remove("DEEP_REVIEW_GATE")
            .env_remove("MX_TASK_ID")
            .env_remove("MX_TMUX_BIN")
            .env_remove("TMUX")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(payload.to_string().as_bytes())
            .unwrap();
        child.wait_with_output().unwrap()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.tmux().arg("kill-server").output();
    }
}

#[test]
fn workspace_chat_targets_exact_managed_pane_and_rejects_reused_task_ids() {
    if !["tmux", "python3"]
        .iter()
        .all(|program| Command::new(program).arg("-V").output().is_ok())
    {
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
        "workspace-chat-top:mx-worker",
        top_pid,
        false,
    );
    let coordinator = f.task(
        &f.root,
        "coordinator",
        "workspace-chat-top:mx-coordinator",
        coord_pid,
        true,
    );
    let nested = f.task(
        &f.nested,
        "worker",
        "workspace-chat-nested:mx-worker",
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
