use super::*;
use crate::app::{Action, MAX_REQUEST, session};
use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;

const CODE: &str = "0123456789abcdef0123456789abcdef";

const PEER_TIMEOUT: Duration = Duration::from_secs(5);

// A signal may interrupt the fixture while it waits for the CLI to close.
// Retry only EINTR, charging each attempt against the original deadline.
fn peer_read(
    mut remaining: impl FnMut() -> Duration,
    mut read: impl FnMut(Duration) -> io::Result<usize>,
) -> io::Result<usize> {
    loop {
        let left = remaining();
        if left.is_zero() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        match read(left) {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            result => return result,
        }
    }
}

impl Channel {
    #[track_caller]
    fn assert_eof(&mut self) {
        let end = Instant::now() + PEER_TIMEOUT;
        let count = peer_read(
            || end.saturating_duration_since(Instant::now()),
            |left| self.read_once(&mut [0], left),
        );
        assert_eq!(count.unwrap(), 0, "unexpected byte after the final request");
    }

    fn receive(&mut self, max: usize) -> Result<Vec<u8>, &'static str> {
        self.receive_before(max, Instant::now() + PEER_TIMEOUT)
    }
}

#[test]
fn interrupted_peer_read_preserves_eof_bytes_errors_and_deadline() {
    use io::ErrorKind::{Interrupted, TimedOut, WouldBlock};
    for outcome in [Ok(0), Ok(1), Err(WouldBlock), Err(TimedOut)] {
        let mut budget = [5, 3].into_iter().map(Duration::from_secs);
        let result = peer_read(
            || budget.next().unwrap(),
            |left| {
                if left == Duration::from_secs(5) {
                    return Err(Interrupted.into());
                }
                assert_eq!(left, Duration::from_secs(3));
                outcome.map_err(io::Error::from)
            },
        );
        assert_eq!(result.map_err(|e| e.kind()), outcome);
    }

    let mut budget = [PEER_TIMEOUT, Duration::ZERO].into_iter();
    let result = peer_read(|| budget.next().unwrap(), |_| Err(Interrupted.into()));
    assert_eq!(result.unwrap_err().kind(), TimedOut);
}

fn peer(stream: UnixStream, code: &str) -> Channel {
    Channel {
        stream,
        key: LessSafeKey::new(UnboundKey::new(&CHACHA20_POLY1305, code.as_bytes()).unwrap()),
        binding: vec![0; 16],
        sequence: 0,
    }
}

#[test]
fn endpoint_is_exclusive_private_and_removed_after_pairing() {
    let code = format!("{:032x}", u128::from_be_bytes(random().unwrap()));
    let (endpoint, listener) = Endpoint::bind(&code).unwrap();
    let path = endpoint.0.clone();
    assert_eq!(
        fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert!(Endpoint::bind(&code).is_err());
    let _stream = UnixStream::connect(path.join("pair")).unwrap();
    let _peer = listener.accept().unwrap();
    drop(endpoint);
    assert!(!path.exists());
}

#[test]
fn mutual_handshake_binds_both_peers_and_ordered_replies() {
    let (a, b) = UnixStream::pair().unwrap();
    a.set_nonblocking(true).unwrap();
    let task = std::thread::spawn(move || {
        let mut client = Channel::open(a, CODE).unwrap();
        assert!(!client.closed(Instant::now() + Duration::from_secs(5)));
        assert_eq!(
            client
                .exchange(
                    br#"{"action":"read"}"#,
                    Instant::now() + Duration::from_secs(5)
                )
                .unwrap()["revision"],
            2
        );
    });
    let mut app = peer(b, CODE);
    app.stream.read_exact(&mut app.binding).unwrap();
    app.send(&[9; 16]).unwrap();
    app.binding.extend([9; 16]);
    assert_eq!(app.receive(16).unwrap(), ACK);
    assert_eq!(app.receive(1024).unwrap(), br#"{"action":"read"}"#);
    app.send(br#"{"revision":2}"#).unwrap();
    task.join().unwrap();
    assert!(app.closed(Instant::now() + Duration::from_secs(5)));
}

#[test]
fn mismatched_key_stale_challenge_out_of_order_and_oversize_fail_closed() {
    for failure in 0..4 {
        let (a, b) = UnixStream::pair().unwrap();
        let mut sender = peer(a, CODE);
        let mut receiver = peer(
            b,
            if failure == 0 {
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
            } else {
                CODE
            },
        );
        if failure == 1 {
            receiver.binding[0] ^= 1;
        }
        if failure == 2 {
            receiver.sequence = 1;
        }
        sender.send(b"secret").unwrap();
        assert!(receiver.receive(if failure == 3 { 4 } else { 16 }).is_err());
    }
}

#[test]
fn swift_frame_interoperates() {
    let (mut a, b) = UnixStream::pair().unwrap();
    let mut receiver = peer(b, CODE);
    let frame = "000000000000000000000000a62524a3c0c74f1c46629f02ba91c155573d7208eef9b5dbd2f715681716bd0efb";
    let bytes: Vec<_> = (0..frame.len())
        .step_by(2)
        .map(|n| u8::from_str_radix(&frame[n..n + 2], 16).unwrap())
        .collect();
    a.write_all(&(bytes.len() as u32).to_be_bytes()).unwrap();
    a.write_all(&bytes).unwrap();
    assert_eq!(receiver.receive(128).unwrap(), br#"{"action":"read"}"#);
}

fn pairing_path(code: &str) -> PathBuf {
    PathBuf::from(format!("/tmp/mx-app-{:x}", Sha256::digest(code.as_bytes())))
}

#[test]
fn cancelled_pairing_unlinks_even_if_a_connection_was_queued() {
    let cancelled = AtomicBool::new(false);
    let mut path = PathBuf::new();
    let result = accept(&cancelled, |code| {
        path = pairing_path(code);
        let _waiting = UnixStream::connect(path.join("pair")).unwrap();
        cancelled.store(true, Ordering::Relaxed);
    });
    assert_eq!(result.unwrap_err(), "Pairing cancelled or expired.");
    assert!(!path.exists());
}

#[test]
fn short_authenticated_challenge_cannot_establish_a_session() {
    let (a, b) = UnixStream::pair().unwrap();
    let client = std::thread::spawn(move || Channel::open(a, CODE));
    let mut app = peer(b, CODE);
    app.stream.read_exact(&mut app.binding).unwrap();
    app.send(&[0; 15]).unwrap();
    assert!(client.join().unwrap().is_err());
    assert!(app.closed(Instant::now() + Duration::from_secs(5)));
}

/// Connect through the same one-use listener, key and frame sequence as Settings.
fn paired() -> (Channel, Channel) {
    let mut remote = None;
    let (stream, code) = accept(&AtomicBool::new(false), |code| {
        let path = pairing_path(code);
        remote = Some(peer(UnixStream::connect(path.join("pair")).unwrap(), code));
    })
    .unwrap();
    assert!(!pairing_path(&code).exists());
    let client = std::thread::spawn(move || Channel::open(stream, &code).unwrap());
    let mut app = remote.unwrap();
    app.stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    app.stream.read_exact(&mut app.binding).unwrap();
    app.send(&[7; 16]).unwrap();
    app.binding.extend([7; 16]);
    assert_eq!(app.receive(16).unwrap(), ACK);
    (client.join().unwrap(), app)
}

fn dialogue(
    command: Action,
    input: &[u8],
    expected: &[(Value, Value)],
) -> (Result<(), &'static str>, Vec<Value>) {
    let (cli, mut app) = paired();
    let input = input.to_vec();
    let task = std::thread::spawn(move || {
        let mut output = Vec::new();
        let result = session(
            command,
            cli,
            || io::Cursor::new(input),
            &mut output,
            Instant::now() + Duration::from_secs(5),
        );
        (result, output)
    });
    for (request, reply) in expected {
        let received: Value = serde_json::from_slice(&app.receive(MAX_REQUEST).unwrap()).unwrap();
        assert_eq!(received, *request);
        app.send(reply.to_string().as_bytes()).unwrap();
    }
    let (result, output) = task.join().unwrap();
    // EOF and local failures must not send another request.
    app.assert_eof();
    let values = std::str::from_utf8(&output)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    (result, values)
}

#[test]
fn discovery_reads_and_single_proposals_match_the_application_wire_format() {
    for (command, name) in [(Action::Discover, "discover"), (Action::Read, "read")] {
        let reply = json!({"revision": 4, "values":{"appearance.theme":"orbit"}});
        let (result, output) = dialogue(
            command,
            b"ignored",
            &[(json!({"action":name}), reply.clone())],
        );
        assert_eq!(result, Ok(()));
        assert_eq!(output, [reply]);
    }
    let proposal = json!({"action":"set","revision":4,"values":{"appearance.theme":"black"}});
    let pending = json!({"status":"pending","message":"Approval requested"});
    let input = format!("{proposal}\n{{\"action\":\"read\"}}\n");
    let (result, output) = dialogue(
        Action::Request,
        input.as_bytes(),
        &[(proposal, pending.clone())],
    );
    assert_eq!(result, Ok(()));
    assert_eq!(output, [pending]);
}

#[test]
fn session_reports_rejections_then_continues_in_order_until_eof() {
    let request = json!({"action":"read"});
    let accepted = json!({"revision":8});
    let rejected = json!({"error":"Read the current settings."});
    for (command, first, result) in [
        (
            Action::Request,
            rejected.clone(),
            Err("Action rejected by Multplx."),
        ),
        (
            Action::Session,
            rejected,
            Err("One or more actions failed."),
        ),
        (Action::Session, accepted.clone(), Ok(())),
    ] {
        let mut turns = vec![(request.clone(), first)];
        if matches!(command, Action::Session) {
            turns.push((request.clone(), accepted.clone()));
        }
        let (actual, output) =
            dialogue(command, format!("{request}\n{request}").as_bytes(), &turns);
        assert_eq!(actual, result);
        assert_eq!(
            output,
            turns
                .into_iter()
                .map(|(_, reply)| reply)
                .collect::<Vec<_>>()
        );
    }
}

#[test]
fn inspection_budgets_include_time_for_the_app_to_reply() {
    for (operation, seconds) in [
        ("mcp", 90),
        ("mcp_page", 90),
        ("library_list", 90),
        ("library_scan", 90),
        ("native_page", 90),
        ("library_preview_local", 90),
        ("library_preview_edit_local", 90),
        ("detect_provider", 120),
        ("models", 20),
        ("skills", 20),
    ] {
        let request = json!({"action":"inspect","operation":operation});
        assert_eq!(
            reply_budget(request.to_string().as_bytes()),
            Duration::from_secs(seconds) + IO_TIMEOUT
        );
    }
    for body in [
        r#"{"action":"invoke","operation":"mcp"}"#,
        r#"{"action":"inspect","operation":"edit_mcp"}"#,
        r#"{"action":"set","values":{"operation":"detect_provider"}}"#,
        r#"{"action":"read"}"#,
    ] {
        assert_eq!(reply_budget(body.as_bytes()), IO_TIMEOUT);
    }
}

#[test]
fn slow_inspection_completes_once_then_the_paired_session_reads_again() {
    for failed in [false, true] {
        let (cli, mut app) = paired();
        // A manual soak keeps the real handshake timeout. Normal runs model
        // the same ordering with a shortened inherited socket timeout.
        let delay = if !failed && std::env::var("MX_TEST_PAIRED_STALL_60S").as_deref() == Ok("1") {
            Duration::from_secs(60)
        } else {
            cli.stream
                .set_read_timeout(Some(Duration::from_millis(10)))
                .unwrap();
            Duration::from_millis(60)
        };
        let inspect = r#"{"action":"inspect","operation":"mcp"}"#;
        let read = r#"{"action":"read"}"#;
        let input = format!("{inspect}\n{read}\n");
        let task = std::thread::spawn(move || {
            let mut output = Vec::new();
            let result = session(
                Action::Session,
                cli,
                || io::Cursor::new(input),
                &mut output,
                Instant::now() + delay + Duration::from_secs(5),
            );
            (result, String::from_utf8(output).unwrap())
        });
        assert_eq!(app.receive(MAX_REQUEST).unwrap(), inspect.as_bytes());
        std::thread::sleep(delay);
        let first = if failed {
            r#"{"error":"Inspection timed out."}"#
        } else {
            r#"{"servers":[]}"#
        };
        app.send(first.as_bytes()).unwrap();
        assert_eq!(app.receive(MAX_REQUEST).unwrap(), read.as_bytes());
        app.send(br#"{"revision":3}"#).unwrap();
        let (result, output) = task.join().unwrap();
        assert_eq!(
            result,
            if failed {
                Err("One or more actions failed.")
            } else {
                Ok(())
            }
        );
        assert_eq!(output, format!("{first}\n{{\"revision\":3}}\n"));
        app.assert_eof();
    }
}

#[test]
fn partial_inspection_at_session_expiry_never_forwards_the_next_action() {
    let (cli, mut app) = paired();
    let input = b"{\"action\":\"inspect\",\"operation\":\"library_scan\"}\n{\"action\":\"set\"}\n";
    let task = std::thread::spawn(move || {
        let mut output = Vec::new();
        let result = session(
            Action::Session,
            cli,
            move || io::Cursor::new(input),
            &mut output,
            Instant::now() + Duration::from_millis(300),
        );
        assert!(result.unwrap_err().starts_with("Connection lost."));
        assert!(output.is_empty());
    });
    assert_eq!(
        app.receive(MAX_REQUEST).unwrap(),
        br#"{"action":"inspect","operation":"library_scan"}"#
    );
    app.stream.write_all(&40_u32.to_be_bytes()).unwrap();
    // No body arrives. The session ends without another request or retry.
    app.assert_eof();
    task.join().unwrap();
}

#[test]
fn empty_malformed_oversize_and_privileged_input_never_reaches_the_app() {
    for (input, message) in [
        (&b""[..], "Expected a JSON action"),
        (b"not-json", "Expected a JSON object"),
        (br#"{"action":"decide","allow":true}"#, "Unsupported action"),
        (&vec![b'x'; MAX_REQUEST + 1], "Failed to read"),
    ] {
        let (result, output) = dialogue(Action::Request, input, &[]);
        assert!(result.unwrap_err().starts_with(message));
        assert!(output.is_empty());
    }
}

#[test]
fn lost_connection_bad_reply_or_broken_output_never_retries_the_action() {
    let (cli, app) = paired();
    drop(app);
    let error = session(
        Action::Read,
        cli,
        io::empty,
        io::sink(),
        Instant::now() + Duration::from_secs(5),
    );
    assert!(error.unwrap_err().starts_with("Connection lost."));
    let request = json!({"action":"read"});
    let (result, output) = dialogue(Action::Read, b"", &[(request, Value::Null)]);
    assert!(result.unwrap_err().starts_with("Connection lost."));
    assert!(output.is_empty());
    let (cli, mut app) = paired();
    let task = std::thread::spawn(move || {
        session(
            Action::Read,
            cli,
            io::empty,
            &mut [0u8; 0][..],
            Instant::now() + Duration::from_secs(5),
        )
    });
    assert_eq!(app.receive(MAX_REQUEST).unwrap(), br#"{"action":"read"}"#);
    app.send(b"{}").unwrap();
    assert_eq!(task.join().unwrap(), Err("Cannot write the response."));
    app.assert_eof();
}

#[test]
fn session_disconnects_while_stdin_is_idle_or_time_has_expired() {
    for expired in [true, false] {
        let (cli, app) = paired();
        let (idle, _writer) = UnixStream::pair().unwrap();
        let end = if expired {
            Instant::now() + Duration::from_millis(15)
        } else {
            Instant::now() + Duration::from_secs(5)
        };
        if !expired {
            drop(app);
        }
        let result = session(
            Action::Session,
            cli,
            || io::BufReader::new(idle),
            io::sink(),
            end,
        );
        assert_eq!(result, Err("Session ended."));
    }
}

#[test]
fn interrupted_idle_probe_requires_a_conclusive_empty_socket() {
    use io::ErrorKind::{ConnectionReset, Interrupted, WouldBlock};
    for outcome in [
        Ok(0),
        Ok(1),
        Err(WouldBlock),
        Err(ConnectionReset),
        Err(Interrupted),
    ] {
        let mut reads = [Err(Interrupted), Err(Interrupted), outcome].into_iter();
        let end = Instant::now() + Duration::from_secs(5);
        let idle = idle_peer(end, || reads.next().unwrap().map_err(io::Error::from));
        assert_eq!(idle, outcome == Err(WouldBlock));
        assert!(reads.next().is_none());
    }
    assert!(!idle_peer(Instant::now(), || panic!(
        "expired session probed"
    )));
}

#[test]
fn interrupted_accept_preserves_pairing_and_honors_cancellation() {
    let cancelled = AtomicBool::new(false);
    let end = Instant::now() + Duration::from_secs(5);
    let (stream, _peer) = UnixStream::pair().unwrap();
    let mut attempts = [Err(io::ErrorKind::Interrupted.into()), Ok(stream)].into_iter();
    assert!(wait_for_peer(&cancelled, end, || attempts.next().unwrap()).is_ok());
    let result = wait_for_peer(&cancelled, end, || {
        assert!(!cancelled.swap(true, Ordering::Relaxed));
        Err(io::ErrorKind::Interrupted.into())
    });
    assert_eq!(result.unwrap_err(), "Pairing cancelled or expired.");
}

#[test]
fn closed_peer_delivers_buffered_reply_and_does_not_hide_extra_bytes() {
    for extra in [false, true] {
        let (a, b) = UnixStream::pair().unwrap();
        let mut sender = peer(a, CODE);
        let mut receiver = peer(b, CODE);
        let reply = br#"{"revision":3}"#;
        sender.send(reply).unwrap();
        if extra {
            sender.stream.write_all(&[7]).unwrap();
        }
        drop(sender);
        assert_eq!(receiver.receive(1024).unwrap(), reply);
        if extra {
            let mut byte = [0];
            assert_eq!(receiver.read_once(&mut byte, PEER_TIMEOUT).unwrap(), 1);
            assert_eq!(byte, [7]);
        }
        receiver.assert_eof();
    }
}

#[test]
fn closed_peer_cannot_complete_a_truncated_frame() {
    let (mut a, b) = UnixStream::pair().unwrap();
    let mut receiver = peer(b, CODE);
    a.write_all(&40_u32.to_be_bytes()).unwrap();
    a.write_all(&[0; 15]).unwrap();
    drop(a);
    assert!(receiver.receive(1024).is_err());
    assert_eq!(receiver.sequence, 0);
}
