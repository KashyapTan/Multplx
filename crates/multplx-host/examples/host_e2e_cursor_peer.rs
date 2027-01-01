//! Synthetic Cursor status + ACP. Only the host's own scoped MCP helper runs.
#[path = "host_e2e/account.rs"]
mod account;
#[path = "host_e2e/library.rs"]
mod library;

use account::{Trace, read, tool};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::{BufRead, BufReader, Write},
    path::Path,
    process::{self, Child, ChildStdout, Command, Stdio},
};

struct Bridge {
    helper: Child,
    output: BufReader<ChildStdout>,
}

impl Bridge {
    fn new(server: &Value, trace: &Trace) -> Self {
        assert_eq!(server["name"], "multplx");
        let command = Path::new(server["command"].as_str().unwrap());
        assert!(command.is_absolute() && command.ends_with("multplx-host"));
        assert_eq!(server["args"], json!(["--cursor-mcp"]));
        let mut cmd = Command::new(command);
        cmd.arg("--cursor-mcp").env_clear();
        for pair in server["env"].as_array().unwrap() {
            let key = pair["name"].as_str().unwrap();
            assert!(matches!(
                key,
                "MX_CURSOR_TOKEN" | "MX_CURSOR_OWNER" | "MX_CURSOR_SOCKET"
            ));
            cmd.env(key, pair["value"].as_str().unwrap());
        }
        let mut helper = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let output = BufReader::new(helper.stdout.take().unwrap());
        let mut bridge = Self { helper, output };
        bridge.request(json!({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}));
        bridge.send(json!({"jsonrpc":"2.0","method":"notifications/initialized","params":{}}));
        let listing =
            bridge.request(json!({"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}));
        if library::side_inventory(&listing["tools"]) {
            trace.record("side-inventory", json!(env::current_dir().unwrap()));
        }
        bridge
    }
    fn send(&mut self, v: Value) {
        writeln!(self.helper.stdin.as_mut().unwrap(), "{v}").unwrap();
    }
    fn request(&mut self, v: Value) -> Value {
        let id = v["id"].clone();
        self.send(v);
        let mut line = String::new();
        self.output.read_line(&mut line).unwrap();
        let reply: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(reply["id"], id);
        assert!(reply.get("error").is_none(), "{reply}");
        reply["result"].clone()
    }
}

impl Drop for Bridge {
    fn drop(&mut self) {
        self.helper.stdin.take();
        self.helper.wait().unwrap();
    }
}

fn reply(id: &Value, result: Value) {
    println!("{}", json!({"jsonrpc":"2.0","id":id,"result":result}));
}

fn update(trace: &Trace, value: Value) {
    println!(
        "{}",
        json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":trace.session,"update":value}})
    );
}

// A controlled test can hold either half of the cancellation barrier.
// Never wait indefinitely if the test host exits before releasing it.
fn wait_for_release(trace: &Trace, hold: &str) {
    use std::time::{Duration, Instant};
    let start = Instant::now();
    while trace.controls.join(hold).exists() {
        assert!(start.elapsed() < Duration::from_secs(15), "{hold}");
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn options(mode: &str, session: &str, controls: &[Value], model: &str) -> Value {
    let mut options = vec![
        json!({"id":"model","category":"model","type":"select","currentValue":model,"options":[{"value":model}]}),
        json!({"id":"mode","category":"mode","type":"select","currentValue":mode,"options":[{"value":"ask"},{"value":"agent"}]}),
    ];
    options.extend_from_slice(controls);
    json!({"sessionId":session,"configOptions":options})
}

// Only Trace::new's disposable adopted node may opt in to marker churn.
struct Running(std::path::PathBuf);

impl Running {
    fn start(trace: &Trace) -> Self {
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
        let dir = env::current_exe().unwrap().with_file_name(".running");
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&dir)
            .unwrap();
        assert!(dir.symlink_metadata().unwrap().is_dir());
        let file = dir.join(process::id().to_string());
        fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o644)
            .open(&file)
            .unwrap()
            .write_all(b"node|")
            .unwrap();
        fs::write(&file, b"cursor-agent|Fri Dec 25 10:11:12 2026").unwrap();
        trace.record("marker", json!(file));
        Self(file)
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        fs::remove_file(&self.0).unwrap();
    }
}

fn main() {
    let mut trace = Trace::new("cursor");
    assert!(Path::new(&env::var_os("HOME").unwrap()).ends_with("cli-profile"));
    assert!(env::var_os("CURSOR_CONFIG_DIR").is_none());
    assert_eq!(env::var("AGENT_CLI_CREDENTIAL_STORE").unwrap(), "file");
    let enterprise = trace.controls.join("enterprise").exists();
    library::check_environment(&trace.controls, "cursor");
    let mut args: Vec<_> = env::args().skip(1).collect();
    assert_eq!(
        env::current_exe().unwrap().with_file_name("index.js"),
        Path::new(&args[0])
    );
    let signed_out = trace.controls.join("signed-out");
    let expired = trace.controls.join("expired");
    if args[1..] == ["status", "--format", "json"] {
        account::expect_probe_eof();
        trace.record("status", json!({"borrowed":true,"email":trace.email()}));
        let signed_in = !signed_out.exists();
        let mut result = json!({"status":if signed_in{"authenticated"}else{"unauthenticated"},
            "isAuthenticated":signed_in,"hasAccessToken":signed_in,"hasRefreshToken":signed_in});
        if expired.exists() {
            result = json!({"status":"partially-authenticated","isAuthenticated":false,
                "hasAccessToken":true,"hasRefreshToken":false});
        } else if signed_in && !trace.controls.join("missing-metadata").exists() {
            result["userInfo"] = json!({"userId":if trace.controls.join("changed-account").exists(){99}else{12},
                "teamId":if trace.controls.join("switch-team").exists(){35}else{34},"email":trace.email(),"subscriptionTier":if enterprise {"Enterprise"} else {"Pro"}});
        }
        println!("{result}");
        return;
    }
    if args[1..] == ["login"] {
        trace.record("login", json!(true));
        if !trace.controls.join("keep-signed-out").exists() {
            fs::remove_file(if expired.exists() {
                expired
            } else {
                signed_out
            })
            .unwrap();
        }
        return;
    }
    assert_eq!(args.last().unwrap(), "acp");
    let running = trace
        .controls
        .join("runtime-markers")
        .exists()
        .then(|| Running::start(&trace));
    let model = if running.is_some() {
        "gemini-fixture"
    } else {
        "test-model"
    };
    let verify = trace.controls.join("verify-cursor-checkpoint").exists();
    let trace_setup = trace.controls.join("trace-cursor-setup").exists();
    let close_barrier = trace.controls.join("cursor-close-barrier").exists();
    let mode = if args.windows(2).any(|w| w == ["--mode", "ask"]) {
        "ask"
    } else {
        "agent"
    };
    assert!(!args.iter().any(|arg| arg == "--force"));
    if args.get(3).is_some_and(|arg| arg == "--trust") {
        // Full Access binds trust to a verified assignment on first launch.
        // In restricted mode only the explicit review fixture may request it.
        assert!(
            trace.controls.join("trust-requested").exists()
                || args[1..3] == ["--sandbox", "disabled"]
        );
        assert!(!verify);
        trace.record("trusted", json!(env::current_dir().unwrap()));
        args.remove(3);
    }
    let full_access = args[1..] == ["--sandbox", "disabled", "--disable-codebase-ref", "acp"];
    assert!(
        full_access
            || args[1..]
                == [
                    "--sandbox",
                    "enabled",
                    "--mode",
                    "ask",
                    "--disable-codebase-ref",
                    "acp"
                ]
            || args[1..] == ["--sandbox", "enabled", "--disable-codebase-ref", "acp"]
    );
    let mut controls = if enterprise {
        vec![
            json!({"id":"thinking","category":"thought_level","name":"Thinking","type":"select","currentValue":"false","options":[{"value":"false"},{"value":"true"}]}),
            json!({"id":"effort","category":"thought_level","name":"Effort","type":"select","currentValue":"medium","options":[{"value":"medium"},{"value":"high"}]}),
        ]
    } else {
        vec![]
    };
    if trace.controls.join("advertise-low").exists() {
        controls[1]["options"]
            .as_array_mut()
            .unwrap()
            .push(json!({"value":"low"}));
    }
    let mut bridge = None;
    while let Some(v) = read() {
        let id = &v["id"];
        let p = &v["params"];
        let method = v["method"].as_str().unwrap();
        if verify || trace_setup && matches!(method, "initialize" | "cursor/list_available_models")
        {
            trace.record(method, Value::Null);
        }
        if verify {
            assert!(matches!(
                method,
                "initialize" | "cursor/list_available_models" | "session/list" | "session/load"
            ));
        }
        let result = match method {
            "initialize" => {
                let mut sessions = json!({"list":{}});
                if close_barrier {
                    sessions["close"] = json!({});
                }
                json!({"protocolVersion":1,"authMethods":[{"id":"cursor_login"}],
                    "agentCapabilities":{"loadSession":true,"sessionCapabilities":sessions}})
            }
            "cursor/list_available_models" => {
                json!({"models":[{"value":model,"configOptions":controls}]})
            }
            "session/set_config_option" => {
                assert_eq!(p["sessionId"], trace.session);
                let option = controls
                    .iter_mut()
                    .find(|o| o["id"] == p["configId"])
                    .unwrap();
                assert!(
                    option["options"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .any(|o| o["value"] == p["value"])
                );
                option["currentValue"] = p["value"].clone();
                trace.record("acp-option", json!([p["configId"], p["value"]]));
                options(mode, &trace.session, &controls, model)
            }
            "session/list" => {
                if trace.controls.join("cursor-missing-session").exists() {
                    trace.record("missing-session", json!(true));
                    reply(id, json!({"sessions":[]}));
                    continue;
                }
                let sessions:Vec<_>=fs::read_dir(&trace.controls).unwrap().filter_map(|entry|{
                    let path=entry.unwrap().path();
                    if !path.file_name()?.to_str()?.starts_with("saved-"){return None;}
                    let cwd=fs::read_to_string(&path).unwrap();
                    Some(json!({"sessionId":path.file_name().unwrap().to_str().unwrap(),"cwd":cwd}))
                }).collect();
                json!({"sessions":sessions})
            }
            "session/load" | "session/new" => {
                let cwd = env::current_dir().unwrap();
                assert_eq!(p["cwd"], json!(cwd));
                if v["method"] == "session/load" {
                    trace.session = p["sessionId"].as_str().unwrap().to_owned();
                    assert!(
                        trace
                            .session
                            .strip_prefix("saved-")
                            .unwrap()
                            .parse::<u32>()
                            .is_ok()
                    );
                    assert_eq!(
                        fs::read_to_string(trace.controls.join(&trace.session)).unwrap(),
                        cwd.to_str().unwrap()
                    );
                    if close_barrier {
                        let prior = trace.session.strip_prefix("saved-").unwrap();
                        let lease =
                            fs::File::open(trace.controls.join(format!("live-{prior}"))).unwrap();
                        lease
                            .try_lock()
                            .expect("new ACP process before original exit");
                    }
                    trace.record("resume", json!(mode));
                } else {
                    trace.session = format!("saved-{}", process::id());
                    fs::write(trace.controls.join(&trace.session), cwd.to_str().unwrap()).unwrap();
                    trace.record("open", json!(mode));
                }
                if verify || trace.controls.join("predict-only").exists() {
                    assert!(!full_access || verify);
                    assert_eq!(p["mcpServers"], json!([]));
                } else {
                    assert_eq!(p["mcpServers"].as_array().unwrap().len(), 1);
                    bridge = Some(Bridge::new(&p["mcpServers"][0], &trace));
                }
                options(mode, &trace.session, &controls, model)
            }
            "session/prompt" => {
                assert_eq!(p["sessionId"], trace.session);
                assert!(trace.turn.is_empty(), "second prompt on same ACP process");
                if trace.controls.join("predict-only").exists() {
                    assert_eq!(mode, "ask");
                    assert_eq!(p["prompt"].as_array().unwrap().len(), 2);
                    assert_eq!(
                        p["prompt"][0]["text"],
                        "Predict the human user's next message in their own words, under 20 words. Never mimic automatic notifications. If there's no clear follow-up, reply with nothing. Output only the message. Do not use tools."
                    );
                    assert!(
                        p["prompt"][1]["text"]
                            .as_str()
                            .unwrap()
                            .contains("completed_answer")
                    );
                }
                trace.turn = id.as_str().unwrap().to_owned();
                let text = p["prompt"].as_array().unwrap().last().unwrap()["text"]
                    .as_str()
                    .unwrap();
                let value = |key: &str| {
                    controls
                        .iter()
                        .find(|c| c["id"] == key)
                        .map(|c| &c["currentValue"])
                };
                trace.record(
                    "selection",
                    json!([model, value("effort"), value("thinking")]),
                );
                trace.record("full_access", json!(full_access));
                trace.record("input", json!(text));
                if text == "controlled lost tool" {
                    let mut start = native_call("lost-call");
                    start["sessionUpdate"] = json!("tool_call");
                    update(&trace, start);
                    // Reap our private MCP child before dropping ACP mid-tool.
                    drop(bridge.take());
                    trace.lose_tool("lost-call");
                }
                for (id, blocks) in
                    library::images::results(text, |name, data| trace.record(name, data))
                {
                    let mut start = native_call(id);
                    start["sessionUpdate"] = json!("tool_call");
                    update(&trace, start);
                    let content = blocks
                        .into_iter()
                        .map(|block| json!({"type":"content","content":block}))
                        .collect::<Vec<_>>();
                    update(
                        &trace,
                        json!({"sessionUpdate":"tool_call_update",
                        "toolCallId":id,"status":"completed","content":content}),
                    );
                }
                let mut sequence = 1;
                let mut invoke = |name: &str, args: Value| {
                    sequence += 1;
                    let key = format!("tool-{}-{sequence}", trace.turn);
                    update(
                        &trace,
                        json!({"sessionUpdate":"tool_call","toolCallId":key,"kind":"other","status":"pending",
                        "title":format!("multplx: {name}"),"rawInput":{"providerIdentifier":"multplx","toolName":name,"args":args}}),
                    );
                    let result = bridge
                        .as_mut()
                        .unwrap()
                        .request(json!({"jsonrpc":"2.0","id":sequence,"method":"tools/call",
                        "params":{"name":name,"arguments":args}}));
                    trace.record("call", json!(name));
                    update(
                        &trace,
                        json!({"sessionUpdate":"tool_call_update","toolCallId":key,"status":"completed"}),
                    );
                    result
                };
                let answer = library::run(text, |name, args| {
                    let result = invoke(name, args);
                    (
                        result["isError"] == false,
                        serde_json::from_str(result["content"][0]["text"].as_str().unwrap())
                            .unwrap(),
                    )
                })
                .unwrap_or_else(|| {
                    if trace.controls.join("predict-only").exists()
                        && text.contains("completed_answer")
                        && text.contains("invoice testing")
                    {
                        "How should we test the invoice totals?".to_string()
                    } else {
                        format!("Received: {text}")
                    }
                });
                update(
                    &trace,
                    json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":answer}}),
                );
                if text == "wait" {
                    continue;
                }
                if text == "native offer" || text == "native withdrawal" {
                    update(
                        &trace,
                        json!({"sessionUpdate":"prompt_suggestions_update",
                        "suggestions":[{"prompt":[{"type":"text","text":"Inspect the latest patch."}]}]}),
                    );
                    if text == "native withdrawal" {
                        update(
                            &trace,
                            json!({"sessionUpdate":"prompt_suggestions_update","suggestions":[]}),
                        );
                    }
                }
                if text == "controlled busy cursor" || text == "invoice testing" {
                    wait_for_release(&trace, "hold-cursor-turn");
                }
                if let Some((name, args)) = tool(text) {
                    let result = invoke(name, args);
                    assert_eq!(result["isError"], false, "{result}");
                } else if matches!(text, "permission" | "controlled native consent") {
                    permission(&trace, text == "controlled native consent");
                }
                trace.record("terminal", json!(false));
                json!({"stopReason":"end_turn"})
            }
            "session/cancel" => {
                assert_eq!(p["sessionId"], trace.session);
                assert!(v.get("id").is_none() && !trace.turn.is_empty());
                trace.record("interrupt", json!(true));
                wait_for_release(&trace, "hold-cursor-cancel");
                if trace.controls.join("drop-cursor-cancel").exists() {
                    return;
                }
                let cancelled = !trace.controls.join("late-cursor-cancel").exists();
                trace.record("terminal", json!(cancelled));
                let reason = if cancelled { "cancelled" } else { "end_turn" };
                reply(&json!(trace.turn), json!({"stopReason":reason}));
                continue;
            }
            "session/close" if close_barrier => {
                assert_eq!(p["sessionId"], trace.session);
                trace.record("close", json!(true));
                wait_for_release(&trace, "hold-cursor-close");
                json!({})
            }
            other => panic!("unexpected request {other}"),
        };
        reply(id, result);
    }
}

fn native_call(id: &str) -> Value {
    json!({"toolCallId":id,"kind":"other","title":"Sample lookup","status":"pending",
        "_meta":{"mcpServerName":"fixture-service","mcpToolName":"search"}})
}

fn permission(trace: &Trace, native: bool) {
    let key = format!("tool-{}", trace.turn);
    let call = if native {
        native_call(&key)
    } else {
        json!({"toolCallId":key,"kind":"read","title":"Read fixture.txt","status":"pending"})
    };
    let mut start = call.clone();
    start["sessionUpdate"] = json!("tool_call");
    update(trace, start);
    println!(
        "{}",
        json!({"jsonrpc":"2.0","id":"approval","method":"session/request_permission",
        "params":{"sessionId":trace.session,"toolCall":call,"options":[
        {"kind":"allow_once","optionId":"allow","name":"Allow once"},
        {"kind":"reject_once","optionId":"deny","name":"Deny once"}]}})
    );
    let answer = read().unwrap();
    assert_eq!(answer["id"], "approval");
    trace.record(
        "permission",
        answer["result"]["outcome"]["optionId"].clone(),
    );
    let status = if native && answer["result"]["outcome"]["optionId"] == "deny" {
        "cancelled"
    } else {
        "completed"
    };
    update(
        trace,
        json!({"sessionUpdate":"tool_call_update","toolCallId":key,"status":status}),
    );
}
