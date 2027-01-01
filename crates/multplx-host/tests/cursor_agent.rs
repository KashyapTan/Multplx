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

#[path = "cursor_agent/follow_up.rs"]
mod follow_up;

#[test]
fn cursor_agent_acp_declines_steering_without_replacing_the_running_prompt() {
    let mut a = running(&config());
    let chunk = || {
        Input::Frame(json!({
            "jsonrpc":"2.0", "method":"session/update",
            "params":{"sessionId":"saved","update":{
                "sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"work"}
            }}
        }))
    };
    assert!(matches!(
        a.handle(chunk()).unwrap().first(),
        Some(Output::Event(Event::Started { turn })) if turn == "prompt"
    ));
    assert!(!a.can_steer());
    for (session, turn) in [("saved", "prompt"), ("other", "prompt"), ("saved", "old")] {
        assert_eq!(
            a.handle(Input::Steer {
                id: "guide".into(),
                session: session.into(),
                turn: turn.into(),
                text: "Follow-up".into(),
                attachments: vec![],
            }),
            Ok(vec![Output::Event(Event::Steer {
                id: "guide".into(),
                turn: turn.into(),
                status: SteerStatus::Rejected,
            })])
        );
    }
    assert_eq!(
        a.handle(chunk()).unwrap(),
        [Output::Event(Event::Delta {
            item: "prompt".into(),
            text: "work".into(),
        })]
    );
    assert_eq!(
        a.handle(reply("prompt", json!({"stopReason":"end_turn"})))
            .unwrap(),
        [Output::Event(Event::Ended {
            turn: "prompt".into(),
            status: End::Completed,
        })]
    );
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
        [
            "/isolated/bin/index.js",
            "--sandbox",
            "enabled",
            "--disable-codebase-ref",
            "acp"
        ]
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
        efforts: vec!["low".into(), "high".into()]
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
fn compact_is_never_a_custom_command_or_prompt_on_a_resumed_cursor_session() {
    let c = Config {
        resume: Some("saved".into()),
        ..config()
    };
    let (mut a, _) = session(&c);
    let load = a
        .handle(reply(
            3,
            json!({"sessions":[{"sessionId":"saved","cwd":c.cwd}]}),
        ))
        .unwrap();
    assert_eq!(send(&load)["method"], "session/load");
    a.handle(reply(4, options("ask", "composer", "low")))
        .unwrap();
    let commands = Input::Frame(json!({"jsonrpc":"2.0","method":"session/update",
    "params":{"sessionId":"saved","update":{"sessionUpdate":"available_commands_update",
        "availableCommands":[
            {"name":"compact","description":"Compact context"},
            {"name":"summarize","description":"Summarize thread"},
            {"name":"compress","description":"Compress conversation"}
        ]}}}));
    assert!(a.handle(commands).unwrap().is_empty());
    assert_eq!(
        a.handle(Input::Compact {
            session: "other".into()
        }),
        Err(Error::Stale)
    );
    assert_eq!(
        a.handle(Input::Compact {
            session: "saved".into()
        }),
        Err(Error::Unsupported)
    );
    let out = a
        .handle(Input::Start {
            id: "prompt".into(),
            text: "continue".into(),
        })
        .unwrap();
    assert_eq!(out.len(), 1);
    assert_eq!(send(&out)["method"], "session/prompt");
    assert_eq!(
        send(&out)["params"],
        json!({"sessionId":"saved","prompt":[{"type":"text","text":"continue"}]})
    );
    assert_eq!(
        a.handle(Input::Compact {
            session: "saved".into()
        }),
        Err(Error::Stale)
    );
    assert!(matches!(
        a.handle(reply("prompt", json!({"stopReason":"end_turn"})))
            .unwrap()
            .last(),
        Some(Output::Event(Event::Ended {
            status: End::Completed,
            ..
        }))
    ));
}

#[test]
fn direct_resumed_and_prediction_launches_do_not_leave_a_codebase_worker() {
    for c in [
        config(),
        Config {
            resume: Some("saved".into()),
            ..config()
        },
        Config {
            prediction_only: true,
            ..config()
        },
    ] {
        let adapter = cursor::new(&c).unwrap();
        assert_eq!(
            adapter.args(),
            [
                "/isolated/bin/index.js",
                "--sandbox",
                "enabled",
                "--mode",
                "ask",
                "--disable-codebase-ref",
                "acp"
            ]
        );
    }
    let generic = Config {
        version: "2.1.0".into(),
        account: None,
        ..config()
    };
    assert!(
        !cursor::new(&generic)
            .unwrap()
            .args()
            .iter()
            .any(|a| a == "--disable-codebase-ref")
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
fn side_chat_respects_effective_file_mode_without_routing_questions() {
    for (writable, full_access) in [(false, false), (true, false), (false, true), (true, true)] {
        let mut a = running(&Config {
            role: "side_chat".into(),
            tools: multplx_host::tools::schemas("side_chat"),
            cursor_mcp: Some(json!({"name":"multplx"})),
            writable,
            full_access,
            ..config()
        });
        let args = a.args();
        assert_eq!(args.iter().any(|v| v == "ask"), !writable && !full_access);
        assert_eq!(args.iter().any(|v| v == "disabled"), full_access);
        let out = a
            .handle(Input::Frame(json!({
                "jsonrpc":"2.0","id":"rq","method":"cursor/ask_question",
                "params":{"toolCallId":"ask","questions":[{"id":"q","prompt":"Ask parent?"}]}
            })))
            .unwrap();
        assert_eq!(out.len(), 1);
        assert_eq!(send(&out)["result"]["outcome"]["outcome"], "cancelled");
    }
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

#[path = "cursor_agent/consent.rs"]
mod consent;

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
            "--disable-codebase-ref",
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
    let Some(Output::Event(Event::Permission { id, summary, .. })) = events.last() else {
        panic!()
    };
    assert!(summary.contains("Full Access") && summary.contains("Cursor requires"));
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
        [
            "/isolated/bin/index.js",
            "--sandbox",
            "enabled",
            "--disable-codebase-ref",
            "acp"
        ]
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

fn dynamic_model(thinking: &str, effort: &str, fast: bool) -> Value {
    json!({"value":"composer","configOptions":[
        {"id":"thinking","category":"thought_level","name":"Thinking","type":"select","currentValue":thinking,
            "options":[{"group":"options","name":"Thinking","options":[{"group":"usage","name":"Usage","options":["false","true"]}]}]},
        {"id":"effort","category":"thought_level","name":"Effort","type":"select","currentValue":effort,"options":["low","high"]},
        {"id":"fast","type":"boolean","category":"speed","currentValue":fast},
        {"id":"future","type":"slider","category":"thought_level","currentValue":12}
    ]})
}

fn dynamic_session(thinking: &str, effort: &str, fast: bool) -> Value {
    let mut state = options("ask", "composer", "low");
    let controls = state["configOptions"].as_array_mut().unwrap();
    controls.pop();
    controls.extend(
        dynamic_model(thinking, effort, fast)["configOptions"]
            .as_array()
            .unwrap()
            .iter()
            .cloned(),
    );
    state
}

#[test]
fn model_labels_only_finishes_without_opening_a_cursor_session() {
    let c = Config {
        probe: true,
        model_labels_only: true,
        ..config()
    };
    let (_, out) = session(&c);
    assert_eq!(out.last(), Some(&Output::Event(Event::Probed)));
    assert!(!out.iter().any(|o| matches!(o, Output::Send(_))));
}

#[test]
fn model_labels_are_limited_to_unique_usable_cursor_values() {
    let c = Config {
        probe: true,
        ..config()
    };
    let (mut adapter, _) = init(&c, status());
    let models = json!({"models":[
        {"value":"invalid id","name":"Bad ID"},
        {"value":"duplicate","name":"Duplicate"},{"value":"duplicate","name":"Duplicate"},
        {"value":"missing","description":"No alias"},
        {"value":"unsafe","name":"Bad\nName"},
        {"value":"ambiguous","name":"One","displayName":"Two"},
        {"value":"composer","name":"Composer 2"}
    ]});
    let out = adapter.handle(reply(2, models)).unwrap();
    assert!(out.contains(&Output::Event(Event::ModelLabels(
        [("composer".into(), "Composer 2".into())].into()
    ))));
}

#[test]
fn catalog_keeps_independent_controls_and_degrades_only_an_incompatible_entry() {
    let c = Config {
        probe: true,
        ..config()
    };
    let (mut adapter, _) = init(&c, status());
    let models = json!({"models":[
        {"value":"bad model ID"},
        {"value":"other","configOptions":[{"id":"future","type":"select","options":[]}]},
        {"value":"duplicate"},{"value":"duplicate"},
        dynamic_model("true","high",false)
    ]});
    let out = adapter.handle(reply(2, models)).unwrap();
    assert!(out.contains(&Output::Event(Event::Models(vec![
        "other".into(),
        "composer".into()
    ]))));
    assert!(out.contains(&Output::Event(Event::Efforts {
        model: "composer".into(),
        efforts: vec!["low".into(), "high".into()]
    })));
    let controls = out
        .iter()
        .find_map(|o| match o {
            Output::Event(Event::Controls { model, controls }) if model == "composer" => {
                Some(controls)
            }
            _ => None,
        })
        .unwrap();
    assert_eq!(controls.len(), 3);
    assert_eq!(controls[0].id, "thinking");
    assert_eq!(controls[0].current.as_deref(), Some("true"));
    assert_eq!(controls[0].groups["false"], ["Thinking", "Usage"]);
    assert_eq!(controls[1].values, ["false", "true"]);
    assert!(controls[2].values.is_empty());
    assert_eq!(out.last(), Some(&Output::Event(Event::Probed)));
}

#[test]
fn independent_options_are_set_by_id_then_verified_on_new_and_resumed_sessions() {
    for resume in [false, true] {
        let c = Config {
            resume: resume.then(|| "saved".into()),
            apply_preferences: true,
            effort: Some("high".into()),
            options: [
                ("thinking".into(), "true".into()),
                ("fast".into(), "true".into()),
            ]
            .into(),
            ..config()
        };
        let (mut adapter, _) = init(&c, status());
        let mut out = adapter
            .handle(reply(
                2,
                json!({"models":[dynamic_model("false","low",false)]}),
            ))
            .unwrap();
        let mut seq = 3;
        if resume {
            assert_eq!(send(&out)["method"], "session/list");
            out = adapter
                .handle(reply(seq, json!({"sessions":[],"nextCursor":"opaque=="})))
                .unwrap();
            assert_eq!(send(&out)["params"]["cursor"], "opaque==");
            seq += 1;
            out = adapter
                .handle(reply(
                    seq,
                    json!({"sessions":[{"sessionId":"saved","cwd":c.cwd}]}),
                ))
                .unwrap();
            seq += 1;
            assert_eq!(send(&out)["method"], "session/load");
        } else {
            assert_eq!(send(&out)["method"], "session/new");
        }
        for (state, id, value) in [
            (
                dynamic_session("false", "low", false),
                "thinking",
                json!("true"),
            ),
            (
                dynamic_session("true", "low", false),
                "effort",
                json!("high"),
            ),
            (dynamic_session("true", "high", false), "fast", json!(true)),
        ] {
            out = adapter.handle(reply(seq, state)).unwrap();
            let request = send(&out);
            assert_eq!(request["method"], "session/set_config_option");
            assert_eq!(request["params"]["configId"], id);
            assert_eq!(request["params"]["value"], value);
            if value.is_boolean() {
                assert_eq!(request["params"]["type"], "boolean");
            }
            seq += 1;
        }
        out = adapter
            .handle(reply(seq, dynamic_session("true", "high", true)))
            .unwrap();
        assert!(matches!(
            out.last(),
            Some(Output::Event(Event::Ready { .. }))
        ));
        let mut update = dynamic_session("false", "high", true);
        update["sessionUpdate"] = json!("config_option_update");
        assert_eq!(adapter.handle(Input::Frame(json!({"method":"session/update","jsonrpc":"2.0","params":{"sessionId":"saved","update":update}}))),Err(Error::Model));
    }
}

#[test]
fn unknown_controls_keep_provider_defaults_and_cannot_change_permissions() {
    for id in ["future", "mode", "model", "effort", "absent"] {
        let c = Config {
            options: [(id.into(), "agent".into())].into(),
            ..config()
        };
        let (mut adapter, _) = init(&c, status());
        assert_eq!(
            adapter.handle(reply(
                2,
                json!({"models":[dynamic_model("true","high",true)]})
            )),
            Err(Error::Model)
        );
    }
    let (mut adapter, _) = init(&config(), status());
    adapter
        .handle(reply(
            2,
            json!({"models":[dynamic_model("true","high",true)]}),
        ))
        .unwrap();
    let out = adapter
        .handle(reply(3, dynamic_session("true", "high", true)))
        .unwrap();
    assert!(matches!(
        out.last(),
        Some(Output::Event(Event::Ready { .. }))
    ));
    assert!(!out.iter().any(|o| matches!(o, Output::Send(_))));
}

#[test]
fn an_updated_control_must_not_reuse_a_selected_id_for_privileged_settings() {
    for category in ["auth", "mode", "model"] {
        let c = Config {
            options: [("thinking".into(), "true".into())].into(),
            ..config()
        };
        let (mut adapter, _) = init(&c, status());
        adapter
            .handle(reply(
                2,
                json!({"models":[dynamic_model("false","low",false)]}),
            ))
            .unwrap();
        let mut state = dynamic_session("false", "low", false);
        assert_eq!(state["configOptions"][2]["id"], "thinking");
        state["configOptions"][2]["category"] = json!(category);
        assert_eq!(adapter.handle(reply(3, state)), Err(Error::Model));
    }
}

#[test]
fn native_fetch_and_workspace_diff_preserve_individual_tool_approval() {
    for (kind, title, content, expected) in [
        (
            "fetch",
            "Fetch https://example.invalid",
            Value::Null,
            "example.invalid",
        ),
        (
            "edit",
            "Update README",
            json!([{"type":"diff","path":"README","oldText":"example","newText":"current"}]),
            "current",
        ),
    ] {
        let c = Config {
            role: "implementer".into(),
            writable: kind == "edit",
            ..config()
        };
        let mut a = running(&c);
        let out=a.handle(Input::Frame(json!({
            "jsonrpc":"2.0","method":"session/request_permission","id":22,
            "params":{"sessionId":"saved","toolCall":{"kind":kind,"toolCallId":"one","title":title,"content":content},
            "options":[{"kind":"allow_always","optionId":"persist","name":"Allow always"},
                       {"kind":"allow_once","optionId":"ok","name":"Only once"},
                       {"kind":"reject_once","optionId":"no","name":"Deny"}]}
        }))).unwrap();
        let Some(Output::Event(Event::Permission { id, summary, .. })) = out.last() else {
            panic!()
        };
        assert!(summary.contains(expected));
        let answer = a
            .handle(Input::Decide {
                id: id.clone(),
                allow: false,
            })
            .unwrap();
        assert_eq!(send(&answer)["result"]["outcome"]["optionId"], "no");
    }
}

#[test]
fn workspace_refusal_and_quota_errors_have_individual_remedies() {
    for (message, expected) in [
        (
            "Workspace Trust Required: selected directory",
            Error::CursorWorkspace,
        ),
        (
            "Organization policy does not permit the operation",
            Error::OrganizationPolicy,
        ),
        ("Spending limit reached", Error::Quota),
    ] {
        let (mut adapter, _) = session(&config());
        assert_eq!(
            adapter.handle(Input::Frame(
                json!({"jsonrpc":"2.0","id":3,"error":{"code":-32600,"message":message}})
            )),
            Err(expected)
        );
    }
}

#[test]
fn ask_mode_explains_external_consent_and_refuses_marked_mutations() {
    for annotations in [
        json!({}),
        json!({"readOnlyHint":false}),
        json!({"destructiveHint":true}),
    ] {
        let mut a = running(&config());
        let out=a.handle(Input::Frame(json!({
            "jsonrpc":"2.0","method":"session/request_permission","id":48,
            "params":{"sessionId":"saved","toolCall":{"kind":"other","toolCallId":"ext","title":"External action","annotations":annotations},
            "options":[{"kind":"allow_once","optionId":"ok","name":"Only once"},{"kind":"reject_once","optionId":"no","name":"Decline"}]}
        })));
        if annotations == json!({}) {
            assert!(
                matches!(out.unwrap().last(),Some(Output::Event(Event::Permission { summary, .. })) if summary.contains("may change remote data"))
            );
        } else {
            assert_eq!(out, Err(Error::Policy));
        }
    }
}

fn hint_update(session: &str, suggestions: Value) -> Input {
    Input::Frame(json!({
        "jsonrpc":"2.0","method":"session/update",
        "params":{"sessionId":session,"update":{
            "sessionUpdate":"prompt_suggestions_update","suggestions":suggestions
        }}
    }))
}

#[test]
fn cursor_offers_only_the_latest_text_prediction_on_success() {
    let mut c = config();
    for enabled in [false, true] {
        c.prompt_suggestions = enabled;
        let mut a = cursor::new(&c).unwrap();
        a.status(0, status()).unwrap();
        let r = a.handle(Input::Open).unwrap();
        assert_eq!(
            send(&r)["params"]["clientCapabilities"]["session"]["promptSuggestions"].is_object(),
            enabled
        );
    }
    let mut a = running(&c);
    assert_eq!(
        running(&c).handle(hint_update("other", json!([]))),
        Err(Error::Stale)
    );
    for suggestions in [
        json!([{"prompt":[{"type":"text","text":"Earlier"}]}]),
        json!([{"prompt":[{"type":"resource"},{"type":"text","text":"Never"}]},
               {"prompt":[{"type":"text","text":"Show "},{"type":"text","text":"the tests."}]}]),
    ] {
        assert!(
            a.handle(hint_update("saved", suggestions))
                .unwrap()
                .is_empty()
        );
    }
    let out = a
        .handle(reply("prompt", json!({"stopReason":"end_turn"})))
        .unwrap();
    assert!(
        matches!(out.as_slice(), [..,Output::Event(Event::PromptSuggestion{turn,text}),
        Output::Event(Event::Ended{status:End::Completed,..})] if turn=="prompt" && text=="Show the tests.")
    );
}

#[test]
fn cursor_never_offers_disabled_withdrawn_or_unsuccessful_predictions() {
    for case in [
        "disabled",
        "withdrawn",
        "upgrade",
        "cancel",
        "cancelled",
        "refusal",
        "invalid",
    ] {
        let mut c = config();
        c.prompt_suggestions = case != "disabled";
        let mut a = running(&c);
        let hint = || {
            hint_update(
                "saved",
                json!([{"prompt":[{"type":"text","text":"Inspect the diff."}]}]),
            )
        };
        assert!(a.handle(hint()).unwrap().is_empty());
        let mut stop = "end_turn";
        match case {
            "upgrade" => {
                a.handle(hint_update(
                    "saved",
                    json!([{"prompt":[{"type":"text","text":"Upgrade your plan to continue"}]}]),
                ))
                .unwrap();
            }
            "withdrawn" => {
                a.handle(hint_update("saved", json!([]))).unwrap();
            }
            "invalid" => {
                a.handle(hint_update("saved", json!([{"prompt":[{"type":"image"}]}])))
                    .unwrap();
            }
            "cancel" => {
                a.cancel_prompt_suggestion();
                a.handle(hint()).unwrap();
            }
            "cancelled" | "refusal" => stop = case,
            _ => {}
        }
        let out = a
            .handle(reply("prompt", json!({"stopReason":stop})))
            .unwrap();
        assert_eq!(
            out.iter()
                .any(|o| matches!(o, Output::Event(Event::SuggestionHandled { .. }))),
            case == "withdrawn"
        );
        assert!(
            !out.iter()
                .any(|o| matches!(o, Output::Event(Event::PromptSuggestion { .. }))),
            "{case}"
        );
    }
}
