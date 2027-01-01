//! Controlled Cursor ACP peer, real execution guard, bundled MCP helper and
//! private Unix channel. The mock owner supplies results to the real driver.
use multplx_host::{providers::*, tools::schemas};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::Command,
    time::{Duration, Instant},
};

fn fixture(case: &str) -> (tempfile::TempDir, Config) {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let executable = root.join("node");
    // The macOS Python launcher changes image on exec. Pin the interpreter.
    let interpreter=Command::new("/usr/bin/python3").env_clear().args(["-I","-c",
        "import sys; print(sys.prefix + '/Resources/Python.app/Contents/MacOS/Python' if sys.platform == 'darwin' else sys.executable)"])
        .output().unwrap();
    assert!(interpreter.status.success());
    let source = include_str!("fixtures/cursor_bridge.py").replacen(
        "/usr/bin/python3",
        std::str::from_utf8(&interpreter.stdout).unwrap().trim(),
        1,
    );
    // Keep the executable's writable descriptor out of concurrent test
    // forks. A sibling can otherwise hold it until exec (ETXTBSY on Linux).
    let script = root.join("node.source");
    fs::write(&script, &source).unwrap();
    let copy = Command::new("/bin/cp")
        .env_clear()
        .arg(script)
        .arg(&executable)
        .output()
        .unwrap();
    assert!(copy.status.success(), "{copy:?}");
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let home = root.join("profile");
    // Synthetic status identifies user 123, without a team.
    let identity = format!("cursor-agent\0{}\0{}\0", home.display(), 123);
    let config = Config {
        account: Some(format!("cursor-{:x}", Sha256::digest(identity))),
        provider: "cursor".into(),
        executable,
        version: "2026.10.01-e373342".into(),
        sha256: format!("{:x}", Sha256::digest(source.as_bytes())),
        model: Some("composer".into()),
        role: "researcher".into(),
        tools: schemas("researcher"),
        cwd: root.join(case),
        home,
        ..Default::default()
    };
    fs::create_dir(&config.cwd).unwrap();
    fs::create_dir(&config.home).unwrap();
    (tmp, config)
}

fn start(config: Config) -> Driver {
    let mut d = Driver::spawn_with(Path::new(env!("CARGO_BIN_EXE_multplx-host")), config).unwrap();
    assert!(d.open().unwrap().is_empty());
    d
}

fn next(d: &mut Driver) -> Result<Vec<Event>, Error> {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        assert!(
            Instant::now() < deadline,
            "No response from controlled Cursor peer"
        );
        let events = d.poll(Duration::from_millis(15))?;
        if !events.is_empty() {
            return Ok(events);
        }
    }
}

fn separate_execution(case: &str) {
    let (_temp, mut config) = fixture(case);
    for turn in ["new", "resume"] {
        let mut d = start(config.clone());
        let first = next(&mut d).unwrap();
        let [Event::Account(account)] = &first[..] else {
            panic!("missing account binding")
        };
        assert_eq!(config.account.as_ref(), Some(account));
        config.resume = Some("saved".into());
        assert!(
            matches!(next(&mut d).unwrap().last(),Some(Event::Ready{session,..}) if session=="saved")
        );
        d.input(Input::Start {
            id: turn.into(),
            text: case.into(),
        })
        .unwrap();
        let mut index = 3;
        loop {
            let mut finished = false;
            for event in next(&mut d).unwrap() {
                match event {
                    Event::Started { turn: seen } => assert_eq!(seen, turn),
                    Event::Call { id, name, args } => {
                        assert_eq!(id, format!("mcp.{turn}-{index}"));
                        assert_eq!(
                            name,
                            [
                                "mx_delegate",
                                "mx_ask",
                                "mx_report_status",
                                "mx_send",
                                "mx_list_capabilities",
                                "mx_read_skill",
                                "mx_list_mcp_tools",
                                "mx_call_mcp"
                            ][index - 3]
                        );
                        match name.as_str() {
                            "mx_delegate" => assert_eq!(args["items"][0]["text"], case),
                            "mx_list_capabilities" => assert_eq!(args, json!({})),
                            "mx_read_skill" => assert_eq!(args["reference"], case),
                            "mx_list_mcp_tools" => assert_eq!(args["id"], "c".repeat(64)),
                            "mx_call_mcp" => assert_eq!(
                                serde_json::from_str::<serde_json::Value>(
                                    args["arguments"].as_str().unwrap()
                                )
                                .unwrap(),
                                json!({"text":case})
                            ),
                            _ => assert_eq!(args["text"], case),
                        }
                        let reply = Input::ToolResult {
                            id,
                            result: json!({"source":case,"index":index}),
                            error: matches!(name.as_str(), "mx_send" | "mx_call_mcp"),
                        };
                        assert!(d.input(reply.clone()).unwrap().is_empty());
                        assert_eq!(d.input(reply), Err(Error::Stale));
                        index += 1;
                    }
                    Event::Tool { .. } => (),
                    Event::Ended {
                        status: End::Completed,
                        ..
                    } => finished = true,
                    _ => panic!("unexpected event during MCP execution"),
                }
            }
            if finished {
                break;
            }
        }
        assert_eq!(index, 11);
        let proof = d.stop().unwrap();
        assert_eq!(proof.code, Some(0));
        assert!(proof.output_closed && !proof.escalated);
    }
}

#[test]
fn reused_ids_in_parallel_sessions_and_on_resume_never_cross_routes() {
    std::thread::scope(|s| {
        for case in ["first", "second"] {
            s.spawn(move || separate_execution(case));
        }
    });
}

#[test]
fn missing_connection_wrong_token_or_pre_prompt_action_fail_closed() {
    for (case, error) in [
        ("missing", Error::Policy),
        ("bad-token", Error::Transport),
        ("early", Error::Stale),
    ] {
        let (_tmp, config) = fixture(case);
        let mut d = start(config);
        assert!(matches!(
            next(&mut d).unwrap().as_slice(),
            [Event::Account(_)]
        ));
        assert_eq!(next(&mut d), Err(error), "{case}");
        assert_eq!(
            d.input(Input::Start {
                id: "denied".into(),
                text: "blocked".into()
            }),
            Err(Error::Busy)
        );
        d.stop().unwrap();
    }
}

#[test]
fn declined_acp_tool_cannot_return_on_the_stdio_channel() {
    review_skill("denied", false);
}

#[test]
fn cursor_progress_before_review_does_not_decide_the_stdio_call() {
    review_skill("preview-denied", false);
    review_skill("preview-allowed", true);
}

fn review_skill(case: &str, allow: bool) {
    let (_tmp, config) = fixture(case);
    let mut d = start(config);
    assert!(matches!(
        next(&mut d).unwrap().as_slice(),
        [Event::Account(_)]
    ));
    assert!(matches!(
        next(&mut d).unwrap().last(),
        Some(Event::Ready { .. })
    ));
    d.input(Input::Start {
        id: "turn".into(),
        text: "work".into(),
    })
    .unwrap();
    assert!(matches!(
        next(&mut d).unwrap().as_slice(),
        [Event::Started { .. }, Event::Tool { .. }]
    ));
    let permission = next(&mut d).unwrap();
    let [Event::Permission { id, .. }] = permission.as_slice() else {
        panic!("Missing approval request")
    };
    if case.starts_with("preview-") {
        // Deliberately leave the prompt open until both updates arrive.
        for _ in 0..2 {
            assert!(matches!(
                next(&mut d).unwrap().as_slice(),
                [Event::Tool { active: true, .. }]
            ));
        }
    }
    d.input(Input::Decide {
        id: id.clone(),
        allow,
    })
    .unwrap();
    if allow {
        let events = next(&mut d).unwrap();
        let [Event::Call { id, name, args }] = events.as_slice() else {
            panic!("Expected a single reviewed call, got {events:?}");
        };
        assert_eq!(name, "mx_read_skill");
        assert_eq!(*args, json!({"id": "b".repeat(64)}));
        d.input(Input::ToolResult {
            id: id.clone(),
            result: json!({"ok": true}),
            error: false,
        })
        .unwrap();
        assert!(matches!(
            next(&mut d).unwrap().as_slice(),
            [Event::Tool { active: false, .. }]
        ));
        assert!(matches!(
            next(&mut d).unwrap().as_slice(),
            [Event::Ended {
                status: End::Completed,
                ..
            }]
        ));
    } else {
        assert_eq!(next(&mut d), Err(Error::Policy));
    }
    d.stop().unwrap();
}

#[test]
fn unadvertised_tools_and_wrong_session_updates_cannot_authorize_a_call() {
    for case in ["wrong-session", "undiscovered"] {
        let (_tmp, config) = fixture(case);
        let mut d = start(config);
        assert!(matches!(
            next(&mut d).unwrap().as_slice(),
            [Event::Account(_)]
        ));
        assert!(matches!(
            next(&mut d).unwrap().last(),
            Some(Event::Ready { .. })
        ));
        d.input(Input::Start {
            id: "turn".into(),
            text: "work".into(),
        })
        .unwrap();
        assert_eq!(next(&mut d), Err(Error::Stale));
        d.stop().unwrap();
    }
}
