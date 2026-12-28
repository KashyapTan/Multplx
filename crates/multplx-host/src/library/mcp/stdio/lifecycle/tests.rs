use super::*;
use crate::protocol::SessionCredentials;
use serde_json::json;
use std::{fs, os::unix::fs::PermissionsExt};

const SERVER: &str = r#"#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
root = Path(__file__).parent
assert os.getcwd() == str(root)
assert os.environ["EXAMPLE_TOKEN"] == "synthetic-value"
assert os.environ.get("USER") is None and os.environ["HOME"] != str(root)
seen = set()
def record(text):
    with open(root / 'events', 'a') as out: print(text, file=out)
record('start')
for line in sys.stdin:
    msg = json.loads(line)
    method = msg["method"]
    record(method)
    if "id" not in msg: continue
    assert msg["id"] not in seen
    seen.add(msg["id"])
    if method == "initialize":
        if (root / 'hang').exists():
            (root / 'pid').write_text(str(os.getpid()))
            import time
            time.sleep(60)
        result = dict(protocolVersion='2025-06-18', capabilities=dict(tools={}))
    elif method == "tools/list":
        result = dict(tools=[dict(name='send', inputSchema=dict(type='object'))])
    elif method == "tools/call":
        if (root / 'crash').exists(): sys.exit(0)
        result = dict(content=[dict(type='text', text='ok')])
    else:
        raise AssertionError(method)
    print(json.dumps(dict(jsonrpc='2.0', id=msg["id"], result=result)), flush=True)
record('stop')
"#;

struct Fixture {
    _dir: tempfile::TempDir,
    home: PathBuf,
    root: PathBuf,
}

fn wait(check: impl Fn() -> bool) {
    let until = Instant::now() + Duration::from_secs(8);
    while !check() {
        assert!(Instant::now() < until, "local MCP did not settle");
        thread::sleep(Duration::from_millis(10));
    }
}

impl Fixture {
    fn new(binding: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let home = root.join("workspace");
        crate::store::private_directory(&home).unwrap();
        let source = library::user_home(&home).unwrap().join(".codex");
        fs::create_dir_all(&source).unwrap();
        let script = root.join("peer.py");
        fs::write(&script, SERVER).unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(
            source.join("config.toml"),
            format!(
                "[mcp_servers.local]\ncommand='{}'\ncwd='{}'\n{binding}\n",
                script.display(),
                root.display()
            ),
        )
        .unwrap();
        Self {
            _dir: dir,
            home,
            root,
        }
    }

    fn action(&self, action: Value) -> Value {
        library::execute(&self.home, None, &serde_json::from_value(action).unwrap()).unwrap()
    }

    fn apply(&self, enabled: bool, autostart: bool) -> (String, String) {
        let item = &self.action(json!({"kind":"library_scan"}))["items"][0];
        assert!(item["blocked"].is_null(), "{item}");
        self.action(json!({"kind":"library_apply","choices":[{
            "id":item["id"],"revision":item["revision"],"enabled":enabled,
            "autostart":autostart,"roles":["researcher"],"providers":["claude"],
            "approve_environment":true
        }]}));
        let saved = &self.action(json!({"kind":"library_list"}))["items"][0];
        (
            saved["id"].as_str().unwrap().into(),
            saved["revision"].as_str().unwrap().into(),
        )
    }

    fn count(&self, event: &str) -> usize {
        fs::read_to_string(self.root.join("events"))
            .unwrap_or_default()
            .lines()
            .filter(|line| *line == event)
            .count()
    }

    fn request(&self, recipient: &str, digest: Option<&str>) -> Result<Value, String> {
        let item = library::approved(&self.home, None, "claude", "researcher")?
            .pop()
            .ok_or(CHANGED)?;
        assert!(item.autostart);
        let library::Payload::Mcp(server) = &item.payload else {
            panic!()
        };
        let args = json!({});
        mcp::invoke(
            &self.home,
            (&item.id, &item.revision, Some(recipient)),
            server,
            digest.map_or(
                mcp::Request::List {
                    query: None,
                    cursor: None,
                },
                |d| mcp::Request::Call("send", &args, d),
            ),
            &|| false,
            &|| library::auth_target(&self.home, &item.id, &item.revision).map(drop),
        )
        .map(|output| output.value)
    }
}

#[test]
fn no_launch_without_opt_in_and_credentials_then_reuse_one_grant_only() {
    let f = Fixture::new("env_vars=['EXAMPLE_TOKEN']");
    f.apply(true, false);
    let _owner = LocalServers::start(&f.home).unwrap();
    assert!(LocalServers::start(&f.home).is_none());
    let (id, rev) = f.apply(true, true);
    wait(|| startup_status(&f.home, &id, &rev).contains("EXAMPLE_TOKEN"));
    assert_eq!(f.count("start"), 0);
    let credentials = SessionCredentials(BTreeMap::from([(
        "EXAMPLE_TOKEN".into(),
        "synthetic-value".into(),
    )]));
    secrets::prepare(&f.home, id.clone(), rev.clone(), credentials, vec![]).unwrap()().unwrap();
    wait(|| startup_status(&f.home, &id, &rev) == "Running");
    // A late catalog wake and credential wake for the same committed
    // binding must not replace an already initialized server.
    catalog_changed(&f.home, &id, Some(&rev));
    refresh(&f.home, &id);
    assert_eq!(f.count("tools/list"), 0);
    assert_eq!(f.count("tools/call"), 0);
    let list = f.request("first", None).unwrap();
    let digest = list["tools"][0]["schema_digest"].as_str().unwrap();
    let result = f.request("first", Some(digest)).unwrap();
    assert_eq!(result["content"][0]["text"], "ok");
    assert_eq!(f.count("tools/list"), 2);
    assert_eq!(f.count("initialize"), 1);
    f.request("second", None).unwrap();
    assert_eq!(f.count("start"), 2);
    assert_eq!(f.count("stop"), 1);
    secrets::revoke(&f.home, &id, &rev);
    wait(|| f.count("stop") == 2);
    assert!(f.request("second", None).is_err());
    assert_eq!(f.count("start"), 2);
}

#[test]
fn crash_does_not_replay_and_restart_rechecks_the_program() {
    let f = Fixture::new("env={EXAMPLE_TOKEN='synthetic-value'}");
    let (id, rev) = f.apply(true, true);
    assert_eq!(f.count("start"), 0);
    let owner = LocalServers::start(&f.home).unwrap();
    wait(|| startup_status(&f.home, &id, &rev) == "Running");
    let list = f.request("first", None).unwrap();
    let digest = list["tools"][0]["schema_digest"].as_str().unwrap();
    fs::write(f.root.join("crash"), "").unwrap();
    assert!(
        f.request("first", Some(digest))
            .unwrap_err()
            .contains("may have run")
    );
    f.request("first", None).unwrap();
    assert_eq!(f.count("start"), 2);
    assert_eq!(f.count("tools/call"), 1);
    drop(owner);
    assert_eq!(f.count("stop"), 1);
    let owner = LocalServers::start(&f.home).unwrap();
    wait(|| f.count("start") == 3);
    f.apply(false, false);
    wait(|| f.count("stop") == 2);
    f.apply(true, true);
    wait(|| f.count("start") == 4);
    fs::write(f.root.join("peer.py"), format!("{SERVER}\n# changed")).unwrap();
    wait(|| f.count("stop") == 3);
    assert!(f.request("first", None).is_err());
    drop(owner);
    assert_eq!(f.count("start"), 4);
}

#[test]
fn quitting_during_initialize_reaps_the_unresponsive_child() {
    let f = Fixture::new("env={EXAMPLE_TOKEN='synthetic-value'}");
    fs::write(f.root.join("hang"), "").unwrap();
    f.apply(true, true);
    let owner = LocalServers::start(&f.home).unwrap();
    let pid = || fs::read_to_string(f.root.join("pid")).ok()?.parse().ok();
    wait(|| pid().is_some());
    let child = rustix::process::Pid::from_raw(pid().unwrap()).unwrap();
    let start = Instant::now();
    drop(owner);
    assert!(start.elapsed() < Duration::from_secs(5));
    assert!(rustix::process::test_kill_process(child).is_err());
    assert_eq!(f.count("tools/list"), 0);
}

#[test]
fn a_full_catalog_checks_only_active_inputs_and_retires_a_source_opt_out() {
    let f = Fixture::new("env={EXAMPLE_TOKEN='synthetic-value'}");
    let (id, rev) = f.apply(true, true);
    let mut catalog = disk::load(&f.home).unwrap();
    let template = serde_json::to_value(&catalog.saved[&id]).unwrap();
    for n in 1..library::LIMIT {
        let mut row: Record = serde_json::from_value(template.clone()).unwrap();
        row.copy.origin = format!("fixture-{n}");
        row.enabled = n % 2 == 0;
        row.autostart = false;
        let key = catalog.id(&row.copy, None).unwrap();
        row.revision = row.digest(&key).unwrap();
        catalog.saved.insert(key, row);
    }
    disk::save(&f.home, &catalog).unwrap();
    let owner = LocalServers::start(&f.home).unwrap();
    wait(|| startup_status(&f.home, &id, &rev) == "Running");
    assert_eq!(lock(&owner.pool.slots).len(), 1);
    let start = Instant::now();
    for _ in 0..100 {
        assert_eq!(owner.pool.check_idle(), 1);
    }
    eprintln!(
        "100 idle checks, 128 records, one active server: {:?}",
        start.elapsed()
    );
    assert_eq!(f.count("start"), 1);
    let config = library::user_home(&f.home)
        .unwrap()
        .join(".codex/config.toml");
    fs::write(config, "[mcp_servers.local]\nenabled=false\n").unwrap();
    wait(|| f.count("stop") == 1);
    assert_eq!(f.count("start"), 1);
}
