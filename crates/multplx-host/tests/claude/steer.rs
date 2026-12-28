//! Ordered stream-json fixtures from a disposable Claude Code process
//! against loopback model responses, including the late-input boundary.
use super::*;

pub(super) fn system_init() -> Value {
    json!({"type":"system","subtype":"init","model":MODEL,"cwd":"/example",
        "permissionMode":"default","tools":["Read"],"mcp_servers":[],"claude_code_version":"2.1.332",
        "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1","interrupt_cancel_queued_v1"]})
}

fn request(turn: &str, id: &str) -> Input {
    Input::Steer {
        id: id.into(),
        session: SESSION.into(),
        turn: turn.into(),
        text: "/verbatim @literal".into(),
        attachments: vec![],
    }
}

fn receipt(turn: &str, id: &str, status: SteerStatus) -> Output {
    Output::Event(Event::Steer {
        turn: turn.into(),
        id: id.into(),
        status,
    })
}

fn submit(a: &mut Adapter, turn: &str, id: &str) -> String {
    let out = a.handle(request(turn, id)).unwrap();
    let [Output::Send(user), submitted] = out.as_slice() else {
        panic!()
    };
    assert_eq!(*submitted, receipt(turn, id, SteerStatus::Submitted));
    let uuid = user["uuid"].as_str().unwrap();
    assert_ne!(uuid, turn);
    assert_eq!(
        *user,
        json!({"type":"user","session_id":SESSION,"uuid":uuid,
        "client_composed":true,"parent_tool_use_id":null,"priority":"next",
        "origin":{"kind":"human"},"message":{"role":"user","content":"/verbatim @literal"}})
    );
    assert!(frame(a, lifecycle(uuid, "queued")).unwrap().is_empty());
    uuid.into()
}

fn ended(turn: &str, status: End) -> Output {
    Output::Event(Event::Ended {
        turn: turn.into(),
        status,
    })
}

#[test]
fn live_input_folds_at_tool_boundary_and_settles_once() {
    let (mut a, turn) = running();
    let first = submit(&mut a, &turn, "first");
    let second = submit(&mut a, &turn, "second");
    assert_ne!(first, second);
    for id in [&first, &second] {
        let replay = json!({"type":"user","isReplay":true,"uuid":id});
        assert!(frame(&mut a, replay).unwrap().is_empty());
    }
    for (uuid, id) in [(&first, "first"), (&second, "second")] {
        assert_eq!(
            frame(&mut a, lifecycle(uuid, "started")).unwrap(),
            [receipt(&turn, id, SteerStatus::Accepted)]
        );
    }
    let ids = json!([turn, first, second]);
    frame(
        &mut a,
        json!({"type":"system","subtype":"status","user_message_uuids":ids}),
    )
    .unwrap();
    for uuid in [&first, &second] {
        assert!(
            frame(&mut a, lifecycle(uuid, "completed"))
                .unwrap()
                .is_empty()
        );
    }
    let mut done = result(&turn, "completed");
    done["user_message_uuids"] = ids;
    assert!(matches!(
        &frame(&mut a, done).unwrap()[..],
        [Output::Event(Event::Usage { .. })]
    ));
    assert_eq!(
        a.handle(request(&turn, "late")).unwrap(),
        [receipt(&turn, "late", SteerStatus::Rejected)]
    );
    assert_eq!(
        frame(&mut a, lifecycle(&turn, "completed")).unwrap(),
        [ended(&turn, End::Completed)]
    );
}

#[test]
fn response_ending_first_drains_a_batch_without_another_host_start_or_send() {
    for queued in [0, 2] {
        let (mut a, turn) = running();
        let first = submit(&mut a, &turn, "first");
        let second = submit(&mut a, &turn, "second");
        let mut done = result(&turn, "completed");
        done["queued_turn_count"] = json!(queued);
        assert!(matches!(
            &frame(&mut a, done).unwrap()[..],
            [Output::Event(Event::Usage { .. })]
        ));
        assert!(
            frame(&mut a, lifecycle(&turn, "completed"))
                .unwrap()
                .is_empty()
        );
        assert!(!a.can_steer());
        frame(&mut a, json!({"type":"user","isReplay":true,"uuid":first})).unwrap();
        for uuid in [&first, &second] {
            assert!(
                frame(&mut a, lifecycle(uuid, "started"))
                    .unwrap()
                    .is_empty()
            );
        }
        let mut init = system_init();
        init["user_message_uuids"] = json!([first, second]);
        assert_eq!(
            frame(&mut a, init).unwrap(),
            [
                receipt(&turn, "first", SteerStatus::Accepted),
                receipt(&turn, "second", SteerStatus::Accepted)
            ]
        );
        assert!(a.can_steer());
        let mut done = result(&second, "completed");
        done["user_message_uuids"] = json!([first, second]);
        assert!(matches!(
            &frame(&mut a, done).unwrap()[..],
            [Output::Event(Event::Usage { .. })]
        ));
        assert!(
            frame(&mut a, lifecycle(&first, "completed"))
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            frame(&mut a, lifecycle(&second, "completed")).unwrap(),
            [ended(&turn, End::Completed)]
        );
    }
}

#[test]
fn unanswered_steer_does_not_release_or_wait_forever() {
    let (mut a, turn) = running();
    submit(&mut a, &turn, "first");
    frame(&mut a, result(&turn, "completed")).unwrap();
    assert!(
        frame(&mut a, lifecycle(&turn, "completed"))
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        a.active_tick(std::time::Instant::now() + std::time::Duration::from_secs(31)),
        Err(Error::Uncertain)
    );
}

#[test]
fn stale_duplicate_and_unknown_identifiers_cannot_claim_delivery() {
    let (mut a, turn) = running();
    let first = submit(&mut a, &turn, "first");
    for (active, id) in [
        ("wrong", "wrong-turn"),
        (turn.as_str(), "first"),
        (&turn, "pending-1"),
    ] {
        assert_eq!(
            a.handle(request(active, id)).unwrap(),
            [receipt(active, id, SteerStatus::Rejected)]
        );
    }
    assert_eq!(
        frame(&mut a, lifecycle("unknown", "started")),
        Err(Error::Stale)
    );
    assert_eq!(
        frame(
            &mut a,
            json!({"type":"user","isReplay":true,"uuid":"unknown"})
        ),
        Err(Error::Stale)
    );
    assert_eq!(
        frame(&mut a, result(&first, "completed")),
        Err(Error::Stale)
    );
    let mut bad = result(&turn, "completed");
    bad["user_message_uuids"] = json!([turn, first]);
    assert_eq!(frame(&mut a, bad), Err(Error::Stale));
    frame(&mut a, lifecycle(&first, "started")).unwrap();
    assert_eq!(frame(&mut a, result(&turn, "completed")), Err(Error::Stale));
}

#[test]
fn only_an_explicit_stop_cancels_pending_input() {
    let (mut a, turn) = running();
    let first = submit(&mut a, &turn, "first");
    let out = a
        .handle(Input::Interrupt {
            session: SESSION.into(),
            turn: turn.clone(),
        })
        .unwrap();
    let [Output::Send(stop)] = out.as_slice() else {
        panic!()
    };
    assert_eq!(
        stop["request"],
        json!({"subtype":"interrupt","cancel_queued":true})
    );
    assert_eq!(
        a.handle(request(&turn, "late")).unwrap(),
        [receipt(&turn, "late", SteerStatus::Rejected)]
    );
    assert_eq!(
        frame(&mut a, lifecycle(&first, "cancelled")).unwrap(),
        [receipt(&turn, "first", SteerStatus::Rejected)]
    );
    frame(
        &mut a,
        reply(
            stop["request_id"].as_str().unwrap(),
            json!({"still_queued":[],"cancelled":[first]}),
        ),
    )
    .unwrap();
    frame(&mut a, result(&turn, "aborted_streaming")).unwrap();
    assert_eq!(
        frame(&mut a, lifecycle(&turn, "cancelled")).unwrap(),
        [ended(&turn, End::Interrupted)]
    );
}

#[test]
fn missing_safe_stop_capability_preserves_ordinary_turn() {
    let mut a = ready();
    let Output::Send(user) = a.handle(start()).unwrap().remove(0) else {
        panic!()
    };
    let turn = user["uuid"].as_str().unwrap();
    frame(&mut a, lifecycle(turn, "started")).unwrap();
    let mut init = system_init();
    init["capabilities"] = json!(["interrupt_receipt_v1", "msg_lifecycle_v1"]);
    frame(&mut a, init).unwrap();
    assert!(!a.can_steer());
    assert_eq!(
        a.handle(request(turn, "first")).unwrap(),
        [receipt(turn, "first", SteerStatus::Rejected)]
    );
    frame(&mut a, result(turn, "completed")).unwrap();
    assert_eq!(
        frame(&mut a, lifecycle(turn, "completed")).unwrap(),
        [ended(turn, End::Completed)]
    );
}

#[test]
fn unsupported_inline_content_never_fails_the_active_turn() {
    let (mut a, turn) = running();
    let attached = |mime: &str, bytes: Vec<u8>| {
        let mut input = request(&turn, "attached");
        let Input::Steer { attachments, .. } = &mut input else {
            unreachable!()
        };
        attachments.push(Attachment {
            name: "example".into(),
            mime: mime.into(),
            bytes,
        });
        input
    };
    for bad in [
        attached("text/plain", vec![255]),
        attached("image/png", vec![0; 512 * 1024 + 1]),
        attached("application/zip", vec![1]),
    ] {
        assert_eq!(
            a.handle(bad).unwrap(),
            [receipt(&turn, "attached", SteerStatus::Rejected)]
        );
    }
    let out = a.handle(attached("image/png", b"abc".to_vec())).unwrap();
    let [Output::Send(user), _] = out.as_slice() else {
        panic!()
    };
    assert_eq!(user["message"]["content"][1]["source"]["data"], "YWJj");
}

#[test]
fn late_decline_settles_without_an_extra_result() {
    let (mut a, turn) = running();
    let id = submit(&mut a, &turn, "late");
    frame(&mut a, result(&turn, "completed")).unwrap();
    assert!(
        frame(&mut a, lifecycle(&turn, "completed"))
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        frame(&mut a, lifecycle(&id, "failed")).unwrap(),
        [
            receipt(&turn, "late", SteerStatus::Rejected),
            ended(&turn, End::Completed),
        ]
    );
}

#[test]
fn usage_detail_matches_only_the_current_result_and_retains_reported_zero() {
    let (mut a, turn) = running();
    let next = submit(&mut a, &turn, "follow-up");
    let stream = |id: &str| {
        json!({"type":"stream_event","api_message_id":id,
        "event":{"type":"message_start","message":{"id":id,"model":MODEL}}})
    };
    let assistant = |id: &str| {
        json!({"type":"assistant","message":{"id":id,"model":MODEL,
        "content":[{"type":"text","text":"ok"}]}})
    };
    let batch = |a: &mut Adapter, id: &str| {
        let mut done = result(id, "completed");
        done["model_usage_since_last_result"] = json!({(MODEL):{
            "inputTokens":20,"outputTokens":3,"cacheReadInputTokens":0,
            "cacheCreationInputTokens":0,"costUSD":0}});
        let out = frame(a, done).unwrap();
        let [Output::Event(Event::Usage { detail, .. })] = out.as_slice() else {
            panic!()
        };
        assert_eq!(detail.reported_usd_nanos, Some(0));
        assert!(!format!("{detail:?}").contains("msg_"));
        detail.message_ids.clone()
    };

    frame(&mut a, stream("msg_first")).unwrap();
    frame(&mut a, assistant("msg_first")).unwrap();
    frame(&mut a, assistant("msg_first")).unwrap();
    frame(&mut a, stream("msg_stream")).unwrap();
    let mut replay = assistant("msg_old");
    replay["isReplay"] = json!(true);
    frame(&mut a, replay).unwrap();
    assert_eq!(batch(&mut a, &turn), ["msg_first", "msg_stream"]);

    frame(&mut a, lifecycle(&turn, "completed")).unwrap();
    frame(&mut a, json!({"type":"user","isReplay":true,"uuid":next})).unwrap();
    frame(&mut a, lifecycle(&next, "started")).unwrap();
    let mut init = system_init();
    init["user_message_uuids"] = json!([next]);
    frame(&mut a, init).unwrap();
    frame(&mut a, assistant("msg_second")).unwrap();
    assert_eq!(batch(&mut a, &next), ["msg_second"]);
    assert_eq!(
        frame(&mut a, lifecycle(&next, "completed")).unwrap(),
        [ended(&turn, End::Completed)]
    );
}

#[test]
fn peer_steer_does_not_claim_a_human_origin() {
    let (mut adapter, turn) = running();
    let output = adapter.handle(request(&turn, "peer-in-note")).unwrap();
    let [Output::Send(frame), submitted] = output.as_slice() else {
        panic!()
    };
    assert!(frame.get("origin").is_none());
    assert_eq!(
        *submitted,
        receipt(&turn, "peer-in-note", SteerStatus::Submitted)
    );
}
