//! Opt-in real Codex app-server check. No real login, external inference
//! service, home, project, credentials or model. Use absolute executable
//! paths in MX_TEST_CODEX and (optionally) MX_TEST_CODEX_NEXT.
use multplx_host::providers::*;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    io::{BufRead, BufReader, Read, Write},
    net::TcpListener,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};

fn responses(listener: TcpListener, changed: bool) {
    for (i, exchange) in listener.incoming().take(3).enumerate() {
        let mut conn = BufReader::new(exchange.unwrap());
        conn.get_ref()
            .set_read_timeout(Some(Duration::from_secs(8)))
            .unwrap();
        let mut size = 0;
        let mut headers = String::new();
        while !headers.ends_with("\r\n\r\n") {
            assert_ne!(conn.read_line(&mut headers).unwrap(), 0);
        }
        assert!(headers.starts_with("POST /v1/responses "));
        for l in headers.lines() {
            if let Some(n) = l.to_lowercase().strip_prefix("content-length: ") {
                size = n.parse().unwrap()
            }
        }
        assert!(size > 0 && size < 1024 * 1024);
        let mut body = vec![0; size];
        conn.read_exact(&mut body).unwrap();
        let wire = String::from_utf8(body).unwrap();
        assert!(wire.contains("mx_inspect"));
        if changed {
            let request: Value = serde_json::from_str(&wire).unwrap();
            assert_eq!(
                request["reasoning"]["effort"],
                if i == 2 { "high" } else { "medium" }
            );
        }
        if i == 2 {
            assert!(wire.contains("Revised assignment"));
        }
        assert!(!wire.contains("spawn_agent"));
        let item = match i {
            0 => {
                json!({"type":"function_call","id":"f1","name":"mx_inspect","call_id":"one","arguments":"{}"})
            }
            1 => json!({"type":"function_call","id":"f2","name":"exec_command","call_id":"two",
                "arguments":json!({"cmd":"echo isolated","sandbox_permissions":"require_escalated","justification":"Permit fixture?"}).to_string()}),
            _ => {
                json!({"type":"message","id":"answer","role":"assistant","content":[{"type":"output_text","text":"fresh"}]})
            }
        };
        let out = conn.get_mut();
        write!(
            out,
            "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/event-stream\r\n\r\n"
        )
        .unwrap();
        for frame in [
            json!({"type":"response.created","response":{"id":format!("response{i}")}}),
            json!({"type":"response.output_item.done","item":item}),
            json!({"type":"response.completed","response":{"id":format!("response{i}"),"usage":{"input_tokens":12,"output_tokens":3,"total_tokens":15}}}),
        ] {
            writeln!(
                out,
                "event: {}\ndata: {frame}\n",
                frame["type"].as_str().unwrap()
            )
            .unwrap();
        }
    }
}

fn version(path: &Path, home: &Path) -> String {
    let result = Command::new(path)
        .arg("--version")
        .env_clear()
        .env("HOME", home)
        .env("CODEX_HOME", home)
        .current_dir(home)
        .output()
        .unwrap();
    String::from_utf8(result.stdout)
        .unwrap()
        .trim()
        .strip_prefix("codex-cli ")
        .unwrap()
        .into()
}

struct Server(Child);
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn exercise(cfg: &mut Config, port: u16) {
    let mut adapter = codex::new(cfg).unwrap();
    let mock = port != 0;
    let shared = cfg.existing_codex.is_some();
    let resume = cfg.resume.is_some();
    let mut cmd = Command::new(&cfg.executable);
    cmd.args(adapter.args())
        .current_dir(&cfg.home)
        .env_clear()
        .env("HOME", &cfg.home)
        .envs(adapter.env());
    if mock {
        for flag in [
            "model_provider=\"fixture\"",
            "model_providers.fixture.name=\"fixture\"",
            &format!("model_providers.fixture.base_url=\"http://127.0.0.1:{port}/v1\""),
            "model_providers.fixture.wire_api=\"responses\"",
            "model_providers.fixture.requires_openai_auth=false",
        ] {
            cmd.args(["-c", flag]);
        }
    }
    let mut server = Server(
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let mut stdin = server.0.stdin.take().unwrap();
    let stdout = server.0.stdout.take().unwrap();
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
    let mut queue = VecDeque::from([Input::Open]);
    let mut bound = String::new();
    let mut turn = String::new();
    let mut saw_call = false;
    let mut saw_permission = false;
    let mut saw_final = false;
    let mut saw_server = false;
    let mut submissions = 0;
    let mut resumes = 0;
    let mut done = false;
    let mut previous = String::new();
    while !done {
        let input = if let Some(i) = queue.pop_front() {
            i
        } else {
            let mut v = rx
                .recv_timeout(Duration::from_secs(12))
                .expect("missing Codex frame");
            // This translation exists only in the isolated test harness.
            // Verify the actual mock provider first. Production only accepts
            // OpenAI and refuses the signed-out account below.
            if mock {
                if v["result"]["config"].is_object() {
                    assert_eq!(v["result"]["config"]["model_provider"], "fixture");
                    v["result"]["config"]["model_provider"] = json!("openai");
                    if shared {
                        let providers = v["result"]["config"]["model_providers"]
                            .as_object_mut()
                            .unwrap();
                        assert_eq!(providers.len(), 1);
                        assert!(providers.remove("fixture").is_some());
                    }
                }
                if v["result"].get("account").is_some() {
                    assert!(v["result"]["account"].is_null());
                    v["result"] = json!({"account":{"type":"chatgpt"},"userId":"test","workspaceRouting":{"chatgptAccountId":"fixture"},"requiresOpenaiAuth":true});
                }
                for path in [
                    "/result/modelProvider",
                    "/result/thread/modelProvider",
                    "/params/thread/modelProvider",
                    "/params/threadSettings/modelProvider",
                ] {
                    if let Some(id) = v.pointer_mut(path) {
                        assert_eq!(*id, "fixture");
                        *id = json!("openai");
                    }
                }
            }
            previous = v["method"].as_str().unwrap_or(&previous).into();
            Input::Frame(v)
        };
        for action in adapter
            .handle(input)
            .unwrap_or_else(|e| panic!("{previous}: {e:?}"))
        {
            match action {
                Output::Send(mut v) => {
                    if let Some(method) = v["method"].as_str() {
                        previous = method.into()
                    }
                    match v["method"].as_str() {
                        Some("accountSession/list") if mock && shared => {
                            assert_eq!(v["params"]["refreshWorkspaceMetadata"], true);
                            queue.push_back(Input::Frame(json!({"id":v["id"],"result":{"activeSessionId":"one","sessions":[{
                                "sessionId":"one","isActive":true,"userId":"test","selectedWorkspaceAccountId":"fixture",
                                "workspaces":[{"accountId":"fixture","kind":"personal"}]
                            }]}})));
                            continue;
                        }
                        Some("account/rateLimits/read") if mock => {
                            queue.push_back(Input::Frame(json!({"id":v["id"],"result":{"ordinaryUsageAllowed":true,"accountId":"fixture","rateLimits":{"primary":{"usedPercent":10}}}})));
                            continue;
                        }
                        Some("thread/start") => {
                            assert!(mock && !resume);
                            v["params"]["modelProvider"] = json!("fixture");
                        }
                        Some("thread/resume") => {
                            assert!(mock && resume);
                            if cfg.apply_preferences {
                                assert_eq!(
                                    v["params"],
                                    json!({"threadId":cfg.resume,"excludeTurns":true,"permissions":"multplx-read-only","model":cfg.model,"config":{"model_reasoning_effort":cfg.effort}})
                                );
                            } else {
                                assert_eq!(
                                    v["params"],
                                    json!({"threadId":cfg.resume,"excludeTurns":true})
                                );
                            }
                            resumes += 1;
                        }
                        Some("turn/start") => {
                            assert!(mock);
                            submissions += 1;
                            assert_eq!(submissions, 1);
                        }
                        Some(
                            "turn/steer"
                            | "account/login/start"
                            | "account/logout"
                            | "accountSession/switch"
                            | "thread/list"
                            | "thread/search",
                        ) => panic!("unexpected request"),
                        _ => {}
                    }
                    writeln!(stdin, "{v}").unwrap();
                }
                Output::Event(e) => match e {
                    Event::SignedOut if !mock => done = true,
                    Event::Account(id) => cfg.account = Some(id),
                    Event::McpStatus(rows) => {
                        assert!(mock && !saw_server);
                        assert_eq!(rows.len(), 1);
                        assert_eq!(rows[0].status, "active");
                        assert_eq!(rows[0].name, "example");
                        assert_eq!(rows[0].tools, ["sample"]);
                        saw_server = true;
                    }
                    Event::Blocked(e) => panic!("Blocked by {e}"),
                    Event::Ready { session, .. } => {
                        assert_eq!(saw_server, !shared);
                        if resume {
                            assert_eq!(Some(&session), cfg.resume.as_ref())
                        }
                        bound = session;
                        queue.push_back(Input::Start {
                            id: format!("msg-{resume}"),
                            text: "fixture".into(),
                        });
                    }
                    Event::Started { turn: id } => turn = id,
                    Event::Call { id, name, .. } => {
                        assert_eq!((&*id, &*name), ("one", "mx_inspect"));
                        saw_call = true;
                        queue.push_back(Input::ToolResult {
                            id,
                            result: json!({"ok":true}),
                            error: false,
                        });
                    }
                    Event::Permission { .. } => {
                        saw_permission = true;
                        queue.push_back(Input::Interrupt {
                            session: bound.clone(),
                            turn: turn.clone(),
                        });
                    }
                    Event::Final { text, .. } | Event::FinalAnswer { text, .. } => {
                        saw_final = text == "fresh"
                    }
                    Event::Ended { status, .. } => {
                        assert_eq!(
                            status,
                            if resume {
                                End::Completed
                            } else {
                                End::Interrupted
                            }
                        );
                        done = true;
                    }
                    _ => {}
                },
                _ => panic!("unexpected stdin close"),
            }
        }
    }
    drop(stdin);
    assert!(server.0.wait().unwrap().success());
    if mock {
        assert_eq!((resumes, submissions), (usize::from(resume), 1));
        assert_eq!(
            (saw_call, saw_permission, saw_final),
            (!resume, !resume, resume)
        );
        cfg.resume = Some(bound);
    }
}

#[test]
#[ignore = "requires explicit MX_TEST_CODEX absolute executable, local synthetic inference only"]
fn local_codex_approval_stop_and_same_thread_resume() {
    run_case(false, false);
    run_case(true, false);
}

#[test]
#[ignore = "requires explicit MX_TEST_CODEX and only a temporary synthetic CLI profile"]
fn local_codex_profile_preserves_prior_settings_and_resumes_own_thread() {
    run_case(true, true);
}

fn run_case(changed: bool, shared: bool) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let home = root.join("provider");
    let cwd = root.join("checkout");
    std::fs::create_dir(&home).unwrap();
    std::fs::create_dir(&cwd).unwrap();
    std::fs::create_dir(cwd.join(".git")).unwrap();
    let executable = PathBuf::from(std::env::var_os("MX_TEST_CODEX").unwrap());
    assert!(executable.is_absolute());
    let mut cfg = Config {
        provider: "codex".into(),
        version: version(&executable, &home),
        home,
        cwd,
        executable,
        writable: true,
        model: Some("gpt-6.2-sol".into()),
        instructions: "Act only inside this sample".into(),
        tools: vec![
            json!({"name":"mx_inspect","description":"inspect","inputSchema":{"type":"object","properties":{}}}),
        ],
        ..Config::default()
    };
    const PRIOR: &str = "model_reasoning_effort=\"medium\"\n[projects.\"/synthetic/unrelated\"]\ntrust_level=\"trusted\"\n";
    let cli = root.join("existing");
    if shared {
        std::fs::create_dir(&cli).unwrap();
        std::fs::write(cli.join("config.toml"), PRIOR).unwrap();
        std::fs::create_dir(cli.join("sessions")).unwrap();
        std::fs::write(cli.join("sessions/fixture"), "unrelated synthetic session").unwrap();
        cfg.codex_home = Some(cli.clone());
        cfg.codex_store = Some("file".into());
        cfg.existing_codex = Some("a".repeat(64));
        cfg.account = Some(format!(
            "cli:{:x}",
            Sha256::digest(
                json!([
                    "codex",
                    "openai",
                    "chatgpt",
                    "cli",
                    cfg.existing_codex,
                    "test",
                    "fixture"
                ])
                .to_string()
            )
        ));
    } else {
        let approved = fixture(&root);
        cfg.probe = true;
        exercise(&mut cfg, 0);
        cfg.probe = false;
        assert!(!root.join("mcp.events").exists());
        cfg.account = Some(format!(
            "{:x}",
            Sha256::digest(json!(["codex", "openai", "chatgpt", "test", "fixture"]).to_string())
        ));
        cfg.mcp_servers = vec![approved];
    }
    if changed {
        cfg.effort = Some("medium".into());
    }
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = thread::spawn(move || responses(listener, changed));
    exercise(&mut cfg, port);
    cfg.instructions = "Revised assignment".into();
    if changed {
        cfg.effort = Some("high".into());
        cfg.apply_preferences = true;
        cfg.writable = false;
    }
    if let Some(path) = std::env::var_os("MX_TEST_CODEX_NEXT") {
        cfg.executable = PathBuf::from(path);
        assert!(cfg.executable.is_absolute());
        cfg.version = version(&cfg.executable, &cfg.home);
    }
    exercise(&mut cfg, port);
    server.join().unwrap();
    let config = std::fs::read_to_string(cfg.home.join("config.toml")).unwrap_or_default();
    assert!(!config.contains("trust_level"));
    assert!(!config.contains("mcp_servers"));
    if shared {
        assert_eq!(
            std::fs::read_to_string(cli.join("config.toml")).unwrap(),
            PRIOR
        );
        assert_eq!(
            std::fs::read_to_string(cli.join("sessions/fixture")).unwrap(),
            "unrelated synthetic session"
        );
        assert!(!root.join("mcp.events").exists());
        return;
    }
    let log = std::fs::read_to_string(root.join("mcp.events")).unwrap();
    assert_eq!(log.lines().filter(|&line| line == "launched").count(), 2);
    assert_eq!(log.lines().filter(|&line| line == "tools/list").count(), 2);
    assert!(!log.contains("tools/call"));
}

// One fixture subprocess per explicit launch. A broad inventory RPC would
// create additional connections, which the marker assertion detects.
fn fixture(root: &Path) -> ApprovedServer {
    use std::os::unix::fs::PermissionsExt;
    let path = root.join("mcp-fixture");
    let body = r#"#!/usr/bin/python3 -I
import json,sys,pathlib
def mark(m):
 with (pathlib.Path(__file__).parent/'mcp.events').open('a') as f:f.write(m+'\n')
mark('launched')
for line in sys.stdin:
 req=json.loads(line)
 method=req.get('method','')
 mark(method)
 if 'id' not in req:continue
 if method=='initialize':result={'protocolVersion':req['params']['protocolVersion'],'capabilities':{'tools':{}},'serverInfo':{'name':'fixture','version':'1'}}
 elif method=='tools/list':result={'tools':[{'name':'sample','description':'test only','inputSchema':{'type':'object','properties':{}}}]}
 elif method=='resources/list':result={'resources':[]}
 elif method=='resources/templates/list':result={'resourceTemplates':[]}
 else:result={}
 print(json.dumps({'jsonrpc':'2.0','id':req['id'],'result':result}),flush=True)
"#;
    std::fs::write(&path, body).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700)).unwrap();
    ApprovedServer {
        name: "example".into(),
        revision: "a".repeat(32),
        entry: json!({"command":path,"args":[]}),
        executable_sha256: Some(format!("{:x}", Sha256::digest(body))),
    }
}
