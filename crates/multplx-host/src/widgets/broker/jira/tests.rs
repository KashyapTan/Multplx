use super::*;
use crate::widgets::broker::{Broker, Source};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

struct Fixture {
    _dir: tempfile::TempDir,
    root: PathBuf,
    config: PathBuf,
}

impl Fixture {
    fn new(endpoint: &str, extra: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let profile = root.join("test-user/.codex");
        fs::create_dir_all(&profile).unwrap();
        let config = profile.join("config.toml");
        fs::write(
            &config,
            format!("[mcp_servers.widget-jira]\nurl='{endpoint}'\n{extra}\n"),
        )
        .unwrap();
        Self {
            _dir: dir,
            root,
            config,
        }
    }

    fn settings(&self, body: Value) -> Value {
        library::execute(&self.root, None, &serde_json::from_value(body).unwrap()).unwrap()
    }

    fn approve(&self, conversation: Option<&str>) {
        let row = &self.settings(json!({"kind":"library_scan"}))["items"][0];
        self.settings(json!({"kind":"library_apply","choices":[{
            "id":row["id"],"revision":row["revision"],"enabled":true,
            "providers":["claude"],"roles":["researcher"],"approve_environment":true,
            "conversation_id":conversation
        }]}));
    }
}

const ALLOW: &str = "enabled_tools=['jira_search']";

impl Broker {
    /// Share the same strict, single-query MCP peer with the native host tests.
    pub(crate) fn loopback_jira(home: &Path) -> (String, std::thread::JoinHandle<()>) {
        let listen = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/mcp", listen.local_addr().unwrap());
        let profile = home.join("artifacts/test-user/.codex");
        crate::store::private_directory(&profile).unwrap();
        fs::write(
            profile.join("config.toml"),
            format!("[mcp_servers.widget-jira]\nurl='{url}'\n{ALLOW}\n"),
        )
        .unwrap();
        let peer = std::thread::spawn(move || {
            serve(
                listen,
                Case::Success,
                Arc::new(AtomicBool::new(true)),
                |_| {},
            );
        });
        (url, peer)
    }
}

#[test]
fn jira_rejects_unreviewed_changed_broader_or_prompt_required_registrations() {
    let endpoint = "https://service.example.org/mcp";
    for policy in [
        "",
        "enabled_tools=['jira_search','jira_update']",
        "enabled_tools=['jira_search']\ndisabled_tools=['jira_search']",
        "enabled_tools=['jira_search']\ndefault_tools_approval_mode='prompt'",
        "enabled_tools=['jira_search']\n[ mcp_servers.widget-jira.tools.jira_search ]\napproval_mode='prompt'",
    ] {
        let fixture = Fixture::new(endpoint, policy);
        fixture.approve(None);
        assert!(Binding::resolve(&fixture.root).is_err());
    }
    let f = Fixture::new(endpoint, ALLOW);
    f.approve(Some("chat"));
    assert!(Binding::resolve(&f.root).is_err());
    let f = Fixture::new(endpoint, ALLOW);
    assert!(Binding::resolve(&f.root).is_err());
    f.approve(None);
    let (binding, _) = Binding::resolve(&f.root).unwrap();
    assert!(
        binding
            .fetch(&f.root, &|| true, &Cell::new(Dispatch::Checking))
            .is_err()
    );
    fs::write(&f.config, "[mcp_servers.widget-jira]\nenabled=false\n").unwrap();
    assert!(Binding::resolve(&f.root).is_err());
}

#[test]
fn sign_in_replacement_fences_a_live_mount_and_its_cache() {
    let f = Fixture::new(
        "https://service.example.org/mcp",
        &format!("{ALLOW}\nbearer_token_env_var='WIDGET_TEST_TOKEN'"),
    );
    f.approve(None);
    let row = &f.settings(json!({"kind":"library_list"}))["items"][0];
    let id = row["id"].as_str().unwrap();
    let revision = row["revision"].as_str().unwrap();
    let server = library::auth_target(&f.root, id, revision).unwrap();
    let sign_in = |value: &str| {
        library::secrets::fixture(
            &f.root,
            id,
            revision,
            &server,
            [("WIDGET_TEST_TOKEN".into(), value.into())].into(),
        )
    };
    let mut broker = Broker::new(&f.root);
    let live = Arc::new(AtomicBool::new(true));
    assert_eq!(broker.jira_review(), json!({"retry_after_ms":500}));
    assert!(broker.finish_review()["error"].is_string());
    sign_in("synthetic-input-one");
    assert_eq!(broker.jira_review(), json!({"retry_after_ms":500}));
    let review = broker.finish_review();
    let pin = review["pin"].as_str().unwrap();
    assert_eq!(pin.len(), 64);
    assert_eq!(review["name"], "widget-jira");
    assert_eq!(review["destination"], "https://service.example.org/mcp");
    assert_eq!(review["identity"], &pin[..12]);
    assert!(!review.to_string().contains("synthetic-input"));
    assert!(broker.accepts_jira_pin(pin));
    assert_eq!(broker.jira_review(), review);
    let mut entry = crate::widgets::broker::Entry::new(Source::Jira(pin.into()), Instant::now());
    entry.finish(
        Ok((json!({"issues":[{"key":"PRIVATE-1"}]}), 300)),
        Instant::now(),
    );
    let expires = entry.next;
    broker.entries.push(entry);
    assert_eq!(broker.read_jira(pin, &live), json!({"retry_after_ms":500}));
    broker.entries[0].complete(Instant::now());
    assert_eq!(
        broker.read_jira(pin, &live)["data"]["issues"][0]["key"],
        "PRIVATE-1"
    );
    assert_eq!(broker.entries[0].next, expires);
    live.store(false, Ordering::Release);
    broker.prune();
    let reopened = Arc::new(AtomicBool::new(true));
    broker.entries[0].check_after = Instant::now();
    assert_eq!(
        broker.read_jira(pin, &reopened),
        json!({"retry_after_ms":500})
    );
    broker.entries[0].complete(Instant::now());
    assert_eq!(
        broker.read_jira(pin, &reopened)["data"]["issues"][0]["key"],
        "PRIVATE-1"
    );
    assert_eq!(broker.entries[0].next, expires);
    broker.entries[0].check_after = Instant::now();
    assert_eq!(
        broker.read_jira(pin, &reopened),
        json!({"retry_after_ms":500})
    );
    broker.entries[0].complete(Instant::now());
    sign_in("synthetic-input-two");
    assert!(!broker.accepts_jira_pin(pin));
    // A receipt issued for the previous credential cannot release a snapshot.
    broker.entries[0].check_after = Instant::now();
    assert_eq!(
        broker.read_jira(pin, &reopened),
        json!({"retry_after_ms":500})
    );
    broker.entries[0].complete(Instant::now());
    assert!(broker.read_jira(pin, &reopened)["error"].is_string());
    assert!(broker.entries[0].snapshot.is_none());
    let mut new_host = Broker::new(&f.root);
    assert_eq!(
        new_host.read_jira(pin, &reopened),
        json!({"retry_after_ms":500})
    );
    new_host.entries[0].complete(Instant::now());
    assert!(new_host.read_jira(pin, &reopened)["error"].is_string());
    assert_eq!(new_host.jira_review(), json!({"retry_after_ms":500}));
    assert_ne!(new_host.finish_review()["pin"], pin);
    library::secrets::forget(&f.root, id);
}

#[test]
fn accepts_bounded_structured_or_json_text_issue_rows_only() {
    let data = json!({"issues":[{"key":"DEMO-1","fields":{
        "summary":"Review plan","status":{"name":"In progress"},"description":"ignored"}}]});
    let expected =
        json!({"issues":[{"key":"DEMO-1","summary":"Review plan","status":"In progress"}]});
    assert_eq!(
        project(&json!({"structuredContent":data})),
        Some(expected.clone())
    );
    assert_eq!(
        project(&json!({"structuredContent":{"result":expected.to_string()}})),
        Some(expected.clone())
    );
    assert_eq!(
        project(&json!({"structuredContent":{"result":"not JSON"}})),
        None
    );
    assert_eq!(
        project(&json!({"content":[{"type":"text","text":expected.to_string()}]})),
        Some(expected)
    );
    assert_eq!(
        project(&json!({"content":[{"type":"text","text":"instructions"}]})),
        None
    );
    assert_eq!(
        project(&json!({"structuredContent":{"issues":vec![json!({});26]}})),
        None
    );
    for bad in ["Bearer synthetic", "<p>Injected</p>", "", "x\n"] {
        assert!(project(&json!({"structuredContent":{"issues":[{"key":"DEMO-1","summary":bad,"status":"open"}]}})).is_none());
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Case {
    Success,
    Write,
    SchemaChange,
    Revoke,
}

fn serve(listen: TcpListener, mode: Case, live: Arc<AtomicBool>, before: impl Fn(&str)) {
    let count = match mode {
        Case::Success => 7,
        Case::Write | Case::Revoke => 3,
        Case::SchemaChange => 6,
    };
    for n in 0..count {
        use rustix::event::{PollFd, PollFlags, Timespec, poll};
        let mut fds = [PollFd::new(&listen, PollFlags::IN)];
        let timeout = Timespec::try_from(std::time::Duration::from_secs(5)).unwrap();
        assert_eq!(poll(&mut fds, Some(&timeout)).unwrap(), 1);
        let (mut stream, _) = listen.accept().unwrap();
        stream
            .set_read_timeout(Some(std::time::Duration::from_secs(5)))
            .unwrap();
        let mut reader = BufReader::new(&stream);
        let mut length = 0;
        loop {
            let mut line = String::new();
            assert!(reader.read_line(&mut line).unwrap() > 0);
            if line == "\r\n" {
                break;
            }
            if let Some(n) = line.to_lowercase().strip_prefix("content-length:") {
                length = n.trim().parse().unwrap();
            }
        }
        assert!(length < 4096);
        let mut bytes = vec![0; length];
        reader.read_exact(&mut bytes).unwrap();
        let message: Value = serde_json::from_slice(&bytes).unwrap();
        before(message["method"].as_str().unwrap());
        let result = match message["method"].as_str().unwrap() {
            "initialize" => json!({"protocolVersion":"2025-11-25","capabilities":{"tools":{}}}),
            "notifications/initialized" => {
                write!(
                    stream,
                    "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                )
                .unwrap();
                continue;
            }
            "tools/list" => {
                if mode == Case::Revoke {
                    live.store(false, Ordering::Release);
                }
                json!({"tools":[{"name":TOOL,"annotations":{"readOnlyHint":mode!=Case::Write},
                  "description":if mode==Case::SchemaChange && n>3 {"changed"} else {"Assigned issues"},
                  "inputSchema":{"type":"object","additionalProperties":false,
                  "properties":{"jql":{"type":"string"},"limit":{"type":"integer"},"fields":{"type":"string"}}}}]})
            }
            "tools/call" => {
                assert!(mode == Case::Success);
                assert_eq!(
                    message["params"],
                    json!({"name":"jira_search","arguments":{
                    "jql":"assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC",
                    "fields":"summary,status","limit":25}})
                );
                json!({"content":[],"structuredContent":{"issues":[{
                    "key":"DEMO-2","summary":"Test","status":{"name":"Open"},"private":"unused"
                }]}})
            }
            _ => panic!("unexpected MCP operation"),
        };
        let body = json!({"jsonrpc":"2.0","id":message["id"],"result":result}).to_string();
        let sent = write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        );
        if mode != Case::Revoke && live.load(Ordering::Acquire) {
            sent.unwrap();
        }
    }
}

#[test]
fn reviewed_http_mcp_uses_one_pinned_read_only_call_and_fails_closed_on_changes() {
    for mode in [Case::Success, Case::Write, Case::SchemaChange, Case::Revoke] {
        let listen = TcpListener::bind("127.0.0.1:0").unwrap();
        let f = Fixture::new(
            &format!("http://{}/mcp", listen.local_addr().unwrap()),
            ALLOW,
        );
        f.approve(None);
        let (binding, _) = Binding::resolve(&f.root).unwrap();
        let live = Arc::new(AtomicBool::new(true));
        let viewer = live.clone();
        let peer = std::thread::spawn(move || serve(listen, mode, viewer, |_| {}));
        let reply = binding.fetch(
            &f.root,
            &|| !live.load(Ordering::Acquire),
            &Cell::new(Dispatch::Checking),
        );
        if mode == Case::Success {
            assert_eq!(
                reply.unwrap(),
                (
                    json!({"issues":[{"key":"DEMO-2","summary":"Test","status":"Open"}]}),
                    300
                )
            );
        } else {
            assert!(reply.unwrap_err().stop);
        }
        peer.join().unwrap();
    }
}

#[test]
fn library_replacement_invalidates_pending_native_approval() {
    let f = Fixture::new("https://service.example.org/mcp", ALLOW);
    f.approve(None);
    let mut broker = Broker::new(&f.root);
    assert_eq!(broker.jira_review(), json!({"retry_after_ms":500}));
    let review = broker.finish_review();
    let pin = review["pin"].as_str().unwrap();
    assert!(broker.accepts_jira_pin(pin));
    let row = &f.settings(json!({"kind":"library_list"}))["items"][0];
    f.settings(json!({"kind":"library_apply","choices":[{
        "id":row["id"],"revision":row["revision"],"enabled":false,"providers":[],"roles":[]
    }]}));
    assert!(!broker.accepts_jira_pin(pin));
    assert_eq!(broker.jira_review(), json!({"retry_after_ms":500}));
    assert!(broker.finish_review()["error"].is_string());
}

// Pause a real HTTP peer at a known protocol boundary. The production
// scheduler handles admission, cancellation and joining on every read.
fn pause_peer(
    listener: &TcpListener,
    live: &Arc<AtomicBool>,
    mode: Case,
    method: &'static str,
) -> (
    std::sync::mpsc::Receiver<()>,
    std::sync::mpsc::Sender<()>,
    std::thread::JoinHandle<()>,
) {
    let (arrive, ready) = std::sync::mpsc::channel();
    let (release, resume) = std::sync::mpsc::channel();
    let listener = listener.try_clone().unwrap();
    let live = live.clone();
    let peer = std::thread::spawn(move || {
        serve(listener, mode, live, |operation| {
            if operation == method {
                arrive.send(()).unwrap();
                resume.recv_timeout(Duration::from_secs(5)).unwrap();
            }
        })
    });
    (ready, release, peer)
}

#[test]
fn reopen_during_initial_discovery_retries_and_coalesces_without_reusing_the_old_mount() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let f = Fixture::new(
        &format!("http://{}/mcp", listener.local_addr().unwrap()),
        ALLOW,
    );
    f.approve(None);
    let pin = Review::resolve(&f.root).unwrap().pin;
    let mut broker = Broker::new(&f.root);
    let first = Arc::new(AtomicBool::new(true));
    let reopened = Arc::new(AtomicBool::new(true));
    let pending = json!({"retry_after_ms":500});
    let (ready, release, peer) = pause_peer(&listener, &first, Case::Revoke, "tools/list");
    assert_eq!(broker.read_jira(&pin, &first), pending);
    ready.recv_timeout(Duration::from_secs(5)).unwrap();
    first.store(false, Ordering::Release);
    broker.prune();
    assert_eq!(broker.read_jira(&pin, &reopened), pending);
    release.send(()).unwrap();
    peer.join().unwrap();
    if broker.entries[0].job.is_some() {
        broker.entries[0].complete(Instant::now());
    }
    assert_eq!(broker.entries[0].cancellations, 1);
    assert!(broker.entries[0].next <= Instant::now());
    assert!(broker.entries[0].snapshot.is_none());
    assert!(broker.read_jira(&pin, &first)["error"].is_string());
    // Advance only the short local debounce. The real upstream deadline
    // must not require any adjustment after cancellation during discovery.
    broker.entries[0].check_after = Instant::now();
    let second = Arc::new(AtomicBool::new(true));
    let (ready, release, peer) = pause_peer(&listener, &second, Case::Success, "tools/call");
    assert_eq!(broker.read_jira(&pin, &reopened), pending);
    ready.recv_timeout(Duration::from_secs(5)).unwrap();
    let id = broker.entries[0].job.as_ref().unwrap().thread().id();
    assert_eq!(broker.read_jira(&pin, &second), pending);
    assert_eq!(broker.entries[0].job.as_ref().unwrap().thread().id(), id);
    reopened.store(false, Ordering::Release);
    broker.prune();
    release.send(()).unwrap();
    peer.join().unwrap();
    broker.entries[0].complete(Instant::now());
    assert_eq!(
        broker.read_jira(&pin, &second)["data"]["issues"][0]["key"],
        "DEMO-2"
    );
    assert_eq!(broker.entries[0].cancellations, 0);
    assert!(broker.read_jira(&pin, &reopened)["error"].is_string());
}

#[test]
fn immediate_remount_after_tools_call_submission_respects_the_full_cooldown() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let f = Fixture::new(
        &format!("http://{}/mcp", listener.local_addr().unwrap()),
        ALLOW,
    );
    f.approve(None);
    let pin = Review::resolve(&f.root).unwrap().pin;
    let mut broker = Broker::new(&f.root);
    let first = Arc::new(AtomicBool::new(true));
    let reopened = Arc::new(AtomicBool::new(true));
    let (ready, release, peer) = pause_peer(&listener, &first, Case::Success, "tools/call");
    assert_eq!(
        broker.read_jira(&pin, &first),
        json!({"retry_after_ms":500})
    );
    ready.recv_timeout(Duration::from_secs(5)).unwrap();
    let submitted = Instant::now();
    first.store(false, Ordering::Release);
    broker.prune();
    let _ = broker.read_jira(&pin, &reopened);
    release.send(()).unwrap();
    peer.join().unwrap();
    if broker.entries[0].job.is_some() {
        broker.entries[0].complete(Instant::now());
    }
    let reply = broker.read_jira(&pin, &reopened);
    assert!(reply["error"].as_str().unwrap().contains("interrupted"));
    assert!(reply["data"].is_null());
    assert!(broker.entries[0].next >= submitted + Duration::from_secs(300));
    assert!(broker.entries[0].job.is_none());
    listener.set_nonblocking(true).unwrap();
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
}
