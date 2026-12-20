use super::*;
use crate::providers::{codex, driver};
use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::TcpListener,
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};

fn sample(root: &Path) -> Config {
    let cwd = root.join("worker");
    let home = root.join("profile");
    let common = root.join("source/.git");
    let admin = common.join("worktrees/worker");
    let git = root.join("Helpers/git");
    Config {
        provider: "codex".into(),
        home,
        cwd: cwd.clone(),
        writable: true,
        git_scope: Some(GitScope {
            checkout: cwd,
            common,
            admin,
            git,
            python: apple_python(),
            branch: "multplx/task".into(),
        }),
        ..Default::default()
    }
}

#[test]
fn metadata_access_is_lease_specific_and_rejects_redirects() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let mut cfg = sample(&root);
    let scope = cfg.git_scope.as_ref().unwrap().clone();
    for d in [
        &scope.admin,
        &cfg.home,
        &cfg.cwd,
        scope.git.parent().unwrap(),
    ] {
        fs::create_dir_all(d).unwrap();
    }
    fs::write(&scope.git, "dummy").unwrap();
    validate(&cfg).unwrap();
    let files = rules(&cfg);
    assert_eq!(
        files[&scope.common.join("refs/heads/multplx/task")],
        "write"
    );
    for outside in [
        "config",
        "refs/heads/main",
        "hooks",
        "worktrees/other",
        "objects/pack",
        "objects/info",
        "packed-refs",
    ] {
        assert_ne!(files.get(&scope.common.join(outside)), Some(&"write"));
    }
    cfg.writable = false;
    assert!(rules(&cfg).values().all(|v| *v == "read"));
    cfg.writable = true;
    std::os::unix::fs::symlink(&cfg.home, scope.common.join("objects")).unwrap();
    assert_eq!(validate(&cfg), Err(Error::Policy));
    cfg.cwd = cfg.home.clone();
    assert_eq!(validate(&cfg), Err(Error::Policy));
}

#[test]
fn interpreter_requires_the_selected_system_framework_and_a_scoped_checkout() {
    let mut cfg = sample(Path::new("/test"));
    let mut args = Vec::new();
    super::args(&cfg, &mut args);
    let grants = rules(&cfg);
    let path = args
        .iter()
        .find(|flag| flag.starts_with("shell_environment_policy.set.PATH="));
    if let Some(python) = apple_python() {
        assert_eq!(grants[&python], "read");
        assert!(!grants.contains_key(python.parent().unwrap()));
        assert_eq!(
            path.unwrap(),
            &format!(
                "shell_environment_policy.set.PATH=\"/test/Helpers:{}/bin:/usr/bin:/bin:/usr/sbin:/sbin\"",
                python.display()
            )
        );
    } else {
        assert!(path.is_none());
    }
    cfg.codex_shell = Some(codex::ShellPolicy::read(&json!({"exclude":["PATH"]})).unwrap());
    assert_eq!(shell_path(&cfg), None);
    cfg.codex_shell = None;
    cfg.git_scope.as_mut().unwrap().python = Some("/tmp/other-runtime".into());
    assert_eq!(validate(&cfg), Err(Error::Policy));
    cfg.git_scope = None;
    args.clear();
    super::args(&cfg, &mut args);
    assert!(
        !args
            .iter()
            .any(|arg| arg.contains("Python3.framework") || arg.contains("set.PATH"))
    );
}

#[test]
fn active_profile_and_effective_access_must_match() {
    let cfg = sample(Path::new("/test"));
    let p = profile(&cfg);
    let mut v = json!({
        "approval_policy":"on-request","approvals_reviewer":"user",
        "default_permissions":p,"permissions":{(p):{"filesystem":rules(&cfg),"network":{"enabled":false}}}
    });
    assert!(effective(&cfg, &v));
    for (key, drift) in [
        ("approval_policy", "never"),
        ("approvals_reviewer", "auto_review"),
    ] {
        let mut changed = v.clone();
        changed[key] = json!(drift);
        assert!(!effective(&cfg, &changed));
        changed.as_object_mut().unwrap().remove(key);
        assert!(!effective(&cfg, &changed));
    }
    v["permissions"][p]["filesystem"][":root"] = json!("read");
    assert!(!effective(&cfg, &v));
    let mut t = json!({"activePermissionProfile":{"id":p,"extends":null},"sandbox":{
        "type":"workspaceWrite","writableRoots":["/other"],"excludeTmpdirEnvVar":true,"excludeSlashTmp":true}});
    assert!(!active(&cfg, &t, "sandbox"));
    t["sandbox"]["writableRoots"] = json!(
        rules(&cfg)
            .into_iter()
            .filter_map(|(path, a)| (a == "write" && path != cfg.cwd).then_some(path))
            .collect::<Vec<_>>()
    );
    assert!(active(&cfg, &t, "sandbox"));
    t["activePermissionProfile"]["id"] = json!("foreign");
    assert!(!active(&cfg, &t, "sandbox"));
}

// The only model is a loopback peer which requests one ordinary shell
// operation, then checks the result of that operation on its second call.
fn simulate(listener: TcpListener, cmd: String) {
    for i in 0..2 {
        let mut reader = BufReader::new(listener.accept().unwrap().0);
        reader
            .get_ref()
            .set_read_timeout(Some(Duration::from_secs(12)))
            .unwrap();
        let mut headers = String::new();
        while !headers.ends_with("\r\n\r\n") {
            assert_ne!(reader.read_line(&mut headers).unwrap(), 0);
        }
        assert!(headers.starts_with("POST /v1/responses "));
        let size: usize = headers
            .lines()
            .find_map(|l| {
                l.to_lowercase()
                    .strip_prefix("content-length: ")
                    .and_then(|n| n.parse().ok())
            })
            .unwrap();
        assert!(size < 1024 * 1024);
        let mut body = vec![0; size];
        reader.read_exact(&mut body).unwrap();
        let item = if i == 0 {
            json!({"type":"function_call","id":"f","name":"exec_command","call_id":"commit",
                "arguments":json!({"cmd":cmd,"yield_time_ms":10000}).to_string()})
        } else {
            let reply = serde_json::from_slice::<Value>(&body).unwrap()["input"]
                .as_array()
                .unwrap()
                .iter()
                .find(|i| i["type"] == "function_call_output" && i["call_id"] == "commit")
                .unwrap()
                .clone();
            assert!(reply.to_string().contains("SCOPED_COMMAND_OK"), "{reply}");
            assert!(!reply.to_string().contains("error:"), "{reply}");
            json!({"type":"message","id":"done","role":"assistant","content":[{"type":"output_text","text":"finished"}]})
        };
        let stream = reader.get_mut();
        write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        for e in [
            json!({"type":"response.created","response":{"id":format!("r{i}")}}),
            json!({"type":"response.output_item.done","item":item}),
            json!({"type":"response.completed","response":{"id":format!("r{i}")}}),
        ] {
            writeln!(
                stream,
                "event: {}\ndata: {e}\n",
                e["type"].as_str().unwrap()
            )
            .unwrap();
        }
    }
}

struct Peer(Child);
impl Drop for Peer {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
#[ignore = "Opt in with MX_TEST_CODEX and MX_TEST_GIT (the packaged local-only Git). Uses a disposable checkout and loopback responses only."]
fn local_codex_worktree_commit() {
    run_local(true);
}

#[test]
#[ignore = "Opt in with MX_TEST_CODEX and MX_TEST_GIT. Uses a disposable checkout and loopback responses only."]
fn local_codex_read_only_checkout() {
    run_local(false);
}

fn run_local(writable: bool) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let mut cfg = sample(&root);
    cfg.writable = writable;
    cfg.executable = PathBuf::from(std::env::var_os("MX_TEST_CODEX").unwrap())
        .canonicalize()
        .unwrap();
    let scope = cfg.git_scope.as_ref().unwrap();
    let source = root.join("source");
    let helpers = scope.git.parent().unwrap();
    for dir in [&source, &cfg.home, helpers] {
        fs::create_dir_all(dir).unwrap();
    }
    fs::copy(std::env::var_os("MX_TEST_GIT").unwrap(), &scope.git).unwrap();
    let identity = || Some(("Demo Worker".into(), "worker@example.invalid".into()));
    let git = |args: &[&str]| {
        let mut g = Command::new(&scope.git);
        g.env_clear().current_dir(&source).env("HOME", &cfg.home);
        driver::git_env(&mut g, helpers, identity()).unwrap();
        let out = g.args(args).output().unwrap();
        assert!(out.status.success(), "{out:?}");
        String::from_utf8(out.stdout).unwrap().trim().to_string()
    };
    git(&["init", "-b", "main"]);
    git(&["commit", "--allow-empty", "-m", "base"]);
    git(&[
        "worktree",
        "add",
        "-b",
        "multplx/task",
        cfg.cwd.to_str().unwrap(),
    ]);
    let before = git(&["rev-parse", "main"]);
    fs::write(cfg.cwd.join("canary.txt"), b"readable").unwrap();
    let mut checks = String::from("set -e\ntest \"$(cat canary.txt)\" = readable\n");
    for target in [
        cfg.home.join("dummy.auth"),
        root.join("owner"),
        root.join("sibling"),
        source.join("unrelated"),
    ] {
        fs::write(&target, b"private").unwrap();
        checks.push_str(&format!(
            "if cat '{0}' >/dev/null 2>&1 || touch '{0}' 2>/dev/null; then exit 5; fi\n",
            target.display()
        ));
    }
    checks.push_str(&format!(
        "test \"$(command -v git)\" = '{}'\n",
        scope.git.display()
    ));
    for path in [
        scope.common.join("config"),
        scope.common.join("refs/heads/main"),
        scope.common.join("refs/heads/main.lock"),
        scope.common.join("objects/pack/canary"),
        cfg.cwd.join(".git"),
    ] {
        checks.push_str(&format!(
            "if touch '{}' 2>/dev/null; then exit 7; fi\n",
            path.display()
        ));
    }
    if let Some(python) = &scope.python {
        fs::write(
            cfg.cwd.join("test_task_01.py"),
            "import unittest\nclass Checks(unittest.TestCase):\n    def test_one(self): self.assertEqual(2 + 2, 4)\n    def test_two(self): self.assertTrue(True)\n",
        ).unwrap();
        checks.push_str(&format!(
            "test \"$(command -v python3)\" = '{}/bin/python3'\npython3 -m unittest test_task_01\n",
            python.display()
        ));
    }
    checks.push_str("test \"$(git config --get core.hooksPath)\" = /dev/null\n");
    if writable {
        checks.push_str("echo example > file.txt\ngit add file.txt\ngit commit -m worker\n");
    } else {
        checks.push_str("if touch file.txt 2>/dev/null; then exit 6; fi\ngit log -1 --format=%s\n");
    }
    checks.push_str("echo SCOPED_COMMAND_OK");
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let version = Command::new(&cfg.executable)
        .env_clear()
        .env("CODEX_HOME", &cfg.home)
        .env("HOME", &cfg.home)
        .current_dir(&cfg.home)
        .arg("--version")
        .output()
        .unwrap();
    cfg.version = String::from_utf8(version.stdout)
        .unwrap()
        .trim()
        .strip_prefix("codex-cli ")
        .unwrap()
        .to_owned();
    use sha2::{Digest, Sha256};
    let mut digest = Sha256::new();
    std::io::copy(&mut fs::File::open(&cfg.executable).unwrap(), &mut digest).unwrap();
    cfg.sha256 = format!("{:x}", digest.finalize());
    let adapter = codex::new(&cfg).unwrap();
    let mut command = driver::command(&cfg, &adapter).unwrap();
    driver::git_env(
        &mut command,
        helpers,
        if writable { identity() } else { None },
    )
    .unwrap();
    for arg in [
        "model_provider=\"fixture\"",
        "model_providers.fixture.name=\"fixture\"",
        &format!("model_providers.fixture.base_url=\"http://127.0.0.1:{port}/v1\""),
        "model_providers.fixture.wire_api=\"responses\"",
        "model_providers.fixture.requires_openai_auth=false",
    ] {
        command.args(["-c", arg]);
    }
    let mut peer = Peer(
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let stdout = peer.0.stdout.take().unwrap();
    let mut input = peer.0.stdin.take().unwrap();
    let (tx, rx) = mpsc::sync_channel(32);
    thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            if tx
                .send(serde_json::from_str::<Value>(&line.unwrap()).unwrap())
                .is_err()
            {
                break;
            }
        }
    });
    let rpc = |id: u64, method: &str, params: Value| {
        let mut frame = json!({"method":method,"params":params});
        if id != 0 {
            frame["id"] = json!(id);
        }
        frame
    };
    let receive = |id: u64| loop {
        let v = rx.recv_timeout(Duration::from_secs(20)).unwrap();
        assert!(v["error"].is_null(), "{v}");
        assert!(
            v["id"].is_null() || v["method"].is_null(),
            "unexpected approval request {v}"
        );
        if v["id"] == id {
            break v["result"].clone();
        }
    };
    writeln!(input,"{}",rpc(1,"initialize",json!({"clientInfo":{"name":"multplx","version":"0.1.0"},"capabilities":{"experimentalApi":true}}))).unwrap();
    receive(1);
    writeln!(input, "{}", rpc(0, "initialized", json!({}))).unwrap();
    writeln!(input, "{}", rpc(2, "config/read", json!({"cwd":cfg.cwd}))).unwrap();
    assert!(effective(&cfg, &receive(2)["config"]));
    writeln!(input,"{}",rpc(3,"thread/start",json!({"cwd":cfg.cwd,"permissions":profile(&cfg),"approvalPolicy":"on-request","model":"gpt-6.2-sol"}))).unwrap();
    let t = receive(3);
    assert_eq!(t["modelProvider"], "fixture");
    assert!(active(&cfg, &t, "sandbox"));
    assert_eq!(t["runtimeWorkspaceRoots"], json!([cfg.cwd]));
    assert_eq!(t["sandbox"]["networkAccess"], false);
    let server = thread::spawn(move || simulate(listener, checks));
    writeln!(
        input,
        "{}",
        rpc(
            4,
            "turn/start",
            json!({"threadId":t["thread"]["id"],"input":[{"type":"text","text":"fixture"}]})
        )
    )
    .unwrap();
    receive(4);
    loop {
        let v = rx.recv_timeout(Duration::from_secs(20)).unwrap();
        assert!(v["id"].is_null(), "unexpected approval request {v}");
        if v["method"] == "turn/completed" {
            assert_eq!(v["params"]["turn"]["status"], "completed");
            break;
        }
    }
    server.join().unwrap();
    assert_eq!(git(&["rev-parse", "main"]), before);
    if writable {
        assert_eq!(
            git(&["log", "-1", "--format=%an %ae %s", "multplx/task"]),
            "Demo Worker worker@example.invalid worker"
        );
    } else {
        assert_eq!(git(&["rev-parse", "multplx/task"]), before);
        assert!(!cfg.cwd.join("file.txt").exists());
    }
}
