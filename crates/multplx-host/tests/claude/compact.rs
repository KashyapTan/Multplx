//! Ordered fixtures from Claude Code 2.1.332 with a disposable transcript
//! and synthetic responses on loopback, including the empty-history failure.
use super::*;
use multplx_host::protocol::ContextWindow;

fn request() -> Input {
    Input::Compact {
        session: SESSION.into(),
    }
}

fn advertised(info: Value) -> Adapter {
    let mut a = signed(&config());
    let open = a.handle(Input::Open).unwrap();
    assert!(matches!(&open[..], [Output::Send(v)]
        if v["request"] == json!({"subtype":"initialize","sdkMcpServers":[]})));
    frame(&mut a, reply("init", info)).unwrap();
    qualify(&mut a, false);
    a
}

fn available() -> Adapter {
    let mut info = init();
    info["commands"] = json!([{"name":"compact","builtin":true}]);
    advertised(info)
}

fn started() -> (Adapter, String) {
    let mut a = available();
    let out = a.handle(request()).unwrap();
    let [Output::Send(v)] = out.as_slice() else {
        panic!()
    };
    let id = v["uuid"].as_str().unwrap().to_owned();
    assert_eq!(id.len(), 36);
    assert_ne!(id, SESSION);
    assert_eq!(
        *v,
        json!({"type":"user","session_id":SESSION,"uuid":id,
        "client_composed":false,"parent_tool_use_id":null,
        "message":{"role":"user","content":"/compact"}})
    );
    for state in ["queued", "started"] {
        assert!(frame(&mut a, lifecycle(&id, state)).unwrap().is_empty());
    }
    (a, id)
}

fn active() -> (Adapter, String) {
    let (mut a, id) = started();
    for mut v in [
        json!({"type":"system","subtype":"status","status":"compacting"}),
        json!({"type":"system","subtype":"status","status":null,"compact_result":"success"}),
        steer::system_init(),
    ] {
        if v["subtype"] == "init" {
            v["user_message_uuids"] = json!([id]);
        }
        assert!(frame(&mut a, v).unwrap().is_empty());
    }
    assert!(!a.can_steer());
    (a, id)
}

fn boundary() -> Value {
    json!({"type":"system","subtype":"compact_boundary","compact_metadata":{
        "trigger":"manual","pre_tokens":2800,"post_tokens":467}})
}

fn local(id: &str) -> Value {
    json!({"type":"result","local_command":"compact","num_turns":0,
        "stop_reason":null,"subtype":"success","is_error":false,"queued_turn_count":0,
        "usage":{"input_tokens":0,"output_tokens":0},
        "model_usage_since_last_result":{(MODEL):{"contextWindow":200000,
            "inputTokens":5000,"outputTokens":600,"cacheReadInputTokens":0,"cacheCreationInputTokens":0}},
        "user_message_uuid":id,"user_message_uuids":[id]})
}

#[test]
fn native_command_settles_only_after_same_session_boundary_result_and_completion() {
    let (mut a, id) = active();
    assert!(frame(&mut a, boundary()).unwrap().is_empty());
    for v in [
        json!({"type":"user","uuid":"summary","isSynthetic":true,"message":{"role":"user","content":"private summary"}}),
        json!({"type":"user","uuid":"stdout","isReplay":true,"message":{"role":"user","content":"local stdout"}}),
        json!({"type":"user","uuid":id,"isReplay":true,"message":{"role":"user","content":"command replay"}}),
    ] {
        assert!(frame(&mut a, v).unwrap().is_empty());
    }
    let out = frame(&mut a, local(&id)).unwrap();
    assert!(matches!(
        &out[..],
        [Output::Event(Event::Usage {
            input: 5000,
            output: 600,
            ..
        })]
    ));
    assert_eq!(
        frame(&mut a, lifecycle(&id, "completed")).unwrap(),
        [
            Output::Event(Event::ContextWindow(Some(ContextWindow {
                used_tokens: 467,
                capacity_tokens: 200000
            }))),
            Output::Event(Event::Compacted {
                session: SESSION.into()
            })
        ]
    );
    assert_eq!(
        frame(&mut a, lifecycle(&id, "completed")),
        Err(Error::Stale)
    );
}

#[test]
fn no_fallback_to_prompt_skill_or_new_session() {
    for commands in [
        Value::Null,
        json!(["compact"]),
        json!([{"name":"compact"}]),
        json!([{"name":"compact","builtin":false}]),
        json!([{"name":"compact","builtin":true,"enabled":false}]),
        json!([{"name":"compact","builtin":true,"restricted":true}]),
        json!([{"name":"compact","builtin":true,"accessible":false}]),
        json!([{"name":"compact","builtin":true},{"name":"compact"}]),
    ] {
        let mut info = init();
        info["commands"] = commands;
        assert_eq!(
            advertised(info).handle(request()).unwrap(),
            [Output::Event(Event::Blocked(Error::Unsupported))]
        );
    }
    let mut info = init();
    info["commands"] = json!([{"name":"compact","builtin":true}]);
    info["skills"] = json!([{"name":"compact"}]);
    assert_eq!(
        advertised(info).handle(request()).unwrap(),
        [Output::Event(Event::Blocked(Error::Unsupported))]
    );
    assert_eq!(
        available().handle(Input::Compact {
            session: "other".into()
        }),
        Err(Error::Stale)
    );
    let mut c = config();
    c.resume = None;
    let mut a = opened(c);
    let out = qualify(&mut a, false);
    let Some(Output::Event(Event::Ready { session, .. })) = out.last() else {
        panic!()
    };
    assert_eq!(
        a.handle(Input::Compact {
            session: session.clone()
        }),
        Err(Error::Policy)
    );
    let (mut a, _) = running();
    assert_eq!(a.handle(request()), Err(Error::Stale));
}

#[test]
fn rejects_cross_session_automatic_replayed_and_untrusted_events() {
    for v in [
        json!({"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":9}}),
        json!({"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual"}}),
        json!({"type":"system","subtype":"status","status":"compacting","permissionMode":"bypassPermissions"}),
        json!({"type":"system","subtype":"session_writes_lost"}),
        json!({"type":"system","subtype":"status","compact_result":"failure"}),
        json!({"type":"control_request","request_id":"tool","request":{"subtype":"can_use_tool"}}),
        json!({"type":"user","message":{"role":"user","content":"unexpected"}}),
        json!({"type":"assistant","message":{"content":[{"type":"text","text":"unrelated"}]}}),
        lifecycle("unrelated", "completed"),
    ] {
        let (mut a, _) = active();
        assert!(frame(&mut a, v).is_err());
    }
    let (mut a, _) = started();
    assert_eq!(frame(&mut a, steer::system_init()), Err(Error::Stale));
    let (mut a, _) = started();
    assert_eq!(frame(&mut a, boundary()), Err(Error::Uncertain));
    let (mut a, _) = active();
    let mut old = boundary();
    old["isReplay"] = json!(true);
    assert_eq!(frame(&mut a, old), Err(Error::Uncertain));
    let (mut a, _) = active();
    let mut wrong = boundary();
    wrong["session_id"] = json!("wrong");
    assert_eq!(frame(&mut a, wrong), Err(Error::Stale));
    let (mut a, id) = active();
    assert_eq!(frame(&mut a, local(&id)), Err(Error::Uncertain));
    let (mut a, id) = active();
    assert_eq!(
        frame(
            &mut a,
            json!({"type":"assistant","local_command_run":{"command":"compact","args":""},
        "local_command_outcome":{"kind":"failed"}})
        )
        .unwrap(),
        [Output::Event(Event::Blocked(Error::Compaction))]
    );
    assert_eq!(frame(&mut a, local(&id)), Err(Error::Stale));
}

#[test]
fn mismatched_and_failed_results_or_lifecycle_cannot_confirm_compaction() {
    for (field, bad) in [
        ("user_message_uuid", json!("another")),
        ("user_message_uuids", json!(["other"])),
        ("local_command", json!("custom")),
        ("num_turns", json!(1)),
        ("queued_turn_count", json!(1)),
        ("stop_reason", json!("end_turn")),
        ("terminal_reason", json!("completed")),
        ("permission_denials", json!([{}])),
        ("deferred_tool_use", json!({})),
        ("api_error_status", json!(429)),
        ("subagent_stats", json!({"spawned":1})),
        ("subtype", json!("error")),
    ] {
        let (mut a, id) = active();
        frame(&mut a, boundary()).unwrap();
        let mut value = local(&id);
        value[field] = bad;
        assert!(frame(&mut a, value).is_err());
    }
    let (mut a, id) = active();
    frame(&mut a, boundary()).unwrap();
    let mut failed = local(&id);
    failed["is_error"] = json!(true);
    assert_eq!(
        frame(&mut a, failed).unwrap(),
        [Output::Event(Event::Blocked(Error::Compaction))]
    );
    let (mut a, id) = active();
    frame(&mut a, boundary()).unwrap();
    frame(&mut a, local(&id)).unwrap();
    assert_eq!(
        frame(&mut a, lifecycle(&id, "cancelled")),
        Err(Error::Uncertain)
    );
}

#[test]
fn mismatched_context_capacity_is_unknown_even_if_the_command_completed() {
    let (mut a, id) = active();
    frame(&mut a, boundary()).unwrap();
    assert!(
        frame(&mut a, lifecycle(&id, "completed"))
            .unwrap()
            .is_empty()
    );
    let mut value = local(&id);
    value["model_usage_since_last_result"] =
        json!({"other":{"contextWindow":100000,"inputTokens":1,"outputTokens":2}});
    let out = frame(&mut a, value).unwrap();
    assert!(matches!(
        &out[..],
        [
            Output::Event(Event::Usage { .. }),
            Output::Event(Event::ContextWindow(None)),
            Output::Event(Event::Compacted { .. })
        ]
    ));
}
