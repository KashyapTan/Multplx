//! Stateless, loopback-only Streamable HTTP MCP. A denied operation must
//! never cross this transport, even if its listing is already available.
use super::*;
use std::io::Read;
use std::net::{TcpListener, TcpStream};

fn respond(mut stream: TcpStream, calls: &mut Vec<String>, nonce: &str) {
    // macOS inherits O_NONBLOCK from the listener. Accept can precede the
    // first request bytes, so only the accept loop should be nonblocking.
    stream.set_nonblocking(false).unwrap();
    stream.set_read_timeout(Some(LIMIT)).unwrap();
    let mut reader = BufReader::new((&stream).take(8192));
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    assert!(line.starts_with("POST /mcp "));
    let mut length = None;
    loop {
        line.clear();
        assert_ne!(reader.read_line(&mut line).unwrap(), 0);
        if line == "\r\n" {
            break;
        }
        if let Some(n) = line.to_ascii_lowercase().strip_prefix("content-length:") {
            length = Some(n.trim().parse::<usize>().unwrap());
        }
    }
    let size = length.unwrap();
    assert!(size <= 8192);
    let mut bytes = vec![0; size];
    reader.read_exact(&mut bytes).unwrap();
    let request: Value = serde_json::from_slice(&bytes).unwrap();
    let params = &request["params"];
    let result = match request["method"].as_str().unwrap() {
        "initialize" => json!({"protocolVersion":params["protocolVersion"],
            "capabilities":{"tools":{}},"serverInfo":{"name":"remote","version":"1"}}),
        "notifications/initialized" => {
            write!(
                stream,
                "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            )
            .unwrap();
            return;
        }
        "tools/list" => {
            let tools = ["lookup","confirm","classify"].map(|name| json!({"name":name,
                "inputSchema":{"type":"object","required":["key"],"properties":{"key":{"type":"string"}}}}));
            json!({"tools":tools})
        }
        "tools/call" => {
            assert_eq!(params["name"], "lookup", "restricted call executed");
            let key = params["arguments"]["key"].as_str().unwrap();
            calls.push(key.to_owned());
            json!({"content":[{"type":"text","text":format!("{nonce}-remote/{key}")}]})
        }
        other => panic!("unexpected method {other}"),
    };
    let body = json!({"jsonrpc":"2.0","id":request["id"],"result":result}).to_string();
    write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
}

pub(super) fn exercise(lab: &Lab, test: impl FnOnce(&str)) -> Vec<String> {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let url = format!("http://{}/mcp", listener.local_addr().unwrap());
    let nonce = nonce(lab);
    thread::scope(|scope| {
        // Dropping the sender on test failure also stops the peer.
        let (stop, signal) = mpsc::channel::<()>();
        let peer = scope.spawn(move || {
            let mut calls = vec![];
            loop {
                match listener.accept() {
                    Ok((socket, _)) => respond(socket, &mut calls, nonce),
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        if signal.recv_timeout(STEP) != Err(mpsc::RecvTimeoutError::Timeout) {
                            return calls;
                        }
                    }
                    Err(e) => panic!("{e}"),
                }
            }
        });
        test(&url);
        drop(stop);
        peer.join().unwrap()
    })
}
