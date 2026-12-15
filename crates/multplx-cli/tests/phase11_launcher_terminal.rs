//! Terminal-level Phase 11 acceptance with an isolated tmux server and synthetic harness.

use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use rustix::process::{Pid, Signal, kill_process_group};

fn launch_harness(args: &[&str], environment: &[(&str, &Path)]) -> std::process::Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_mx"));
    command
        .arg("launch-harness")
        .args(args)
        .env_remove("MX_ROOT_OVERRIDE")
        .env_remove("MX_HOME")
        .env_remove("MX_LAUNCH_VALIDATED")
        .env_remove("MX_REAL_CLAUDE")
        .env_remove("MX_REAL_CODEX")
        .env_remove("MX_REAL_CURSOR_AGENT")
        .env_remove("MX_REAL_PI");
    for (name, value) in environment {
        command.env(name, value);
    }
    command.output().expect("run harness launch contract")
}

fn assert_code(output: &std::process::Output, expected: i32) {
    assert_eq!(
        output.status.code(),
        Some(expected),
        "stdout:\n{}\nstderr:\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn true_executable() -> &'static Path {
    if cfg!(target_os = "macos") {
        Path::new("/usr/bin/true")
    } else {
        Path::new("/bin/true")
    }
}

#[test]
fn isolated_tmux_attach_and_crash_reservation_keep_one_owner() {
    if !Command::new("tmux")
        .arg("-V")
        .status()
        .is_ok_and(|status| status.success())
    {
        return;
    }
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    // Native hook consent fingerprints the actual executable bytes. Use the
    // deployed shape of this same binary so debug sections do not consume the
    // fixture's existing bounded startup and crash-reservation waits.
    let executable_dir = tempfile::tempdir().expect("isolated terminal executable");
    let executable = executable_dir.path().join("mx");
    std::fs::copy(env!("CARGO_BIN_EXE_mx"), &executable).expect("copy terminal executable");
    let stripped = Command::new("strip")
        .arg("-S")
        .arg(&executable)
        .output()
        .expect("strip debug sections from isolated terminal executable");
    assert_code(&stripped, 0);
    // A child deliberately survives a launcher crash. Collect output in a file
    // so an inherited pipe cannot hold the test open after the shell exits.
    let log_path = executable_dir.path().join("terminal.log");
    let log = std::fs::File::create(&log_path).expect("create terminal log");
    let mut child = Command::new("bash")
        .arg(root.join("tests/mx-launcher-connection.test.sh"))
        .env("MX_TEST_BINARY", &executable)
        .env("MX_RUST_BIN", &executable)
        .env("MX_RUST_SOURCE_ROOT", &root)
        .current_dir(&root)
        .stdin(Stdio::null())
        .stdout(log.try_clone().expect("duplicate terminal log"))
        .stderr(log)
        .process_group(0)
        .spawn()
        .expect("run isolated launcher terminal fixture");

    // The six PTY scenarios have separate per-action deadlines totalling
    // roughly six minutes. Bound the remaining external commands as well.
    let deadline = Instant::now() + Duration::from_secs(7 * 60);
    let diagnostics = || String::from_utf8_lossy(&std::fs::read(&log_path).unwrap()).into_owned();
    loop {
        if let Some(status) = child.try_wait().expect("poll terminal fixture") {
            assert!(
                status.success(),
                "terminal fixture {status}:\n{}",
                diagnostics()
            );
            break;
        }
        if Instant::now() >= deadline {
            let group = Pid::from_raw(child.id() as i32).expect("fixture process group");
            let _ = kill_process_group(group, Signal::TERM);
            let grace = Instant::now() + Duration::from_secs(2);
            while child.try_wait().expect("poll fixture cleanup").is_none() {
                if Instant::now() >= grace {
                    let _ = kill_process_group(group, Signal::KILL);
                    let _ = child.wait();
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            panic!(
                "terminal fixture timed out after seven minutes:\n{}",
                diagnostics()
            );
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn harness_launch_rejects_invalid_boundaries_and_runs_a_short_lived_child() {
    let temp = tempfile::tempdir().expect("tempdir");
    let runtime = temp.path().join("runtime");
    let home = temp.path().join("home");
    std::fs::create_dir_all(runtime.join("bin")).unwrap();
    std::fs::create_dir_all(home.join("state")).unwrap();
    std::fs::write(runtime.join("AGENTS.md"), "fixture\n").unwrap();
    for script in [
        "mx-native-observe.sh",
        "mx-subagent-pretool-check.sh",
        "mx-codex-idle.sh",
        "mx-turnend-guard.sh",
    ] {
        std::fs::write(runtime.join("bin").join(script), "#!/bin/sh\nexit 0\n").unwrap();
    }
    std::fs::write(runtime.join("bin/mx-lock.sh"), "#!/bin/sh\n").unwrap();
    let mut permissions = std::fs::metadata(runtime.join("bin/mx-lock.sh"))
        .unwrap()
        .permissions();
    use std::os::unix::fs::PermissionsExt;
    permissions.set_mode(0o700);
    std::fs::set_permissions(runtime.join("bin/mx-lock.sh"), permissions).unwrap();

    assert_code(&launch_harness(&["other"], &[]), 2);
    assert_code(&launch_harness(&["codex"], &[]), 2);
    assert_code(
        &launch_harness(
            &["codex"],
            &[
                ("MX_ROOT_OVERRIDE", Path::new("relative")),
                ("MX_HOME", &home),
                ("MX_LAUNCH_VALIDATED", Path::new("1")),
            ],
        ),
        2,
    );
    assert_code(
        &launch_harness(
            &["codex"],
            &[
                ("MX_ROOT_OVERRIDE", temp.path().join("missing").as_path()),
                ("MX_HOME", &home),
                ("MX_LAUNCH_VALIDATED", Path::new("1")),
            ],
        ),
        2,
    );

    let validated = [
        ("MX_ROOT_OVERRIDE", runtime.as_path()),
        ("MX_HOME", home.as_path()),
        ("MX_LAUNCH_VALIDATED", Path::new("1")),
    ];
    assert_code(&launch_harness(&["codex"], &validated), 127);

    let relative_real = [
        ("MX_ROOT_OVERRIDE", runtime.as_path()),
        ("MX_HOME", home.as_path()),
        ("MX_LAUNCH_VALIDATED", Path::new("1")),
        ("MX_REAL_CODEX", Path::new("codex")),
    ];
    assert_code(&launch_harness(&["codex"], &relative_real), 127);

    let cursor = [
        ("MX_ROOT_OVERRIDE", runtime.as_path()),
        ("MX_HOME", home.as_path()),
        ("MX_LAUNCH_VALIDATED", Path::new("1")),
        ("MX_REAL_CURSOR_AGENT", true_executable()),
    ];
    assert_code(&launch_harness(&["cursor", "--yolo"], &cursor), 2);

    std::fs::write(home.join("state/workspace-launch.json"), "not json").unwrap();
    let codex = [
        ("MX_ROOT_OVERRIDE", runtime.as_path()),
        ("MX_HOME", home.as_path()),
        ("MX_LAUNCH_VALIDATED", Path::new("1")),
        ("MX_REAL_CODEX", true_executable()),
    ];
    assert_code(&launch_harness(&["codex"], &codex), 3);
    std::fs::remove_file(home.join("state/workspace-launch.json")).unwrap();

    assert_code(&launch_harness(&["codex"], &codex), 2);
    std::fs::create_dir(home.join("config")).unwrap();
    assert_code(&launch_harness(&["codex"], &codex), 0);
}

#[test]
fn managed_launch_enables_idle_bridge_only_for_codex() {
    use std::os::unix::fs::PermissionsExt;
    let temp = tempfile::tempdir().unwrap();
    let runtime = temp.path().join("runtime");
    let home = temp.path().join("home");
    for path in [runtime.join("bin"), home.join("state"), home.join("config")] {
        std::fs::create_dir_all(path).unwrap();
    }
    std::fs::write(runtime.join("AGENTS.md"), "fixture\n").unwrap();
    for script in [
        "mx-native-observe.sh",
        "mx-subagent-pretool-check.sh",
        "mx-codex-idle.sh",
        "mx-turnend-guard.sh",
    ] {
        std::fs::write(runtime.join("bin").join(script), "#!/bin/sh\nexit 0\n").unwrap();
    }
    let lock = runtime.join("bin/mx-lock.sh");
    std::fs::write(&lock, "#!/bin/sh\nexit 0\n").unwrap();
    std::fs::set_permissions(&lock, std::fs::Permissions::from_mode(0o755)).unwrap();
    let real = temp.path().join("fake-harness");
    std::fs::write(
        &real,
        "#!/bin/sh\nprintf '%s' \"${MX_CODEX_IDLE_CLI-unset}\" > \"$MX_HOME/flag\"\nsleep .1\n",
    )
    .unwrap();
    std::fs::set_permissions(&real, std::fs::Permissions::from_mode(0o755)).unwrap();
    for (harness, real_variable, expected) in [
        ("codex", "MX_REAL_CODEX", "1"),
        ("claude", "MX_REAL_CLAUDE", "unset"),
        ("pi", "MX_REAL_PI", "unset"),
    ] {
        let environment = [
            ("MX_ROOT_OVERRIDE", runtime.as_path()),
            ("MX_HOME", home.as_path()),
            ("MX_LAUNCH_VALIDATED", Path::new("1")),
            (real_variable, real.as_path()),
            ("MX_CODEX_IDLE_CLI", Path::new("inherited")),
        ];
        assert_code(&launch_harness(&[harness], &environment), 0);
        assert_eq!(
            std::fs::read_to_string(home.join("flag")).unwrap(),
            expected
        );
    }
}

#[test]
fn primary_model_labels_and_custom_hook_collisions_fail_before_launch_state() {
    for args in [
        vec!["codex", "--model", "GPT-6 Luna"],
        vec!["codex", "-c", "hooks.SessionStart=[]"],
        vec!["claude", "--model=Claude Sonnet"],
    ] {
        let output = launch_harness(&args, &[]);
        assert_code(&output, 2);
        let diagnostic = String::from_utf8_lossy(&output.stderr);
        assert!(
            diagnostic.contains("model selection") || diagnostic.contains("conflicts with"),
            "{diagnostic}"
        );
    }
}

#[test]
fn settings_help_reaches_the_same_command_through_the_launcher() {
    use std::fs;
    use std::os::unix::fs::symlink;

    let root = tempfile::tempdir().unwrap();
    for directory in [
        "state",
        "data",
        "config",
        "projects",
        ".agents/skills",
        "share/shell/shims",
        "bin",
    ] {
        fs::create_dir_all(root.path().join(directory)).unwrap();
    }
    fs::write(root.path().join("AGENTS.md"), "").unwrap();
    fs::write(
        root.path().join(".multplx-release"),
        env!("CARGO_PKG_VERSION"),
    )
    .unwrap();
    symlink(true_executable(), root.path().join("bin/mx-launcher.sh")).unwrap();
    let mx = Path::new(env!("CARGO_BIN_EXE_mx"));
    let multplx = root.path().join("bin/multplx");
    symlink(mx, &multplx).unwrap();
    let help = |executable: &Path, args: &[&str]| {
        let output = Command::new(executable)
            .env_clear()
            // Preserve coverage collection for the child without inheriting the caller’s profile.
            .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|value| ("LLVM_PROFILE_FILE", value)))
            .env("HOME", root.path())
            .env("PATH", "/bin:/usr/bin")
            .env("MX_ROOT_OVERRIDE", root.path())
            .env("MX_HOME", root.path())
            .args(args)
            .arg("--help")
            .output()
            .unwrap();
        assert_code(&output, 0);
        String::from_utf8(output.stdout).unwrap()
    };

    let direct = help(mx, &[]);
    let launcher = help(&multplx, &[]);
    for name in ["models", "usage", "mcp", "skills"] {
        assert!(direct.contains(name) && launcher.contains(name));
        let detail = help(mx, &[name]);
        assert!(detail.contains(name));
        assert_eq!(detail, help(&multplx, &[name]));
    }
    assert_eq!(fs::read_dir(root.path().join("config")).unwrap().count(), 0);
}
