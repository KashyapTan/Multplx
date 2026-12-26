//! Old state can still contain retired Mac routes. The owner must never
//! turn them into a different handoff or consume a failed approval.
use super::*;

fn removed() -> [(&'static str, Value); 5] {
    [
        ("open_tool", json!({"tool":"terminal"})),
        ("open_tool", json!({"tool":"browser"})),
        ("open_settings", json!({"section":"terminal"})),
        ("open_settings", json!({"section":"browser"})),
        ("review_history", json!({})),
    ]
}

#[test]
fn only_current_destinations_can_be_offered_and_invoked() {
    let (_tmp, mut host, main) = fixture();
    let view = agent(
        &mut host,
        &main,
        "discover-current",
        json!({"action":"discover"}),
    );
    assert_eq!(view["parameters"]["tool"], json!(["github"]));
    let sections = view["parameters"]["section"].as_array().unwrap();
    assert!(sections.iter().any(|name| name == "github"));
    assert!(
        !sections
            .iter()
            .any(|name| name == "browser" || name == "terminal")
    );
    assert!(
        !view["operations"]
            .as_array()
            .unwrap()
            .iter()
            .any(|op| op["operation"] == "review_history")
    );
    for (operation, arguments) in removed() {
        for action in ["preview", "validate", "invoke"] {
            denied(
                &mut host,
                &main,
                "unavailable",
                json!({"action":action,"operation":operation,"arguments":arguments}),
            );
        }
    }
    assert_eq!(read(&mut host)["pending"], json!([]));
    assert!(host.runs.is_empty());
    approve(
        &mut host,
        &main,
        "github",
        "open_tool",
        json!({"tool":"github"}),
    );
    assert_eq!(read(&mut host)["history"][0]["status"], "handoff");
}

#[test]
fn historical_proposals_can_be_read_and_declined_but_never_approved() {
    let (_tmp, mut host, main) = fixture();
    let p = agent(
        &mut host,
        &main,
        "legacy",
        json!({
            "action":"invoke","operation":"open_tool","arguments":{"tool":"github"}
        }),
    );
    let mut state = host.store.state().clone();
    let mut legacy = json!(state.application);
    let mut rows = vec![];
    for (index, (operation, arguments)) in removed().into_iter().enumerate() {
        let mut row = legacy["pending"][0].clone();
        row["id"] = json!(format!("legacy-{index}"));
        row["operation"] = json!(operation);
        row["arguments"] = arguments;
        row["summary"] = json!("Original review");
        row.as_object_mut().unwrap().remove("review");
        rows.push(row);
    }
    assert_eq!(legacy["pending"][0]["id"], p["id"]);
    legacy["pending"] = json!(rows);
    state.application = serde_json::from_value(legacy).unwrap();
    state.restore_application_reviews();
    host.store.commit(state).unwrap();

    for (index, row) in rows.iter().enumerate() {
        let view = read(&mut host);
        let pending = &view["pending"][0];
        assert_eq!(pending["id"], row["id"]);
        assert_eq!(pending["arguments"], row["arguments"]);
        assert_eq!(pending["summary"], "Original review");
        assert!(pending["validation"].as_str().unwrap().contains("Decline"));
        assert!(
            app(
                &mut host,
                &format!("cannot-{index}"),
                json!({
                    "action":"decide","id":row["id"],"allow":true
                })
            )
            .is_err()
        );
        assert_eq!(view, read(&mut host));
        app(
            &mut host,
            &format!("decline-{index}"),
            json!({
                "action":"decide","id":row["id"],"allow":false
            }),
        )
        .unwrap();
        let after = read(&mut host);
        assert_eq!(after["history"][0]["operation"], row["operation"]);
        assert_eq!(after["history"][0]["status"], "denied");
    }
    assert!(host.runs.is_empty());
    assert_eq!(read(&mut host)["pending"], json!([]));
}

#[test]
fn dormant_preferences_are_neither_offered_nor_writable_before_or_after_registration() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    let mut legacy = json!(state.application);
    let values = json!({
        "toolbar.terminal":true, "toolbar.browser":false,
        "browser.private_chat_links":true, "terminal.text_size":17
    });
    for (key, value) in values.as_object().unwrap() {
        legacy["values"][key] = value.clone();
        legacy["schema"][key] = json!({
            "type":if value.is_boolean() {"boolean"} else {"integer"}, "default":value
        });
    }
    legacy["history"] = json!([{
        "id":"past-edit","caller":"App","operation":"set","time_ms":1,"status":"applied",
        "patch":{"before":{"terminal.text_size":14},"after":{"terminal.text_size":17}}
    }]);
    state.application = serde_json::from_value(legacy).unwrap();
    state.restore_application_reviews();
    host.store.commit(state).unwrap();
    for round in 0..2 {
        if round == 1 {
            register(&mut host);
        }
        let view = read(&mut host);
        assert_eq!(view["history"][0]["before"]["terminal.text_size"], 14);
        assert_eq!(view["history"][0]["undoable"], false);
        assert!(
            app(
                &mut host,
                &format!("no-undo-{round}"),
                json!({
                    "action":"undo","id":"past-edit","revision":view["revision"]
                })
            )
            .is_err()
        );
        let catalog = agent(
            &mut host,
            &main,
            &format!("discover-{round}"),
            json!({"action":"discover"}),
        );
        for (key, value) in values.as_object().unwrap() {
            assert!(view["schema"].get(key).is_none());
            assert!(view["values"].get(key).is_none());
            assert!(catalog["schema"].get(key).is_none());
            assert_eq!(json!(host.store.state().application)["values"][key], *value);
            denied(
                &mut host,
                &main,
                "retired-key",
                json!({
                    "action":"set","revision":view["revision"],"values":{(key):value}
                }),
            );
        }
    }
}
