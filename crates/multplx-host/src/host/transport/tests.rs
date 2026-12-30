use super::*;
use serde_json::{Value, json};

fn call(host: &mut Host, request: Value) -> Option<Reply> {
    let mut request = request;
    request["v"] = json!(VERSION);
    process(host, &serde_json::to_vec(&request).unwrap())
}

#[test]
fn health_requires_hello_and_checks_the_current_lease_without_a_snapshot() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().join("workspace");
    let mut host = Host::open(&home).unwrap();
    let health = json!({"id":"probe","op":"health"});
    assert!(matches!(call(&mut host, health.clone()),
        Some(Reply::Error { code, .. }) if code == "hello_required"));
    host.connected = true;
    let cursor = host.store.cursor();
    let lease = host.store.lease().clone();
    let Some(Reply::Settings { id, value }) = call(&mut host, health.clone()) else {
        panic!("expected health");
    };
    assert_eq!(id, "probe");
    assert_eq!(
        value,
        json!({"owner_id":lease.owner_id,"home_id":lease.root_id,"cursor":cursor})
    );
    assert_eq!(host.store.cursor(), cursor);
    assert!(
        matches!(call(&mut host, json!({"id":"malformed","op":"health","target":null})),
        Some(Reply::Error { code, .. }) if code == "invalid_request")
    );
    std::fs::rename(&home, dir.path().join("moved")).unwrap();
    assert!(matches!(call(&mut host, health),
        Some(Reply::Error { code, .. }) if code == "storage"));
}

#[test]
fn delayed_catalogs_have_independent_budgets_and_late_results_are_discarded() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    host.connected = true;
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let request = |id: &str, kind: &str| json!({"id":id,"op":"settings","target":target,"action":{"kind":kind}});
    // Hold actual reader completions in the mailbox until we advance time.
    for (id, kind) in [
        ("m1", "mcp"),
        ("m2", "mcp"),
        ("l1", "library_list"),
        ("l2", "library_list"),
    ] {
        assert!(call(&mut host, request(id, kind)).is_none());
    }
    assert!(call(&mut host, json!({"id":"m1","op":"quit","target":target})).is_none());
    assert!(call(&mut host, json!({"id":"m1","op":"unknown"})).is_none());
    assert!(!host.quitting);
    assert!(matches!(call(&mut host, request("m3","mcp")),
        Some(Reply::Error { code, retryable:true, .. }) if code == "busy"));
    assert!(matches!(
        call(&mut host, json!({"op":"health","id":"probe"})),
        Some(Reply::Settings { .. })
    ));
    assert!(call(&mut host, request("local", "models")).is_none());
    assert!(
        matches!(call(&mut host,json!({"op":"settings","id":"preferences","target":target,
        "action":{"kind":"save_concurrency","expected":DEFAULT_ACTIVE_TURNS,"limit":MIN_ACTIVE_TURNS}})),
        Some(Reply::Receipt { status, .. }) if status == "saved")
    );
    host.expire_change_reads(Instant::now() + Duration::from_secs(60))
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(matches!(&host.results[..], [Reply::Error { id, .. }] if id == "local"));
    host.expire_change_reads(Instant::now() + Duration::from_secs(90))
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(host.results.len(), 5);
    assert!(matches!(&host.results[3], Reply::Error {code, message, ..}
        if code == "inspection_timeout" && message.contains("MCP")));
    assert!(matches!(call(&mut host,request("m4","mcp")),
        Some(Reply::Error { code, .. }) if code == "busy"));
    for _ in 0..5 {
        let Update::Inspection(id, mcp, result) =
            host.inbox.recv_timeout(Duration::from_secs(5)).unwrap()
        else {
            panic!("unexpected update");
        };
        assert!(host.finish_inspection(id, mcp, result).is_ok());
    }
    assert_eq!(host.results.len(), 5);
    assert!(
        host.readers.is_empty() && host.read_classes.is_empty() && host.change_deadlines.is_empty()
    );
}

#[test]
fn only_the_last_projected_reader_invalidates_after_timeout_or_cancellation() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    host.connected = true;
    let cursor = host.store.cursor();
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let mut projected = ProjectedReads::default();
    for (id, class) in [
        ("image", inspection::ReadClass::Image),
        ("catalog", inspection::ReadClass::Catalog),
        ("access", inspection::ReadClass::Access),
    ] {
        host.readers.insert(id.into(), target.clone());
        host.read_classes.insert(id.into(), class);
    }
    let snapshot = call(&mut host, json!({"op":"snapshot","id":"view"})).unwrap();
    projected.observe(&host, &snapshot);
    projected.observe(&host, &snapshot);
    host.change_deadlines
        .insert("image".into(), Some(Instant::now()));
    assert!(host.expire_change_reads(Instant::now()).is_ok());
    assert_eq!(host.results.len(), 1);
    assert!(!projected.settled(&host));
    for id in ["catalog", "access"] {
        assert!(
            host.finish_inspection(id.into(), false, Err("Cancelled".into()))
                .is_ok()
        );
        assert!(!projected.settled(&host));
    }
    assert!(
        host.finish_inspection("image".into(), false, Err("Late".into()))
            .is_ok()
    );
    assert_eq!(host.results.len(), 3);
    assert!(projected.settled(&host));
    assert!(!projected.settled(&host));
    let fresh = call(&mut host, json!({"op":"snapshot","id":"fresh"})).unwrap();
    projected.observe(&host, &fresh);
    host.readers.insert("later".into(), target);
    assert!(
        host.finish_inspection("later".into(), false, Err("Cancelled".into()))
            .is_ok()
    );
    assert!(!projected.settled(&host));
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn a_full_writer_queue_retains_correlated_replies_in_order() {
    let (out, rx) = mpsc::sync_channel(1);
    let mut pending = Outbox::default();
    for id in ["first", "too-large", "last"] {
        pending
            .push(Reply::Settings {
                id: id.into(),
                value: if id == "too-large" {
                    Value::String("x".repeat(MAX_FRAME_BYTES))
                } else {
                    Value::Null
                },
            })
            .unwrap();
    }
    for id in ["first", "too-large", "last"] {
        pending.flush(&out).unwrap();
        let value: Value = serde_json::from_slice(&rx.try_recv().unwrap()).unwrap();
        assert_eq!(value["id"], id);
        if id == "too-large" {
            assert_eq!(value["code"], "frame_limit");
        }
    }
    assert!(pending.frames.is_empty());
    assert!(pending.blocked_since.is_none());
    drop(rx);
    pending
        .push(Reply::Settings {
            id: "closed".into(),
            value: Value::Null,
        })
        .unwrap();
    assert_eq!(pending.flush(&out), Err(HostFailure::Io));
}

#[test]
fn read_bounds_distinguish_eof_from_a_damaged_frame() {
    let read = |bytes: &[u8]| {
        let (tx, rx) = mpsc::sync_channel(2);
        read_requests(bytes, tx);
        rx.into_iter()
            .map(|frame| frame.map(|line| line.0.to_vec()))
            .collect::<Vec<_>>()
    };
    assert_eq!(read(b"hello\n"), vec![Ok(b"hello".to_vec())]);
    assert_eq!(read(b"half"), vec![Err(HostFailure::Framing)]);
    let mut huge = vec![b' '; MAX_FRAME_BYTES + 1];
    huge.push(b'\n');
    assert_eq!(read(&huge), vec![Err(HostFailure::Framing)]);
}

#[test]
fn only_fixed_failure_categories_cross_the_process_boundary() {
    for (error, status) in [
        (StoreError::Busy, 75),
        (StoreError::Unsafe, 77),
        (StoreError::Corrupt, 65),
        (StoreError::Incompatible, 78),
        (StoreError::Io(io::Error::other("sensitive-path")), 74),
    ] {
        let failure = HostFailure::from(error);
        assert_eq!(failure.exit_status(), status);
        assert!(!failure.to_string().contains("sensitive-path"));
    }
    use crate::providers::Deadline;
    for (kind, stage, seconds) in [
        (Deadline::Launch, "launch", 90),
        (Deadline::Handshake, "handshake", 90),
        (Deadline::Discovery, "discovery", 90),
        (Deadline::Login, "login", 600),
        (Deadline::CancelLogin, "cancel_login", 2),
    ] {
        assert_eq!(kind.stage(), stage);
        assert_eq!(kind.seconds(), seconds);
        assert!(!kind.to_string().is_empty());
    }
}

#[test]
fn private_input_failure_only_recovers_the_request_id() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let sample = "z".repeat(33);
    let input = json!({"v":VERSION,"id":"fixture","op":"settings","target":target,
        "action":{"kind":"widgets","request":{"action":"private_read","bearer":sample}}});
    let Some(reply) = process(&mut host, &serde_json::to_vec(&input).unwrap()) else {
        panic!("missing error")
    };
    assert!(matches!(&reply,Reply::Error{id,code,..} if id=="fixture" && code=="invalid_request"));
    let encoded = Frame::new(reply).encode().unwrap();
    assert!(memchr::memmem::find(&encoded, sample.as_bytes()).is_none());
}
