use super::*;

#[test]
fn nullable_fields_and_composed_schemas_enforce_every_boundary() {
    let input = json!({
        "$schema":"https://json-schema.org/draft/2020-12/schema",
        "type":"object","minProperties":1,"maxProperties":2,
        "properties":{
            "preview":{"type":["boolean","null"]},
            "tags":{"type":"array","maxItems":2,"items":{"type":"string"}},
            "limit":{"allOf":[{"type":"number"},{"exclusiveMinimum":0},{"maximum":10}]},
            "selection":{"oneOf":[{"type":"integer"},{"enum":[0,"default"]}]}
        },
        "additionalProperties":{"type":"boolean"}
    });
    assert!(schema::supported(&input));
    for args in [
        json!({"preview":null,"tags":["one","two"]}),
        json!({"limit":0.5,"selection":"default"}),
        json!({"preview":true,"optional":false}),
        json!({"selection":1}),
    ] {
        assert!(schema::accepts(&input, &args), "{args}");
    }
    for args in [
        json!({}),
        json!({"preview":true,"tags":[],"limit":1}),
        json!({"preview":"true"}),
        json!({"tags":["a","b","c"]}),
        json!({"limit":0}),
        json!({"limit":11}),
        json!({"optional":1}),
        json!({"selection":0}), // matches both branches, hence ambiguous
        json!({"selection":false}),
    ] {
        assert!(!schema::accepts(&input, &args), "{args}");
    }
}

#[test]
fn malformed_and_expensive_schemas_cannot_authorize_a_call() {
    for child in [
        json!("not a schema"),
        json!({"type":[]}),
        json!({"type":["string","date"]}),
        json!({"$ref":"#/properties/x"}),
        json!({"$ref":"#/$defs/part/item"}),
        json!({"$ref":"#/definitions/missing"}),
    ] {
        let input = json!({"type":"object","properties":{"x":child}});
        assert!(!schema::supported(&input), "{input}");
    }
    // A compact, valid request can still exhaust the nested evaluation budget.
    let input = json!({"type":"object","properties":{
        "list":{"type":"array","items":{"allOf":[{"type":"integer"},{"minimum":0}]}}
    }});
    assert!(schema::supported(&input));
    let args = json!({"list":vec![0;22_000]});
    assert!(args.to_string().len() < 64 * 1024);
    assert!(!schema::accepts(&input, &args));
}

#[test]
fn transport_policy_rejects_bad_references_and_tool_filters_before_contact() {
    let mut service = Server::Http {
        query: None,
        query_digest: None,
        legacy_sse: false,
        headers: Default::default(),
        literals: Default::default(),
        automatic: false,
        options: Default::default(),
        url: "http://127.0.0.1/mcp".into(),
        bearer_env: Some("SERVICE_TOKEN".into()),
        allow: None,
        deny: vec![],
    };
    assert!(validate(&service).unwrap_err().contains("HTTPS"));
    if let Server::Http {
        url, bearer_env, ..
    } = &mut service
    {
        *url = "https://example.org/mcp".into();
        *bearer_env = Some("PATH".into());
    }
    assert!(validate(&service).unwrap_err().contains("variable"));

    let (tmp, mut local) = fixture(&[]);
    if let Server::Stdio { allow, deny, .. } = &mut local {
        *allow = Some(vec!["echo".into(), "off".into()]);
        deny.push("bad/name".into());
    }
    assert!(validate(&local).unwrap_err().contains("restrictions"));
    if let Server::Stdio { deny, .. } = &mut local {
        let _ = deny.pop();
    }
    validate(&local).unwrap();
    for name in ["off", "outside"] {
        let err = run_test(&tmp, &local, Some((name, &json!({}), &"a".repeat(64)))).unwrap_err();
        assert!(err.contains("approved limits"));
    }
    if let Server::Stdio { sha256, .. } = &mut local {
        sha256.clear();
    }
    assert!(run_test(&tmp, &local, None).is_err());
    assert!(!tmp.path().join("started").exists());
}

#[test]
fn interpreter_and_argument_policy_prevents_unreviewed_file_loading() {
    let (tmp, server) = fixture(&[]);
    let Server::Stdio { command, .. } = server else {
        unreachable!()
    };
    for arg in [
        "",
        "../config",
        "@other",
        "--config=../file",
        "$HOME",
        "a ; b",
    ] {
        assert!(stdio_digest(&command, &[arg.into()]).is_err());
    }
    assert!(stdio_digest(&command, &["serve".into(), "--port".into(), "8080".into()]).is_ok());
    assert!(stdio_digest(&command, &vec!["--flag".into(); 65]).is_err());
    for name in ["", "python\n", "name\0suffix"] {
        assert!(resolve(name).is_err());
    }
    let python = resolve("python3").unwrap();
    let linked = tmp.path().join("linked.py");
    std::os::unix::fs::symlink(&command, &linked).unwrap();
    assert!(stdio_digest(&python, &[linked.to_str().unwrap().into()]).is_err());
    for shebang in ["#!/usr/bin/env python3 -c", "#!/usr/bin/true"] {
        fs::write(&command, format!("{shebang}\n")).unwrap();
        assert!(stdio_digest(&command, &[]).is_err());
    }
    let interpreter = tmp.path().canonicalize().unwrap().join("python3");
    fs::write(&interpreter, "#!/usr/bin/env python3\n").unwrap();
    fs::set_permissions(&interpreter, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(&command, format!("#!{}\n", interpreter.display())).unwrap();
    assert!(stdio_digest(&command, &[]).is_err());
    fs::write(&command, PEER).unwrap();
    assert!(stdio_digest(&command, &[]).is_ok());
    fs::set_permissions(&command, fs::Permissions::from_mode(0o720)).unwrap();
    assert!(stdio_digest(&command, &[]).is_err());
    fs::set_permissions(&command, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(resolve(&command).is_err());
    assert!(!tmp.path().join("started").exists());
}

#[test]
fn untrusted_rpc_and_tool_outputs_are_filtered() {
    for packet in [
        json!({"id":1,"result":{}}),
        json!({"jsonrpc":"2.0","id":1,"result":"malformed"}),
        json!({"jsonrpc":"2.0","id":1,"method":"sampling/createMessage"}),
    ] {
        assert_eq!(response(packet, 1).unwrap_err(), INVALID);
    }
    for result in [
        json!({"content":[{"type":"text","text":1}]}),
        json!({"content":[],"structuredContent":["private"]}),
        json!({"content":[],"isError":"private"}),
    ] {
        assert!(
            !tool_result(result.into(), &[])
                .unwrap_err()
                .contains("private")
        );
    }
    let invalid = tool_result(
        json!({"content":[{"type":"image","data":"private"}]}).into(),
        &[],
    )
    .unwrap();
    assert!(invalid.images.is_empty() && invalid.omitted);
    assert!(!invalid.value.to_string().contains("private"));
    let output=tool_result(json!({"content":[{"type":"text","text":"no match","_meta":{"token":"private"}}],"isError":true}).into(),&[]).unwrap().value;
    assert_eq!(
        output,
        json!({"content":[{"type":"text","text":"no match"}],"isError":true})
    );
}

#[test]
fn stdio_handshake_inventory_and_optional_features_fail_independently() {
    for (flag, reason) in [
        ("--incompatible", "compatible MCP tools"),
        ("--duplicates", "duplicate"),
        ("--endless", TOO_LARGE),
    ] {
        let (tmp, server) = fixture(&[flag]);
        assert!(run_test(&tmp, &server, None).unwrap_err().contains(reason));
        assert!(!tmp.path().join("called").exists());
    }
    let (tmp, server) = fixture(&["--tasks"]);
    let list = run_test(&tmp, &server, None).unwrap();
    assert_eq!(list["tools"], json!([]));
    assert_eq!(list["unavailable"][0]["name"], "export");
    assert!(
        list["unavailable"][0]["reason"]
            .as_str()
            .unwrap()
            .contains("asynchronous")
    );
}

// A regression that skips a POST or DELETE must fail instead of hanging
// the suite on a listener waiting for an expected request.
pub(super) fn next_request(listener: &TcpListener) -> TcpStream {
    use rustix::event::{PollFd, PollFlags, Timespec, poll};
    let mut fds = [PollFd::new(listener, PollFlags::IN)];
    let timeout = Timespec::try_from(Duration::from_secs(5)).unwrap();
    assert_eq!(
        poll(&mut fds, Some(&timeout)).unwrap(),
        1,
        "missing MCP request"
    );
    listener.accept().unwrap().0
}

#[test]
fn invalid_http_replies_cannot_start_a_tool_session() {
    let tmp = tempfile::tempdir().unwrap();
    let malformed = [
        (
            "401 Unauthorized",
            "WWW-Authenticate: Bearer scope=\"read\"\r\nWWW-Authenticate: Bearer scope=\"write\"\r\n",
            String::new(),
            "ambiguous",
        ),
        (
            "200 OK",
            "Content-Type: text/html\r\n",
            "unexpected html".into(),
            INVALID,
        ),
        (
            "200 OK",
            "Content-Type: application/json\r\n",
            "x".repeat(FRAME + 1),
            TOO_LARGE,
        ),
        (
            "200 OK",
            "Content-Type: application/json\r\nMcp-Session-Id: invalid id\r\n",
            "{}".into(),
            INVALID,
        ),
        (
            "200 OK",
            "Content-Type: text/event-stream\r\n",
            ": closed without response\n\n".into(),
            INVALID,
        ),
    ];
    for (status, headers, body, reason) in malformed {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let server = endpoint(&format!("http://{}/mcp", listener.local_addr().unwrap()));
        let peer = std::thread::spawn(move || {
            let stream = next_request(&listener);
            let (_, msg) = read_http(&stream);
            assert_eq!(msg["method"], "initialize");
            write_http(stream, status, headers, &body);
        });
        let err = run_test(&tmp, &server, None).unwrap_err();
        peer.join().unwrap();
        assert!(err.contains(reason), "{err}");
        assert!(!err.contains("scope"));
    }
}

#[test]
fn http_rejects_a_session_change_and_closes_only_the_original() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/mcp", listener.local_addr().unwrap());
    let peer = std::thread::spawn(move || {
        for operation in [
            "initialize",
            "notifications/initialized",
            "tools/list",
            "close",
        ] {
            let stream = next_request(&listener);
            let (headers, msg) = read_http(&stream);
            if operation != "initialize" {
                assert!(headers.contains("mcp-session-id: original"));
                assert!(!headers.contains("replacement"));
            }
            if operation == "close" {
                assert!(headers.starts_with("delete /mcp "));
                write_http(stream, "204 No Content", "", "");
                continue;
            }
            assert_eq!(msg["method"], operation);
            if operation == "notifications/initialized" {
                write_http(stream, "200 OK", "", "");
            } else if operation == "initialize" {
                let progress = json!({"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"private"}});
                let init = json!({"jsonrpc":"2.0","id":msg["id"],"result":{"protocolVersion":VERSION,"capabilities":{"tools":{}}}});
                write_http(
                    stream,
                    "200 OK",
                    "Content-Type: text/event-stream\r\nMcp-Session-Id: original\r\n",
                    &format!("data: {progress}\n\ndata: {init}\n\n"),
                );
            } else {
                write_http(
                    stream,
                    "200 OK",
                    "Content-Type: application/json\r\nMcp-Session-Id: replacement\r\n",
                    &json!({"jsonrpc":"2.0","id":msg["id"],"result":{"tools":[]}}).to_string(),
                );
            }
        }
    });
    let tmp = tempfile::tempdir().unwrap();
    assert_eq!(run_test(&tmp, &endpoint(&url), None).unwrap_err(), INVALID);
    peer.join().unwrap();
}

#[test]
fn virtual_environment_keeps_its_interpreter_alias_and_pins_the_context() {
    let tmp = tempfile::tempdir().unwrap();
    let venv = tmp.path().canonicalize().unwrap();
    fs::create_dir(venv.join("bin")).unwrap();
    let interpreter = venv.join("bin/python");
    let config = venv.join("pyvenv.cfg");
    fs::write(&config, "home = /usr/bin\n").unwrap();
    std::os::unix::fs::symlink(resolve("python3").unwrap(), &interpreter).unwrap();
    let reviewed = resolve(interpreter.to_str().unwrap()).unwrap();
    let args = ["-m".into(), "example_package".into()];
    let launch = pin::launch(&reviewed, &args).unwrap();
    assert_eq!(Path::new(&launch.program), interpreter);
    launch.verify().unwrap();
    fs::write(&config, "home = /another/interpreter\n").unwrap();
    assert!(launch.verify().is_err());
    assert_ne!(launch.digest, stdio_digest(&reviewed, &args).unwrap());
    fs::remove_file(interpreter).unwrap();
    assert!(pin::launch(&reviewed, &args).is_err());
}
