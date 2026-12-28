use multplx_host::attachments::Attachment;
use multplx_host::providers::{
    claude::{Adapter, new},
    *,
};
use serde_json::{Value, json};

#[path = "claude/authority.rs"]
mod authority;
#[path = "claude/compact.rs"]
mod compact;
#[path = "claude/steer.rs"]
mod steer;
#[path = "claude/suggestions.rs"]
mod suggestions;

const MODEL: &str = "claude-sonnet-4-6";
const SESSION: &str = "1d2d6934-b046-4cac-80a3-d734682c14bf";

fn status(profile: &std::path::Path) -> Value {
    json!({"loggedIn":true,"apiProvider":"firstParty","authMethod":"claude.ai",
        "configDirectory":profile,"email":"fixture@example.invalid","orgId":"org001",
        "orgName":"fixture","subscriptionType":"max","storedClaudeAiLogin":true})
}

fn signed(c: &Config) -> Adapter {
    let mut a = new(c).unwrap();
    a.status(0, status(c.claude_home.as_deref().unwrap_or(&c.home)))
        .unwrap();
    a
}

fn init() -> Value {
    json!({"claude_code_version":"2.1.332","current_permission_mode":"default","session_state":"idle",
        "capabilities":["get_usage_detached_v1"],
        "account":{"apiProvider":"firstParty","tokenSource":"claude.ai","email":"fixture@example.invalid",
            "organization":"fixture","subscriptionType":"max"},
        "models":[{"value":"fixture","resolvedModel":MODEL,"supportedEffortLevels":["low","medium","high"]}]})
}
fn reply(id: &str, value: Value) -> Value {
    json!({"type":"control_response","response":{"request_id":id,"subtype":"success","response":value}})
}
fn frame(a: &mut Adapter, mut value: Value) -> Result<Vec<Output>, Error> {
    if value.get("session_id").is_none() {
        let args = a.args();
        let session = args
            .windows(2)
            .find(|pair| pair[0] == "--session-id")
            .map_or(SESSION, |pair| pair[1].as_str());
        value["session_id"] = json!(session);
    }
    a.handle(Input::Frame(value))
}
fn probe() -> Adapter {
    let mut a = signed(&Config {
        provider: "claude".into(),
        version: "2.1.332".into(),
        probe: true,
        home: "/home/example".into(),
        ..Default::default()
    });
    a.handle(Input::Open).unwrap();
    a
}
fn config() -> Config {
    let out = qualified_probe();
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
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    let mut info = init();
    if c.full_access && !c.verify_checkpoint {
        info["current_permission_mode"] = json!("bypassPermissions");
    }
    let out = frame(&mut a, reply("init", info)).unwrap();
    assert!(matches!(out.last(),Some(Output::Send(r)) if r["request"]["subtype"]=="get_settings"));
    a
}
fn settings(probe: bool) -> Value {
    let ask = if probe {
        vec!["mcp__*"]
    } else {
        vec!["Read", "Glob", "Grep", "mcp__*"]
    };
    let effective = json!({"permissions":{"ask":ask,"blockReadsOutsideWorkingDirectories":true,
        "blockWritesOutsideWorkingDirectories":true}});
    json!({"applied":{"model":MODEL,"effort":"high","outsideFileToolReadsBlocked":true,
        "outsideFileToolWritesBlocked":true},"effective":effective,
        "sources":[{"source":"flagSettings","settings":effective}]})
}
fn hooks() -> Value {
    json!({"safeMode":{"managedHooksStillApply":false},"policy":{"allDisabled":true,"policyHookCount":0},"hooks":[],"events":[]})
}
fn usage() -> Value {
    json!({"subscription_type":"max","rate_limits_available":true,"rate_limits":{"extra_usage":{"is_enabled":false}},"behaviors":null})
}
fn qualify(a: &mut Adapter, probe: bool) -> Vec<Output> {
    qualify_settings(a, settings(probe))
}
fn qualify_settings(a: &mut Adapter, config: Value) -> Vec<Output> {
    let check = frame(a, reply("settings", config)).unwrap();
    assert!(matches!(&check[..],[Output::Send(r)] if r["request"]["subtype"]=="get_hooks_listing"));
    let next = frame(a, reply("hooks", hooks())).unwrap();
    assert!(
        matches!(&next[..],[Output::Send(r)] if r["request"]==json!({"subtype":"get_usage","skip_behaviors":true}))
    );
    frame(a, reply("usage", usage())).unwrap()
}
fn qualified_probe() -> Vec<Output> {
    let mut a = probe();
    let init = frame(&mut a, reply("init", init())).unwrap();
    assert!(matches!(&init[..],[Output::Send(r)] if r["request"]["subtype"]=="get_settings"));
    qualify(&mut a, true)
}
#[test]
fn model_labels_only_finishes_after_account_and_policy_checks_without_usage_or_turn() {
    let mut cfg = config();
    cfg.resume = None;
    cfg.probe = true;
    cfg.model_labels_only = true;
    let mut a = signed(&cfg);
    a.handle(Input::Open).unwrap();
    frame(&mut a, reply("init", init())).unwrap();
    frame(&mut a, reply("settings", settings(true))).unwrap();
    let out = frame(&mut a, reply("hooks", hooks())).unwrap();
    assert_eq!(out.last(), Some(&Output::Event(Event::Probed)));
    assert!(!out.iter().any(|o| matches!(o, Output::Send(_))));
}

#[test]
fn model_labels_use_resolved_ids_and_explicit_names_only() {
    let mut a = probe();
    let mut info = init();
    info["models"][0]["displayName"] = json!("Sonnet 4.6");
    info["models"].as_array_mut().unwrap().extend([
        json!({"value":"alias","displayName":"Missing ID"}),
        json!({"value":"other","resolvedModel":"claude-other","description":"No alias"}),
    ]);
    frame(&mut a, reply("init", info)).unwrap();
    let out = qualify(&mut a, true);
    assert!(out.contains(&Output::Event(Event::ModelLabels(
        [(MODEL.into(), "Sonnet 4.6".into())].into()
    ))));
    assert!(
        !qualified_probe()
            .iter()
            .any(|o| matches!(o, Output::Event(Event::ModelLabels(_))))
    );
}

fn ready() -> Adapter {
    let mut a = opened(config());
    let out = qualify(&mut a, false);
    assert!(
        matches!(out.last(),Some(Output::Event(Event::Ready{session,model})) if session==SESSION && model==MODEL)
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
    assert!(frame(&mut a, lifecycle(&id, "started")).unwrap().is_empty());
    assert!(!a.can_steer());
    let out = frame(&mut a, steer::system_init()).unwrap();
    assert!(matches!(&out[0],Output::Event(Event::Started{turn}) if turn==&id));
    assert!(a.can_steer());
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
    c.version = "2.1.352".into();
    assert!(new(&c).is_ok());
    for v in ["2.1.352", "3.0.0-rc.1"] {
        c.version = v.into();
        let mut a = signed(&c);
        a.handle(Input::Open).unwrap();
        let mut response = init();
        response["claude_code_version"] = json!(v);
        assert!(frame(&mut a, reply("init", response)).is_ok());
        let mut a = signed(&c);
        a.handle(Input::Open).unwrap();
        assert_eq!(
            frame(&mut a, reply("init", init())).err(),
            Some(Error::Unsupported)
        );
    }
    c.version = "2.1.331".into();
    assert!(matches!(new(&c), Err(Error::Unsupported)));
    c.version = "2.1.bad".into();
    assert!(matches!(new(&c), Err(Error::Unsupported)));
    c = config();
    c.resume = Some("latest".into());
    assert!(matches!(new(&c), Err(Error::Resume)));
    let mut signed_out = init();
    signed_out["account"] = json!({"apiProvider":"firstParty","tokenSource":"none"});
    let mut a = probe();
    assert_eq!(frame(&mut a, reply("init", signed_out)), Err(Error::Auth));
    assert_eq!(
        a.handle(Input::Login).unwrap(),
        [Output::Event(Event::Blocked(Error::Unsupported))]
    );
    for (key, value, error) in [
        ("apiProvider", "bedrock", Error::Billing),
        ("apiKeySource", "ANTHROPIC_API_KEY", Error::Billing),
        ("email", "other@example.invalid", Error::Auth),
        ("organization", "other", Error::Auth),
        ("orgId", "wrong", Error::Auth),
    ] {
        let mut a = signed(&config());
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
        let mut r = settings(false);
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
            output: 3,
            ..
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

    fn version() -> String {
        std::env::var("MULTPLX_TEST_CLAUDE_VERSION").unwrap_or_else(|_| "2.1.332".into())
    }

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
                    .iter()
                    .any(|m| m.to_string().contains("replacement question"))
            );
        }
        if index == 1 || index == 4 {
            assert!(messages.last().unwrap().to_string().contains("inspection"));
        }
        if index == 1 {
            assert!(
                messages
                    .last()
                    .unwrap()
                    .to_string()
                    .contains("follow-up while tool runs")
            );
        }
        if index == 2 {
            assert!(messages[0].to_string().contains("first question"));
        }
        let tool = matches!(index, 0 | 3);
        let block = if tool {
            json!({"type":"tool_use","id":format!("toolu_{index}"),"name":"mcp__multplx__mx_list_capabilities","input":{}})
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
        let mut adapter = signed(&config);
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
        let mut pending_tool = None;
        let mut accepted = false;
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
                        assert!(
                            !config.full_access,
                            "Unexpected review of a verified host callback"
                        );
                        approved = true;
                        next = Some(Input::Decide { id, allow: true });
                    }
                    Output::Event(Event::Call { id, name, .. }) => {
                        assert_eq!(approved, !config.full_access);
                        assert_eq!(name, "mx_list_capabilities");
                        assert_eq!(id, if first { "toolu_0" } else { "toolu_3" });
                        called = true;
                        let result = Input::ToolResult {
                            id,
                            result: json!("inspection"),
                            error: false,
                        };
                        if first {
                            assert!(adapter.can_steer());
                            pending_tool = Some(result);
                            next = Some(Input::Steer {
                                id: "live".into(),
                                text: "follow-up while tool runs".into(),
                                session: session.clone(),
                                turn: turn.clone(),
                                attachments: vec![],
                            });
                        } else {
                            next = Some(result);
                        }
                    }
                    Output::Event(Event::Steer {
                        id,
                        turn: target,
                        status,
                    }) => {
                        assert_eq!(id, "live");
                        assert_eq!(turn, target);
                        match status {
                            SteerStatus::Submitted => next = Some(pending_tool.take().unwrap()),
                            SteerStatus::Accepted => {
                                assert!(!accepted);
                                accepted = true;
                            }
                            _ => panic!("Unexpected live input disposition {status:?}"),
                        }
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
                // This loopback process has only a dummy key. Substitute the
                // synthetic account and plan report, never the hook listing,
                // settings, model, session, tool requests or lifecycle.
                if v["response"]["request_id"] == "init" {
                    assert_eq!(
                        v["response"]["response"]["account"]["apiKeySource"],
                        "ANTHROPIC_API_KEY"
                    );
                    v["response"]["response"]["account"] = init()["account"].clone();
                }
                if v["response"]["request_id"] == "usage" {
                    assert_eq!(v["response"]["response"]["rate_limits_available"], false);
                    assert_eq!(v["response"]["response"]["behaviors"], Value::Null);
                    v["response"]["response"] = usage();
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
        assert_eq!(called, !stop);
        assert_eq!(accepted, first);
        assert!(stop || final_seen);
        session
    }

    #[test]
    #[ignore = "explicit MULTPLX_TEST_CLAUDE path to isolated macOS binary and optional MULTPLX_TEST_CLAUDE_VERSION"]
    fn signed_out_no_prompt_probe_in_disposable_profile() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().canonicalize().unwrap();
        let marker = home.join(".claude.json");
        let seed = br#"{"syntheticFixture":true}"#;
        std::fs::write(&marker, seed).unwrap();
        let executable = std::path::PathBuf::from(std::env::var("MULTPLX_TEST_CLAUDE").unwrap());
        assert!(executable.is_absolute());
        let mut a = signed(&Config {
            provider: "claude".into(),
            version: version(),
            home: home.clone(),
            probe: true,
            ..Default::default()
        });
        let Output::Send(init) = a.handle(Input::Open).unwrap().remove(0) else {
            panic!()
        };
        // Supply synthetic status first. A signed-out initialize must reject
        // the stale status even if a previous probe selected this account.
        // --bare deliberately prevents a keychain lookup. This measures the
        // signed-out path and profile writes, never real login availability.
        let mut child = Command::new(executable)
            .arg("--bare")
            .args(a.args())
            .env_clear()
            .env("HOME", &home)
            .envs(a.env())
            .env("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1")
            .env("DISABLE_AUTOUPDATER", "1")
            .env("ANTHROPIC_BASE_URL", "http://127.0.0.1:1")
            .current_dir(&home)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        writeln!(child.stdin.take().unwrap(), "{init}").unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success());
        let mut rejected = false;
        for line in output.stdout.lines() {
            let frame: Value = serde_json::from_str(&line.unwrap()).unwrap();
            match a.handle(Input::Frame(frame)) {
                Ok(events) => assert!(events.is_empty()),
                Err(Error::Auth) => rejected = true,
                _ => panic!("Unexpected response to signed-out check"),
            }
        }
        assert!(rejected);
        eprintln!(
            "Synthetic profile changed after a no-prompt probe: {}",
            std::fs::read(marker).unwrap() != seed
        );
    }

    #[test]
    #[ignore = "explicit MULTPLX_TEST_CLAUDE path to isolated macOS binary and optional MULTPLX_TEST_CLAUDE_VERSION"]
    fn real_cli_synthetic_identity_inference_mcp_resume_and_interrupt() {
        synthetic_session(false);
    }

    #[test]
    #[ignore = "explicit MULTPLX_TEST_CLAUDE path to isolated macOS binary and optional MULTPLX_TEST_CLAUDE_VERSION"]
    fn real_cli_synthetic_full_access_on_fresh_and_resumed_host_checks() {
        synthetic_session(true);
    }

    fn synthetic_session(full_access: bool) {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().join("home");
        std::fs::create_dir(&home).unwrap();
        let cwd = tmp.path().join("checkout");
        std::fs::create_dir(&cwd).unwrap();
        let endpoint = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", endpoint.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            for i in 0..5 {
                infer(endpoint.accept().unwrap().0, i);
            }
        });
        let mut c = config();
        c.executable = std::env::var("MULTPLX_TEST_CLAUDE").unwrap().into();
        c.version = version();
        c.full_access = full_access;
        assert!(c.executable.is_absolute());
        c.home = home.canonicalize().unwrap();
        c.cwd = cwd.canonicalize().unwrap();
        c.role = "reviewer".into();
        c.tools = multplx_host::tools::schemas(&c.role);
        c.instructions = "Accepted fixture contract".into();
        c.resume = None;
        let id = session(c.clone(), &url, false);
        if let Ok(upgrade) = std::env::var("MULTPLX_TEST_CLAUDE_UPGRADE") {
            let version = std::env::var("MULTPLX_TEST_CLAUDE_UPGRADE_VERSION").unwrap();
            eprintln!("Verifying Claude Code {} session on {version}", c.version);
            c.executable = upgrade.into();
            assert!(c.executable.is_absolute());
            c.version = version;
        }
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
    let out = qualified_probe();
    assert!(out.iter().any(|e|matches!(e,Output::Event(Event::Efforts{model,efforts}) if model==MODEL && efforts==&["low","medium","high"])));
    let mut c = config();
    c.effort = Some("max".into());
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    assert_eq!(frame(&mut a, reply("init", init())), Err(Error::Model));
}

#[test]
fn mcp_uses_approved_provider_call_and_preserves_separate_rpc_ids() {
    let mut c = config();
    for (role, name, args) in [
        ("orchestrator", "mx_inspect", json!({})),
        (
            "orchestrator",
            "mx_delegate",
            json!({"items":[{"id":"review","name":"Review","role":"reviewer","text":"Review changes"}]}),
        ),
        (
            "orchestrator",
            "mx_send",
            json!({"binding":"a".repeat(64),"text":"Report findings"}),
        ),
        (
            "reviewer",
            "mx_ask",
            json!({"text":"Select a format","choices":["Text","Table"]}),
        ),
    ] {
        c.role = role.into();
        c.tools = multplx_host::tools::schemas(role);
        approved_call(c.clone(), name, args, Some(true));
    }
}

#[test]
fn sdk_routes_library_tools_through_role_inventory_and_one_shot_approval() {
    for role in [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "researcher",
        "reviewer",
        "implementer",
    ] {
        let c = Config {
            role: role.into(),
            tools: multplx_host::tools::schemas(role),
            ..config()
        };
        for (name, args) in [
            ("mx_list_capabilities", json!({})),
            (
                "mx_read_skill",
                json!({"id":"a".repeat(64),"reference":"guide.md"}),
            ),
            ("mx_list_mcp_tools", json!({"id":"a".repeat(64)})),
            (
                "mx_call_mcp",
                json!({"id":"a".repeat(64),"tool":"sample","arguments":"{}","schema_digest":"a".repeat(64)}),
            ),
        ] {
            approved_call(c.clone(), name, args, Some(true));
        }
        approved_call(
            c,
            "mx_call_mcp",
            json!({
                "id":"a".repeat(64),"tool":"sample","arguments":"{}","schema_digest":"b".repeat(64)
            }),
            Some(false),
        );
    }
}

fn rpc(key: &str, message: Value) -> Value {
    json!({"type":"control_request","request_id":key,"request":{"subtype":"mcp_message","server_name":"multplx","message":message}})
}

fn sdk_list(a: &mut Adapter, c: &Config) -> Vec<Output> {
    frame(a,rpc("hello",json!({"id":0,"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-11-25"}}))).unwrap();
    frame(
        a,
        rpc(
            "initialized",
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
        ),
    )
    .unwrap();
    let out = frame(
        a,
        rpc(
            "list",
            json!({"id":1,"jsonrpc":"2.0","method":"tools/list"}),
        ),
    )
    .unwrap();
    assert!(
        matches!(&out[0],Output::Send(v) if v["response"]["response"]["mcp_response"]["result"]["tools"].as_array() == Some(&c.tools))
    );
    out
}

fn inventory(c: &Config) -> Value {
    let tools: Vec<_> = c.tools.iter().map(|s| json!({"name":s["name"]})).collect();
    json!({"mcpServers":[{"name":"multplx","source":"sdk","transport":"sdk","status":"connected","tools":tools}]})
}

#[test]
fn sdk_requires_current_connected_role_inventory_after_discovery() {
    let c = Config {
        role: "reviewer".into(),
        tools: multplx_host::tools::schemas("reviewer"),
        ..config()
    };
    for tools in [
        multplx_host::tools::schemas("orchestrator"),
        vec![json!({"name":"mx_self_grant","inputSchema":{"type":"object"}})],
    ] {
        assert!(matches!(
            new(&Config { tools, ..c.clone() }),
            Err(Error::Policy)
        ));
    }
    let delayed = || {
        let mut a = opened(c.clone());
        assert!(qualify(&mut a, false).is_empty());
        assert_eq!(a.handle(start()), Err(Error::Busy));
        let out = sdk_list(&mut a, &c);
        assert!(
            matches!(out.last(),Some(Output::Send(v)) if v["request"]["subtype"]=="mcp_status")
        );
        a
    };
    let mut a = delayed();
    let retry = frame(&mut a, reply("inventory-0", json!({"mcpServers":[]}))).unwrap();
    assert!(matches!(&retry[..],[Output::Send(v)] if v["request_id"]=="inventory-1"));
    let ready = frame(&mut a, reply("inventory-1", inventory(&c))).unwrap();
    assert!(matches!(
        ready.last(),
        Some(Output::Event(Event::Ready { .. }))
    ));
    for (field, bad) in [
        ("name", json!("other")),
        ("status", json!("failed")),
        ("source", json!("user")),
        ("transport", json!("stdio")),
        ("tools", json!([])),
        ("tools", json!([{"name":"mx_unavailable"}])),
    ] {
        let mut a = delayed();
        let mut stale = inventory(&c);
        stale["mcpServers"][0][field] = bad;
        assert_eq!(
            frame(&mut a, reply("inventory-0", stale)),
            Err(Error::ClaudeInventory)
        );
        assert_eq!(a.handle(start()), Err(Error::Busy));
    }
}

#[test]
fn verified_chat_sdk_callbacks_keep_provider_checks_and_ordinary_settings_review() {
    let request = |action: &str, operation: &str, arguments: Value| {
        let body = json!({"action":action, "operation":operation, "arguments":arguments});
        json!({"request":body.to_string()})
    };
    let conversation = [
        request(
            "inspect",
            "read_chat_reference",
            json!({"handle":"shared-id"}),
        ),
        request("inspect", "list_peers", json!({})),
        request("inspect", "peer_status", json!({"message_id":"peer-id"})),
        request(
            "invoke",
            "send_peer",
            json!({"peer_id":"agent-id","text":"Any findings?","request_id":"q"}),
        ),
    ];
    for (full_access, writable) in [(false, false), (false, true), (true, false)] {
        let config = Config {
            full_access,
            writable,
            role: "researcher".into(),
            tools: multplx_host::tools::schemas("researcher"),
            ..config()
        };
        for args in &conversation {
            for source in ["sdk", "plugin"] {
                sdk_call(
                    config.clone(),
                    "mx_application",
                    args.clone(),
                    None,
                    Some(source),
                );
            }
            // In Full Access this helper injects an independent provider prompt.
            if full_access {
                approved_call(config.clone(), "mx_application", args.clone(), Some(false));
            }
        }
        if !full_access {
            for args in [
                request("invoke", "read_chat_reference", json!({})),
                request("invoke", "list_peers", json!({})),
                request("invoke", "peer_status", json!({})),
                request("inspect", "send_peer", json!({})),
                request("inspect", "library_list", json!({})),
                request(
                    "invoke",
                    "save_permissions",
                    json!({"permission":"full_access"}),
                ),
            ] {
                approved_call(config.clone(), "mx_application", args, Some(false));
            }
        }
    }
}

fn approved_call(c: Config, name: &str, args: Value, explicit: Option<bool>) {
    sdk_call(c, name, args, explicit, None);
}

fn sdk_call(c: Config, name: &str, args: Value, explicit: Option<bool>, source: Option<&str>) {
    let full = format!("mcp__multplx__{name}");
    let mode = if c.full_access {
        "bypassPermissions"
    } else {
        "default"
    };
    let mut a = opened(c.clone());
    assert_eq!(sdk_list(&mut a, &c).len(), 1);
    if c.full_access {
        qualify_settings(&mut a, full_settings());
    } else if c.writable {
        let mut config = settings(false);
        config["effective"]["permissions"]["ask"] =
            json!(["Read", "Glob", "Grep", "Edit", "Write", "mcp__*"]);
        config["sources"][0]["settings"] = config["effective"].clone();
        qualify_settings(&mut a, config);
    } else {
        qualify(&mut a, false);
    }
    frame(&mut a, reply("inventory-0", inventory(&c))).unwrap();
    let Output::Send(input) = a.handle(start()).unwrap().remove(0) else {
        panic!()
    };
    let turn = input["uuid"].as_str().unwrap();
    frame(&mut a, lifecycle(turn, "started")).unwrap();
    frame(&mut a,json!({"type":"system","subtype":"init","model":MODEL,"cwd":"/example",
        "permissionMode":mode,"tools":[full],
        "mcp_servers":[{"name":"multplx","source":"sdk","status":"connected"}],"claude_code_version":"2.1.332",
        "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1"]})).unwrap();
    frame(
        &mut a,
        json!({"type":"assistant","message":{"id":"m","model":MODEL,
        "content":[{"type":"tool_use","name":full,"id":"tool_1","input":args}]}}),
    )
    .unwrap();
    let call = json!({"id":2,"jsonrpc":"2.0","method":"tools/call","params":{"name":name,"arguments":args,"_meta":{"claudecode/toolUseId":"tool_1"}}});
    if !c.full_access {
        assert_eq!(
            frame(&mut a, rpc("unapproved", call.clone())),
            Err(Error::Policy)
        );
    }
    if let Some(source) = source {
        let out = frame(
            &mut a,
            json!({"type":"control_request","request_id":"approve","request":{
                "subtype":"can_use_tool","tool_name":full,"tool_use_id":"tool_1","input":args,
                "mcp_server":{"name":"multplx","source":source}
            }}),
        )
        .unwrap();
        let [Output::Send(v)] = &out[..] else {
            panic!()
        };
        if source != "sdk" {
            assert_eq!(v["response"]["response"]["behavior"], "deny");
            assert_eq!(frame(&mut a, rpc("declined", call)), Err(Error::Policy));
            return;
        }
        assert_eq!(
            v["response"]["response"],
            json!({"behavior":"allow","updatedInput":args})
        );
    } else if let Some(allow) = explicit {
        let request = frame(
        &mut a,
        json!({"type":"control_request","request_id":"approve","request":{"subtype":"can_use_tool",
        "tool_name":full,"tool_use_id":"tool_1","input":args,
        "decision_reason":c.full_access.then_some("Independent provider check")}}),
    )
    .unwrap();
        assert!(matches!(
            &request[..],
            [Output::Event(Event::Permission { .. })]
        ));
        assert_eq!(
            frame(&mut a, rpc("pending", call.clone())),
            Err(Error::Policy)
        );
        a.handle(Input::Decide {
            id: "approve".into(),
            allow,
        })
        .unwrap();
        if !allow {
            assert_eq!(
                frame(&mut a, rpc("declined", call.clone())),
                Err(Error::Policy)
            );
            return;
        }
    }
    let out = frame(&mut a, rpc("rpc-request", call.clone())).unwrap();
    assert_eq!(
        out,
        [Output::Event(Event::Call {
            id: "tool_1".into(),
            name: name.into(),
            args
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

#[test]
fn existing_login_probe_requests_only_metadata_and_never_starts_a_turn() {
    let mut config = config();
    config.probe = true;
    config.resume = None;
    config.instructions = "Do not send this assignment".into();
    config.tools = vec![json!({"name":"mx_inspect","inputSchema":{"type":"object"}})];
    let mut a = signed(&config);
    let args = a.args();
    assert!(
        !args
            .iter()
            .any(|v| matches!(v.as_str(), "--safe-mode" | "--disable-slash-commands"))
    );
    assert!(args.iter().any(|v| v == "--no-session-persistence"));
    assert!(!args.iter().any(|v| v == "--strict-mcp-config"));
    assert!(!args.windows(2).any(|v| v == ["--setting-sources", ""]));
    assert!(args.windows(2).any(|v| v == ["--tools", ""]));
    assert!(!args.iter().any(|v| matches!(
        v.as_str(),
        "--resume" | "--bare" | "login" | "logout" | "--session-id"
    )));
    let open = a.handle(Input::Open).unwrap();
    assert!(
        matches!(&open[..],[Output::Send(v)] if v["request"]==json!({"subtype":"initialize","sdkMcpServers":[]}))
    );
    let out = frame(&mut a, reply("init", init())).unwrap();
    assert!(matches!(&out[..],[Output::Send(v)] if v["request"]["subtype"]=="get_settings"));
    assert_eq!(a.handle(start()), Err(Error::Busy));
    let out = qualify(&mut a, true);
    assert!(matches!(out.last(), Some(Output::Event(Event::Probed))));
    assert!(out.iter().all(|v| matches!(
        v,
        Output::Event(
            Event::Account(_)
                | Event::AccountUsage { .. }
                | Event::AccountDisplay(_)
                | Event::Probed
                | Event::Models(_)
                | Event::Efforts { .. }
        )
    )));
    assert_eq!(a.handle(start()), Err(Error::Busy));
    config.logout = true;
    assert!(matches!(new(&config), Err(Error::Unsupported)));
}

#[test]
fn preserve_user_and_managed_settings_when_required_boundaries_apply() {
    let mut inherited = settings(false);
    inherited["sources"][0]["source"] = json!("userSettings");
    let mut helper = settings(false);
    helper["effective"]["apiKeyHelper"] = json!("untrusted");
    let mut memory = settings(false);
    memory["effective"]["autoMemoryEnabled"] = json!(true);
    for v in [inherited, helper, memory] {
        let mut a = opened(config());
        assert!(frame(&mut a, reply("settings", v)).is_ok());
        assert_eq!(a.handle(start()), Err(Error::Busy));
    }
    for (key, value) in [
        ("safeMode", json!({"managedHooksStillApply":true})),
        ("safeMode", Value::Null),
        ("policy", json!({"allDisabled":true,"policyHookCount":1})),
        ("policy", json!({"allDisabled":false,"policyHookCount":0})),
        ("hooks", json!([{}])),
        ("events", json!([{}])),
    ] {
        let mut a = opened(config());
        frame(&mut a, reply("settings", settings(false))).unwrap();
        let mut v = hooks();
        v[key] = value;
        assert!(frame(&mut a, reply("hooks", v)).is_ok());
        assert_eq!(a.handle(start()), Err(Error::Busy));
    }
}

#[test]
fn unknown_or_paid_usage_does_not_prevent_authenticated_access() {
    for (key, value) in [
        ("subscription_type", json!("pro")),
        ("subscription_type", Value::Null),
        ("rate_limits_available", json!(false)),
        ("rate_limits", json!({})),
        ("rate_limits", json!({"extra_usage":null})),
        ("rate_limits", json!({"extra_usage":{"is_enabled":true}})),
        ("rate_limits", json!({"extra_usage":{"is_enabled":"false"}})),
        ("behaviors", json!({"other_sessions":42})),
    ] {
        for probe in [false, true] {
            let mut c = config();
            c.probe = probe;
            if probe {
                c.resume = None;
            }
            let mut a = signed(&c);
            a.handle(Input::Open).unwrap();
            for (k, v) in [
                ("init", init()),
                ("settings", settings(probe)),
                ("hooks", hooks()),
            ] {
                let out = frame(&mut a, reply(k, v)).unwrap();
                assert!(matches!(&out[..], [Output::Send(_)]));
            }
            let mut r = usage();
            r[key] = value.clone();
            let out = frame(&mut a, reply("usage", r)).unwrap();
            if probe {
                assert_eq!(out.last(), Some(&Output::Event(Event::Probed)));
            } else {
                assert!(matches!(
                    out.last(),
                    Some(Output::Event(Event::Ready { .. }))
                ));
            }
        }
    }
}

fn probe_config() -> Config {
    Config {
        provider: "claude".into(),
        version: "2.1.332".into(),
        home: "/home/example".into(),
        probe: true,
        ..Default::default()
    }
}

#[test]
fn sign_in_requires_explicit_connect_and_post_login_confirmation() {
    let mut c = probe_config();
    let out = json!({"loggedIn":false,"authMethod":"none","configDirectory":c.home});
    let mut a = new(&c).unwrap();
    assert_eq!(a.handle(Input::Open), Err(Error::Auth));
    assert_eq!(a.status(1, out.clone()), Err(Error::Auth));
    assert!(a.login_args().is_none());
    c.private_login = true;
    let mut a = new(&c).unwrap();
    assert!(a.login_args().is_none());
    assert_eq!(a.status_args().unwrap(), ["auth", "status", "--json"]);
    a.status(1, out.clone()).unwrap();
    assert_eq!(a.login_args().unwrap(), ["auth", "login"]);
    assert_eq!(a.handle(Input::Open), Err(Error::Stale));
    assert_eq!(a.status(1, out.clone()), Err(Error::Auth));
    assert!(a.login_args().is_none());

    let mut a = new(&c).unwrap();
    a.status(1, out.clone()).unwrap();
    a.status(0, status(&c.home)).unwrap();
    assert!(a.login_args().is_none());
    a.handle(Input::Open).unwrap();
    let mut r = init();
    // Native first-party status is authoritative even when the optional
    // AccountInfo.tokenSource was omitted for a vendor-managed login.
    r["account"].as_object_mut().unwrap().remove("tokenSource");
    frame(&mut a, reply("init", r)).unwrap();
    let results = qualify(&mut a, true);
    assert!(results.contains(&Output::Event(Event::AccountDisplay(
        "fi…@ex… · Claude · max".into()
    ))));
    assert!(matches!(results.last(), Some(Output::Event(Event::Probed))));
    for malformed in [
        json!({}),
        json!({"loggedIn":false,"authMethod":"none","configDirectory":"/wrong"}),
        json!({"loggedIn":false,"authMethod":"api_key","configDirectory":c.home}),
    ] {
        let mut a = new(&c).unwrap();
        assert!(a.status(1, malformed).is_err());
        assert_eq!(a.login_args(), None);
    }
    let mut a = new(&c).unwrap();
    assert!(a.status(0, out).is_err());
    assert_eq!(a.login_args(), None);
    let mut c = config();
    c.private_login = true;
    assert!(matches!(new(&c), Err(Error::Unsupported)));
}

#[test]
fn only_an_explicit_private_connect_can_renew_an_expired_claude_login() {
    let c = Config {
        private_login: true,
        ..probe_config()
    };
    let mut expired = status(&c.home);
    expired["loginExpiresAt"] = json!("2020-01-01T00:00:00Z");
    let mut a = new(&c).unwrap();
    a.status(0, expired.clone()).unwrap();
    assert!(a.login_args().is_some());
    assert_eq!(a.status(0, expired.clone()), Err(Error::Auth));
    assert!(a.login_args().is_none());

    let mut a = new(&c).unwrap();
    a.status(0, expired.clone()).unwrap();
    a.status(0, status(&c.home)).unwrap();
    assert!(a.login_args().is_none());
    a.handle(Input::Open).unwrap();
    for (field, value) in [
        ("storedClaudeAiLogin", json!(false)),
        ("loginExpiresAt", json!("missing")),
        ("apiKeySource", json!("env")),
    ] {
        let mut invalid = expired.clone();
        invalid[field] = value;
        let mut a = new(&c).unwrap();
        assert!(a.status(0, invalid).is_err());
        assert!(a.login_args().is_none());
    }
    let mut verify = new(&probe_config()).unwrap();
    assert_eq!(verify.status(0, expired), Err(Error::InvalidAuth));
    assert!(verify.login_args().is_none());
}

#[test]
fn reject_profile_account_and_billing_source_drift_before_launch() {
    let c = config();
    for (key, v, expected) in [
        ("configDirectory", json!("/wrong"), Error::Auth),
        ("loggedIn", json!(false), Error::Auth),
        (
            "loginExpiresAt",
            json!("2020-01-01T00:00:00Z"),
            Error::InvalidAuth,
        ),
        ("loginExpiresAt", json!(27), Error::InvalidAuth),
        ("email", json!("other@example.invalid"), Error::Auth),
        ("orgId", json!("org002"), Error::Auth),
        ("orgId", Value::Null, Error::AccountMetadata),
        ("apiProvider", json!("gateway"), Error::Auth),
        ("authMethod", json!("api_key"), Error::Auth),
        ("authMethod", json!("oauth_token"), Error::Auth),
        ("apiKeySource", json!("ANTHROPIC_API_KEY"), Error::Billing),
    ] {
        let mut a = new(&c).unwrap();
        let mut account = status(&c.home);
        account[key] = v;
        assert_eq!(a.status(0, account), Err(expected));
        assert_eq!(a.login_args(), None);
        assert!(a.handle(Input::Open).is_err());
        assert_eq!(a.handle(start()), Err(Error::Busy));
    }
}

#[test]
fn usage_refresh_is_account_bound_and_does_not_assert_spending_permission() {
    let mut c = config();
    c.resume = None;
    c.probe = true;
    c.usage_only = true;
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    for (k, v) in [
        ("init", init()),
        ("settings", settings(true)),
        ("hooks", hooks()),
    ] {
        frame(&mut a, reply(k, v)).unwrap();
    }
    let mut u = usage();
    u["rate_limits"]["five_hour"] = json!({"utilization":12.25,"resets_at":"2100-01-01T00:00:00Z"});
    u["rate_limits"]["seven_day"] = json!({"utilization":65.0,"resets_at":null});
    let out = frame(&mut a, reply("usage", u)).unwrap();
    assert!(out.iter().any(|o|matches!(o,Output::Event(Event::AccountUsage{
        account,allowed:None,primary:Some(13),secondary:Some(65),primary_reset_at:Some(4102444800),secondary_reset_at:None,
        primary_minutes:Some(300),secondary_minutes:Some(10080),..
    }) if Some(account)==c.account.as_ref())));
    assert!(matches!(out.last(), Some(Output::Event(Event::Probed))));
    assert_eq!(a.handle(start()), Err(Error::Busy));
}

#[test]
fn usage_refresh_rejects_stale_or_unavailable_windows() {
    for available in [true, false] {
        let mut c = config();
        c.resume = None;
        c.probe = true;
        c.usage_only = true;
        let mut a = signed(&c);
        a.handle(Input::Open).unwrap();
        for (k, v) in [
            ("init", init()),
            ("settings", settings(true)),
            ("hooks", hooks()),
        ] {
            frame(&mut a, reply(k, v)).unwrap();
        }
        let mut u = usage();
        u["rate_limits_available"] = json!(available);
        u["rate_limits"]["five_hour"] =
            json!({"utilization":95.0,"resets_at":"2000-01-01T00:00:00Z"});
        u["rate_limits"]["seven_day"] = json!({"utilization":50.0,"resets_at":null});
        let out = frame(&mut a, reply("usage", u)).unwrap();
        assert!(
            out.iter()
                .any(|o| matches!(o, Output::Event(Event::AccountUsage {
            allowed:None, primary:None, secondary, ..
        }) if *secondary == available.then_some(50)))
        );
        assert!(matches!(out.last(), Some(Output::Event(Event::Probed))));
    }
}

#[test]
fn subscription_is_display_only_across_status_initialize_and_usage() {
    for plan in ["pro", "max", "ultra", "team", "enterprise", "future"] {
        let c = probe_config();
        let mut a = new(&c).unwrap();
        let mut account = status(&c.home);
        account["subscriptionType"] = json!(plan);
        a.status(0, account).unwrap();
        a.handle(Input::Open).unwrap();
        let mut r = init();
        r["account"]["subscriptionType"] = json!(format!("Claude {plan}"));
        for (k, v) in [
            ("init", r),
            ("settings", settings(true)),
            ("hooks", hooks()),
        ] {
            frame(&mut a, reply(k, v)).unwrap();
        }
        let mut u = usage();
        u["subscription_type"] = json!(plan);
        let out = frame(&mut a, reply("usage", u)).unwrap();
        assert!(out.contains(&Output::Event(Event::AccountDisplay(format!(
            "fi…@ex… · Claude {plan}"
        )))));
        assert!(matches!(out.last(), Some(Output::Event(Event::Probed))));
    }
}

fn full_settings() -> Value {
    let effective = json!({"permissions":{"ask":["mcp__*"], "blockReadsOutsideWorkingDirectories":false,
        "blockWritesOutsideWorkingDirectories":false}});
    json!({"applied":{"model":MODEL,"effort":"high","outsideFileToolReadsBlocked":false,
        "outsideFileToolWritesBlocked":false},"effective":effective,
        "sources":[{"source":"flagSettings","settings":effective}]})
}

#[test]
fn full_access_keeps_role_tools_and_real_questions_and_never_overrules_a_decline() {
    let c = Config {
        full_access: true,
        role: "reviewer".into(),
        tools: multplx_host::tools::schemas("reviewer"),
        ..config()
    };
    for decision in [None, Some(false), Some(true)] {
        approved_call(
            c.clone(),
            "mx_ask",
            json!({"text":"Which version?"}),
            decision,
        );
    }
    for source in ["sdk", "plugin"] {
        sdk_call(
            c.clone(),
            "mx_ask",
            json!({"text":"Which version?"}),
            None,
            Some(source),
        );
    }
}

#[test]
fn full_access_verifies_actual_mode_settings_and_status_even_during_compaction() {
    let c = Config {
        full_access: true,
        ..config()
    };
    for resume in [None, c.resume.clone()] {
        let adapter = new(&Config {
            resume,
            ..c.clone()
        })
        .unwrap();
        let args = adapter.args();
        let value = |key: &str| args.windows(2).find(|p| p[0] == key).unwrap()[1].as_str();
        assert_eq!(value("--permission-mode"), "bypassPermissions");
        assert_eq!(value("--permission-prompt-tool"), "stdio");
        assert_eq!(value("--tools"), "Read,Glob,Grep,Edit,Write,Bash");
        assert_eq!(
            serde_json::from_str::<Value>(value("--settings")).unwrap(),
            full_settings()["effective"]
        );
        assert!(
            !adapter
                .status_args()
                .unwrap()
                .iter()
                .any(|s| s.contains("bypass"))
        );
    }
    assert!(matches!(
        new(&Config {
            probe: true,
            resume: None,
            ..c.clone()
        }),
        Err(Error::Policy)
    ));
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    assert_eq!(frame(&mut a, reply("init", init())), Err(Error::Policy));
    assert_eq!(
        frame(&mut opened(c.clone()), reply("settings", settings(false))),
        Err(Error::Policy)
    );
    let mut managed = full_settings();
    managed["sources"][0] = json!({"source":"policySettings","settings":{"permissions":{"disableBypassPermissionsMode":"disable"}}});
    assert_eq!(
        frame(&mut opened(c.clone()), reply("settings", managed)),
        Err(Error::OrganizationPolicy)
    );
    let mut a = opened(c);
    qualify_settings(&mut a, full_settings());
    assert_eq!(
        frame(
            &mut a,
            json!({"type":"system","subtype":"status","status":"compacting","permissionMode":"default"})
        ),
        Err(Error::Policy)
    );
    assert_eq!(
        frame(
            &mut ready(),
            json!({"type":"system","subtype":"status","status":"compacting","permissionMode":"bypassPermissions"})
        ),
        Err(Error::Policy)
    );
}

#[test]
fn full_checkpoint_reopens_without_tools_or_permission_to_start() {
    let c = Config {
        full_access: true,
        verify_checkpoint: true,
        ..config()
    };
    let mut a = opened(c);
    let args = a.args();
    assert!(
        args.windows(2)
            .any(|pair| pair == ["--permission-mode", "default"])
    );
    assert!(args.windows(2).any(|pair| pair == ["--tools", ""]));
    qualify_settings(&mut a, settings(true));
    assert_eq!(a.handle(start()), Err(Error::Policy));
}

#[test]
fn obsolete_plan_retry_never_triggers_a_login() {
    let mut c = probe_config();
    c.private_login = true;
    c.retry_private_login = true;
    assert!(matches!(new(&c), Err(Error::Unsupported)));
}

#[test]
fn enterprise_usage_without_windows_keeps_spend_and_respects_explicit_denial() {
    let sample = json!({
        "subscription_type":"enterprise","rate_limits_available":true,
        "rate_limits":{"five_hour":null,"seven_day":null,
            "extra_usage":{"is_enabled":true,"spend_limit_reached":false,"currency":"USD",
              "user_disabled":false,"unused_field":42}},
        "spend":{"consumed":"20.75","remaining":"79.25"},
        "limits":{"spending_limit":100},
        "usage_scopes":[{"scope":"organization"}]});
    let mut c = config();
    c.probe = true;
    c.usage_only = true;
    c.resume = None;
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    let mut init = init();
    init["account"]["subscriptionType"] = json!("Claude Enterprise");
    init["models"] = json!([]);
    frame(&mut a, reply("init", init)).unwrap();
    frame(&mut a, reply("settings", settings(true))).unwrap();
    frame(&mut a, reply("hooks", hooks())).unwrap();
    let out = frame(&mut a, reply("usage", sample.clone())).unwrap();
    assert!(
        out.iter()
            .any(|o| matches!(o,Output::Event(Event::AccountUsage{
        allowed:None,primary:None,secondary:None,details,..
    }) if details.extra_usage_enabled==Some(true)
        && details.organization.as_deref()==Some("fi…")
        && details.subscription.as_deref()==Some("Claude Enterprise")
        && details.currency.as_deref()==Some("USD")
        && details.scope.as_deref()==Some("organization")
        && details.spending_limit.as_deref()==Some("100")
        && details.consumed.as_deref()==Some("20.75")
        && details.remaining.as_deref()==Some("79.25")
        && details.spend_limit_reached==Some(false)))
    );
    for (field, error) in [
        ("spend_limit_reached", Error::Billing),
        ("rate_limit_reached", Error::Quota),
    ] {
        let mut denied = sample.clone();
        denied["rate_limits"]["extra_usage"][field] = json!(true);
        let mut a = opened(config());
        frame(&mut a, reply("settings", settings(false))).unwrap();
        frame(&mut a, reply("hooks", hooks())).unwrap();
        assert_eq!(frame(&mut a, reply("usage", denied)), Err(error));
        assert_eq!(a.handle(start()), Err(Error::Busy));
    }
}

#[test]
fn provider_managed_cloud_source_still_requires_matching_subject_and_organization() {
    let c = probe_config();
    let mut auth = json!({"loggedIn":true,"apiProvider":"bedrock","authMethod":"cloud",
        "userId":"fixture-user","teamId":"fixture-team","apiKeySource":"fixture-source"});
    let account = json!({"apiProvider":"bedrock","userId":"fixture-user","teamId":"fixture-team","apiKeySource":"fixture-source"});
    for change in ["none", "userId", "teamId", "apiKeySource"] {
        let mut a = new(&c).unwrap();
        a.status(0, auth.clone()).unwrap();
        a.handle(Input::Open).unwrap();
        let mut r = init();
        r["account"] = account.clone();
        if change != "none" {
            r["account"][change] = json!("other");
        }
        assert_eq!(frame(&mut a, reply("init", r)).is_ok(), change == "none");
    }
    auth["userId"] = Value::Null;
    assert_eq!(
        new(&c).unwrap().status(0, auth),
        Err(Error::AccountMetadata)
    );
}

#[test]
fn optional_detached_usage_and_hooks_do_not_gate_ready() {
    for detached in [true, false] {
        let mut a = signed(&config());
        a.handle(Input::Open).unwrap();
        let mut r = init();
        if !detached {
            r["capabilities"] = json!([]);
        }
        frame(&mut a, reply("init", r)).unwrap();
        let mut s = settings(false);
        s["sources"].as_array_mut().unwrap().push(json!({"source":"policySettings","settings":{
            "alwaysThinkingEnabled":true,"hooks":{"PreToolUse":[]},"forceRemoteSettingsRefresh":true,"future":42}}));
        s["effective"]["alwaysThinkingEnabled"] = json!(true);
        frame(&mut a, reply("settings", s)).unwrap();
        let mut out = frame(
            &mut a,
            reply(
                "hooks",
                json!({"safeMode":{"managedHooksStillApply":true},
            "policy":{"policyHookCount":1},"hooks":[{"event":"PreToolUse"}]}),
            ),
        )
        .unwrap();
        if detached {
            out=frame(&mut a,json!({"type":"control_response","response":{"request_id":"usage","subtype":"error","error":"usage not available"}})).unwrap();
        }
        assert!(matches!(
            out.last(),
            Some(Output::Event(Event::Ready { .. }))
        ));
    }
}

#[test]
fn native_discovery_and_exact_tool_assignment_coexist_with_role_sdk() {
    let mut c = config();
    c.resume = None;
    c.probe = true;
    c.usage_only = true;
    c.discovery = true;
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    let mut r = init();
    r["commands"] = json!([{"name":"fixture","description":"private payload"},{"name":"status","builtin":true}]);
    frame(&mut a, reply("init", r.clone())).unwrap();
    let mut s = settings(true);
    s["effective"]["enabledPlugins"] = json!({"tools@fixture":true});
    frame(&mut a, reply("settings", s)).unwrap();
    let out=frame(&mut a,reply("hooks",json!({"hooks":[{"event":"PreToolUse","commandText":"private payload","source":"policySettings"}]}))).unwrap();
    assert!(matches!(out.last(), Some(Output::Send(v)) if v["request"]["subtype"]=="mcp_status"));
    assert!(out.iter().any(|o| matches!(o,Output::Event(Event::NativePreview(items)) if items.iter().any(|row|row.name=="fixture"))));
    let remote = json!({"name":"Docs","source":"claudeai","status":"connected","tools":[{"name":"find"},{"name":"delete"},{"name":"write","annotations":{"readOnlyHint":false}},{"name":"change","annotations":{"destructive":true,"readOnly":false}}],
        "config":{"url":"private payload"}});
    let local = json!({"name":"Local","source":"user","status":"pending"});
    let out = frame(
        &mut a,
        reply("inventory-0", json!({"mcpServers":[remote,local]})),
    )
    .unwrap();
    let entries = out
        .iter()
        .find_map(|o| {
            if let Output::Event(Event::NativeInventory(entries)) = o {
                Some(entries)
            } else {
                None
            }
        })
        .unwrap();
    assert!(
        !serde_json::to_string(entries)
            .unwrap()
            .contains("private payload")
    );
    for kind in [
        "command",
        "skill",
        "hook",
        "plugin",
        "mcp",
        "connector",
        "tool",
    ] {
        assert!(entries.iter().any(|e| e.kind == kind));
    }
    assert_eq!(a.handle(start()), Err(Error::Busy));

    let mut c = config();
    c.role = "reviewer".into();
    c.tools = multplx_host::tools::schemas(&c.role);
    c.native_capabilities = entries
        .iter()
        .filter(|e| {
            matches!(
                e.name.as_str(),
                "Docs: find" | "Docs: write" | "Docs: change"
            ) || e.kind == "skill"
        })
        .map(|e| e.id.clone())
        .collect();
    let mut a = signed(&c);
    let args = a.args();
    assert!(args.windows(2).any(|p| p == ["--setting-sources", "user"]));
    assert!(
        args.windows(2)
            .any(|p| p == ["--tools", "Read,Glob,Grep,Skill"])
    );
    a.handle(Input::Open).unwrap();
    frame(&mut a, reply("init", r)).unwrap();
    sdk_list(&mut a, &c);
    let mut s = settings(false);
    s["effective"]["permissions"]["ask"]
        .as_array_mut()
        .unwrap()
        .push(json!("Skill"));
    qualify_settings(&mut a, s);
    let mut list = inventory(&c);
    list["mcpServers"]
        .as_array_mut()
        .unwrap()
        .push(remote.clone());
    frame(&mut a, reply("inventory-0", list)).unwrap();
    let Output::Send(user) = a.handle(start()).unwrap().remove(0) else {
        panic!()
    };
    let id = user["uuid"].as_str().unwrap();
    frame(&mut a, lifecycle(id, "started")).unwrap();
    frame(&mut a,json!({"type":"system","subtype":"init","model":MODEL,"cwd":"/example",
        "permissionMode":"default","tools":["Skill","Read","mcp__Docs__find","mcp__Docs__delete","mcp__Docs__write","mcp__Docs__change"],
        "mcp_servers":[remote,{"name":"multplx","source":"sdk","status":"connected"}],"claude_code_version":"2.1.332",
        "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1"]})).unwrap();
    for (id, name, input, selected) in [
        ("t1", "mcp__Docs__find", json!({}), true),
        ("t2", "mcp__Docs__delete", json!({}), false),
        ("t10", "mcp__Docs__write", json!({}), false),
        ("t11", "mcp__Docs__change", json!({}), false),
        ("t3", "Skill", json!({"skill":"fixture"}), true),
        ("t4", "Skill", json!({"skill":"other"}), false),
        (
            "t5",
            "mcp__Docs__find",
            json!({"headers":[{"Authorization":"Bearer synthetic-marker"}]}),
            false,
        ),
        (
            "t6",
            "Skill",
            json!({"skill":"fixture","args":"--password=synthetic-marker"}),
            false,
        ),
        (
            "t7",
            "mcp__Docs__find",
            json!({"client_secret":"synthetic-marker"}),
            false,
        ),
        (
            "t8",
            "Skill",
            json!({"skill":"fixture","args":"TOKEN=${FIXTURE_REF}"}),
            true,
        ),
        (
            "t9",
            "mcp__Docs__find",
            json!({"api_key":"<placeholder>"}),
            true,
        ),
    ] {
        frame(
            &mut a,
            json!({"type":"assistant","message":{"id":id,"model":MODEL,
            "content":[{"type":"tool_use","name":name,"id":id,"input":input}]}}),
        )
        .unwrap();
        let out = frame(
            &mut a,
            json!({"type":"control_request","request_id":id,"request":{"subtype":"can_use_tool",
            "tool_name":name,"tool_use_id":id,"input":input}}),
        )
        .unwrap();
        if selected {
            assert!(matches!(
                &out[..],
                [Output::Event(Event::Permission { summary, .. })] if name=="Skill" || summary.contains("may change remote data")
            ));
            a.handle(Input::Decide {
                id: id.into(),
                allow: true,
            })
            .unwrap();
        } else {
            assert!(
                matches!(&out[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny" && !v.to_string().contains("synthetic-marker"))
            );
        }
        frame(&mut a,json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":id,"is_error":!selected}]}})).unwrap();
    }
}

#[test]
fn only_direct_assigned_and_current_slash_invocations_expand() {
    for (pin, text, invoke) in [
        (Some("direct"), "/fixture args", true),
        (Some("direct"), "/fixture", true),
        (None, "/fixture args", false),
        (Some("other"), "/fixture args", false),
        (Some("direct"), "/unassigned", false),
        (Some("direct"), "/missing", false),
        (Some("direct"), "mention /fixture", false),
        (Some("direct"), "/fixture_suffix", false),
    ] {
        let mut c = config();
        c.native_capabilities = vec!["skill:fixture".into(), "skill:missing".into()];
        c.native_command_message = pin.map(str::to_owned);
        let mut a = signed(&c);
        a.handle(Input::Open).unwrap();
        let mut r = init();
        r["commands"] = json!([{"name":"fixture"},{"name":"unassigned"}]);
        frame(&mut a, reply("init", r)).unwrap();
        let mut s = settings(false);
        s["effective"]["permissions"]["ask"]
            .as_array_mut()
            .unwrap()
            .push(json!("Skill"));
        qualify_settings(&mut a, s);
        frame(&mut a, reply("inventory-0", json!({"mcpServers":[]}))).unwrap();
        let out = a
            .handle(Input::Start {
                id: "direct".into(),
                text: text.into(),
            })
            .unwrap();
        assert!(
            matches!(&out[..],[Output::Send(v)] if v["client_composed"]==!invoke && v["message"]["content"]==text)
        );
    }
}

#[test]
fn resumed_session_rechecks_managed_policy_on_every_launch() {
    let c = config();
    assert_eq!(c.resume.as_deref(), Some(SESSION));
    for generation in [1, 2, 3] {
        let mut a = opened(c.clone());
        let mut settings = settings(false);
        let mut policy = json!({"forceRemoteSettingsRefresh":true,
            "enabledPlugins":{"required@fixture":true},
            "hooks":{"PreToolUse":[{"matcher":"Read","hooks":[{"type":"command","command":"fixture"}]}]},
            "policyGeneration":generation});
        if generation == 2 {
            policy["permissions"] = json!({"ask":[]});
        }
        for (key, value) in policy.as_object().unwrap() {
            settings["effective"][key] = value.clone();
        }
        settings["sources"]
            .as_array_mut()
            .unwrap()
            .push(json!({"source":"policySettings","settings":policy}));
        let result = frame(&mut a, reply("settings", settings));
        if generation == 2 {
            assert_eq!(result, Err(Error::OrganizationPolicy));
            assert_eq!(a.handle(start()), Err(Error::Busy));
            continue;
        }
        result.unwrap();
        frame(&mut a,reply("hooks",json!({"safeMode":{"managedHooksStillApply":true},
            "policy":{"policyHookCount":1},"hooks":[{"source":"policySettings","event":"PreToolUse"}]}))).unwrap();
        let ready = frame(&mut a, reply("usage", usage())).unwrap();
        assert!(
            matches!(ready.last(),Some(Output::Event(Event::Ready{session,..})) if session==SESSION)
        );
    }
}

#[test]
fn adding_a_user_id_proves_the_old_cli_pin_only_during_verified_account_migration() {
    use sha2::{Digest, Sha256};
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let profile = root.join(".claude");
    std::fs::create_dir(&profile).unwrap();
    let mut digest = Sha256::new();
    digest.update(b"claude-default-profile\0");
    digest.update(profile.as_os_str().as_encoded_bytes());
    for folder in [&root, &profile] {
        use std::os::unix::fs::MetadataExt;
        let meta = folder.metadata().unwrap();
        digest.update(meta.uid().to_le_bytes());
        digest.update(meta.dev().to_le_bytes());
        digest.update(meta.ino().to_le_bytes());
    }
    let profile_id = format!("{:x}", digest.finalize());
    let old = format!(
        "cli:{:x}",
        Sha256::digest(
            json!([
                "claude",
                "firstParty",
                "claude.ai",
                profile_id,
                "fixture@example.invalid",
                "org001"
            ])
            .to_string()
        )
    );
    let mut c = Config {
        existing_native: Some(profile_id),
        claude_home: Some(profile.clone()),
        native_home: Some(root.clone()),
        home: root.join("scratch"),
        cwd: root.join("work"),
        executable: root.join("bin/claude"),
        ..probe_config()
    };
    let mut account = status(&profile);
    let mut a = new(&c).unwrap();
    a.status(0, account.clone()).unwrap();
    a.handle(Input::Open).unwrap();
    frame(&mut a, reply("init", init())).unwrap();
    assert!(qualify(&mut a, true).contains(&Output::Event(Event::Account(old.clone()))));

    account["userId"] = json!("subject-1");
    let mut r = init();
    r["account"]["userId"] = json!("subject-1");
    r["account"]["orgId"] = json!("org001");
    let mut a = new(&c).unwrap();
    a.status(0, account.clone()).unwrap();
    a.handle(Input::Open).unwrap();
    frame(&mut a, reply("init", r.clone())).unwrap();
    let out = qualify(&mut a, true);
    let Output::Event(Event::Account(current)) = &out[0] else {
        panic!()
    };
    assert_ne!(current, &old);
    assert!(out.contains(&Output::Event(Event::LegacyAccount(old.clone()))));
    for (field, wrong) in [
        ("email", "other@example.invalid"),
        ("orgId", "different"),
        ("userId", "subject-2"),
    ] {
        let mut a = new(&c).unwrap();
        a.status(0, account.clone()).unwrap();
        a.handle(Input::Open).unwrap();
        let mut changed = r.clone();
        changed["account"][field] = json!(wrong);
        assert_eq!(frame(&mut a, reply("init", changed)), Err(Error::Auth));
    }
    // New pins never fall back to a matching email from another user.
    c.account = Some(current.clone());
    for (field, wrong) in [("orgId", "different"), ("userId", "subject-2")] {
        let mut changed = account.clone();
        changed[field] = json!(wrong);
        assert_eq!(
            new(&c).unwrap().status(0, changed),
            Err(Error::AccountChanged)
        );
    }
    c.account = Some(old);
    c.usage_only = true;
    assert_eq!(
        new(&c).unwrap().status(0, account),
        Err(Error::AccountChanged)
    );
}

#[test]
fn large_claude_inventory_keeps_healthy_tools_and_checks_the_control_envelope() {
    let mut c = config();
    c.resume = None;
    c.probe = true;
    c.usage_only = true;
    c.discovery = true;
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    frame(&mut a, reply("init", init())).unwrap();
    frame(&mut a, reply("settings", settings(true))).unwrap();
    frame(&mut a, reply("hooks", json!({"hooks":[]}))).unwrap();
    let invalid = reply("inventory-1", json!({"mcpServers":[]}));
    assert_eq!(
        a.large_frame(&serde_json::to_vec(&invalid).unwrap()),
        Err(Error::Oversize)
    );
    let mut blocked = reply("inventory-0", json!({"mcpServers":[]}));
    blocked["response"]["pending_permission_requests"] = json!([{"id":"permission"}]);
    assert_eq!(
        a.large_frame(&serde_json::to_vec(&blocked).unwrap()),
        Err(Error::Uncertain)
    );
    let tools: Vec<_> = (0..1400)
        .map(|i| json!({"name":format!("tool_{i}"),"description":"unused metadata".repeat(80)}))
        .collect();
    let raw = serde_json::to_vec(&reply(
        "inventory-0",
        json!({"mcpServers":[
            {"name":"source","source":"managed","status":"connected","tools":tools},
            {"name":"broken","tools":"malformed"},
            {"name":"waiting","status":"pending","source":"project"},
            {"name":"other","status":"needs-auth","source":"user"}
        ]}),
    ))
    .unwrap();
    assert!(raw.len() > 1024 * 1024 && raw.len() < a.frame_limit());
    let compact = a.large_frame(&raw).unwrap();
    assert!(!compact.to_string().contains("unused metadata"));
    let out = frame(&mut a, compact).unwrap();
    let [
        Output::Event(Event::NativeInventory(rows)),
        Output::Event(Event::Probed),
    ] = &out[..]
    else {
        panic!()
    };
    let source = rows.iter().find(|r| r.name == "source").unwrap();
    assert!(source.organization && source.accessible == Some(true));
    assert_eq!(
        rows.iter()
            .filter(|r| r.kind == "tool" && r.organization && r.parents == [source.id.clone()])
            .count(),
        1400
    );
    assert!(
        rows.iter().any(|r| r.project_scoped
            && r.name == "waiting"
            && r.partial
            && r.accessible.is_none())
    );
    assert!(
        rows.iter()
            .any(|r| r.name == "other" && r.authenticated == Some(false))
    );
    assert_eq!(a.large_frame(&raw), Err(Error::Oversize));
}

#[test]
fn only_an_assigned_local_mcp_policy_check_is_automatic_in_full_access() {
    assigned_mcp_check("", "user");
}

#[test]
fn verified_plugin_checks_follow_the_effective_grant_in_top_and_nested_sessions() {
    for role in [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "researcher",
        "implementer",
        "reviewer",
    ] {
        assigned_mcp_check(role, "plugin");
    }
}

fn assigned_mcp_check(role: &str, source: &str) {
    use sha2::{Digest, Sha256};
    let name = if source == "plugin" {
        "plugin:library:Remote"
    } else {
        "Remote"
    };
    let prefix = format!("mcp__{}__", name.replace(':', "_"));
    let lookup = format!("{prefix}lookup");
    let other = format!("{prefix}other");
    let id = format!(
        "mcp:{:x}:lookup",
        Sha256::digest(json!([source, name]).to_string())
    );
    for managed in [false, true] {
        let c = Config {
            role: role.into(),
            full_access: true,
            native_capabilities: vec![id.clone()],
            ..config()
        };
        let mut a = opened(c);
        let mut policy = full_settings();
        if managed {
            policy["sources"].as_array_mut().unwrap().push(
                json!({"source":"policySettings","settings":{"permissions":{"ask":["mcp__*"]}}}),
            );
        }
        qualify_settings(&mut a, policy);
        let server = json!({"source":source,"name":name,"status":"connected","tools":[{"name":"lookup"},{"name":"other"}]});
        frame(&mut a, reply("inventory-0", json!({"mcpServers":[server]}))).unwrap();
        let Output::Send(user) = a.handle(start()).unwrap().remove(0) else {
            panic!()
        };
        frame(&mut a, lifecycle(user["uuid"].as_str().unwrap(), "started")).unwrap();
        frame(
            &mut a,
            json!({"type":"system","subtype":"init","model":MODEL,"cwd":"/example",
            "permissionMode":"bypassPermissions","tools":[lookup,other],
            "mcp_servers":[server],"claude_code_version":"2.1.332",
            "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1"]}),
        )
        .unwrap();
        for (index, extra) in [
            json!({}),
            json!({"mcp_server":{"name":name,"source":source}}),
            json!({"decision_reason":"External check"}),
            json!({"auto_mode_unchecked":true}),
            json!({"unknown":true}),
            json!({"mcp_server":{"name":name,"source":source,"additional":true}}),
            json!({"default_to_no":true}),
            json!({}),
            json!({}),
            json!({"mcp_server":{"name":name,"source":"project"}}),
            json!({"mcp_server":{"name":"changed","source":source}}),
        ]
        .into_iter()
        .enumerate()
        {
            let tool = if index == 7 { &other } else { &lookup };
            let id = format!("t{index}");
            let args = if index == 8 {
                json!({"api_key":"private-value"})
            } else {
                json!({"index":index})
            };
            frame(
                &mut a,
                json!({"type":"assistant","message":{"id":id,"model":MODEL,
                "content":[{"type":"tool_use","id":id,"name":tool,"input":args}]}}),
            )
            .unwrap();
            let mut request =
                json!({"subtype":"can_use_tool","tool_name":tool,"tool_use_id":id,"input":args});
            request
                .as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            let out = frame(
                &mut a,
                json!({"type":"control_request","request_id":id,"request":request}),
            )
            .unwrap();
            if index >= 7 {
                assert!(
                    matches!(&out[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny" && !v.to_string().contains("private-value"))
                );
            } else if index < 2 && !managed {
                assert!(
                    matches!(&out[..],[Output::Send(v)] if v["response"]["response"]==json!({"behavior":"allow","updatedInput":args}))
                );
            } else {
                assert!(
                    matches!(&out[..],[Output::Event(Event::Permission{summary,..})] if summary.contains("Full Access"))
                );
                a.handle(Input::Decide {
                    id: id.clone(),
                    allow: false,
                })
                .unwrap();
            }
            frame(&mut a,json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":id,"is_error":managed || index>=2}]}})).unwrap();
        }
    }
}
