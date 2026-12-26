use super::*;

fn steer(id: &str, session: &str, turn: &str) -> Input {
    Input::Steer {
        session: session.into(),
        turn: turn.into(),
        id: id.into(),
        text: "Check the regression first".into(),
        attachments: vec![Attachment {
            name: "input.txt".into(),
            mime: "text/plain".into(),
            bytes: b"example".to_vec(),
        }],
    }
}

fn status(id: &str, status: SteerStatus) -> Event {
    Event::Steer {
        id: id.into(),
        turn: "t".into(),
        status,
    }
}

#[test]
fn steer_matches_rpc_session_and_turn_without_starting_a_replacement() {
    let mut p = Peer::active();
    assert!(p.adapter.can_steer());
    for (session, turn) in [("other", "t"), ("thread", "stale")] {
        assert_eq!(p.apply(steer("1", session, turn)), Err(Error::Stale));
    }
    let sent = p.sent.len();
    p.apply(steer("1", "thread", "t")).unwrap();
    assert_eq!(p.sent.len(), sent + 1);
    assert_eq!(p.method(), "turn/steer");
    assert_eq!(
        p.current()["params"],
        json!({
            "threadId":"thread","expectedTurnId":"t","clientUserMessageId":"1",
            "input":[
                {"type":"text","text":"Check the regression first","text_elements":[]},
                {"type":"text","text":"Attachment \"input.txt\"\nexample","text_elements":[]}
            ]
        })
    );
    assert_eq!(p.events.last(), Some(&status("1", SteerStatus::Submitted)));
    let first = p.current()["id"].clone();
    p.apply(steer("1", "thread", "t")).unwrap();
    assert_eq!(p.sent.len(), sent + 1);
    p.apply(steer("2", "thread", "t")).unwrap();
    p.result(json!({"turnId":"t"})).unwrap();
    assert_eq!(p.events.last(), Some(&status("2", SteerStatus::Accepted)));
    let count = p.events.len();
    p.result(json!({"turnId":"t"})).unwrap();
    assert_eq!(p.events.len(), count);
    p.apply(Input::Frame(
        json!({"id":first,"result":{"turnId":"other"}}),
    ))
    .unwrap();
    assert_eq!(
        p.events.last(),
        Some(&status("1", SteerStatus::Unconfirmed))
    );
    assert_eq!(p.apply(start()), Err(Error::Busy));
    p.apply(stop()).unwrap();
    assert_eq!(p.method(), "turn/interrupt");
    assert!(!p.adapter.can_steer());
    let before = p.sent.len();
    p.apply(steer("3", "thread", "t")).unwrap();
    assert_eq!(p.events.last(), Some(&status("3", SteerStatus::Rejected)));
    assert_eq!(p.sent.len(), before);
}

#[test]
fn rejected_and_racing_guidance_do_not_poison_verified_completion() {
    let mut p = Peer::active();
    p.apply(steer("1", "thread", "t")).unwrap();
    p.apply(Input::Frame(
        json!({"id":p.current()["id"],"error":{"code":-32600,"message":"no active turn to steer"}}),
    ))
    .unwrap();
    assert_eq!(p.events.last(), Some(&status("1", SteerStatus::Rejected)));
    p.apply(steer("2", "thread", "t")).unwrap();
    let in_flight = p.current()["id"].clone();
    p.notify(
        "turn/completed",
        json!({"threadId":"thread","turn":{"id":"t","status":"completed"}}),
    )
    .unwrap();
    assert!(!p.adapter.can_steer());
    p.apply(steer("3", "thread", "t")).unwrap();
    assert_eq!(p.events.last(), Some(&status("3", SteerStatus::Rejected)));
    p.apply(Input::Frame(
        json!({"id":in_flight,"result":{"turnId":"t"}}),
    ))
    .unwrap();
    assert_eq!(p.events.last(), Some(&status("2", SteerStatus::Accepted)));
    p.until("thread/backgroundTerminals/list");
    p.result(empty()).unwrap();
    assert_eq!(
        p.events.last(),
        Some(&Event::Ended {
            turn: "t".into(),
            status: End::Completed
        })
    );
    assert!(!p.sent.iter().any(|v| v["method"] == "turn/interrupt"));
    assert_eq!(
        p.sent
            .iter()
            .filter(|v| v["method"] == "turn/steer")
            .count(),
        2
    );
}
