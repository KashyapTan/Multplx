use super::*;

fn compact() -> Input {
    Input::Compact {
        session: "thread".into(),
    }
}

fn resumed() -> Peer {
    let mut p = Peer::resume();
    p.until("thread/backgroundTerminals/list");
    p.result(empty()).unwrap();
    assert!(matches!(p.events.last(), Some(Event::Ready { .. })));
    p
}

fn acknowledged() -> Peer {
    let mut p = resumed();
    p.apply(compact()).unwrap();
    assert_eq!(p.method(), "thread/compact/start");
    assert_eq!(p.current()["params"], json!({"threadId":"thread"}));
    p.result(json!({})).unwrap();
    p
}

fn started() -> Peer {
    let mut p = acknowledged();
    p.notify(
        "turn/started",
        json!({"threadId":"thread","turn":{"id":"native","status":"inProgress"}}),
    )
    .unwrap();
    p.notify("item/started", item()).unwrap();
    p
}

fn item() -> Value {
    json!({"threadId":"thread","turnId":"native","item":{"type":"contextCompaction","id":"boundary"}})
}

fn end() -> Value {
    json!({"threadId":"thread","turn":{"id":"native","status":"completed","items":[],"itemsView":"notLoaded"}})
}

#[test]
fn compaction_requires_one_correlated_boundary_verified_idle_and_clean_exit_checks() {
    let mut p = started();
    assert!(!p.adapter.can_steer());
    assert_eq!(p.apply(compact()), Err(Error::Busy));
    assert_eq!(p.apply(start()), Err(Error::Busy));
    assert_eq!(
        p.apply(Input::Interrupt {
            session: "thread".into(),
            turn: "native".into()
        }),
        Err(Error::Stale)
    );
    p.notify("item/completed", item()).unwrap();
    p.notify("turn/completed", end()).unwrap();
    assert_eq!(p.method(), "thread/read");
    p.until("thread/backgroundTerminals/list");
    assert!(matches!(p.events.last(), Some(Event::Ready { .. })));
    p.result(empty()).unwrap();
    assert_eq!(
        p.events.last(),
        Some(&Event::Compacted {
            session: "thread".into()
        })
    );
    assert!(!p.sent.iter().any(|v| matches!(
        v["method"].as_str(),
        Some("turn/start" | "turn/interrupt" | "turn/steer" | "thread/start")
    )));
}

#[test]
fn compaction_rejects_other_sessions_active_turns_missing_or_stale_boundaries() {
    let mut p = Peer::active();
    assert_eq!(p.apply(compact()), Err(Error::Busy));
    let mut p = resumed();
    assert_eq!(
        p.apply(Input::Compact {
            session: "foreign".into()
        }),
        Err(Error::Stale)
    );
    let mut p = acknowledged();
    assert!(
        p.notify(
            "turn/started",
            json!({"threadId":"thread","turn":{"id":"previous","status":"inProgress"}})
        )
        .is_err()
    );
    for (field, value) in [
        ("threadId", json!("stale")),
        ("turnId", json!("other")),
        ("item", json!({"id":"wrong","type":"contextCompaction"})),
        ("item", json!({"id":"boundary","type":"userMessage"})),
    ] {
        let mut p = started();
        let mut wrong = item();
        wrong[field] = value;
        assert!(p.notify("item/completed", wrong).is_err());
        assert!(
            !p.events
                .iter()
                .any(|e| matches!(e, Event::Compacted { .. }))
        );
    }
    let mut p = started();
    p.notify(
        "thread/compacted",
        json!({"threadId":"thread","turnId":"native"}),
    )
    .unwrap();
    assert_eq!(p.notify("turn/completed", end()), Err(Error::Uncertain));
    let mut p = started();
    assert_eq!(p.apply(approval()), Err(Error::Policy));
}

#[test]
fn compaction_decline_failure_and_conflicting_activity_never_report_success() {
    let mut p = resumed();
    p.apply(compact()).unwrap();
    p.apply(Input::Frame(
        json!({"id":p.current()["id"],"error":{"code":-32601,"message":"method not found"}}),
    ))
    .unwrap();
    assert_eq!(p.events.last(), Some(&Event::Blocked(Error::Unsupported)));
    let mut p = started();
    p.notify(
        "thread/status/changed",
        json!({"threadId":"thread","status":{"type":"systemError"}}),
    )
    .unwrap();
    let mut failed = end();
    failed["turn"]["status"] = json!("failed");
    p.notify("turn/completed", failed).unwrap();
    assert_eq!(p.events.last(), Some(&Event::Blocked(Error::Compaction)));
    let mut p = started();
    p.notify("item/completed", item()).unwrap();
    p.notify("turn/completed", end()).unwrap();
    p.until("thread/queue/list");
    assert!(p.result(json!({"data":[{}],"nextCursor":null})).is_err());
    assert!(
        !p.events
            .iter()
            .any(|e| matches!(e, Event::Compacted { .. }))
    );
}
