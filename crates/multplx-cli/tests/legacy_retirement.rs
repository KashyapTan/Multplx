//! Retired entry points must be absent even in an old shell with working
//! tools. An unavailable endpoint is never permission to try a different one.
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::process::Command;

#[test]
fn retired_commands_neither_execute_nor_rewrite_old_state() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let bin = home.join("bin");
    let state = home.join("state");
    fs::create_dir(&state).unwrap();
    fs::create_dir(&bin).unwrap();
    let calls = home.join("calls");
    for tool in ["herdr", "tmux", "cmux", "python3", "jq", "curl", "brew"] {
        let trap = bin.join(tool);
        fs::write(
            &trap,
            "#!/bin/sh\necho \"$0 $*\" >> \"$HOME/calls\"\nexit 99\n",
        )
        .unwrap();
        fs::set_permissions(&trap, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let journal = state.join("worker.herdr-presentation");
    let lab = state.join("mx-lab-test.system-state.json");
    let snapshot = state.join("sessions.json");
    let destination = home.join("install");
    let socket = home.join("old.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    listener.set_nonblocking(true).unwrap();
    for path in [&journal, &lab, &snapshot] {
        fs::write(path, b"original\n").unwrap();
    }
    let run = |args: &[&str]| {
        let result = Command::new(env!("CARGO_BIN_EXE_mx"))
            .env_clear()
            .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|v| ("LLVM_PROFILE_FILE", v)))
            .current_dir(&home)
            .env("HOME", &home)
            .env("MX_HOME", &home)
            .env("MX_ROOT_OVERRIDE", &home)
            .env("MX_STATE_OVERRIDE", &state)
            .env("MX_HERDR_LAB_STATE_DIR", &state)
            .env("HERDR_SESSION", "named")
            .env("HERDR_ENV", "1")
            .env("HERDR_MANAGED", "1")
            .env("HERDR_PANE_ID", "w1:p2")
            .env("MX_HERDR_BIN", bin.join("herdr"))
            .env("MX_TMUX_BIN", bin.join("tmux"))
            .env("MX_CMUX_BIN", bin.join("cmux"))
            .env("MX_BACKEND_CMUX_BIN", bin.join("cmux"))
            .env("PATH", &bin)
            .args(args)
            .output()
            .unwrap();
        assert!(
            !calls.exists(),
            "{args:?} invoked a tool: {:?}",
            fs::read_to_string(&calls)
        );
        assert!(!destination.exists(), "{args:?} created an installation");
        for path in [&journal, &lab, &snapshot] {
            assert_eq!(fs::read(path).unwrap(), b"original\n", "{args:?}");
        }
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock,
            "{args:?}"
        );
        result
    };
    let socket = socket.to_str().unwrap();
    let snapshot = snapshot.to_str().unwrap();
    for args in [
        &["herdr", "--help"][..],
        &["herdr", "server-ensure", "named"],
        &["herdr", "task-create", "named", "worker"],
        &["herdr", "list-live", "named"],
        &["herdr", "cli", "named", "status", "--json"],
        &["herdr", "capture", "named:w1:p2", "20"],
        &["herdr", "send-literal", "named:w1:p2", "text"],
        &["herdr", "send-key", "named:w1:p2", "Enter"],
        &["herdr", "kill", "named:w1:p2"],
        &["herdr", "journal-create", state.to_str().unwrap(), "worker"],
        &["herdr", "workspace-move", socket, "child", "1"],
        &["herdr", "event-reader", socket, "1", "w1:p2"],
        &["herdr-session-cleanup"],
        &["herdr-lab", "prepare", "default"],
        &["herdr-lab", "prepare", "mx-lab-test"],
        &["herdr-lab", "provision", "mx-lab-test"],
        &["herdr-lab", "run", "mx-lab-test", "status", "--json"],
        &["herdr-lab", "stop", "mx-lab-test"],
        &["herdr-lab", "teardown", "mx-lab-test"],
        &["herdr-ci-cleanup", "snapshot", snapshot],
        &["herdr-ci-cleanup", "teardown", snapshot],
        &["install-herdr", destination.to_str().unwrap()],
    ] {
        let output = run(args);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
        assert!(output.stdout.is_empty());
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("unrecognized subcommand"),
            "{args:?}: {output:?}"
        );
    }
    // A pane label without its session is also a syntactically valid tmux
    // address. Neither the full address nor the shorthand may probe tmux.
    let metadata = state.join("worker.meta");
    for record in [
        "kind=actor\nbackend=herdr\nwindow=named:w1:p2\nherdr_session=named\nherdr_pane_id=w1:p2\n",
        "kind=actor\nwindow=named:w1:p2\n",
        "kind=actor\nbackend=tmux\nwindow=w1:p2\nherdr_pane_id=w1:p2\n",
    ] {
        fs::write(&metadata, record).unwrap();
        for selector in ["worker", "mx-worker", "named:w1:p2", "w1:p2"] {
            for args in [
                &["send", selector, "private"][..],
                &["send", selector, "--key", "Enter"],
            ] {
                let output = run(args);
                assert!(
                    !output.status.success() && output.stdout.is_empty(),
                    "{args:?}: {output:?}"
                );
                assert!(
                    String::from_utf8_lossy(&output.stderr).contains("unsupported"),
                    "{args:?}: {output:?}"
                );
                assert_eq!(fs::read_to_string(&metadata).unwrap(), record);
            }
        }
        let force = run(&["teardown", "worker", "--force"]);
        assert_eq!(force.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&force.stderr).contains("unsupported"));
        assert_eq!(fs::read_to_string(&metadata).unwrap(), record);
    }

    // Independent argument validation formerly covered by the adapter suite.
    assert_eq!(run(&["actor-state"]).status.code(), Some(2));
    for args in [
        &["--help"][..],
        &["spawn", "--help"],
        &["launcher", "--help"],
    ] {
        let help = run(args);
        assert!(help.status.success(), "{args:?}: {help:?}");
        let text = String::from_utf8_lossy(&help.stdout).to_ascii_lowercase();
        assert!(
            text.contains("usage:") && !text.contains("herdr"),
            "{args:?}: {text}"
        );
    }
}
