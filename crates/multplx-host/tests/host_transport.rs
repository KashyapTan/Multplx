//! Exercise real inherited pipes and the exclusive workspace lease.
//! No provider installation, account or network is required.
use multplx_host::protocol::VERSION;
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

const LIMIT: Duration = Duration::from_secs(15);

struct Host(Child);

impl Host {
    fn launch(root: &Path) -> Self {
        let child = Command::new(env!("CARGO_BIN_EXE_multplx-host"))
            .env_clear()
            .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|p| ("LLVM_PROFILE_FILE", p)))
            .env("HOME", root)
            .env("MULTPLX_LIBRARY_FIXTURE_HOME", root)
            .env("PATH", root.join("no-tools"))
            .current_dir(root)
            .arg("--home")
            .arg(root.join("workspace"))
            .arg("--stdio")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        Self(child)
    }

    fn status(&mut self) -> i32 {
        let start = Instant::now();
        loop {
            if let Some(exit) = self.0.try_wait().unwrap() {
                return exit.code().expect("unexpected signal");
            }
            assert!(start.elapsed() < LIMIT, "host did not exit");
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn send(&mut self, request: Value) {
        writeln!(self.0.stdin.as_mut().unwrap(), "{request}").unwrap();
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn a_burst_survives_a_slow_viewer_and_lease_contention() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut host = Host::launch(&root);
    let out = host.0.stdout.take().unwrap();
    let (resume, gate) = mpsc::channel();
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        for line in BufReader::new(out).lines().map_while(Result::ok) {
            let frame = serde_json::from_str::<Value>(&line).unwrap();
            if frame["type"] == "event" {
                continue;
            }
            let first = frame["id"] == "open";
            if tx.send(frame).is_err() || (first && gate.recv_timeout(LIMIT).is_err()) {
                break;
            }
        }
    });
    host.send(json!({"v":VERSION,"id":"open","op":"hello"}));
    let open = rx.recv_timeout(LIMIT).unwrap();
    assert_eq!(open["type"], "snapshot");
    let owner = &open["snapshot"]["owner_id"];
    let home = &open["snapshot"]["home_id"];

    // Queue more replies than both the OS pipe and the bounded writer
    // mailbox can hold. The input writer can apply backpressure too.
    let mut input = host.0.stdin.take().unwrap();
    let writer = thread::spawn(move || {
        for n in 0..512 {
            writeln!(
                input,
                "{}",
                json!({"v":VERSION,"id":format!("p{n}"),"op":"health"})
            )
            .unwrap();
        }
        input
    });
    assert_eq!(Host::launch(&root).status(), 75);
    resume.send(()).unwrap();
    let end = Instant::now() + LIMIT;
    for n in 0..512 {
        let frame = rx
            .recv_timeout(end.saturating_duration_since(Instant::now()))
            .unwrap();
        assert_eq!(frame["id"], format!("p{n}"));
        assert_eq!(&frame["value"]["owner_id"], owner);
        assert_eq!(&frame["value"]["home_id"], home);
    }
    host.0.stdin = Some(writer.join().unwrap());
    host.send(json!({"v":VERSION,"id":"quit","op":"quit","target":open["snapshot"]["agents"][0]["target"]}));
    assert_eq!(rx.recv_timeout(LIMIT).unwrap()["status"], "saved");
    assert_eq!(host.status(), 0);
}

#[test]
fn a_truncated_frame_or_closed_output_releases_the_owner() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let mut first = Host::launch(&root);
    first.0.stdin.take().unwrap().write_all(b"{").unwrap();
    assert_eq!(first.status(), 76);
    let mut second = Host::launch(&root);
    drop(second.0.stdout.take());
    second.send(json!({"v":VERSION,"op":"hello","id":"open"}));
    assert_eq!(second.status(), 74);
}
