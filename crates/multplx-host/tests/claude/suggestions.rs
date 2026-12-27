use super::*;

fn enabled() -> Config {
    Config {
        prompt_suggestions: true,
        native_command_message: Some("pending-1".into()),
        ..config()
    }
}

fn begin(c: Config, settings: Value) -> (Adapter, String) {
    let mut a = opened(c);
    qualify_settings(&mut a, settings);
    let Output::Send(user) = a.handle(start()).unwrap().remove(0) else {
        panic!()
    };
    let id = user["uuid"].as_str().unwrap().to_owned();
    frame(&mut a, lifecycle(&id, "queued")).unwrap();
    frame(&mut a, lifecycle(&id, "started")).unwrap();
    frame(&mut a, steer::system_init()).unwrap();
    (a, id)
}

fn hint() -> Value {
    json!({"type":"prompt_suggestion","session_id":SESSION,
        "uuid":"9780fa1c-40b5-4a7b-a066-cc987ebe48dc","suggestion":"Review the pending changes"})
}

fn completed(a: &mut Adapter, turn: &str) -> Vec<Output> {
    let out = frame(a, result(turn, "completed")).unwrap();
    assert!(matches!(
        out.as_slice(),
        [Output::Event(Event::Usage { .. })]
    ));
    frame(a, lifecycle(turn, "completed")).unwrap()
}

#[test]
fn suggestions_need_a_direct_opted_in_turn_and_respect_provider_opt_out() {
    let opted = |c| {
        signed(&c)
            .args()
            .iter()
            .any(|s| s == "--prompt-suggestions")
    };
    assert!(opted(enabled()));
    assert!(!opted(config()));
    assert!(!opted(Config {
        native_command_message: None,
        ..enabled()
    }));
    assert!(!opted(Config {
        verify_checkpoint: true,
        ..enabled()
    }));
    assert!(!opted(Config {
        probe: true,
        resume: None,
        ..enabled()
    }));
    let mut native = settings(false);
    native["effective"]["promptSuggestionEnabled"] = json!(false);
    let mut managed = settings(false);
    managed["sources"]
        .as_array_mut()
        .unwrap()
        .push(json!({"source":"policySettings","settings":{"promptSuggestionEnabled":false}}));
    let mut environment = settings(false);
    environment["effective"]["env"]["CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION"] = json!("false");
    for (cfg, settings) in [
        (config(), settings(false)),
        (enabled(), native),
        (enabled(), managed),
        (enabled(), environment),
    ] {
        let (mut a, id) = begin(cfg, settings);
        assert!(frame(&mut a, hint()).unwrap().is_empty());
        assert!(matches!(
            completed(&mut a, &id).as_slice(),
            [Output::Event(Event::Ended {
                status: End::Completed,
                ..
            })]
        ));
        assert!(!a.awaiting_suggestion());
        assert!(a.trailing_suggestion(&hint()).is_empty());
    }
}

#[test]
fn early_suggestions_require_success_and_keep_only_the_first_usable_frame() {
    for before_result in [true, false] {
        let (mut a, id) = begin(enabled(), settings(false));
        if before_result {
            assert!(frame(&mut a, hint()).unwrap().is_empty());
        }
        frame(&mut a, result(&id, "completed")).unwrap();
        assert!(frame(&mut a, hint()).unwrap().is_empty());
        let mut duplicate = hint();
        duplicate["uuid"] = json!("duplicate");
        duplicate["suggestion"] = json!("Different message");
        assert!(frame(&mut a, duplicate).unwrap().is_empty());
        let out = frame(&mut a, lifecycle(&id, "completed")).unwrap();
        assert!(matches!(out.as_slice(),[
            Output::Event(Event::PromptSuggestion{turn,text}),
            Output::Event(Event::Ended{status:End::Completed,..})
        ] if turn==&id && text=="Review the pending changes"));
        assert!(!a.awaiting_suggestion());
    }
    let (mut a, id) = begin(enabled(), settings(false));
    frame(&mut a, hint()).unwrap();
    frame(&mut a, result(&id, "failure")).unwrap();
    assert!(matches!(
        frame(&mut a, lifecycle(&id, "failed")).unwrap().as_slice(),
        [Output::Event(Event::Ended {
            status: End::Failed,
            ..
        })]
    ));
    assert!(!a.awaiting_suggestion());
}

#[test]
fn suggestions_can_arrive_once_after_a_verified_completion_without_granting_controls() {
    let (mut a, id) = begin(enabled(), settings(false));
    assert!(a.trailing_suggestion(&hint()).is_empty());
    assert!(matches!(
        completed(&mut a, &id).as_slice(),
        [Output::Event(Event::Ended {
            status: End::Completed,
            ..
        })]
    ));
    assert!(a.awaiting_suggestion());
    assert!(!a.can_steer());
    assert!(
        a.trailing_suggestion(&json!({"type":"keep_alive"}))
            .is_empty()
    );
    assert!(
        matches!(a.trailing_suggestion(&hint()).as_slice(),[Event::PromptSuggestion{turn,text}] if turn==&id && text=="Review the pending changes")
    );
    assert!(!a.awaiting_suggestion());
    assert!(a.trailing_suggestion(&hint()).is_empty());
    let (mut a, id) = begin(enabled(), settings(false));
    completed(&mut a, &id);
    assert!(
        a.trailing_suggestion(&json!({"type":"control_request"}))
            .is_empty()
    );
    assert!(!a.awaiting_suggestion());
}

#[test]
fn suggestions_drop_unrelated_frames_and_untrusted_commands_without_affecting_turn() {
    let (mut a, id) = begin(enabled(), settings(false));
    for (key, value) in [
        ("session_id", json!("wrong")),
        ("user_message_uuid", json!("wrong")),
        ("turn_id", json!("wrong")),
        ("uuid", Value::Null),
        ("uuid", json!(id)),
        ("isReplay", json!(true)),
        ("agent_id", json!("other")),
        ("parent_tool_use_id", json!("tool")),
        ("suggestion", json!("   ")),
        ("suggestion", json!(123)),
        ("suggestion", json!("!command")),
        ("suggestion", json!(" /command")),
        ("suggestion", json!("left\nright")),
        ("suggestion", json!("bidi\u{202e}test")),
        ("suggestion", json!("token=fixture")),
        ("suggestion", json!("x".repeat(1025))),
        ("suggestion", json!("文".repeat(97))),
        ("suggestion", json!("word ".repeat(13))),
    ] {
        let mut v = hint();
        v[key] = value;
        assert!(frame(&mut a, v).unwrap().is_empty());
    }
    assert!(matches!(
        completed(&mut a, &id).as_slice(),
        [Output::Event(Event::Ended { .. })]
    ));
    let mut v = hint();
    v["session_id"] = json!("other");
    assert!(a.trailing_suggestion(&v).is_empty());
    assert!(!a.awaiting_suggestion());
}

#[test]
fn cancelled_or_steered_suggestions_never_escape_the_original_turn() {
    let (mut a, id) = begin(enabled(), settings(false));
    frame(&mut a, hint()).unwrap();
    assert!(a.cancel_prompt_suggestion().is_empty());
    assert!(matches!(
        completed(&mut a, &id).as_slice(),
        [Output::Event(Event::Ended { .. })]
    ));
    assert!(!a.awaiting_suggestion());

    let (mut a, id) = begin(enabled(), settings(false));
    frame(&mut a, hint()).unwrap();
    let Output::Send(sent) = a
        .handle(Input::Steer {
            id: "more".into(),
            text: "please pause".into(),
            attachments: vec![],
            session: SESSION.into(),
            turn: id.clone(),
        })
        .unwrap()
        .remove(0)
    else {
        panic!()
    };
    let next = sent["uuid"].as_str().unwrap();
    frame(&mut a, lifecycle(next, "cancelled")).unwrap();
    assert!(matches!(
        completed(&mut a, &id).as_slice(),
        [Output::Event(Event::Ended { .. })]
    ));
    assert!(!a.awaiting_suggestion());
}
