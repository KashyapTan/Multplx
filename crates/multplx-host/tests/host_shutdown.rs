//! Exercise the actual private helper against a disposable, manifest-bound
//! test bundle. This verifies ownership and shutdown, not code signing.
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};

struct PrivateClient {
    _temporary: tempfile::TempDir,
    application: PathBuf,
    child: Child,
    output: mpsc::Receiver<Value>,
}

impl Drop for PrivateClient {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl PrivateClient {
    fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let contents = root.join("Test.app/Contents");
        let mac = contents.join("MacOS");
        fs::create_dir_all(&mac).unwrap();
        fs::create_dir(contents.join("Resources")).unwrap();
        let binary = mac.join("multplx-host");
        fs::copy(env!("CARGO_BIN_EXE_multplx-host"), &binary).unwrap();
        let application = mac.join("Multplx");
        fs::write(&application, b"client").unwrap();
        fs::write(mac.join("MultplxService"), b"service").unwrap();
        let hash = |path: &str| format!("{:x}", Sha256::digest(fs::read(mac.join(path)).unwrap()));
        let manifest = json!({"channel":"testing","identifier":"com.kashyaptan.multplx.tests",
            "version":"1","build":1,"protocolMin":1,"protocolMax":1,"schemaMin":1,"schemaMax":1,
            "files":{"MacOS/multplx-host":hash("multplx-host"),"MacOS/MultplxService":hash("MultplxService")}});
        fs::write(
            contents.join("Resources/RuntimeManifest.json"),
            manifest.to_string(),
        )
        .unwrap();
        let mut child = Command::new(binary)
            .env_clear()
            .current_dir(&root)
            .arg("--home")
            .arg(root.join("workspace"))
            .arg("--stdio")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, output) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if tx.send(serde_json::from_str(&line).unwrap()).is_err() {
                    break;
                }
            }
        });
        Self {
            _temporary: dir,
            application,
            child,
            output,
        }
    }

    fn call(&mut self, mut request: Value) -> Value {
        request["v"] = json!(1);
        writeln!(self.child.stdin.as_mut().unwrap(), "{request}").unwrap();
        loop {
            let frame = self.output.recv_timeout(Duration::from_secs(15)).unwrap();
            if frame["type"] != "event" {
                assert_eq!(frame["id"], request["id"]);
                return frame;
            }
        }
    }
}

#[test]
fn only_the_current_idle_bundle_can_exit_for_an_update() {
    let mut host = PrivateClient::start();
    let snapshot = host.call(json!({"id":"hello","op":"hello"}))["snapshot"].clone();
    let target = &snapshot["agents"][0]["target"];
    let quit =
        json!({"op":"quit_for_update","id":"update","target":target,"cursor":snapshot["cursor"]});
    let receipt = host.call(quit);
    assert_eq!(receipt["status"], "saved", "{receipt}");
    assert!(matches!(
        host.output.recv_timeout(Duration::from_secs(10)),
        Err(mpsc::RecvTimeoutError::Disconnected)
    ));
    assert!(host.child.wait().unwrap().success());
}

#[test]
fn new_work_and_replaced_clients_revoke_update_shutdown() {
    let mut host = PrivateClient::start();
    let snapshot = host.call(json!({"id":"hello","op":"hello"}))["snapshot"].clone();
    let target = &snapshot["agents"][0]["target"];
    let send = host
        .call(json!({"id":"work","op":"send","target":target,"mode":"queue","text":"Do not drop"}));
    assert_eq!(send["status"], "saved");
    for (id, cursor, code) in [
        ("old", &snapshot["cursor"], "stale_target"),
        ("unsettled", &send["cursor"], "invalid_state"),
    ] {
        let refused =
            host.call(json!({"op":"quit_for_update","id":id,"target":target,"cursor":cursor}));
        assert_eq!(refused["code"], code, "{refused}");
    }
    let queued = host.call(json!({"op":"snapshot","id":"queued"}));
    let item = &queued["snapshot"]["agents"][0]["queue"][0];
    assert_eq!(item["text"], "Do not drop");
    let deleted =
        host.call(json!({"id":"delete","op":"delete","target":target,"item_id":item["id"]}));
    fs::write(&host.application, b"replacement client").unwrap();
    let stale = host.call(
        json!({"op":"quit_for_update","id":"changed","target":target,"cursor":deleted["cursor"]}),
    );
    assert_eq!(stale["code"], "stale_target", "{stale}");
    let fresh = host.call(json!({"op":"snapshot","id":"fresh"}));
    let refused=host.call(json!({"op":"quit_for_update","id":"changed2","target":target,"cursor":fresh["snapshot"]["cursor"]}));
    assert_eq!(refused["code"], "invalid_state", "{refused}");
}
