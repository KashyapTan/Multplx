mod catalog;
mod legacy;
mod results;
mod validation;

use super::*;
use std::collections::BTreeMap;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;

fn tool_result(result: Output, secrets: &[&String]) -> Result<Output, String> {
    output::tool_result(
        result,
        secrets,
        &Budget {
            until: Instant::now() + Duration::from_secs(30),
            cancelled: &|| false,
        },
    )
}

const PEER: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
folder = Path(__file__).parent
(folder / 'started').write_text(str(os.getpid()))
assert os.path.samefile(os.getcwd(), os.environ['HOME'])
assert not any(key in os.environ for key in ['USER', 'LOGNAME', 'SSH_AUTH_SOCK', 'CARGO', 'PYTHONPATH'])
def send(data):
    print(json.dumps(dict(jsonrpc='2.0', **data)), flush=True)
def reply(result):
    send(dict(id=req['id'], result=result))
for line in sys.stdin:
    req = json.loads(line)
    method = req.get('method')
    if method == 'initialize':
        if '--hang' in sys.argv:
            time.sleep(90)
        if '--overflow' in sys.argv:
            print('a' * (1024*1024), flush=True)
        if '--error' in sys.argv:
            send(dict(id=req['id'], error=dict(code=1,message='private-debug-data')))
        if '--incompatible' in sys.argv:
            reply(dict(protocolVersion='unknown', capabilities=dict(tools={})))
            continue
        send(dict(id='ping',method='ping'))
        assert json.loads(sys.stdin.readline())['id'] == 'ping'
        reply(dict(protocolVersion='2025-06-18', capabilities=dict(tools={}),
                   serverInfo=dict(name='peer', version='1')))
    elif method == 'notifications/initialized':
        initialized = True
    elif method == 'tools/list':
        assert initialized
        if '--large' in sys.argv:
            batch = int(sys.argv[2])
            count = int(sys.argv[3]) if len(sys.argv) > 3 else 1001
            start = int(req['params'].get('cursor','0'))
            tools = [dict(name=f'read_{n}', description='read' * 88, inputSchema={
                'type':'object','properties':{'word':{'type':'string'}},'required':['word']
            }) for n in range(start, min(start + batch, count))]
            result = dict(tools=tools)
            if start + batch < count:
                result['nextCursor'] = str(start + batch)
            else:
                if (folder / 'duplicate').exists():
                    tools.append(dict(name='read_0', inputSchema=dict(type='object')))
                if (folder / 'changed').exists():
                    tools[-1]['annotations'] = dict(readOnlyHint=False)
                tools.append(dict(name='off', inputSchema=dict(type='object')))
                tools.append(dict(name='huge', description='x'*140000, inputSchema=dict(type='object')))
                tools.append(dict(name='unsupported',inputSchema={'type':'object','$ref':'https://invalid/'}))
            reply(result)
            continue
        if '--endless' in sys.argv:
            reply(dict(tools=[], nextCursor='more'))
            continue
        if '--duplicates' in sys.argv:
            reply(dict(tools=[dict(name='duplicate',inputSchema=dict(type='object'))] * 2))
            continue
        if '--tasks' in sys.argv:
            send(dict(method='notifications/progress', params=dict(progress=1)))
            reply(dict(tools=[dict(name='export',execution=dict(taskSupport='required'))]))
            continue
        if 'cursor' in req['params']:
            assert req['params']['cursor'] == "page2"
            if '--delay' in sys.argv:
                time.sleep(.05)
                (folder / 'revoke').touch()
            reply(dict(tools=[dict(name='echo', description='Echo a word', inputSchema={
                'type':'object', 'properties':{'word':{'type':'string','maxLength':32}},
                'required':['word'], 'additionalProperties':False})]))
        else:
            reply(dict(tools=[dict(name='off',inputSchema=dict(type='object')),
                         dict(name='unsupported',inputSchema={'type':'object','$ref':'https://invalid/'})],nextCursor='page2'))
    elif method == 'tools/call':
        with open(folder / 'called', 'a') as f:
            f.write('called\n')
        if '--lost' in sys.argv:
            sys.exit(0)
        word = req['params']['arguments']['word']
        if (folder / 'output.json').exists():
            reply(json.loads((folder / 'output.json').read_text()))
            continue
        if word == 'echo-credential':
            word = os.environ['API_KEY']
        reply(dict(content=[dict(type='text',text=word)],
                   structuredContent=dict(ok=True),_meta=dict(private='never forward')))
"#;

fn fixture(args: &[&str]) -> (tempfile::TempDir, Server) {
    let tmp = tempfile::tempdir().unwrap();
    let script = tmp.path().join("server.py");
    fs::write(&script, PEER).unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    let command = resolve(script.to_str().unwrap()).unwrap();
    let args = args.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let sha256 = stdio_digest(&command, &args).unwrap();
    (
        tmp,
        Server::Stdio {
            cwd: None,
            literals: Default::default(),
            automatic: false,
            options: Default::default(),
            command,
            args,
            sha256,
            env: BTreeMap::new(),
            allow: None,
            deny: vec!["off".into()],
        },
    )
}

fn run_test(
    tmp: &tempfile::TempDir,
    server: &Server,
    call: Option<(&str, &Value, &str)>,
) -> Result<Value, String> {
    invoke(
        tmp.path(),
        ("id", "rev", None),
        server,
        call.map_or(
            Request::List {
                query: None,
                cursor: None,
            },
            |(name, args, digest)| Request::Call(name, args, digest),
        ),
        &|| false,
        &|| Ok(()),
    )
    .map(|output| output.value)
}

#[test]
fn stdio_rechecks_permissions_schema_and_pin_before_effects() {
    let (tmp, server) = fixture(&[]);
    let called = tmp.path().join("called");
    assert!(!tmp.path().join("started").exists());
    let inventory = run_test(&tmp, &server, None).unwrap();
    assert_eq!(inventory["tools"].as_array().unwrap().len(), 1);
    assert_eq!(inventory["unavailable"].as_array().unwrap().len(), 1);
    assert_eq!(inventory["unavailable"][0]["name"], "unsupported");
    let digest = inventory["tools"][0]["schema_digest"].as_str().unwrap();
    let args = json!({"word":"fixture-stdio"});
    for call in [
        ("off", &args, digest),
        (
            "echo",
            &args,
            "0000000000000000000000000000000000000000000000000000000000000000",
        ),
        ("echo", &json!({"word": 42}), digest),
        ("echo", &json!({"word":"ok","extra":true}), digest),
    ] {
        assert!(run_test(&tmp, &server, Some(call)).is_err());
    }
    assert!(!called.exists());
    let call = Some(("echo", &args, digest));
    let output = run_test(&tmp, &server, call).unwrap();
    assert_eq!(output["content"][0]["text"], "fixture-stdio");
    assert_eq!(output["structuredContent"]["ok"], true);
    assert!(!output.to_string().contains("private"));
    assert_eq!(fs::read_to_string(&called).unwrap(), "called\n");
    fs::write(tmp.path().join("server.py"), format!("{PEER}\n# changed")).unwrap();
    assert!(
        run_test(&tmp, &server, call)
            .unwrap_err()
            .contains("changed")
    );
    assert_eq!(fs::read_to_string(&called).unwrap(), "called\n");
}

#[test]
fn stdio_rejects_inline_code_and_pins_interpreter_script() {
    let (tmp, _) = fixture(&[]);
    let program = resolve("python3").unwrap();
    let args = [tmp.path().join("server.py").to_str().unwrap().into()];
    let digest = stdio_digest(&program, &args).unwrap();
    assert!(stdio_digest(&program, &["-I".into(), args[0].clone()]).is_ok());
    let error = stdio_digest(&program, &["-IS".into(), args[0].clone()]).unwrap_err();
    assert!(error.contains("Unsupported Python option") && !error.contains("inline shell"));
    assert_ne!(
        digest,
        stdio_digest(&program, &["-u".into(), args[0].clone()]).unwrap()
    );
    fs::write(&args[0], format!("{PEER}\n# replaced")).unwrap();
    assert_ne!(digest, stdio_digest(&program, &args).unwrap());
    for args in [
        vec!["-c".into(), "do_something".into()],
        vec!["relative.py".into()],
        vec!["-m".into(), "bad/module".into()],
    ] {
        assert!(stdio_digest(&program, &args).is_err());
    }
    assert!(stdio_digest(&program, &["-m".into(), "package.server".into()]).is_ok());
    let shell = resolve("/bin/sh").unwrap();
    assert!(stdio_digest(&shell, &["-c".into(), "echo".into()]).is_err());
    assert!(resolve("relative/path").is_err());
    assert!(resolve("/bin/../usr/bin/env").is_err());
}

#[test]
fn stdio_cancellation_reaps_hanging_peer() {
    let (tmp, server) = fixture(&["--hang"]);
    let started = tmp.path().join("started");
    let cancel = || started.exists() && fs::metadata(&started).unwrap().len() > 0;
    let err = invoke(
        tmp.path(),
        ("id", "rev", None),
        &server,
        Request::List {
            query: None,
            cursor: None,
        },
        &cancel,
        &|| Ok(()),
    )
    .unwrap_err();
    assert!(err.contains("cancelled"));
    let pid = rustix::process::Pid::from_raw(fs::read_to_string(started).unwrap().parse().unwrap())
        .unwrap();
    assert!(rustix::process::test_kill_process(pid).is_err());
    let budget = Budget {
        until: Instant::now(),
        cancelled: &|| false,
    };
    assert_eq!(budget.check().unwrap_err(), EXPIRED);
}

#[test]
fn no_replay_on_lost_response_or_raw_server_errors() {
    let (tmp, server) = fixture(&["--lost"]);
    let inventory = run_test(&tmp, &server, None).unwrap();
    let digest = inventory["tools"][0]["schema_digest"].as_str().unwrap();
    let err = run_test(&tmp, &server, Some(("echo", &json!({"word":"hi"}), digest))).unwrap_err();
    assert!(err.contains("may have run"));
    assert_eq!(
        fs::read_to_string(tmp.path().join("called")).unwrap(),
        "called\n"
    );
    for option in ["--error", "--overflow"] {
        let (tmp, server) = fixture(&[option]);
        let err = run_test(&tmp, &server, None).unwrap_err();
        assert!(!err.contains("private-debug-data"));
        if option == "--overflow" {
            assert_eq!(err, TOO_LARGE);
        }
    }
}

#[test]
fn missing_credentials_block_launch_and_private_echoes_are_withheld() {
    let (tmp, mut server) = fixture(&[]);
    if let Server::Stdio { env, .. } = &mut server {
        env.insert("PATH".into(), "SERVICE_TOKEN".into());
    }
    assert!(validate(&server).is_err());
    if let Server::Stdio { env, .. } = &mut server {
        *env = BTreeMap::from([("API_KEY".into(), "SERVICE_TOKEN".into())]);
    }
    assert!(auth_ready(tmp.path(), "id", "rev", &server).is_err());
    assert!(run_test(&tmp, &server, None).is_err());
    assert!(!tmp.path().join("started").exists());
    let secret = "fictional-\"service\"-credential";
    assert!(
        !checked(json!({"echo":secret}), &[&secret.to_string()])
            .unwrap_err()
            .contains(secret)
    );
    assert!(checked(json!({"big":"x".repeat(LIMIT)}), &[]).is_err());
}

fn endpoint(url: &str) -> Server {
    Server::Http {
        query: None,
        query_digest: None,
        legacy_sse: false,
        headers: Default::default(),
        literals: Default::default(),
        automatic: false,
        options: Default::default(),
        url: url.into(),
        bearer_env: None,
        allow: None,
        deny: vec![],
    }
}

fn read_http(stream: &TcpStream) -> (String, Value) {
    stream
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let mut reader = BufReader::new(stream);
    let mut headers = String::new();
    let mut length = 0usize;
    loop {
        let mut line = String::new();
        assert_ne!(reader.read_line(&mut line).unwrap(), 0);
        if line == "\r\n" {
            break;
        }
        let line = line.to_ascii_lowercase();
        if let Some(n) = line.strip_prefix("content-length:") {
            length = n.trim().parse().unwrap();
        }
        headers.push_str(&line);
    }
    let mut body = vec![0; length];
    reader.read_exact(&mut body).unwrap();
    let message = if body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&body).unwrap()
    };
    (headers, message)
}

fn write_http(mut stream: TcpStream, status: &str, headers: &str, body: &str) {
    write!(
        stream,
        "HTTP/1.1 {status}\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .unwrap();
}

fn http_peer(listen: TcpListener, path: &str) {
    for method in [
        "initialize",
        "notifications/initialized",
        "tools/list",
        "cleanup",
        "initialize",
        "notifications/initialized",
        "tools/list",
        "tools/call",
        "cleanup",
    ] {
        let (stream, _) = listen.accept().unwrap();
        let (headers, msg) = read_http(&stream);
        if method != "initialize" {
            assert!(headers.contains("mcp-session-id: peer-session"));
            assert!(headers.contains("mcp-protocol-version: 2025-11-25"));
        }
        if method == "cleanup" {
            assert!(headers.starts_with(&format!("delete {path} ")));
            write_http(stream, "204 No Content", "", "");
            continue;
        }
        assert!(headers.starts_with(&format!("post {path} ")));
        assert!(headers.contains("accept: application/json, text/event-stream"));
        assert_eq!(msg["method"], method);
        let result = match method {
            "initialize" => {
                json!({"protocolVersion":VERSION,"capabilities":{"tools":{}},"serverInfo":{"name":"http","version":"1"}})
            }
            "notifications/initialized" => {
                write_http(stream, "202 Accepted", "", "");
                continue;
            }
            // A large listing is accepted even on a session-bound SSE
            // response. Only the selected definition reaches the bridge.
            "tools/list" => json!({"tools":[{"name":"read","inputSchema":{"type":"object"}},
                {"name":"oversize","description":"x".repeat(FRAME),"inputSchema":{"type":"object"}}]}),
            "tools/call" => json!({"content":[{"type":"text","text":"fixture-http"}]}),
            _ => unreachable!(),
        };
        let wire = json!({"jsonrpc":"2.0","id":msg["id"],"result":result}).to_string();
        if method == "initialize" {
            write_http(
                stream,
                "200 OK",
                "Content-Type: application/json\r\nMcp-Session-Id: peer-session\r\n",
                &wire,
            );
        } else {
            write_http(
                stream,
                "200 OK",
                "Content-Type: text/event-stream; charset=utf-8\r\n",
                &format!(": ping\r\n\r\nevent: message\r\ndata: {wire}\r\n\r\n"),
            );
        }
    }
}

#[test]
fn streamable_http_json_and_sse_round_trip() {
    let tmp = tempfile::tempdir().unwrap();
    let listen = TcpListener::bind("127.0.0.1:0").unwrap();
    let path = "/alpha/v7/workspace-2/bridge/";
    let target = format!("{path}?read_only=true&features=lookup,search");
    let url = format!("http://{}{target}", listen.local_addr().unwrap());
    let item = crate::library::discovery::server_candidate(
        "codex",
        "nested",
        &json!({"url":url}),
        false,
        false,
    );
    assert!(item.detail.ends_with(path));
    let Some(crate::library::Payload::Mcp(server)) = item.payload else {
        panic!("Expected a reviewable route");
    };
    assert!(!item.detail.contains("features"));
    let peer = std::thread::spawn(move || http_peer(listen, &target));
    let inventory = run_test(&tmp, &server, None).unwrap();
    assert_eq!(inventory["unavailable"][0]["name"], "oversize");
    let digest = inventory["tools"][0]["schema_digest"].as_str().unwrap();
    let result = run_test(&tmp, &server, Some(("read", &json!({}), digest))).unwrap();
    assert_eq!(result["content"][0]["text"], "fixture-http");
    peer.join().unwrap();
}

#[test]
fn http_refuses_redirects_challenges_and_disallowed_endpoints() {
    for url in [
        "http://example.org/mcp",
        "https://127.0.0.1/mcp",
        "https://10.0.0.1/mcp",
        "http://127.0.0.1/mcp?key=hidden",
        "https://example.org/secret",
        "http://localhost:0/svc/test",
        "http://localhost:1234/../b",
        "http://localhost:1234/%2E%2E/b",
        "https://example.org/v1/sk-api-hidden",
        "https://user:pass@example.org/mcp",
    ] {
        assert!(validate(&endpoint(url)).is_err());
    }
    for (status, extra, reason) in [
        (
            "307 Temporary Redirect",
            "Location: /other\r\n",
            UNAVAILABLE,
        ),
        (
            "401 Unauthorized",
            "WWW-Authenticate: Bearer realm=\"test\"\r\n",
            "sign-in",
        ),
        ("403 Forbidden", "", "sign-in"),
    ] {
        let tmp = tempfile::tempdir().unwrap();
        let listen = TcpListener::bind("127.0.0.1:0").unwrap();
        let server = endpoint(&format!("http://{}/mcp", listen.local_addr().unwrap()));
        let peer = std::thread::spawn(move || {
            let (stream, _) = listen.accept().unwrap();
            read_http(&stream);
            write_http(stream, status, extra, "private details");
            listen.set_nonblocking(true).unwrap();
            listen
        });
        let err = run_test(&tmp, &server, None).unwrap_err();
        assert!(err.contains(reason));
        assert!(!err.contains("private details"));
        assert!(peer.join().unwrap().accept().is_err());
    }
}

#[test]
fn http_cancellation_interrupts_a_blocked_response() {
    let tmp = tempfile::tempdir().unwrap();
    let listen = TcpListener::bind("127.0.0.1:0").unwrap();
    let server = endpoint(&format!("http://{}/mcp", listen.local_addr().unwrap()));
    let (tx, rx) = std::sync::mpsc::channel();
    let peer = std::thread::spawn(move || {
        let (mut stream, _) = listen.accept().unwrap();
        read_http(&stream);
        tx.send(()).unwrap();
        assert_eq!(stream.read(&mut [0; 1]).unwrap(), 0);
    });
    let err = invoke(
        tmp.path(),
        ("id", "rev", None),
        &server,
        Request::List {
            query: None,
            cursor: None,
        },
        &|| rx.try_recv().is_ok(),
        &|| Ok(()),
    )
    .unwrap_err();
    assert!(err.contains("cancelled"));
    peer.join().unwrap();
}

#[test]
fn schema_subset_is_closed_and_bounds_nested_inputs() {
    let input = json!({"type":"object","properties":{
        "x":{"type":"array","minItems":1,"items":{"anyOf":[{"type":"integer","minimum":1},{"const":null}]}}
    },"required":["x"],"additionalProperties":false});
    assert!(schema::supported(&input));
    assert!(schema::accepts(&input, &json!({"x":[null,1]})));
    for item in [
        json!({}),
        json!({"x":[0]}),
        json!({"x":[]}),
        json!({"x":["1"]}),
        json!({"x":[1],"more":false}),
    ] {
        assert!(!schema::accepts(&input, &item));
    }
    assert!(!schema::supported(
        &json!({"type":"object","$ref":"https://invalid/"})
    ));
    assert!(!schema::supported(&json!({"type":"object","unknown":true})));
}

#[test]
fn local_definitions_enforce_constraints_and_reject_cycles() {
    let mut schema = json!({"type":"object","$defs":{"word":{"type":"string","minLength":1}},
        "properties":{"word":{"$ref":"#/$defs/word"}}});
    assert!(schema::supported(&schema));
    assert!(schema::accepts(&schema, &json!({"word":"x"})));
    assert!(!schema::accepts(&schema, &json!({"word":""})));
    schema["$defs"]["word"] = json!({"$ref":"#/$defs/word"});
    assert!(!schema::supported(&schema));
}

#[test]
fn deadline_expires_while_waiting_for_stdio_response() {
    let (_tmp, server) = fixture(&["--hang"]);
    let Server::Stdio { command, args, .. } = &server else {
        unreachable!()
    };
    let launch = pin::launch(command, args).unwrap();
    let mut session = stdio::Session::start(launch, &BTreeMap::new()).unwrap();
    let budget = Budget {
        until: Instant::now() + Duration::from_millis(200),
        cancelled: &|| false,
    };
    assert_eq!(
        run(
            &mut session,
            &server,
            Request::List {
                query: None,
                cursor: None
            },
            &budget,
            &[],
            &|| Ok(())
        )
        .unwrap_err(),
        EXPIRED
    );
}

#[test]
fn session_credentials_are_scoped_and_echoes_are_withheld() {
    use crate::library::secrets;
    let (tmp, mut server) = fixture(&[]);
    if let Server::Stdio { env, .. } = &mut server {
        env.insert("API_KEY".into(), "SERVICE_TOKEN".into());
    }
    let secret = "session-only-credential";
    secrets::fixture(
        tmp.path(),
        "id",
        "rev",
        &server,
        BTreeMap::from([("SERVICE_TOKEN".into(), secret.into())]),
    );
    assert!(auth_ready(tmp.path(), "id", "rev", &server).is_ok());
    assert!(auth_ready(tmp.path(), "id", "changed", &server).is_err());
    let inventory = run_test(&tmp, &server, None).unwrap();
    let digest = inventory["tools"][0]["schema_digest"].as_str().unwrap();
    let error = run_test(
        &tmp,
        &server,
        Some(("echo", &json!({"word":"echo-credential"}), digest)),
    )
    .unwrap_err();
    assert!(error.contains("withheld"));
    assert!(!error.contains(secret));
    secrets::forget(tmp.path(), "id");
    assert!(run_test(&tmp, &server, None).is_err());
}

#[test]
fn changed_files_after_pin_and_non_native_programs_cannot_start() {
    let (tmp, server) = fixture(&[]);
    let Server::Stdio { command, args, .. } = &server else {
        unreachable!()
    };
    let launch = pin::launch(command, args).unwrap();
    fs::write(command, "echo arbitrary shell text").unwrap();
    assert!(stdio::Session::start(launch, &BTreeMap::new()).is_err());
    assert!(stdio_digest(command, args).is_err());
    assert!(!tmp.path().join("started").exists());
}

#[test]
fn json_numbers_preserve_exact_integer_boundaries_and_equivalence() {
    let bounded = json!({"type":"object","properties":{
        "count":{"type":"integer","maximum":9007199254740992_u64},
        "negative":{"minimum":-9007199254740992_i64},
        "high":{"exclusiveMaximum":u64::MAX},
        "ratio":{"type":"integer","enum":[1,2],"const":1.0}
    }});
    assert!(schema::supported(&bounded));
    for x in [
        json!({"count":9007199254740993_u64}),
        json!({"negative":-9007199254740993_i64}),
        json!({"high":u64::MAX}),
        json!({"ratio":1.5}),
        json!({"ratio":2}),
    ] {
        assert!(!schema::accepts(&bounded, &x));
    }
    for x in [
        json!({"count":9007199254740992_u64,"high":u64::MAX-1}),
        json!({"ratio":1.0}),
        json!({"ratio":1}),
    ] {
        assert!(schema::accepts(&bounded, &x));
    }
}

#[test]
fn revoke_during_paginated_listing_prevents_calls() {
    let (tmp, server) = fixture(&["--delay"]);
    let inventory = run_test(&tmp, &server, None).unwrap();
    let digest = inventory["tools"][0]["schema_digest"].as_str().unwrap();
    let marker = tmp.path().join("revoke");
    fs::remove_file(&marker).unwrap();
    let seen = std::cell::Cell::new(0);
    let result = invoke(
        tmp.path(),
        ("id", "rev", None),
        &server,
        Request::Call("echo", &json!({"word":"ok"}), digest),
        &|| false,
        &|| {
            seen.set(seen.get() + 1);
            if marker.exists() {
                Err("Approval changed.".into())
            } else {
                Ok(())
            }
        },
    );
    assert_eq!(seen.get(), 1);
    assert_eq!(result.unwrap_err(), "Approval changed.");
    assert!(!tmp.path().join("called").exists());
}

#[test]
fn echoed_authorization_tokens_are_withheld_even_without_the_scheme() {
    for auth in [
        "basic synthetic-basic-value",
        "BeArEr   synthetic-bearer-value",
    ] {
        let token = auth.split_whitespace().last().unwrap();
        let err = checked(json!({"text":token}), &[&auth.to_owned()]).unwrap_err();
        assert!(!err.contains(token));
        assert!(err.contains("withheld"));
    }
}
