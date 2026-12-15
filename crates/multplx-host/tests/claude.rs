use multplx_host::attachments::Attachment;
use multplx_host::providers::{
    claude::{Adapter, new},
    *,
};
use serde_json::{Value, json};

const MODEL: &str = "claude-sonnet-4-6";
const SESSION: &str = "1d2d6934-b046-4cac-80a3-d734682c14bf";

fn init() -> Value {
    json!({"claude_code_version":"2.1.332","current_permission_mode":"default","session_state":"idle",
        "account":{"apiProvider":"firstParty","tokenSource":"claude.ai","email":"fixture@example.invalid",
            "organization":"fixture","subscriptionType":"max"},
        "models":[{"value":"fixture","resolvedModel":MODEL,"supportedEffortLevels":["low","medium","high"]}]})
}
fn reply(id: &str, value: Value) -> Value {
    json!({"type":"control_response","response":{"request_id":id,"subtype":"success","response":value}})
}
fn frame(a: &mut Adapter, mut value: Value) -> Result<Vec<Output>, Error> {
    if value.get("session_id").is_none() {
        value["session_id"] = json!(SESSION);
    }
    a.handle(Input::Frame(value))
}
fn probe() -> Adapter {
    let mut a = new(&Config {
        provider: "claude".into(),
        version: "2.1.332".into(),
        probe: true,
        ..Default::default()
    })
    .unwrap();
    a.handle(Input::Open).unwrap();
    a
}
fn config() -> Config {
    let out = frame(&mut probe(), reply("init", init())).unwrap();
    let Output::Event(Event::Account(account)) = &out[0] else {
        panic!()
    };
    assert_eq!(account.len(), 64);
    assert!(matches!(out.last(), Some(Output::Event(Event::Probed))));
    Config {
        provider: "claude".into(),
        version: "2.1.332".into(),
        account: Some(account.clone()),
        model: Some(MODEL.into()),
        effort: Some("high".into()),
        resume: Some(SESSION.into()),
        cwd: "/example".into(),
        home: "/home/example".into(),
        ..Default::default()
    }
}
fn opened(mut c: Config) -> Adapter {
    c.probe = false;
    let mut a = new(&c).unwrap();
    a.handle(Input::Open).unwrap();
    let out = frame(&mut a, reply("init", init())).unwrap();
    assert!(matches!(out.last(),Some(Output::Send(r)) if r["request"]["subtype"]=="get_settings"));
    a
}
fn settings() -> Value {
    json!({"applied":{"model":MODEL,"effort":"high","outsideFileToolReadsBlocked":true,
        "outsideFileToolWritesBlocked":true},"effective":{"permissions":{"ask":["Read","Glob","Grep","mcp__multplx__*"]}}})
}
fn ready() -> Adapter {
    let mut a = opened(config());
    let out = frame(&mut a, reply("settings", settings())).unwrap();
    assert!(
        matches!(&out[0],Output::Event(Event::Ready{session,model}) if session==SESSION && model==MODEL)
    );
    a
}
fn lifecycle(id: &str, state: &str) -> Value {
    json!({"type":"command_lifecycle","command_uuid":id,"state":state})
}
fn start() -> Input {
    Input::Start {
        id: "pending-1".into(),
        text: "/do-not-expand @file".into(),
    }
}
fn running() -> (Adapter, String) {
    let mut a = ready();
    let Output::Send(user) = a.handle(start()).unwrap().remove(0) else {
        panic!()
    };
    assert!(user.get("priority").is_none());
    assert_eq!(user["client_composed"], true);
    let id = user["uuid"].as_str().unwrap().to_owned();
    frame(&mut a, lifecycle(&id, "queued")).unwrap();
    let out = frame(&mut a, lifecycle(&id, "started")).unwrap();
    assert!(matches!(&out[0],Output::Event(Event::Started{turn}) if turn==&id));
    frame(&mut a,json!({"type":"system","subtype":"init","model":MODEL,"cwd":"/example",
        "permissionMode":"default","tools":["Read"],"mcp_servers":[],"claude_code_version":"2.1.332",
        "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1"]})).unwrap();
    (a, id)
}
fn result(id: &str, reason: &str) -> Value {
    json!({"type":"result","terminal_reason":reason,"subtype":"success","is_error":false,
        "stop_reason":"end_turn","queued_turn_count":0,"usage":{"input_tokens":20,"output_tokens":3},
        "user_message_uuid":id,"user_message_uuids":[id]})
}

#[test]
fn fail_closed_on_updates_billing_and_account_changes() {
    let mut c = config();
    let a = new(&c).unwrap();
    let args = a.args();
    assert!(args.windows(2).any(|a| a == ["--resume", SESSION]));
    assert!(
        !args
            .iter()
            .any(|a| a.contains("bypass") || a == "--continue")
    );
    assert_eq!(
        a.env(),
        [("CLAUDE_CONFIG_DIR".into(), "/home/example".into())]
    );
    c.version = "2.1.333".into();
    assert!(matches!(new(&c), Err(Error::Unsupported)));
    c = config();
    c.resume = Some("latest".into());
    assert!(matches!(new(&c), Err(Error::Resume)));
    let mut signed_out = init();
    signed_out["account"] = json!({"apiProvider":"firstParty","tokenSource":"none"});
    let mut a = probe();
    assert_eq!(
        frame(&mut a, reply("init", signed_out)).unwrap(),
        [Output::Event(Event::SignedOut)]
    );
    assert_eq!(
        a.handle(Input::Login).unwrap(),
        [Output::Event(Event::Blocked(Error::Unsupported))]
    );
    for (key, value, error) in [
        ("apiProvider", "bedrock", Error::Billing),
        ("apiKeySource", "ANTHROPIC_API_KEY", Error::Billing),
        ("email", "other@example.invalid", Error::Auth),
        ("organization", "other", Error::Auth),
        ("subscriptionType", "pro", Error::Auth),
    ] {
        let mut a = new(&config()).unwrap();
        a.handle(Input::Open).unwrap();
        let mut r = init();
        r["account"][key] = json!(value);
        assert_eq!(frame(&mut a, reply("init", r)), Err(error));
    }
    for (key, value, error) in [
        ("model", json!("other"), Error::Model),
        ("effort", json!("low"), Error::Model),
        ("outsideFileToolReadsBlocked", json!(false), Error::Policy),
    ] {
        let mut r = settings();
        r["applied"][key] = value;
        assert_eq!(
            frame(&mut opened(config()), reply("settings", r)),
            Err(error)
        );
    }
}

#[test]
fn isolated_single_turn_and_stop_proof() {
    let (mut a, id) = running();
    assert_eq!(a.handle(start()), Err(Error::Busy));
    for (session, turn) in [("wrong", &id[..]), (SESSION, "wrong")] {
        assert_eq!(
            a.handle(Input::Interrupt {
                session: session.into(),
                turn: turn.into()
            }),
            Err(Error::Stale)
        );
    }
    let Output::Send(stop) = a
        .handle(Input::Interrupt {
            session: SESSION.into(),
            turn: id.clone(),
        })
        .unwrap()
        .remove(0)
    else {
        panic!()
    };
    assert_eq!(stop["request"], json!({"subtype":"interrupt"}));
    let out = frame(&mut a, result(&id, "aborted_streaming")).unwrap();
    assert!(matches!(
        &out[..],
        [Output::Event(Event::Usage {
            input: 20,
            output: 3
        })]
    ));
    assert!(
        frame(&mut a, lifecycle(&id, "cancelled"))
            .unwrap()
            .is_empty()
    );
    let ack = reply(
        stop["request_id"].as_str().unwrap(),
        json!({"still_queued":[]}),
    );
    assert_eq!(
        frame(&mut a, ack).unwrap(),
        [Output::Event(Event::Ended {
            turn: id,
            status: End::Interrupted
        })]
    );
    assert_eq!(a.handle(start()), Err(Error::Busy));
}

#[test]
fn mismatched_frames_and_leftover_work_are_not_idle() {
    let (mut a, id) = running();
    let mut bad = result(&id, "completed");
    bad["session_id"] = json!("other");
    assert_eq!(frame(&mut a, bad), Err(Error::Stale));
    assert_eq!(
        frame(&mut a, result("wrong", "completed")),
        Err(Error::Stale)
    );
    let mut bad = result(&id, "completed");
    bad["queued_turn_count"] = json!(1);
    assert_eq!(frame(&mut a, bad), Err(Error::Uncertain));
    let mut bad = result(&id, "completed");
    bad["user_message_uuids"] = json!([id, "other"]);
    assert_eq!(frame(&mut a, bad), Err(Error::Stale));
    let mut bad = result(&id, "completed");
    bad["parent_tool_use_id"] = json!("child");
    assert_eq!(frame(&mut a, bad), Err(Error::Policy));
    frame(&mut a, result(&id, "completed")).unwrap();
    assert_eq!(
        frame(&mut a, lifecycle(&id, "cancelled")),
        Err(Error::Uncertain)
    );
}

#[test]
fn attachments_are_inline_and_never_expanded() {
    let mut a = ready();
    let attach = |mime: &str| Attachment {
        name: "hello".into(),
        mime: mime.into(),
        bytes: b"abc".to_vec(),
    };
    let request = |mime| Input::StartAttached {
        id: "a".into(),
        text: "document".into(),
        attachments: vec![attach(mime), attach("text/plain")],
    };
    assert_eq!(
        a.handle(request("application/octet-stream")),
        Err(Error::Unsupported)
    );
    let Output::Send(msg) = a.handle(request("image/png")).unwrap().remove(0) else {
        panic!()
    };
    assert_eq!(msg["message"]["content"][1]["source"]["data"], "YWJj");
    assert_eq!(msg["message"]["content"][2]["text"], "hello\nabc");
}

#[test]
fn pending_permission_requires_exact_matching_request() {
    let (mut a, id) = running();
    let tool = json!({"type":"assistant","message":{"id":"m","model":MODEL,
        "content":[{"type":"tool_use","name":"Read","id":"tool_1","input":{"file_path":"a"}}]}});
    frame(&mut a, tool).unwrap();
    let mut request = json!({"type":"control_request","request_id":"p1","request":{"subtype":"can_use_tool",
        "tool_name":"Read","tool_use_id":"tool_1","input":{"file_path":"b"}}});
    assert_eq!(frame(&mut a, request.clone()), Err(Error::Policy));
    request["request_id"] = json!("p2");
    request["request"]["input"]["file_path"] = json!("a");
    let out = frame(&mut a, request).unwrap();
    assert!(matches!(&out[0],Output::Event(Event::Permission{id,..}) if id=="p2"));
    let decision = Input::Decide {
        id: "p2".into(),
        allow: false,
    };
    let out = a.handle(decision.clone()).unwrap();
    assert!(matches!(&out[0],Output::Send(s) if s["response"]["response"]["behavior"]=="deny"));
    assert_eq!(a.handle(decision), Err(Error::Stale));
    frame(&mut a, result(&id, "completed")).unwrap();
    assert_eq!(
        frame(&mut a, lifecycle(&id, "completed")),
        Err(Error::Uncertain)
    );
}

// This manual canary uses the vendor executable, no network beyond loopback,
// and synthetic identity and inference. It does not qualify subscription use.
#[cfg(target_os = "macos")]
mod native {
    use super::*;
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::process::{Command, Stdio};
    use std::sync::mpsc;
    use std::time::Duration;

    fn infer(mut socket: TcpStream, index: usize) {
        let mut reader = BufReader::new(&socket);
        let mut size = 0;
        for line in reader.by_ref().lines() {
            let line = line.unwrap().to_ascii_lowercase();
            if line.is_empty() {
                break;
            }
            if let Some(n) = line.strip_prefix("content-length: ") {
                size = n.parse::<usize>().unwrap();
            }
        }
        let mut data = vec![0; size];
        reader.read_exact(&mut data).unwrap();
        let req: Value = serde_json::from_slice(&data).unwrap();
        assert_eq!(req["model"], MODEL);
        let messages = req["messages"].as_array().unwrap();
        assert!(
            req["system"]
                .to_string()
                .contains("Accepted fixture contract")
        );
        if index < 3 {
            assert_eq!(messages.len(), index * 2 + 1);
        } else {
            assert!(messages[0].to_string().contains("first question"));
            assert!(
                messages
                    .last()
                    .unwrap()
                    .to_string()
                    .contains("replacement question")
            );
        }
        if index == 2 {
            assert!(messages[0].to_string().contains("first question"));
        }
        let tool = index == 0;
        let block = if tool {
            json!({"type":"tool_use","id":"toolu_1","name":"mcp__multplx__mx_inspect","input":{}})
        } else {
            json!({"type":"text","text":""})
        };
        let delta = if tool {
            json!({"type":"input_json_delta","partial_json":"{}"})
        } else {
            json!({"type":"text_delta","text":"fixture answer"})
        };
        let events = [
            json!({"type":"message_start","message":{"type":"message","role":"assistant","id":format!("msg_{index}"),"model":MODEL,
            "content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":5,"output_tokens":1}}}),
            json!({"type":"content_block_start","index":0,"content_block":block}),
            json!({"type":"content_block_delta","index":0,"delta":delta}),
            json!({"type":"content_block_stop","index":0}),
            json!({"type":"message_delta","delta":{"stop_reason":if tool{"tool_use"}else{"end_turn"},"stop_sequence":null},"usage":{"output_tokens":3}}),
            json!({"type":"message_stop"}),
        ];
        write!(
            socket,
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        for e in events {
            if writeln!(
                socket,
                "event: {}\ndata: {e}\n",
                e["type"].as_str().unwrap()
            )
            .is_err()
            {
                break;
            }
            if index == 2 && e["type"] == "content_block_delta" {
                std::thread::sleep(Duration::from_millis(600));
            }
        }
    }

    fn session(config: Config, url: &str, stop: bool) -> String {
        let first = config.resume.is_none();
        let mut adapter = new(&config).unwrap();
        let mut process = Command::new(&config.executable)
            .arg("--bare")
            .args(adapter.args())
            .env_clear()
            .env("HOME", &config.home)
            .envs(adapter.env())
            .env("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1")
            .env("DISABLE_AUTOUPDATER", "1")
            .env("ANTHROPIC_API_KEY", "fixture-no-key")
            .env("ANTHROPIC_BASE_URL", url)
            .current_dir(&config.cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut stdin = process.stdin.take().unwrap();
        let stdout = process.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                if tx.send(line.unwrap()).is_err() {
                    break;
                }
            }
        });
        let mut input = Input::Open;
        let mut session = String::new();
        let mut turn = String::new();
        let mut approved = false;
        let mut called = false;
        let mut done = false;
        let mut partial = String::new();
        let mut final_seen = false;
        while !done {
            let mut next = None;
            for out in adapter.handle(input).unwrap() {
                match out {
                    Output::Send(m) => writeln!(stdin, "{m}").unwrap(),
                    Output::Event(Event::Ready { session: s, .. }) => {
                        session = s;
                        next = Some(Input::Start {
                            id: format!("request-{first}-{stop}"),
                            text: if stop {
                                "second question"
                            } else if first {
                                "first question"
                            } else {
                                "replacement question"
                            }
                            .into(),
                        });
                    }
                    Output::Event(Event::Started { turn: id }) => turn = id,
                    Output::Event(Event::Permission { id, .. }) => {
                        approved = true;
                        next = Some(Input::Decide { id, allow: true });
                    }
                    Output::Event(Event::Call { id, name, .. }) => {
                        assert!(approved);
                        assert_eq!(name, "mx_inspect");
                        assert_eq!(id, "toolu_1");
                        called = true;
                        next = Some(Input::ToolResult {
                            id,
                            result: json!("inspection"),
                            error: false,
                        });
                    }
                    Output::Event(Event::Delta { item, .. }) => {
                        partial = item;
                        if stop {
                            next = Some(Input::Interrupt {
                                session: session.clone(),
                                turn: turn.clone(),
                            });
                        }
                    }
                    Output::Event(Event::Final { item, text }) => {
                        assert_eq!(item, partial);
                        assert_eq!(text, "fixture answer");
                        final_seen = true;
                    }
                    Output::Event(Event::Ended { turn: id, status }) => {
                        assert_eq!(turn, id);
                        assert_eq!(
                            status,
                            if stop {
                                End::Interrupted
                            } else {
                                End::Completed
                            }
                        );
                        done = true;
                    }
                    _ => {}
                }
            }
            if done {
                break;
            }
            input = next.unwrap_or_else(|| {
                let line = rx.recv_timeout(Duration::from_secs(6)).unwrap_or_else(|e| {
                    let _ = process.kill();
                    let _ = process.wait();
                    panic!("Fixture provider did not return a frame: {e}");
                });
                let mut v: Value = serde_json::from_str(&line).unwrap();
                eprintln!("CLI frame {} {}", v["type"], v["subtype"]);
                // Only the fake API-key billing metadata is replaced. No CLI
                // arguments, session, model, gates or turn evidence are faked.
                if v["response"]["request_id"] == "init" {
                    assert_eq!(
                        v["response"]["response"]["account"]["apiKeySource"],
                        "ANTHROPIC_API_KEY"
                    );
                    v["response"]["response"]["account"] = init()["account"].clone();
                }
                if v["subtype"] == "init" {
                    assert_eq!(v["apiKeySource"], "ANTHROPIC_API_KEY");
                    v["apiKeySource"] = json!("none");
                }
                Input::Frame(v)
            });
        }
        drop(stdin);
        process.wait().unwrap();
        assert_eq!(called, first);
        assert!(stop || final_seen);
        session
    }

    #[test]
    #[ignore = "explicit MULTPLX_TEST_CLAUDE absolute path to isolated 2.1.332 macOS binary required"]
    fn real_cli_synthetic_identity_inference_mcp_resume_and_interrupt() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("home");
        std::fs::create_dir(&home).unwrap();
        let cwd = tmp.path().join("checkout");
        std::fs::create_dir(&cwd).unwrap();
        let endpoint = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", endpoint.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            for i in 0..4 {
                infer(endpoint.accept().unwrap().0, i);
            }
        });
        let mut c = config();
        c.executable = std::env::var("MULTPLX_TEST_CLAUDE").unwrap().into();
        assert!(c.executable.is_absolute());
        c.home = home.canonicalize().unwrap();
        c.cwd = cwd.canonicalize().unwrap();
        c.tools = vec![
            json!({"name":"mx_inspect","description":"Fixture inspect","inputSchema":{"type":"object"}}),
        ];
        c.instructions = "Accepted fixture contract".into();
        c.resume = None;
        let id = session(c.clone(), &url, false);
        c.resume = Some(id.clone());
        assert_eq!(session(c.clone(), &url, true), id);
        assert_eq!(session(c, &url, false), id);
        server.join().unwrap();
    }
}

#[test]
fn partial_stream_reconciles_final_blocks_and_redacts_thinking() {
    let (mut a, id) = running();
    let mut push = |e| {
        frame(
            &mut a,
            json!({"type":"stream_event","api_message_id":"msg","event":e}),
        )
        .unwrap()
    };
    push(json!({"type":"message_start","message":{"id":"msg","model":MODEL}}));
    push(json!({"type":"content_block_start","index":1,"content_block":{"type":"text"}}));
    let partial = push(
        json!({"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}),
    );
    assert_eq!(
        partial,
        [Output::Event(Event::Delta {
            item: "msg-1".into(),
            text: "Hi".into()
        })]
    );
    let assistant = json!({"type":"assistant","uuid":"frame_1","message":{"id":"msg","model":MODEL,"content":[
        {"type":"thinking","thinking":"not for display"},{"type":"text","text":"Hi there"}]}});
    assert_eq!(
        frame(&mut a, assistant.clone()).unwrap(),
        [Output::Event(Event::Final {
            item: "msg-1".into(),
            text: "Hi there".into()
        })]
    );
    assert!(frame(&mut a, assistant).unwrap().is_empty());
    frame(&mut a, result(&id, "completed")).unwrap();
    assert_eq!(
        frame(&mut a, lifecycle(&id, "completed")).unwrap(),
        [Output::Event(Event::Ended {
            turn: id,
            status: End::Completed
        })]
    );
}

#[test]
fn provider_control_failure_and_held_messages_cannot_release_steer() {
    let (mut a, id) = running();
    let out = frame(
        &mut a,
        json!({"type":"control_request","request_id":"unexpected","request":{"subtype":"shell"}}),
    )
    .unwrap();
    assert!(matches!(&out[0],Output::Send(v) if v["response"]["subtype"]=="error"));
    let Output::Send(stop) = a
        .handle(Input::Interrupt {
            session: SESSION.into(),
            turn: id.clone(),
        })
        .unwrap()
        .remove(0)
    else {
        panic!()
    };
    let ack = reply(
        stop["request_id"].as_str().unwrap(),
        json!({"still_queued":["unrecognized"]}),
    );
    assert_eq!(frame(&mut a, ack), Err(Error::Uncertain));
    assert_eq!(
        frame(&mut a, json!({"type":"system","subtype":"task_started"})),
        Err(Error::Uncertain)
    );
}

#[test]
fn discovery_reports_effective_efforts_and_denies_unavailable_selection() {
    let out = frame(&mut probe(), reply("init", init())).unwrap();
    assert!(out.iter().any(|e|matches!(e,Output::Event(Event::Efforts{model,efforts}) if model==MODEL && efforts==&["low","medium","high"])));
    let mut c = config();
    c.effort = Some("max".into());
    let mut a = new(&c).unwrap();
    a.handle(Input::Open).unwrap();
    assert_eq!(frame(&mut a, reply("init", init())), Err(Error::Model));
}

#[test]
fn mcp_uses_approved_provider_call_and_preserves_separate_rpc_ids() {
    let mut c = config();
    c.tools =
        vec![json!({"name":"mx_inspect","description":"inspect","inputSchema":{"type":"object"}})];
    let mut a = opened(c);
    let rpc = |key: &str, message: Value| json!({"type":"control_request","request_id":key,"request":{"subtype":"mcp_message","server_name":"multplx","message":message}});
    frame(&mut a,rpc("hello",json!({"id":0,"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25"}}))).unwrap();
    frame(
        &mut a,
        rpc(
            "initialized",
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
        ),
    )
    .unwrap();
    frame(&mut a, reply("settings", settings())).unwrap();
    let Output::Send(input) = a.handle(start()).unwrap().remove(0) else {
        panic!()
    };
    let turn = input["uuid"].as_str().unwrap();
    frame(&mut a, lifecycle(turn, "started")).unwrap();
    frame(&mut a,json!({"type":"system","subtype":"init","model":MODEL,"cwd":"/example",
        "permissionMode":"default","tools":["mcp__multplx__mx_inspect"],
        "mcp_servers":[{"name":"multplx","source":"sdk","status":"connected"}],"claude_code_version":"2.1.332",
        "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1"]})).unwrap();
    frame(&mut a,json!({"type":"assistant","message":{"id":"m","model":MODEL,
        "content":[{"type":"tool_use","name":"mcp__multplx__mx_inspect","id":"tool_1","input":{}}]}})).unwrap();
    let call = json!({"id":2,"jsonrpc":"2.0","method":"tools/call","params":{"name":"mx_inspect","arguments":{},"_meta":{"claudecode/toolUseId":"tool_1"}}});
    assert_eq!(
        frame(&mut a, rpc("unapproved", call.clone())),
        Err(Error::Policy)
    );
    frame(
        &mut a,
        json!({"type":"control_request","request_id":"approve","request":{"subtype":"can_use_tool",
        "tool_name":"mcp__multplx__mx_inspect","tool_use_id":"tool_1","input":{}}}),
    )
    .unwrap();
    a.handle(Input::Decide {
        id: "approve".into(),
        allow: true,
    })
    .unwrap();
    let out = frame(&mut a, rpc("rpc-request", call.clone())).unwrap();
    assert_eq!(
        out,
        [Output::Event(Event::Call {
            id: "tool_1".into(),
            name: "mx_inspect".into(),
            args: json!({})
        })]
    );
    assert_eq!(frame(&mut a, rpc("replay", call)), Err(Error::Policy));
    let out = a
        .handle(Input::ToolResult {
            id: "tool_1".into(),
            result: json!("ok"),
            error: false,
        })
        .unwrap();
    let Output::Send(v) = &out[0] else { panic!() };
    assert_eq!(v["response"]["request_id"], "rpc-request");
    assert_eq!(v["response"]["response"]["mcp_response"]["id"], 2);
    let out=frame(&mut a,json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tool_1"}]}})).unwrap();
    assert!(matches!(
        &out[0],
        Output::Event(Event::Tool { active: false, .. })
    ));
    frame(&mut a, result(turn, "completed")).unwrap();
    assert!(matches!(
        frame(&mut a, lifecycle(turn, "completed")).unwrap()[0],
        Output::Event(Event::Ended {
            status: End::Completed,
            ..
        })
    ));
}
