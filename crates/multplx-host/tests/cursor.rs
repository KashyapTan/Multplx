//! Adversarial ACP frames. No external process or credentials.
use multplx_host::{attachments::Attachment, providers::*};
use serde_json::{Value, json};

fn config() -> Config {
    Config {
        provider: "cursor".into(),
        version: "2.0.1".into(),
        cwd: "/checkout".into(),
        home: "/isolated".into(),
        model: Some("selected".into()),
        ..Default::default()
    }
}
fn frame(id: impl Into<Value>, result: Value) -> Input {
    Input::Frame(json!({"jsonrpc":"2.0","id":id.into(),"result":result}))
}
fn sent(outputs: &[Output]) -> &Value {
    outputs
        .iter()
        .find_map(|o| {
            if let Output::Send(v) = o {
                Some(v)
            } else {
                None
            }
        })
        .unwrap()
}
fn initialize(c: &Config, capabilities: Value, methods: Value) -> (cursor::Adapter, Vec<Output>) {
    let mut a = cursor::new(c).unwrap();
    let first = a.handle(Input::Open).unwrap();
    assert_eq!(sent(&first)["method"], "initialize");
    let out = a
        .handle(frame(
            1,
            json!({"protocolVersion":1,"agentCapabilities":capabilities,"authMethods":methods}),
        ))
        .unwrap();
    (a, out)
}
fn auth(c: &Config, cap: Value) -> cursor::Adapter {
    let status = cap["auth"]["status"].is_object();
    let (a, out) = initialize(c, cap, json!([{"id":"cached_token"},{"id":"xai.api_key"}]));
    if status {
        assert_eq!(sent(&out)["method"], "auth/status");
        return a;
    }
    assert_eq!(
        sent(&out)["params"],
        json!({"methodId":"cached_token","_meta":{"headless":true}})
    );
    a
}
fn opened() -> Value {
    json!({"sessionId":"same","configOptions":[{"category":"model","type":"select","currentValue":"selected","options":[
        {"group":"g","options":[{"value":"selected"},{"value":"auto"}]}]}]})
}
fn ready() -> cursor::Adapter {
    let mut a = auth(&config(), json!({"promptCapabilities":{"image":true}}));
    let out = a.handle(frame(2, json!({}))).unwrap();
    assert_eq!(sent(&out)["method"], "session/new");
    let events = a.handle(frame(3, opened())).unwrap();
    assert!(
        matches!(&events[..],[Output::Event(Event::Models(ms)),Output::Event(Event::Ready{session,..})] if ms==&["selected"] && session=="same")
    );
    a
}
fn begin() -> cursor::Adapter {
    let mut a = ready();
    let out = a
        .handle(Input::Start {
            id: "turn-1".into(),
            text: "Hello".into(),
        })
        .unwrap();
    assert_eq!(sent(&out)["method"], "session/prompt");
    a
}
fn update(session: &str, edit: Value) -> Input {
    Input::Frame(
        json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":session,"update":edit}}),
    )
}
fn chunk(session: &str) -> Input {
    update(
        session,
        json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"x"}}),
    )
}
fn permission(id: Value) -> Input {
    Input::Frame(
        json!({"jsonrpc":"2.0","method":"session/request_permission","id":id,"params":{"sessionId":"same",
        "toolCall":{"toolCallId":"read","kind":"read","title":"Read manifest","locations":[{"path":"/checkout/Cargo.toml"}]},
        "options":[{"kind":"allow_always","optionId":"forever","name":"Always"},
        {"kind":"allow_once","optionId":"single","name":"Once"},{"kind":"reject_once","optionId":"no","name":"Decline"}]}}),
    )
}
fn stop(turn: &str) -> Input {
    Input::Interrupt {
        session: "same".into(),
        turn: turn.into(),
    }
}

#[test]
fn versions_and_permissions_fail_closed() {
    for v in ["2.3.0+new", "3.0.0"] {
        assert!(
            cursor::new(&Config {
                version: v.into(),
                ..config()
            })
            .is_ok()
        );
    }
    for v in ["2026.10.01-", "2.x.y", "2.1", "3.0.0/invalid"] {
        assert_eq!(
            cursor::new(&Config {
                version: v.into(),
                ..config()
            })
            .err(),
            Some(Error::Unsupported)
        );
    }
    for c in [
        Config {
            writable: true,
            ..config()
        },
        Config {
            tools: vec![json!({"name":"delegate"})],
            ..config()
        },
        Config {
            bridge: Some("/mcp".into()),
            ..config()
        },
    ] {
        assert_eq!(cursor::new(&c).err(), Some(Error::Policy));
    }
    assert_eq!(
        cursor::new(&Config {
            model: Some("auto".into()),
            ..config()
        })
        .err(),
        Some(Error::Model)
    );
    let mut a = cursor::new(&config()).unwrap();
    a.handle(Input::Open).unwrap();
    assert_eq!(a.handle(frame(1,json!({"protocolVersion":1,"agentCapabilities":{},"authMethods":[{"id":"xai.api_key"},{"id":"cached_token","type":"terminal"}]}))),Err(Error::Billing));
}

#[test]
fn probe_never_initiates_login_even_if_oauth_is_advertised() {
    let c = Config {
        probe: true,
        ..config()
    };
    let (mut a, out) = initialize(
        &c,
        json!({"auth":{"status":{}}}),
        json!([{"id":"cached_token"},{"id":"oauth"}]),
    );
    assert_eq!(sent(&out)["method"], "auth/status");
    assert_eq!(
        a.handle(frame(
            2,
            json!({"state":"unauthenticated","accounts":[{"active":true,"email":"irrelevant"}]})
        )),
        Err(Error::Auth)
    );
    assert_eq!(a.handle(Input::Login), Err(Error::Stale));
    assert_eq!(
        a.handle(frame(2, json!({"state":"authenticated"}))),
        Err(Error::Protocol)
    );
}

#[test]
fn cache_miss_or_ambiguous_auth_cannot_enable_a_session() {
    let c = Config {
        probe: true,
        ..config()
    };
    for reply in [
        Input::Frame(json!({"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"expired"}})),
        frame(2, json!({"methodId":"xai.api_key"})),
        frame(2, json!({"loginUrl":"https://example.invalid/"})),
    ] {
        let mut a = auth(&c, json!({}));
        assert_eq!(a.handle(reply), Err(Error::Auth));
        assert_eq!(a.handle(Input::Login), Err(Error::Stale));
    }
    for state in ["not_required", "unknown", "_future"] {
        let mut a = auth(&c, json!({"auth":{"status":{}}}));
        assert_eq!(a.handle(frame(2, json!({"state":state}))), Err(Error::Auth));
    }
    let mut a = auth(&config(), json!({}));
    assert_eq!(
        a.handle(frame(2, json!({"authenticated":false}))),
        Err(Error::Auth)
    );
}

#[test]
fn accepted_cache_and_display_accounts_do_not_qualify_billing_or_models() {
    let c = Config {
        probe: true,
        ..config()
    };
    let mut a = auth(&c, json!({"auth":{"status":{}}}));
    let request = a
        .handle(frame(
            2,
            json!({
                "state":"authenticated",
                "accounts":[{"label":"A","active":true},{"label":"B","active":true}]
            }),
        ))
        .unwrap();
    assert_eq!(
        request,
        vec![Output::Send(json!({"jsonrpc":"2.0","id":3,
            "method":"authenticate","params":{"methodId":"cached_token","_meta":{"headless":true}}
        }))]
    );
    assert_eq!(
        a.handle(frame(3, json!({}))).unwrap(),
        vec![Output::Event(Event::Blocked(Error::Billing))]
    );
    assert_eq!(a.handle(Input::Login), Err(Error::Stale));
    assert_eq!(
        a.handle(Input::Start {
            id: "turn".into(),
            text: "never".into()
        }),
        Err(Error::Busy)
    );
}

#[test]
fn contradictory_auth_or_wrong_profile_never_unlocks_work() {
    let mut a = auth(&config(), json!({"auth":{"status":{}}}));
    a.handle(frame(2, json!({"state":"authenticated"})))
        .unwrap();
    let denied =
        Input::Frame(json!({"jsonrpc":"2.0","id":3,"error":{"code":-32000,"message":"sensitive"}}));
    assert_eq!(
        a.handle(denied).unwrap(),
        vec![Output::Event(Event::SignedOut)]
    );
    assert_eq!(a.handle(Input::Login), Err(Error::Stale));
    assert_eq!(
        cursor::new(&Config {
            account: Some("other".into()),
            ..config()
        })
        .err(),
        Some(Error::Auth)
    );
    let mut a = auth(&config(), json!({"auth":{"status":{}}}));
    a.handle(frame(2, json!({"state":"authenticated"})))
        .unwrap();
    a.handle(frame(3, json!({}))).unwrap();
    assert_eq!(a.handle(Input::Frame(json!({"jsonrpc":"2.0","method":"auth/status_update","params":{"state":"unauthenticated"}}))),Err(Error::Auth));
}

#[test]
fn resume_only_by_bound_id_and_replay_cannot_answer_permissions() {
    let mut a = auth(&config(), json!({}));
    let first = a.handle(frame(2, json!({}))).unwrap();
    let Output::Event(Event::Account(binding)) = &first[0] else {
        panic!()
    };
    let c = Config {
        resume: Some("same".into()),
        account: Some(binding.clone()),
        ..config()
    };
    let mut disabled = auth(&c, json!({}));
    assert_eq!(disabled.handle(frame(2, json!({}))), Err(Error::Resume));
    let mut load = auth(&c, json!({"loadSession":true}));
    let req = load.handle(frame(2, json!({}))).unwrap();
    assert_eq!(sent(&req)["method"], "session/load");
    assert_eq!(sent(&req)["params"]["sessionId"], "same");
    assert!(load.handle(chunk("same")).unwrap().is_empty());
    assert_eq!(
        sent(&load.handle(permission(json!(123))).unwrap())["result"]["outcome"]["outcome"],
        "cancelled"
    );
    let mut response = opened();
    response["sessionId"] = json!("other");
    assert_eq!(load.handle(frame(3, response)), Err(Error::Resume));
}

#[test]
fn model_and_effort_are_checked_before_emitting_ready() {
    for c in [
        Config {
            model: Some("other".into()),
            ..config()
        },
        Config {
            effort: Some("high".into()),
            ..config()
        },
    ] {
        let mut a = auth(&c, json!({}));
        a.handle(frame(2, json!({}))).unwrap();
        assert_eq!(a.handle(frame(3, opened())), Err(Error::Model));
    }
    let mut changed = opened();
    changed["sessionUpdate"] = json!("config_option_update");
    changed["configOptions"][0]["currentValue"] = json!("auto");
    assert_eq!(begin().handle(update("same", changed)), Err(Error::Model));
}

#[test]
fn decisions_use_wire_id_type_and_allow_only_once() {
    for (id, allow, choice) in [(json!("1"), true, "single"), (json!(1), false, "no")] {
        let mut a = begin();
        let ask = a.handle(permission(id.clone())).unwrap();
        let Output::Event(Event::Permission {
            id: token, summary, ..
        }) = &ask[1]
        else {
            panic!()
        };
        assert!(summary.contains("/checkout/Cargo.toml"));
        let reply = Input::Decide {
            id: token.clone(),
            allow,
        };
        let events = a.handle(reply.clone()).unwrap();
        assert_eq!(sent(&events)["id"], id);
        assert_eq!(sent(&events)["result"]["outcome"]["optionId"], choice);
        assert_eq!(a.handle(reply), Err(Error::Stale));
    }
}

#[test]
fn steering_requires_exact_turn_and_settled_tools() {
    let mut a = begin();
    a.handle(chunk("same")).unwrap();
    assert_eq!(a.handle(stop("other")), Err(Error::Stale));
    let ask = a.handle(permission(json!(7))).unwrap();
    let Output::Event(Event::Permission { id, .. }) = &ask[0] else {
        panic!()
    };
    let cancel = a.handle(stop("turn-1")).unwrap();
    assert_eq!(sent(&cancel)["method"], "session/cancel");
    assert_eq!(
        sent(&cancel[1..])["result"]["outcome"]["outcome"],
        "cancelled"
    );
    assert_eq!(
        a.handle(Input::Decide {
            id: id.clone(),
            allow: true
        }),
        Err(Error::Stale)
    );
    assert_eq!(
        a.handle(Input::Start {
            id: "next".into(),
            text: "No injection".into()
        }),
        Err(Error::Busy)
    );
    assert_eq!(
        a.handle(frame("turn-1", json!({"stopReason":"cancelled"}))),
        Err(Error::Uncertain)
    );
}

#[test]
fn crossing_sessions_and_racing_completions_do_not_release_a_turn() {
    assert_eq!(begin().handle(chunk("wrong")), Err(Error::Stale));
    let mut a = begin();
    a.handle(chunk("same")).unwrap();
    a.handle(stop("turn-1")).unwrap();
    assert_eq!(
        a.handle(frame("turn-1", json!({"stopReason":"end_turn"}))),
        Err(Error::Uncertain)
    );
    let mut a = begin();
    assert_eq!(
        a.handle(frame("other", json!({"stopReason":"cancelled"}))),
        Err(Error::Stale)
    );
}

#[test]
fn generic_acp_image_support_does_not_imply_steering() {
    let mut a = begin();
    a.handle(chunk("same")).unwrap();
    assert!(!a.can_steer());
    assert!(!a.can_interrupt_and_follow_up());
    let steer = Input::Steer {
        id: "guide".into(),
        session: "same".into(),
        turn: "turn-1".into(),
        text: String::new(),
        attachments: vec![Attachment {
            name: "image.png".into(),
            mime: "image/png".into(),
            bytes: vec![42],
        }],
    };
    let rejected = vec![Output::Event(Event::Steer {
        id: "guide".into(),
        turn: "turn-1".into(),
        status: SteerStatus::Rejected,
    })];
    assert_eq!(a.handle(steer.clone()).unwrap(), rejected);
    assert_eq!(
        sent(&a.handle(stop("turn-1")).unwrap())["method"],
        "session/cancel"
    );
    assert_eq!(a.handle(steer).unwrap(), rejected);
    assert_eq!(
        a.handle(frame("turn-1", json!({"stopReason":"cancelled"})))
            .unwrap(),
        [Output::Event(Event::Ended {
            turn: "turn-1".into(),
            status: End::Interrupted,
        })]
    );
}

#[test]
fn attachment_and_reverse_rpc_capabilities_are_explicit() {
    let mut a = ready();
    let request = |mime: &str| Input::StartAttached {
        id: "turn".into(),
        text: String::new(),
        attachments: vec![Attachment {
            name: "local".into(),
            mime: mime.into(),
            bytes: vec![42],
        }],
    };
    assert_eq!(
        a.handle(request("application/pdf")),
        Err(Error::Unsupported)
    );
    assert_eq!(
        sent(&a.handle(request("image/png")).unwrap())["params"]["prompt"][0]["data"],
        "Kg=="
    );
    let denied = a
        .handle(Input::Frame(
            json!({"jsonrpc":"2.0","id":88,"method":"terminal/create","params":{}}),
        ))
        .unwrap();
    assert_eq!(sent(&denied)["error"]["code"], -32601);
    assert_eq!(
        a.handle(update(
            "same",
            json!({"sessionUpdate":"tool_call","toolCallId":"t","title":"Execute","kind":"execute"})
        )),
        Err(Error::Policy)
    );
}

#[test]
fn context_window_cannot_start_an_acp_turn_or_cross_sessions() {
    let mut adapter = begin();
    let report = json!({"sessionUpdate":"usage_update","used":7,"size":10,
                        "cost":{"amount":12.5,"currency":"USD"}});
    assert_eq!(
        begin().handle(update("other", report.clone())),
        Err(Error::Stale)
    );
    assert!(adapter.handle(update("same", report)).unwrap().is_empty());
    assert_eq!(adapter.handle(stop("turn-1")), Err(Error::Stale));
    let observed = adapter.handle(chunk("same")).unwrap();
    assert!(matches!(
        &observed[..],
        [
            Output::Event(Event::Started { .. }),
            Output::Event(Event::ContextWindow(Some(
                multplx_host::protocol::ContextWindow {
                    used_tokens: 7,
                    capacity_tokens: 10
                }
            ))),
            Output::Event(Event::Delta { .. })
        ]
    ));
    let unknown = update("same", json!({"sessionUpdate":"usage_update","used":7}));
    assert_eq!(
        adapter.handle(unknown).unwrap(),
        [Output::Event(Event::ContextWindow(None))]
    );
    let empty = update(
        "same",
        json!({"sessionUpdate":"usage_update","used":0,"size":10}),
    );
    assert_eq!(
        adapter.handle(empty).unwrap(),
        [Output::Event(Event::ContextWindow(Some(
            multplx_host::protocol::ContextWindow {
                used_tokens: 0,
                capacity_tokens: 10,
            }
        )))]
    );
}
