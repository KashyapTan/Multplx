use super::*;

fn active(caps: Value) -> cursor::Adapter {
    let mut a = cursor::new(&config()).unwrap();
    a.status(0, status()).unwrap();
    a.handle(Input::Open).unwrap();
    let mut hello = capabilities();
    hello["agentCapabilities"] = caps;
    a.handle(reply(1, hello)).unwrap();
    a.handle(reply(2, catalog())).unwrap();
    a.handle(reply(3, options("ask", "composer", "low")))
        .unwrap();
    a.handle(Input::Start {
        id: "prompt".into(),
        text: "work".into(),
    })
    .unwrap();
    assert!(!a.can_interrupt_and_follow_up());
    a.handle(Input::Frame(
        json!({"jsonrpc":"2.0","method":"session/update",
        "params":{"sessionId":"saved","update":{"sessionUpdate":"plan","entries":[]}}}),
    ))
    .unwrap();
    assert!(!a.can_steer());
    a
}

fn interrupt(session: &str, turn: &str) -> Input {
    Input::Interrupt {
        session: session.into(),
        turn: turn.into(),
    }
}

#[test]
fn follow_up_requires_both_identity_check_and_reopen_capability() {
    for caps in [
        json!({"loadSession":true}),
        json!({"sessionCapabilities":{"list":{}}}),
        json!({"sessionCapabilities":{"resume":{}}}),
        json!({"sessionCapabilities":{"list":{},"resume":true}}),
    ] {
        assert!(!active(caps).can_interrupt_and_follow_up());
    }
    for caps in [
        json!({"loadSession":true,"sessionCapabilities":{"list":{}}}),
        json!({"sessionCapabilities":{"list":{},"resume":{}}}),
    ] {
        let mut a = active(caps);
        assert!(a.can_interrupt_and_follow_up());
        assert_eq!(a.handle(interrupt("other", "prompt")), Err(Error::Stale));
        assert_eq!(a.handle(interrupt("saved", "old")), Err(Error::Stale));
        assert!(a.can_interrupt_and_follow_up());
        assert_eq!(
            a.handle(interrupt("saved", "prompt")).unwrap(),
            [Output::Send(
                json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"saved"}})
            )]
        );
        assert!(!a.can_interrupt_and_follow_up());
        assert_eq!(a.handle(interrupt("saved", "prompt")), Err(Error::Stale));
        assert_eq!(
            a.handle(Input::Start {
                id: "second".into(),
                text: "guide".into()
            }),
            Err(Error::Busy)
        );
        assert_eq!(
            a.handle(reply("prompt", json!({"stopReason":"cancelled"})))
                .unwrap(),
            [Output::Event(Event::Ended {
                turn: "prompt".into(),
                status: End::Interrupted
            })]
        );
        assert_eq!(
            a.handle(Input::Start {
                id: "second".into(),
                text: "guide".into()
            }),
            Err(Error::Busy)
        );
    }
}

#[test]
fn follow_up_images_require_active_resumable_session_with_image_support() {
    let mut caps = capabilities()["agentCapabilities"].clone();
    assert!(!active(caps.clone()).can_follow_up_with_images());
    caps["promptCapabilities"] = json!({"image":true});
    let mut a = active(caps.clone());
    assert!(a.can_follow_up_with_images());
    a.handle(interrupt("saved", "prompt")).unwrap();
    assert!(!a.can_follow_up_with_images());
    caps["loadSession"] = json!(false);
    assert!(!active(caps).can_follow_up_with_images());
}

#[test]
fn follow_up_requires_cancelled_on_the_exact_prompt_and_close_when_negotiated() {
    for (id, reason, expected) in [
        ("old", "cancelled", Error::Stale),
        ("prompt", "end_turn", Error::Uncertain),
        ("prompt", "refusal", Error::Uncertain),
    ] {
        let mut a = active(capabilities()["agentCapabilities"].clone());
        a.handle(interrupt("saved", "prompt")).unwrap();
        assert_eq!(
            a.handle(reply(id, json!({"stopReason":reason}))),
            Err(expected)
        );
        assert!(!a.can_interrupt_and_follow_up());
    }
    let mut a = active(json!({"loadSession":true,"sessionCapabilities":{"list":{},"close":{}}}));
    a.handle(interrupt("saved", "prompt")).unwrap();
    let closing = a
        .handle(reply("prompt", json!({"stopReason":"cancelled"})))
        .unwrap();
    assert_eq!(closing.len(), 1);
    assert_eq!(send(&closing)["method"], "session/close");
    assert_eq!(send(&closing)["params"]["sessionId"], "saved");
    assert!(!a.can_interrupt_and_follow_up());
    assert_eq!(
        a.handle(reply(send(&closing)["id"].clone(), json!({})))
            .unwrap(),
        [Output::Event(Event::Ended {
            turn: "prompt".into(),
            status: End::Interrupted
        })]
    );
}
