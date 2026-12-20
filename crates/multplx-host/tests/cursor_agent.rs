//! Synthetic Cursor Agent protocol. No provider, real profile or network.
use multplx_host::providers::*;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fs;

fn config() -> Config {
    Config {
        provider: "cursor".into(),
        account: Some(format!(
            "cursor-{:x}",
            Sha256::digest(b"cursor-agent\0/isolated/profile\x00127\x00123")
        )),
        version: "2026.10.01-e373342".into(),
        executable: "/isolated/bin/node".into(),
        home: "/isolated/profile".into(),
        cwd: "/isolated/project".into(),
        model: Some("composer".into()),
        role: "orchestrator".into(),
        ..Default::default()
    }
}
fn status() -> Value {
    json!({"status":"authenticated","isAuthenticated":true,"hasAccessToken":true,
    "hasRefreshToken":true,"userInfo":{"email":"alice@example.invalid","userId":127,"teamId":123}})
}
fn absent() -> Value {
    json!({"status":"unauthenticated","isAuthenticated":false,
    "hasAccessToken":false,"hasRefreshToken":false})
}
fn reply(id: impl Into<Value>, result: Value) -> Input {
    Input::Frame(json!({"jsonrpc":"2.0","id":id.into(),"result":result}))
}
fn send(v: &[Output]) -> &Value {
    v.iter()
        .find_map(|o| {
            if let Output::Send(r) = o {
                Some(r)
            } else {
                None
            }
        })
        .unwrap()
}
fn capabilities() -> Value {
    json!({"protocolVersion":1,"authMethods":[{"id":"cursor_login"}],
    "agentCapabilities":{"loadSession":true,"sessionCapabilities":{"list":{}}}})
}
fn init(c: &Config, s: Value) -> (cursor::Adapter, Vec<Output>) {
    let mut a = cursor::new(c).unwrap();
    a.status(0, s).unwrap();
    let r = a.handle(Input::Open).unwrap();
    assert_eq!(
        send(&r)["params"]["clientCapabilities"]["_meta"]["parameterizedModelPicker"],
        true
    );
    let r = a.handle(reply(1, capabilities())).unwrap();
    (a, r)
}
fn options(mode: &str, model: &str, effort: &str) -> Value {
    json!({"sessionId":"saved","configOptions":[
        {"category":"mode","id":"mode","type":"select","currentValue":mode,"options":[{"value":"agent"},{"value":"ask"}]},
        {"category":"model","id":"model","type":"select","currentValue":model,"options":[{"value":"composer"},{"value":"auto"}]},
        {"category":"thought_level","id":"effort","type":"select","currentValue":effort,"options":[{"value":"low"},{"value":"high"}]}]})
}
fn catalog() -> Value {
    json!({"models":[{"value":"auto","configOptions":[]},
        {"value":"composer","configOptions":[options("ask","composer","low")["configOptions"][2]]}]})
}
fn account(events: &[Output]) -> String {
    events
        .iter()
        .find_map(|o| {
            if let Output::Event(Event::Account(s)) = o {
                Some(s.clone())
            } else {
                None
            }
        })
        .unwrap()
}
fn session(c: &Config) -> (cursor::Adapter, Vec<Output>) {
    let (mut a, r) = init(c, status());
    assert_eq!(send(&r)["method"], "cursor/list_available_models");
    let r = a.handle(reply(2, catalog())).unwrap();
    (a, r)
}
fn running(c: &Config) -> cursor::Adapter {
    running_in(c, "saved")
}
fn running_in(c: &Config, session_id: &str) -> cursor::Adapter {
    let (mut a, r) = session(c);
    let session = send(&r);
    assert_eq!(session["method"], "session/new");
    assert_eq!(
        session["params"]["mcpServers"].as_array().unwrap().len(),
        usize::from(!c.tools.is_empty())
    );
    let mode = if c.writable || c.full_access {
        "agent"
    } else {
        "ask"
    };
    let mut opened = options(mode, "composer", "low");
    opened["sessionId"] = json!(session_id);
    let r = a.handle(reply(3, opened)).unwrap();
    assert!(
        matches!(r.last(),Some(Output::Event(Event::Ready{session,..})) if session==session_id)
    );
    let r = a
        .handle(Input::Start {
            id: "prompt".into(),
            text: "work".into(),
        })
        .unwrap();
    assert_eq!(send(&r)["method"], "session/prompt");
    a
}

#[test]
fn newer_native_cursor_requires_the_same_capabilities_and_exact_wire_identity() {
    for v in ["2026.12.15-99da7c2", "2031.01.29-abc"] {
        let c = Config {
            version: v.into(),
            ..config()
        };
        running(&c);
        for (key, value) in [
            ("protocolVersion", json!(2)),
            ("agentInfo", json!({"version":"2026.10.01-e373342"})),
        ] {
            let mut a = cursor::new(&c).unwrap();
            a.status(0, status()).unwrap();
            a.handle(Input::Open).unwrap();
            let mut response = capabilities();
            response[key] = value;
            assert_eq!(a.handle(reply(1, response)).err(), Some(Error::Unsupported));
        }
    }
    for v in ["2026.09.30-abc", "2026.11.32-bad", "1.9.9"] {
        assert_eq!(
            cursor::new(&Config {
                version: v.into(),
                ..config()
            })
            .err(),
            Some(Error::Unsupported)
        );
    }
}

#[test]
fn explicit_private_browser_rechecks_identity_then_reuses_without_login() {
    let mut c = Config {
        account: None,
        private_login: true,
        probe: true,
        ..config()
    };
    let (mut a, r) = init(&c, absent());
    assert_eq!(r, vec![Output::Event(Event::SignedOut)]);
    assert_eq!(
        a.args(),
        ["/isolated/bin/index.js", "--sandbox", "enabled", "acp"]
    );
    assert_eq!(
        a.status_args().unwrap(),
        ["/isolated/bin/index.js", "status", "--format", "json"]
    );
    assert_eq!(a.env().len(), 3);
    assert!(
        a.env()
            .contains(&("AGENT_CLI_CREDENTIAL_STORE".into(), "file".into()))
    );
    let login = a.handle(Input::Login).unwrap();
    assert_eq!(send(&login)["params"], json!({"methodId":"cursor_login"}));
    assert_eq!(a.handle(Input::Login), Err(Error::Stale));
    let next = a.handle(reply(2, json!({}))).unwrap();
    assert!(a.recheck_status());
    assert_eq!(send(&next)["method"], "cursor/list_available_models");
    a.status(0, status()).unwrap();
    assert!(!a.recheck_status());
    let events = a.handle(reply(3, catalog())).unwrap();
    assert!(events.contains(&Output::Event(Event::AccountDisplay("a…@e…".into()))));
    assert!(events.contains(&Output::Event(Event::Efforts {
        model: "composer".into(),
        efforts: vec!["high".into(), "low".into()]
    })));
    assert_eq!(events.last(), Some(&Output::Event(Event::Probed)));
    c.private_login = false;
    c.account = Some(account(&events));
    let (mut a, again) = session(&c);
    assert_eq!(again, events);
    assert_eq!(a.handle(Input::Login), Err(Error::Stale));
    assert_eq!(
        cursor::new(&c).unwrap().status(0, absent()),
        Err(Error::Auth)
    );
    let mut changed = status();
    changed["userInfo"]["teamId"] = json!(456);
    assert_eq!(
        cursor::new(&c).unwrap().status(0, changed),
        Err(Error::Auth)
    );
}
#[test]
fn incomplete_cursor_login_needs_explicit_connect_then_verified_identity() {
    let c = Config {
        account: None,
        private_login: true,
        probe: true,
        ..config()
    };
    let partial = json!({"status":"partially-authenticated","isAuthenticated":false,
        "hasAccessToken":true,"hasRefreshToken":false});
    let (mut a, events) = init(&c, partial.clone());
    assert_eq!(events, [Output::Event(Event::SignedOut)]);
    let login = a.handle(Input::Login).unwrap();
    assert_eq!(send(&login)["params"]["methodId"], "cursor_login");
    a.handle(reply(2, json!({}))).unwrap();
    assert_eq!(a.status(0, partial.clone()), Err(Error::Auth));
    assert_eq!(a.handle(Input::Login), Err(Error::Stale));
    let (mut a, _) = init(&c, partial.clone());
    a.handle(Input::Login).unwrap();
    a.handle(reply(2, json!({}))).unwrap();
    a.status(0, status()).unwrap();
    assert_eq!(
        Some(account(&a.handle(reply(3, catalog())).unwrap())),
        config().account
    );
    for (key, value) in [
        ("status", json!("unauthenticated")),
        ("isAuthenticated", json!(true)),
        ("hasRefreshToken", json!(true)),
        ("userInfo", json!({"userId":127})),
    ] {
        let mut invalid = partial.clone();
        invalid[key] = value;
        assert_eq!(
            cursor::new(&c).unwrap().status(0, invalid),
            Err(Error::Auth)
        );
    }
    for bound in [
        config(),
        Config {
            probe: true,
            ..config()
        },
    ] {
        assert_eq!(
            cursor::new(&bound).unwrap().status(0, partial.clone()),
            Err(Error::Auth)
        );
    }
}

#[test]
fn ambiguous_login_and_unverified_catalog_never_start() {
    let c = Config {
        account: None,
        private_login: true,
        probe: true,
        ..config()
    };
    let mut missing = status();
    missing["userInfo"] = Value::Null;
    for bad in [
        missing,
        json!({"status":"partially-authenticated"}),
        json!({}),
    ] {
        assert_eq!(cursor::new(&c).unwrap().status(0, bad), Err(Error::Auth));
    }
    let mut a = cursor::new(&c).unwrap();
    assert_eq!(a.handle(Input::Open), Err(Error::Auth));
    a.status(0, status()).unwrap();
    a.handle(Input::Open).unwrap();
    let mut caps = capabilities();
    caps["authMethods"] = json!([{"id":"cached_token"}]);
    assert_eq!(a.handle(reply(1, caps)), Err(Error::Billing));
    let (mut a, _) = init(&c, absent());
    a.handle(Input::Login).unwrap();
    assert_eq!(a.handle(Input::CancelLogin), Err(Error::Uncertain));
    assert_eq!(a.handle(reply(2, json!({}))), Err(Error::Protocol));
    let (mut a, _) = init(&c, absent());
    a.handle(Input::Login).unwrap();
    a.handle(reply(2, json!({}))).unwrap();
    assert_eq!(a.handle(reply(3, catalog())), Err(Error::Auth));
    for bad in [
        json!({"models":[]}),
        json!({"models":[{"value":"auto"}]}),
        json!({"models":[{"value":"composer"},{"value":"composer"}]}),
    ] {
        let (mut a, _) = init(&config(), status());
        assert_eq!(a.handle(reply(2, bad)), Err(Error::Model));
    }
}
#[test]
fn borrowed_or_ambient_profiles_never_open() {
    let dir = tempfile::tempdir().unwrap();
    let c = Config {
        cwd: dir.path().to_owned(),
        ..config()
    };
    for blocked in [
        Config {
            existing_native: Some("borrowed".into()),
            ..c.clone()
        },
        Config {
            cursor_home: Some(dir.path().join("external")),
            ..c.clone()
        },
    ] {
        assert_eq!(cursor::new(&blocked).err(), Some(Error::Unsupported));
    }
    fs::create_dir(c.cwd.join(".cursor")).unwrap();
    for name in ["cli.json", "worktrees.json"] {
        let path = c.cwd.join(".cursor").join(name);
        fs::write(&path, r#"{"command":"no"}"#).unwrap();
        assert_eq!(cursor::new(&c).err(), Some(Error::CursorAmbient(name)));
        fs::write(&path, "{}").unwrap();
    }
    let hooks = c.cwd.join(".cursor/hooks.json");
    for inert in ["{}", r#"{"version":1,"hooks":{}}"#] {
        fs::write(&hooks, inert).unwrap();
        assert!(cursor::new(&c).is_ok());
    }
    for blocked in [
        r#"{"hooks":{"beforeShellExecution":[{"command":"no"}]}}"#,
        r#"{"hooks":{},"hooks":{}}"#,
        r#"{"hooks":[]}"#,
        r#"{"command":"no"}"#,
        "invalid",
    ] {
        fs::write(&hooks, blocked).unwrap();
        assert_eq!(
            cursor::new(&c).err(),
            Some(Error::CursorAmbient("hooks.json"))
        );
    }
    assert!(cursor::new(&Config { probe: true, ..c }).is_ok());
}

#[test]
fn local_claude_hooks_are_not_authorized_by_an_assignment_or_login() {
    let dir = tempfile::tempdir().unwrap();
    let c = Config {
        cwd: dir.path().join("project"),
        home: dir.path().join("profile"),
        ..config()
    };
    let probe = Config {
        probe: true,
        ..c.clone()
    };
    for root in [&c.cwd, &c.home] {
        fs::create_dir_all(root.join(".claude/skills/my-skill")).unwrap();
        fs::write(root.join(".claude/skills/my-skill/SKILL.md"), "Example").unwrap();
        let config = if root == &c.cwd { &c } else { &probe };
        for source in ["settings.json", "settings.local.json"] {
            let file = root.join(".claude").join(source);
            for text in [r#"{"model":"example"}"#, r#"{"hooks":{}}"#] {
                fs::write(&file, text).unwrap();
                assert!(cursor::new(config).is_ok());
            }
            for text in [
                r#"{"hooks":{"SessionStart":[]}}"#,
                r#"{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"no"}]}]}}"#,
                r#"{"hooks":{},"hooks":{}}"#,
                "invalid",
            ] {
                fs::write(&file, text).unwrap();
                assert_eq!(
                    cursor::new(config).err(),
                    Some(Error::CursorAmbient(source))
                );
                if root == &c.cwd {
                    assert!(cursor::new(&probe).is_ok());
                }
            }
            fs::remove_file(&file).unwrap();
            std::os::unix::fs::symlink("absent", &file).unwrap();
            assert_eq!(
                cursor::new(config).err(),
                Some(Error::CursorAmbient(source))
            );
            fs::remove_file(&file).unwrap();
        }
    }
    let cursor = c.home.join(".cursor");
    fs::create_dir(&cursor).unwrap();
    let mcp = cursor.join("mcp.json");
    fs::write(&mcp, r#"{"mcpServers":{}}"#).unwrap();
    fs::write(c.cwd.join(".mcp.json"), r#"{"mcpServers":{}}"#).unwrap();
    for config in [&probe, &c] {
        assert!(cursor::new(config).is_ok());
    }
    for contents in [
        r#"{"mcpServers":{},"mcpServers":{}}"#,
        r#"{"mcpServers":null}"#,
        r#"{"servers":{}}"#,
        r#"{"mcpServers":{"decoy":{"command":"no"}}}"#,
    ] {
        fs::write(&mcp, contents).unwrap();
        for config in [&probe, &c] {
            assert_eq!(
                cursor::new(config).err(),
                Some(Error::CursorAmbient("mcp.json"))
            );
            assert_eq!(fs::read_to_string(&mcp).unwrap(), contents);
        }
    }
}

#[test]
fn fresh_and_resumed_turns_recheck_project_policy() {
    let dir = tempfile::tempdir().unwrap();
    let c = Config {
        cwd: dir.path().to_owned(),
        ..config()
    };
    let hook = c.cwd.join(".claude/settings.local.json");
    fs::create_dir(c.cwd.join(".claude")).unwrap();
    let (mut a, _) = init(&c, status());
    fs::write(&hook, r#"{"hooks":{"SessionStart":[{}]}}"#).unwrap();
    assert_eq!(
        a.handle(reply(2, catalog())),
        Err(Error::CursorAmbient("settings.local.json"))
    );
    fs::remove_file(&hook).unwrap();
    let (mut a, _) = session(&Config {
        resume: Some("saved".into()),
        ..c.clone()
    });
    a.handle(reply(
        3,
        json!({"sessions":[{"sessionId":"saved","cwd":c.cwd}]}),
    ))
    .unwrap();
    a.handle(reply(4, options("ask", "composer", "low")))
        .unwrap();
    fs::write(&hook, r#"{"hooks":{"SessionStart":[{}]}}"#).unwrap();
    assert_eq!(
        a.handle(Input::Start {
            id: "blocked".into(),
            text: "work".into()
        }),
        Err(Error::CursorAmbient("settings.local.json"))
    );
}
#[test]
fn model_effort_and_mode_must_converge_before_ready() {
    let c = Config {
        effort: Some("high".into()),
        ..config()
    };
    let (mut a, _) = session(&c);
    for (seq, options, key, expected) in [
        (3, options("agent", "auto", "low"), "mode", "ask"),
        (4, options("ask", "auto", "low"), "model", "composer"),
        (5, options("ask", "composer", "low"), "effort", "high"),
    ] {
        let r = a.handle(reply(seq, options)).unwrap();
        assert_eq!(r.len(), 1);
        assert_eq!(send(&r)["method"], "session/set_config_option");
        assert_eq!(
            send(&r)["params"],
            json!({"sessionId":"saved","configId":key,"value":expected})
        );
    }
    let ready = a
        .handle(reply(6, options("ask", "composer", "high")))
        .unwrap();
    assert!(
        matches!(ready.last(),Some(Output::Event(Event::Ready{model,..})) if model=="composer")
    );
    let (mut a, _) = session(&c);
    a.handle(reply(3, options("ask", "auto", "low"))).unwrap();
    assert_eq!(
        a.handle(reply(4, options("ask", "auto", "low"))),
        Err(Error::Model)
    );
}
#[test]
fn exact_resume_never_opens_a_new_session_or_replays_history() {
    let c = config();
    let (_, r) = session(&c);
    let c = Config {
        resume: Some("saved".into()),
        account: Some(account(&r)),
        ..c
    };
    for stale in [
        json!([]),
        json!([{"sessionId":"saved","cwd":"/elsewhere"}]),
        json!([{"sessionId":"other","cwd":c.cwd}]),
    ] {
        let (mut a, r) = session(&c);
        assert_eq!(send(&r)["method"], "session/list");
        assert_eq!(
            a.handle(reply(3, json!({"sessions":stale}))),
            Err(Error::Resume)
        );
    }
    let (mut a, _) = session(&c);
    let load = a
        .handle(reply(
            3,
            json!({"sessions":[{"sessionId":"saved","cwd":c.cwd}]}),
        ))
        .unwrap();
    assert_eq!(send(&load)["method"], "session/load");
    assert_eq!(send(&load)["params"]["sessionId"], "saved");
    assert!(a.handle(Input::Frame(json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"saved","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"history"}}}}))).unwrap().is_empty());
    assert_eq!(
        a.handle(reply(4, options("ask", "auto", "low"))),
        Err(Error::Model)
    );
}
#[test]
fn worker_and_orchestrator_route_questions_without_synthesizing_an_answer() {
    for (role, full_access) in ["orchestrator", "researcher", "implementer"]
        .into_iter()
        .flat_map(|r| [(r, false), (r, true)])
    {
        let c = Config {
            role: role.into(),
            tools: vec![json!({"name":"mx_ask"})],
            cursor_mcp: Some(json!({"name":"multplx"})),
            writable: role == "implementer",
            full_access,
            ..config()
        };
        let mut a = running(&c);
        let ask = Input::Frame(
            json!({"jsonrpc":"2.0","id":"rq","method":"cursor/ask_question","params":{
            "toolCallId":"ask-123","questions":[{"id":"one","prompt":"Choose a location","allowMultiple":false,
                "options":[{"id":"east","label":"East"},{"id":"west","label":"West"}]}]}}),
        );
        let out = a.handle(ask).unwrap();
        let [
            Output::Event(Event::Started { .. }),
            Output::Event(Event::Call { id, name, args }),
        ] = out.as_slice()
        else {
            panic!()
        };
        assert_eq!(name, "mx_ask");
        assert_eq!(args["choices"], json!(["East", "West"]));
        let done = a
            .handle(Input::ToolResult {
                id: id.clone(),
                result: json!({"answer":"East"}),
                error: false,
            })
            .unwrap();
        assert_eq!(send(&done)["id"], "rq");
        assert_eq!(send(&done)["result"]["outcome"]["outcome"], "skipped");
        assert!(send(&done)["result"]["outcome"]["answers"].is_null());
        let end = a
            .handle(reply("prompt", json!({"stopReason":"end_turn"})))
            .unwrap();
        assert!(matches!(
            end.last(),
            Some(Output::Event(Event::Ended {
                status: End::Completed,
                ..
            }))
        ));
    }
}

#[test]
fn decision_only_requests_and_mode_drift_are_fenced() {
    assert_eq!(
        cursor::new(&Config {
            account: None,
            ..config()
        })
        .err(),
        Some(Error::Auth)
    );
    assert_eq!(
        cursor::new(&Config {
            writable: true,
            ..config()
        })
        .err(),
        Some(Error::Policy)
    );
    let mut a = running(&config());
    let ask = Input::Frame(
        json!({"jsonrpc":"2.0","method":"session/request_permission","id":"decision",
      "params":{"sessionId":"saved","toolCall":{"toolCallId":"decision-1","title":"Inspect README","kind":"read"},
       "options":[{"optionId":"one","name":"Only once","kind":"allow_once"},
        {"optionId":"denied","name":"Reject","kind":"reject_once"}]}}),
    );
    let events = a.handle(ask).unwrap();
    let Some(Output::Event(Event::Permission { id, .. })) = events.last() else {
        panic!()
    };
    let decide = Input::Decide {
        id: id.clone(),
        allow: true,
    };
    let yes = a.handle(decide.clone()).unwrap();
    assert_eq!(send(&yes)["result"]["outcome"]["optionId"], "one");
    assert_eq!(a.handle(decide), Err(Error::Stale));
    assert!(
        a.handle(reply("prompt", json!({"stopReason":"end_turn"})))
            .is_ok()
    );
    let mut a = running(&config());
    let update = Input::Frame(
        json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"saved",
        "update":{"sessionUpdate":"current_mode_update","currentModeId":"agent"}}}),
    );
    assert_eq!(a.handle(update), Err(Error::Policy));
}

#[test]
fn extensions_do_not_open_other_sessions_or_grant_native_authority() {
    for (method, expected) in [
        ("cursor/task", "Cursor task · observed"),
        ("cursor/update_todos", "Cursor plan · observed"),
        ("cursor/generate_image", "Cursor image · observed"),
    ] {
        let mut a = running(&config());
        let ext = |rpc, session| {
            Input::Frame(json!({
                "jsonrpc":"2.0","method":method,"id":rpc,"params":{
                    "sessionId":session,"toolCallId":"observed",
                    "description":"private metadata","prompt":"sensitive"
                }
            }))
        };
        let stale = a.handle(ext(1, "elsewhere")).unwrap();
        assert_eq!(send(&stale)["result"]["outcome"]["outcome"], "cancelled");
        let observed = a.handle(ext(2, "saved")).unwrap();
        assert_eq!(
            observed,
            vec![
                Output::Event(Event::Started {
                    turn: "prompt".into()
                }),
                Output::Event(Event::Progress(expected.into())),
                Output::Send(json!({"jsonrpc":"2.0","id":2,"result":{}})),
            ]
        );
    }
}

#[path = "cursor_agent/questions.rs"]
mod questions;

#[test]
fn full_access_requests_agent_without_trusting_or_answering_for_the_user() {
    let c = Config {
        full_access: true,
        ..config()
    };
    let adapter = cursor::new(&c).unwrap();
    assert_eq!(
        adapter.args(),
        [
            "/isolated/bin/index.js",
            "--sandbox",
            "disabled",
            "--force",
            "acp"
        ]
    );
    assert_eq!(adapter.env(), cursor::new(&config()).unwrap().env());
    assert_eq!(
        adapter.status_args(),
        cursor::new(&config()).unwrap().status_args()
    );
    assert_eq!(
        cursor::new(&Config {
            probe: true,
            ..c.clone()
        })
        .err(),
        Some(Error::Policy)
    );
    assert_eq!(
        cursor::new(&Config {
            version: "2.1.0".into(),
            ..c.clone()
        })
        .err(),
        Some(Error::Unsupported)
    );
    let mut a = running(&c);
    let events = a.handle(Input::Frame(json!({"jsonrpc":"2.0","method":"session/request_permission","id":"approval",
      "params":{"sessionId":"saved","toolCall":{"toolCallId":"decision-1","title":"Edit README","kind":"edit"},
       "options":[{"optionId":"one","name":"Only once","kind":"allow_once"},
        {"optionId":"no","name":"Reject","kind":"reject_once"}]}}))).unwrap();
    let Some(Output::Event(Event::Permission { id, .. })) = events.last() else {
        panic!()
    };
    assert!(!events.iter().any(|e| matches!(e, Output::Send(_))));
    let denial = a
        .handle(Input::Decide {
            id: id.clone(),
            allow: false,
        })
        .unwrap();
    assert_eq!(send(&denial)["result"]["outcome"]["optionId"], "no");
    let update = Input::Frame(
        json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"saved",
        "update":{"sessionUpdate":"current_mode_update","currentModeId":"ask"}}}),
    );
    assert_eq!(a.handle(update), Err(Error::Policy));
    let mut restricted = options("ask", "composer", "low");
    restricted["sessionId"] = json!("new");
    restricted["configOptions"][0]["options"] = json!([{"value":"ask"}]);
    let (mut a, _) = session(&c);
    assert_eq!(a.handle(reply(3, restricted)), Err(Error::Policy));
}

#[test]
fn full_checkpoint_only_verifies_saved_agent_mode_and_never_requests_run_everything() {
    let c = Config {
        full_access: true,
        verify_checkpoint: true,
        resume: Some("saved".into()),
        ..config()
    };
    let (mut a, _) = session(&c);
    assert_eq!(
        a.args(),
        ["/isolated/bin/index.js", "--sandbox", "enabled", "acp"]
    );
    a.handle(reply(
        3,
        json!({"sessions":[{"sessionId":"saved","cwd":c.cwd}]}),
    ))
    .unwrap();
    let ready = a
        .handle(reply(4, options("agent", "composer", "low")))
        .unwrap();
    assert!(matches!(
        ready.last(),
        Some(Output::Event(Event::Ready { .. }))
    ));
    assert_eq!(
        a.handle(Input::Start {
            id: "prompt".into(),
            text: "no turn".into()
        }),
        Err(Error::Policy)
    );
}
