//! Black-box private host tests. See host_e2e.sh for the additional pinned
//! peer suite. No injected host state, app endpoint or live provider account.

use multplx_host::protocol::{Frame, VERSION};
use serde_json::{Value, json};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::fs::DirBuilderExt,
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicU64, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

const LIMIT: Duration = Duration::from_secs(12);
const STEP: Duration = Duration::from_millis(10);

struct Lab {
    _temp: tempfile::TempDir,
    path: PathBuf,
    controls: PathBuf,
}

impl Lab {
    fn new() -> Self {
        Self::with_temp(tempfile::tempdir().unwrap())
    }

    fn with_temp(temp: tempfile::TempDir) -> Self {
        let path = temp.path().canonicalize().unwrap();
        let controls = path.join(".host-e2e");
        for dir in [&controls, &path.join("home")] {
            fs::DirBuilder::new().mode(0o700).create(dir).unwrap();
        }
        Self {
            _temp: temp,
            path,
            controls,
        }
    }

    fn tool_dir(&self) -> PathBuf {
        self.path.join("no-global-tools")
    }

    fn launch(&self) -> Host {
        self.launch_with_profile("home")
    }

    fn launch_with_profile(&self, profile: &str) -> Host {
        let mut child = Command::new(env!("CARGO_BIN_EXE_multplx-host"))
            .env_clear()
            // Preserve the instrumented child's profile when its disposable
            // home is removed. Do not inherit provider or account settings.
            .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|path| ("LLVM_PROFILE_FILE", path)))
            .env("HOME", self.path.join(profile))
            .env("MULTPLX_LIBRARY_FIXTURE_HOME", self.path.join(profile))
            .env("PATH", self.tool_dir())
            .env(
                "MULTPLX_TEST_PROVIDER_NODE_EXTRA_CA_CERTS",
                self.controls.join("fixture.pem"),
            )
            .env("MULTPLX_TEST_PROVIDER_HTTPS_PROXY", "https://proxy.invalid")
            .env("MX_UNRELATED_SECRET", "fixture-only")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .current_dir(&self.path)
            .arg("--home")
            .arg(self.path.join("Workspace"))
            .arg("--stdio")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let output = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::sync_channel(128);
        thread::spawn(move || {
            for line in BufReader::new(output).lines() {
                if tx.send(line.unwrap()).is_err() {
                    break;
                }
            }
        });
        Host { child, rx }
    }
}

struct Host {
    child: Child,
    rx: mpsc::Receiver<String>,
}

impl Drop for Host {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

impl Host {
    fn exit(&mut self) -> std::process::ExitStatus {
        let start = Instant::now();
        loop {
            if let Some(status) = self.child.try_wait().unwrap() {
                return status;
            }
            assert!(start.elapsed() < LIMIT, "host did not exit");
            thread::sleep(STEP);
        }
    }

    fn ask(&mut self, mut request: Value) -> Value {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = request
            .get("id")
            .cloned()
            .unwrap_or_else(|| json!(format!("client-{}", NEXT.fetch_add(1, Ordering::Relaxed))));
        request["id"] = id.clone();
        request["v"] = json!(VERSION);
        writeln!(self.child.stdin.as_mut().unwrap(), "{request}").unwrap();
        let start = Instant::now();
        loop {
            let line = self
                .rx
                .recv_timeout(LIMIT.saturating_sub(start.elapsed()))
                .unwrap_or_else(|error| panic!("no reply for {request}: {error}"));
            let frame: Frame =
                serde_json::from_str(&line).unwrap_or_else(|error| panic!("{error}: {line}"));
            assert_eq!(frame.v, VERSION);
            let frame: Value = serde_json::from_str(&line).unwrap();
            if frame["type"] == "event" {
                assert!(start.elapsed() < LIMIT, "event flood waiting for {request}");
                continue;
            }
            assert_eq!(frame["id"], id, "wrong correlation for {request}: {frame}");
            return frame;
        }
    }

    fn read(&mut self, op: &str) -> Value {
        let frame = self.ask(json!({"op":op}));
        assert_eq!(frame["type"], "snapshot", "{frame}");
        frame["snapshot"].clone()
    }

    fn accept(&mut self, request: Value) -> Value {
        let frame = self.ask(request.clone());
        assert_eq!(frame["type"], "receipt", "{request} -> {frame}");
        frame
    }

    fn reject(&mut self, request: Value) -> Value {
        let frame = self.ask(request.clone());
        assert_eq!(frame["type"], "error", "{request} -> {frame}");
        frame
    }

    fn quit(&mut self) {
        let snapshot = self.read("snapshot");
        self.accept(json!({"op":"quit","target":main_target(&snapshot)}));
        assert!(self.exit().success());
    }
}

fn main_target(snapshot: &Value) -> &Value {
    &snapshot["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|agent| agent["target"]["task_id"] == "main")
        .unwrap()["target"]
}

fn stale_actions(host: &mut Host, target: &Value) {
    for op in ["open", "stop", "resume", "cleanup", "retire", "send"] {
        let request = if op == "send" {
            json!({"op":op,"mode":"queue","target":target,"text":"wrong recipient"})
        } else {
            json!({"op":op,"target":target})
        };
        let reply = host.reject(request);
        assert_eq!(reply["code"], "stale_target", "{op}: {reply}");
    }
}

#[test]
fn foreground_is_exclusive_and_does_not_autostart_or_reuse_old_authority() {
    let lab = Lab::new();
    let mut host = lab.launch();
    let first = host.read("hello");
    assert_eq!(first["service"], "foreground");
    assert_eq!(first["read_only"], false);
    let original = main_target(&first);
    assert!(original["turn_id"].is_null());
    assert!(
        first["providers"]
            .as_array()
            .unwrap()
            .iter()
            .all(|p| p["state"] != "connected")
    );
    assert!(!lab.launch().exit().success(), "second owner started");
    assert_eq!(original, main_target(&host.read("snapshot")));
    host.quit();
    let mut next = lab.launch();
    let second = next.read("hello");
    assert_eq!(second["home_id"], first["home_id"]);
    assert_ne!(second["owner_id"], first["owner_id"]);
    assert!(main_target(&second)["epoch"].as_u64().unwrap() > original["epoch"].as_u64().unwrap());
    stale_actions(&mut next, original);
    assert_eq!(main_target(&second), main_target(&next.read("snapshot")));
    assert!(lab.controls.read_dir().unwrap().next().is_none());
    next.quit();
}

#[test]
fn simultaneous_launchers_admit_a_single_writer() {
    let lab = Lab::new();
    let mut first = lab.launch();
    let mut second = lab.launch();
    let start = Instant::now();
    let owner = loop {
        match (
            first.child.try_wait().unwrap(),
            second.child.try_wait().unwrap(),
        ) {
            (Some(status), None) => {
                assert!(!status.success());
                break &mut second;
            }
            (None, Some(status)) => {
                assert!(!status.success());
                break &mut first;
            }
            (Some(a), Some(b)) => panic!("neither launcher won: {a}, {b}"),
            (None, None) => {
                assert!(
                    start.elapsed() < LIMIT,
                    "both host processes retained the same home"
                );
                thread::sleep(STEP);
            }
        }
    };
    assert_eq!(owner.read("hello")["read_only"], false);
    owner.quit();
}

// A controlled build can have all peers, only Codex (capacity), or none.
// Advertising their capabilities must not require the production OS.
#[cfg(all(feature = "host-fixtures", debug_assertions))]
#[test]
fn controlled_fixture_login_capabilities_follow_only_compile_time_pins() {
    let lab = Lab::new();
    let mut host = lab.launch();
    let snapshot = host.read("hello");
    let providers = snapshot["providers"].as_array().unwrap();
    for (id, pin) in [
        ("codex", option_env!("MULTPLX_TEST_CODEX_SHA256")),
        ("claude", option_env!("MULTPLX_TEST_CLAUDE_SHA256")),
        ("cursor", option_env!("MULTPLX_TEST_CURSOR_NODE_SHA256")),
    ] {
        let expected = option_env!("MULTPLX_TEST_CLI_PROFILE") == Some("1")
            && pin.is_some_and(|p| p.len() == 64 && p.bytes().all(|b| b.is_ascii_hexdigit()));
        let provider = providers.iter().find(|p| p["id"] == id).unwrap();
        assert_eq!(
            provider["supports_cli_login"] == true,
            expected,
            "{id} {provider}"
        );
        assert_ne!(provider["supports_private_login"], true);
        assert!(provider["account"].is_null());
        if !expected {
            let refusal = host.reject(json!({"op":"connect","provider":id,
                "auth_source":"cli","target":main_target(&snapshot)}));
            assert_eq!(refusal["code"], "unsupported", "{id}");
        }
    }
    assert!(lab.controls.read_dir().unwrap().next().is_none());
    host.quit();
}

#[cfg(not(all(feature = "host-fixtures", debug_assertions)))]
#[test]
fn regular_host_does_not_adopt_a_controlled_peer() {
    let lab = Lab::new();
    let mut host = lab.launch();
    let snapshot = host.read("hello");
    for provider in snapshot["providers"].as_array().unwrap() {
        let eligible = provider["supports_cli_login"] == true;
        assert_ne!(provider["supports_private_login"], true);
        if matches!(provider["id"].as_str(), Some("codex" | "cursor" | "claude")) {
            assert_eq!(
                eligible,
                cfg!(all(target_os = "macos", target_arch = "aarch64"))
            );
        }
        if !eligible {
            let error=host.reject(json!({"op":"connect","provider":provider["id"],"auth_source":"cli","target":main_target(&snapshot)}));
            assert_eq!(error["code"], "unsupported");
        }
    }
    // The standalone test target can also run without building the peer.
    let candidate = std::env::var("MULTPLX_TEST_CODEX_PEER")
        .unwrap_or_else(|_| env!("CARGO_BIN_EXE_multplx-host").to_owned());
    let error = host.reject(json!({"op":"adopt_provider","provider":"codex",
        "path":candidate,"target":main_target(&snapshot)}));
    assert_ne!(error["code"], "invalid_request");
    host.reject(json!({"op":"connect","provider":"codex","target":main_target(&snapshot),"auth_source":"private"}));
    assert!(
        host.read("snapshot")["providers"]
            .as_array()
            .unwrap()
            .iter()
            .all(|p| p["state"] != "connected")
    );
    assert!(lab.controls.read_dir().unwrap().next().is_none());
    host.quit();
}

#[cfg(all(feature = "host-fixtures", debug_assertions))]
#[path = "host_e2e/controlled.rs"]
mod controlled;

#[cfg(all(feature = "host-fixtures", debug_assertions))]
#[path = "host_e2e/ui_discovery.rs"]
mod ui_discovery;
