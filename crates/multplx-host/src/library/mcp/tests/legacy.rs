//! Real loopback HTTP with an open chunked event stream and independent
//! POST connections. All accepts and reads have deadlines.
use super::validation::next_request;
use super::*;

const CONTENT_TYPE: &str = "Content-Type: text/event-stream; charset=utf-8\r\n";

fn fixture() -> (TcpListener, Server) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/tools/sse", listener.local_addr().unwrap());
    let item = crate::library::discovery::server_candidate(
        "cursor",
        "events",
        &json!({"type":"sse","url":url,"disabledTools":["hidden"]}),
        false,
        false,
    );
    let Some(crate::library::Payload::Mcp(server)) = item.payload else {
        panic!("SSE should be reviewable");
    };
    assert!(matches!(
        server,
        Server::Http {
            query: None,
            query_digest: None,
            legacy_sse: true,
            ..
        }
    ));
    no_request(&listener);
    (listener, server)
}

fn no_request(listener: &TcpListener) {
    listener.set_nonblocking(true).unwrap();
    assert_eq!(
        listener.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    listener.set_nonblocking(false).unwrap();
}

// Closing an unfinished chunked body can send a TCP reset. Both that
// and a clean EOF establish teardown. A timeout or any traffic fails.
fn expect_closed(mut stream: TcpStream) {
    match stream.read(&mut [0; 1]) {
        Ok(0) => (),
        Err(error) if error.kind() == std::io::ErrorKind::ConnectionReset => (),
        outcome => panic!("expected closed stream, got {outcome:?}"),
    }
}

fn chunk(mut stream: &TcpStream, data: &str) {
    write!(stream, "{:x}\r\n{data}\r\n", data.len()).unwrap();
}

fn open(listener: &TcpListener) -> TcpStream {
    open_at(listener, "/tools/sse")
}

fn open_at(listener: &TcpListener, path: &str) -> TcpStream {
    let mut stream = next_request(listener);
    let (headers, _) = read_http(&stream);
    assert!(headers.starts_with(&format!("get {path} ")));
    assert!(headers.contains("accept: text/event-stream"));
    write!(
        stream,
        "HTTP/1.1 200 OK\r\n{CONTENT_TYPE}Transfer-Encoding: chunked\r\n\r\n"
    )
    .unwrap();
    chunk(
        &stream,
        ": heartbeat\r\n\r\nevent: endpoint\r\ndata: messages?sessionId=private-fixture\r\n\r\n",
    );
    stream
}

fn peer(listener: &TcpListener, call: Option<&str>) {
    let stream = open(listener);
    for method in ["initialize", "notifications/initialized", "tools/list"]
        .into_iter()
        .chain(call.map(|_| "tools/call"))
    {
        let post = next_request(listener);
        let (headers, msg) = read_http(&post);
        assert!(headers.starts_with("post /tools/messages?sessionid=private-fixture "));
        assert!(headers.contains("content-type: application/json"));
        assert!(!headers.contains("mcp-session-id"));
        assert_eq!(msg["method"], method);
        write_http(post, "202 Accepted", "", "Accepted");
        let result = match method {
            "initialize" => json!({"protocolVersion":"2024-11-05","capabilities":{"tools":{}}}),
            "notifications/initialized" => continue,
            "tools/list" => {
                chunk(
                    &stream,
                    "data: {\"jsonrpc\":\"2.0\",\ndata: \"method\":\"notifications/progress\"}\n\n",
                );
                json!({"tools":[{"name":"read","inputSchema":{"type":"object"}},{"name":"hidden","description":"x".repeat(FRAME),"inputSchema":{"type":"object"}}]})
            }
            "tools/call" => {
                assert_eq!(msg["params"]["name"], "read");
                if call == Some("disconnect") {
                    return;
                }
                if call == Some("large") {
                    results::large_result()
                } else {
                    json!({"content":[{"type":"text","text":call.unwrap()}]})
                }
            }
            _ => unreachable!(),
        };
        let wire = json!({"jsonrpc":"2.0","id":msg["id"],"result":result});
        chunk(&stream, &format!("event: message\ndata: {wire}\n\n"));
    }
    expect_closed(stream);
}

#[test]
fn explicit_sse_uses_one_stream_per_operation_and_preserves_tool_policy() {
    let tmp = tempfile::tempdir().unwrap();
    let (listener, server) = fixture();
    let worker = std::thread::spawn(move || {
        peer(&listener, None);
        peer(&listener, Some("success"));
        peer(&listener, Some("large"));
        peer(&listener, Some("private-fixture"));
        peer(&listener, Some("disconnect"));
        listener
    });
    let list = run_test(&tmp, &server, None).unwrap();
    assert_eq!(list["tools"].as_array().unwrap().len(), 1);
    let digest = list["tools"][0]["schema_digest"].as_str().unwrap();
    let args = json!({});
    assert!(run_test(&tmp, &server, Some(("hidden", &args, digest))).is_err());
    let request = Some(("read", &args, digest));
    let result = run_test(&tmp, &server, request).unwrap();
    assert_eq!(result["content"][0]["text"], "success");
    let large = invoke(
        tmp.path(),
        ("id", "rev", None),
        &server,
        Request::Call("read", &args, digest),
        &|| false,
        &|| Ok(()),
    )
    .unwrap();
    assert_eq!(large.images.len(), 2);
    assert!(!large.omitted);
    assert_eq!(large.value["content"][0]["text"], "first");
    assert!(large.value.to_string().len() < 256);
    let error = run_test(&tmp, &server, request).unwrap_err();
    assert!(error.contains("withheld"));
    assert!(!error.contains("private-fixture"));
    let error = run_test(&tmp, &server, request).unwrap_err();
    assert!(error.contains("may have run"));
    no_request(&worker.join().unwrap());
}

#[test]
fn rejects_bad_handshakes_without_posting() {
    let tmp = tempfile::tempdir().unwrap();
    let oversized = "x".repeat(8193);
    for (status, headers, body, reason) in [
        ("307 Redirect", "Location: /elsewhere\r\n", "", UNAVAILABLE),
        (
            "401 Unauthorized",
            "WWW-Authenticate: Bearer\r\n",
            "private",
            "sign-in",
        ),
        ("200 OK", "Content-Type: text/html\r\n", "private", INVALID),
        ("200 OK", CONTENT_TYPE, "data: /private\n\n", INVALID),
        (
            "200 OK",
            CONTENT_TYPE,
            "event: endpoint\ndata: http://localhost/private\n\n",
            INVALID,
        ),
        ("200 OK", CONTENT_TYPE, oversized.as_str(), TOO_LARGE),
    ] {
        let (listener, server) = fixture();
        let body = body.to_owned();
        let worker = std::thread::spawn(move || {
            let stream = next_request(&listener);
            read_http(&stream);
            write_http(stream, status, headers, &body);
            listener
        });
        let error = run_test(&tmp, &server, None).unwrap_err();
        assert!(error.contains(reason), "{error}");
        assert!(!error.contains("private"));
        no_request(&worker.join().unwrap());
    }
}

#[test]
fn cancellation_closes_idle_stream_during_handshake_and_after_post() {
    let tmp = tempfile::tempdir().unwrap();
    for after_post in [false, true] {
        let (listener, server) = fixture();
        let (tx, rx) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            let stream = if after_post {
                let stream = open(&listener);
                let post = next_request(&listener);
                read_http(&post);
                write_http(post, "202 Accepted", "", "");
                stream
            } else {
                let mut stream = next_request(&listener);
                read_http(&stream);
                write!(
                    stream,
                    "HTTP/1.1 200 OK\r\n{CONTENT_TYPE}Transfer-Encoding: chunked\r\n\r\n"
                )
                .unwrap();
                stream
            };
            tx.send(()).unwrap();
            expect_closed(stream);
            listener
        });
        let error = invoke(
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
        assert!(error.contains("cancelled"), "{error}");
        no_request(&worker.join().unwrap());
    }
}

#[test]
fn post_failure_or_endpoint_change_does_not_restart_the_session() {
    let tmp = tempfile::tempdir().unwrap();
    for (status, headers, event, reason) in [
        ("307 Redirect", "Location: /other\r\n", "", UNAVAILABLE),
        (
            "403 Forbidden",
            "WWW-Authenticate: Bearer realm=\"private-fixture\"\r\n",
            "",
            "malformed",
        ),
        (
            "202 Accepted",
            "",
            "event: endpoint\ndata: /other\n\n",
            INVALID,
        ),
        (
            "202 Accepted",
            "",
            "data: {\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{}}\n\n",
            INVALID,
        ),
    ] {
        let (listener, server) = fixture();
        let worker = std::thread::spawn(move || {
            let stream = open(&listener);
            let post = next_request(&listener);
            read_http(&post);
            write_http(post, status, headers, "");
            if !event.is_empty() {
                chunk(&stream, event);
            }
            expect_closed(stream);
            listener
        });
        let error = run_test(&tmp, &server, None).unwrap_err();
        assert!(error.contains(reason), "{error}");
        assert!(!error.contains("private-fixture"));
        no_request(&worker.join().unwrap());
    }
}

#[test]
fn source_options_are_only_sent_to_the_reviewed_stream() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/tools/sse", listener.local_addr().unwrap());
    let credentials = crate::protocol::SessionCredentials(BTreeMap::new());
    let mut session = http::Session::new(&url, None, &BTreeMap::new(), &credentials)
        .unwrap()
        .with_options(Some("features=alpha,beta&mode=read"))
        .unwrap();
    session.use_legacy_sse();
    let worker = std::thread::spawn(move || {
        let stream = open_at(&listener, "/tools/sse?features=alpha,beta&mode=read");
        let post = next_request(&listener);
        let (headers, _) = read_http(&post);
        assert!(headers.starts_with("post /tools/messages?sessionid=private-fixture "));
        assert!(!headers.contains("features="));
        write_http(post, "202 Accepted", "", "");
        chunk(
            &stream,
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        );
        expect_closed(stream);
        listener
    });
    let budget = Budget {
        until: Instant::now() + Duration::from_secs(5),
        cancelled: &|| false,
    };
    let msg = json!({"jsonrpc":"2.0","method":"initialize","id":1});
    assert_eq!(session.exchange(msg, &budget).unwrap().value, json!({}));
    session.close();
    no_request(&worker.join().unwrap());
}
