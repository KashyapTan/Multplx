use super::*;

fn start(enabled: bool, direct: bool, prompt: &str) -> Adapter {
    start_with_title(enabled, direct, prompt, false)
}

fn start_with_title(enabled: bool, direct: bool, prompt: &str, thread_title: bool) -> Adapter {
    let mut a = new(&Config {
        provider: "codex".into(),
        version: "0.174.0".into(),
        cwd: "/project".into(),
        home: "/provider".into(),
        model: Some("fixture".into()),
        native_command_message: direct.then(|| "message".into()),
        prompt_suggestions: enabled,
        thread_title,
        ..Default::default()
    })
    .unwrap();
    a.session = "session".into();
    a.phase = Phase::Ready;
    let out = a
        .handle(Input::Start {
            id: "message".into(),
            text: prompt.into(),
        })
        .unwrap();
    assert!(matches!(out.as_slice(), [Output::Send(v)] if v["method"]=="turn/start"));
    let turn = json!({"id":"t","status":"inProgress"});
    assert!(
        a.handle(Input::Frame(json!({"id":1,"result":{"turn":turn}})))
            .unwrap()
            .is_empty()
    );
    let out = a
        .notify("turn/started", &json!({"threadId":"session","turn":turn}))
        .unwrap();
    assert!(matches!(
        out.as_slice(),
        [Output::Event(Event::Started { .. })]
    ));
    a
}

fn receipt(a: &mut Adapter, client: &str) {
    a.notify(
        "item/completed",
        &json!({"threadId":"session","turnId":"t",
            "item":{"type":"userMessage","id":"u","clientId":client}}),
    )
    .unwrap();
}

fn delta(a: &mut Adapter) -> Vec<Output> {
    a.notify(
        "item/agentMessage/delta",
        &json!({"threadId":"session","turnId":"t",
        "itemId":"assistant","delta":"Checking the plan."}),
    )
    .unwrap()
}

fn answer(a: &mut Adapter) -> Vec<Output> {
    phased_answer(a, None, "Checking the plan.")
}

fn phased_answer(a: &mut Adapter, phase: Option<&str>, text: &str) -> Vec<Output> {
    let mut item =
        json!({"type":"agentMessage","id":format!("final-{}", a.finals.len()),"text":text});
    if let Some(phase) = phase {
        item["phase"] = json!(phase);
    }
    let mut out = a
        .notify(
            "item/completed",
            &json!({"threadId":"session","turnId":"t","item":item}),
        )
        .unwrap();
    assert_eq!(out.len(), 1);
    // Exercise the sample transport independently of the terminal event,
    // including defensive cancellation while a provider is still active.
    if a.suggestion.has_answer {
        out.extend(a.sample());
    }
    out
}

#[test]
fn sample_waits_for_successful_terminal_even_with_multiple_answers() {
    for status in ["completed", "failed", "interrupted"] {
        let mut a = start(true, true, "Question");
        receipt(&mut a, "message");
        for id in ["early", "last"] {
            let out = a
                .notify(
                    "item/completed",
                    &json!({"threadId":"session","turnId":"t","item":{
                "type":"agentMessage","id":id,"text":"An answer","phase":"final_answer"}}),
                )
                .unwrap();
            assert!(matches!(
                out.as_slice(),
                [Output::Event(Event::FinalAnswer { .. })]
            ));
        }
        let finished = a
            .notify(
                "turn/completed",
                &json!({"threadId":"session","turn":{"id":"t","status":status}}),
            )
            .unwrap();
        assert_eq!(finished.iter().filter(|o|matches!(o,Output::Send(v) if v["method"]=="thread/sample" && v["params"]["allowInProgressTurn"]==false)).count(),usize::from(status=="completed"));
    }
}

fn sampling() -> Adapter {
    let mut a = start(true, true, "Review the plan.");
    receipt(&mut a, "message");
    assert_eq!(delta(&mut a).len(), 1);
    let out = answer(&mut a);
    assert!(
        matches!(out.as_slice(), [Output::Event(Event::Final{..}), Output::Send(v)]
        if *v==json!({"id":2,"method":"thread/sample","params":{"threadId":"session","expectedTurnId":"t",
            "allowInProgressTurn":false,"disableMcp":true,"turnTrigger":"automation","effort":"low","prompt":PROMPT}}))
    );
    assert_eq!(answer(&mut a).len(), 1);
    a
}

fn reply() -> Value {
    json!({"id":2,"result":{"sourceTurnId":"t","responseId":"r","inputTokens":220,
        "cachedInputTokens":50,"outputTokens":24,"text":"Check the next step."}})
}

#[test]
fn first_turn_title_and_optional_hint_share_one_low_effort_metered_request() {
    for (hints, text, title, hint) in [
        (
            false,
            r#"{"title":"Release plan","suggestion":"Check the plan."}"#,
            true,
            false,
        ),
        (
            true,
            r#"{"title":"Release plan","suggestion":"Check the plan."}"#,
            true,
            true,
        ),
        (
            true,
            r#"{"title":"Release plan","suggestion":15}"#,
            true,
            false,
        ),
        (
            true,
            r#"{"title":false,"suggestion":"Check the plan."}"#,
            false,
            true,
        ),
        (true, r#"{"suggestion":"Check the plan."}"#, false, true),
        (true, r#"{"title":"Release plan"}"#, true, false),
        (
            true,
            r#"{"title":"Release plan","suggestion":"release plan"}"#,
            true,
            false,
        ),
        (
            true,
            r#"{"title":"bad\ntext","suggestion":"Check the plan."}"#,
            false,
            true,
        ),
        (
            true,
            r#"{"title":"Release plan","suggestion":"{\"title\":\"Plan\"}"}"#,
            true,
            false,
        ),
        (true, r#"["Release plan","Check the plan."]"#, false, false),
        (true, "Release plan", false, false),
    ] {
        let mut a = start_with_title(hints, true, "Review the release.", true);
        receipt(&mut a, "message");
        let out = answer(&mut a);
        let instruction = if hints { BOTH.as_str() } else { TITLE };
        assert!(
            matches!(out.as_slice(), [Output::Event(Event::Final{..}), Output::Send(v)]
            if *v==json!({"id":2,"method":"thread/sample","params":{"threadId":"session","expectedTurnId":"t",
                "allowInProgressTurn":false,"disableMcp":true,"turnTrigger":"automation","effort":"low","prompt":instruction}}))
        );
        let mut frame = reply();
        frame["result"]["text"] = json!(text);
        let events = a.handle(Input::Frame(frame.clone())).unwrap();
        assert!(matches!(
            events.first(),
            Some(Output::Event(Event::SampleUsage {
                input: 220,
                output: 24,
                ..
            }))
        ));
        assert_eq!(events.len(), 1 + usize::from(title) + usize::from(hint));
        assert_eq!(events.iter().any(|e| matches!(e, Output::Event(Event::ThreadTitle { turn,text }) if turn=="t" && text=="Release plan")), title);
        assert_eq!(events.iter().any(|e| matches!(e, Output::Event(Event::PromptSuggestion { turn,text }) if turn=="t" && text=="Check the plan.")), hint);
        assert!(a.handle(Input::Frame(frame)).unwrap().is_empty());
        assert_eq!(answer(&mut a).len(), 1);
    }
}

#[test]
fn a_title_needs_the_direct_receipt_and_never_retries_or_publishes_after_cancellation() {
    for direct in [false, true] {
        let mut a = start_with_title(false, direct, "Review the release.", true);
        receipt(&mut a, "other");
        assert_eq!(answer(&mut a).len(), 1);
        assert_eq!(a.next, 1);
    }
    let mut a = start_with_title(false, true, "Review the release.", true);
    receipt(&mut a, "message");
    assert_eq!(answer(&mut a).len(), 2);
    assert!(a.retire_sample().is_some());
    let mut frame = reply();
    frame["result"]["text"] = json!(r#"{"title":"Release plan"}"#);
    assert!(matches!(
        a.handle(Input::Frame(frame)).unwrap().as_slice(),
        [Output::Event(Event::SampleUsage { .. })]
    ));
    assert_eq!(answer(&mut a).len(), 1);
}

#[test]
fn only_one_authorized_warm_sample_and_no_extra_turn() {
    let mut a = sampling();
    let out = a.handle(Input::Frame(reply())).unwrap();
    assert!(matches!(out.as_slice(), [Output::Event(Event::SampleUsage{
        turn,response,model:Some(model),input:220,output:24,cached_input:Some(50)}),
        Output::Event(Event::PromptSuggestion{turn:source,text})]
        if turn=="t" && response=="r" && model=="fixture" && source=="t" && text=="Check the next step."));
    assert!(a.handle(Input::Frame(reply())).unwrap().is_empty());
    assert_eq!(answer(&mut a).len(), 1);
    assert!(a.can_steer() && a.waiting.is_empty());
}

fn host_call(a: &mut Adapter) -> Vec<Output> {
    a.config.tools.push(json!({"name":"inspect"}));
    a.handle(Input::Frame(
        json!({"id":"rpc","method":"item/tool/call","params":{
            "threadId":"session","turnId":"t","callId":"call","tool":"inspect","arguments":{}
        }}),
    ))
    .unwrap()
}

#[test]
fn short_first_answer_needs_the_direct_receipt_but_no_delta_or_prior_turn() {
    for phase in [Some("final_answer"), None] {
        let mut a = start(true, true, "Check.");
        receipt(&mut a, "message");
        let out = phased_answer(&mut a, phase, "OK");
        assert!(matches!(out.last(), Some(Output::Send(v)) if v["method"] == "thread/sample"));
        assert_eq!(phased_answer(&mut a, phase, "OK").len(), 1);
        let mut cold = start(true, true, "Check.");
        assert_eq!(phased_answer(&mut cold, phase, "OK").len(), 1);
        assert_eq!(cold.next, 1);
    }
}

#[test]
fn normal_orchestrator_progress_and_host_tools_leave_one_sample_for_the_answer() {
    let mut a = start(true, true, "Check the status.");
    receipt(&mut a, "message");
    for phase in ["commentary", "partial_answer", "unknown"] {
        assert!(matches!(
            phased_answer(&mut a, Some(phase), "Checking.").as_slice(),
            [Output::Event(Event::DisplayOnly { .. })]
        ));
    }
    assert!(matches!(
        host_call(&mut a).as_slice(),
        [Output::Event(Event::Call { .. })]
    ));
    assert!(a.sample().is_none());
    a.handle(Input::ToolResult {
        id: "call".into(),
        result: json!({"internal":"private fixture"}),
        error: false,
    })
    .unwrap();
    let out = phased_answer(&mut a, Some("final_answer"), "Done.");
    assert!(
        matches!(out.as_slice(), [Output::Event(Event::FinalAnswer { .. }), Output::Send(v)]
        if *v==json!({"id":2,"method":"thread/sample","params":{
            "threadId":"session","expectedTurnId":"t","allowInProgressTurn":false,
            "disableMcp":true,"effort":"low","turnTrigger":"automation","prompt":PROMPT}}))
    );
    assert_eq!(answer(&mut a).len(), 1);
    assert!(matches!(
        a.handle(Input::Frame(reply())).unwrap().as_slice(),
        [
            Output::Event(Event::SampleUsage { .. }),
            Output::Event(Event::PromptSuggestion { .. })
        ]
    ));
}

#[test]
fn first_title_after_tools_uses_the_normal_answer_slot() {
    let mut a = start_with_title(true, true, "Check the status.", true);
    receipt(&mut a, "message");
    assert!(matches!(
        phased_answer(&mut a, Some("commentary"), "Checking.").as_slice(),
        [Output::Event(Event::DisplayOnly { .. })]
    ));
    assert!(matches!(
        host_call(&mut a).as_slice(),
        [Output::Event(Event::Call { .. })]
    ));
    assert!(a.sample().is_none());
    a.handle(Input::ToolResult {
        id: "call".into(),
        result: json!({"internal":"private fixture"}),
        error: false,
    })
    .unwrap();
    let out = phased_answer(&mut a, Some("final_answer"), "Done.");
    assert!(
        matches!(out.as_slice(), [Output::Event(Event::FinalAnswer{..}), Output::Send(v)]
        if v["method"] == "thread/sample" && v["params"]["prompt"] == BOTH.as_str())
    );
    assert_eq!(answer(&mut a).len(), 1);
}

#[test]
fn new_host_call_still_revokes_an_in_flight_request() {
    let mut a = sampling();
    assert!(
        matches!(host_call(&mut a).as_slice(), [Output::Event(Event::Call { .. }), Output::Send(v)]
        if v["method"] == "thread/sample/cancel")
    );
    assert!(matches!(
        a.handle(Input::Frame(reply())).unwrap().as_slice(),
        [Output::Event(Event::SampleUsage { .. })]
    ));
}

#[test]
fn no_request_on_cold_automated_or_unauthorized_turns() {
    for (on, direct, source, client) in [
        (false, true, "Question", "message"),
        (true, false, "Question", "message"),
        (true, true, "Question", "another"),
        (true, true, "   ", "message"),
    ] {
        let mut a = start(on, direct, source);
        assert_eq!(answer(&mut a).len(), 1);
        receipt(&mut a, client);
        assert_eq!(answer(&mut a).len(), 1);
    }
    let mut a = start(true, true, "Question");
    receipt(&mut a, "message");
    assert!(a.cancel_prompt_suggestion().is_empty());
    assert_eq!(answer(&mut a).len(), 1);
}

#[test]
fn optional_errors_stale_ids_and_bad_envelopes_do_not_retry_or_poison_source() {
    for frame in [
        json!({"id":2,"error":{"code":-32601,"message":"unavailable"}}),
        json!({"id":2,"error":{"code":-32600,"message":"source already ended"}}),
        json!({"id":2,"error":{"code":429}}),
        json!({"id":2,"result":{"sourceTurnId":"wrong","responseId":"r","text":"wrong","inputTokens":20,"outputTokens":1}}),
        json!({"id":2,"result":false}),
        json!({"id":2,"result":reply()["result"],"error":{}}),
    ] {
        let mut a = sampling();
        assert!(a.handle(Input::Frame(frame)).unwrap().is_empty());
        assert!(a.handle(Input::Frame(reply())).unwrap().is_empty());
        assert_eq!(answer(&mut a).len(), 1);
        assert!(a.can_steer());
    }
    let mut a = sampling();
    assert!(matches!(
        a.handle(Input::Frame(json!({"id":22,"result":{}}))),
        Err(Error::Stale)
    ));
}

#[test]
fn discarded_text_is_still_metered_but_missing_counters_are_never_invented() {
    for value in [
        Value::Null,
        json!(""),
        json!("/command"),
        json!("a\nb"),
        json!("long ".repeat(220)),
        json!("No suggestion."),
        json!("The next step is unclear, so no suggestions."),
        json!("Finished; nothing to suggest!"),
        json!("Ultrathink: [User attached one or more files without additional text."),
        json!("…"),
        json!("Delegated task finished"),
    ] {
        let mut a = sampling();
        let mut frame = reply();
        frame["result"]["text"] = value;
        let out = a.handle(Input::Frame(frame)).unwrap();
        assert!(matches!(
            out.as_slice(),
            [Output::Event(Event::SampleUsage { .. })]
        ));
    }
    let mut a = sampling();
    let mut frame = reply();
    frame["result"]["inputTokens"] = Value::Null;
    assert!(matches!(
        a.handle(Input::Frame(frame)).unwrap().as_slice(),
        [Output::Event(Event::PromptSuggestion { .. })]
    ));
}

#[test]
fn cancellation_and_timeout_retire_only_the_sample() {
    for manual in [true, false] {
        let mut a = sampling();
        let out = if manual {
            a.cancel_prompt_suggestion()
        } else {
            a.active_tick(Instant::now() + Duration::from_secs(10))
                .unwrap()
        };
        assert!(
            matches!(out.as_slice(),[Output::Send(v)] if *v==json!({"id":3,"method":"thread/sample/cancel","params":{"requestId":2}}))
        );
        assert!(a.cancel_prompt_suggestion().is_empty());
        assert!(
            a.handle(Input::Frame(json!({"id":3,"result":{}})))
                .unwrap()
                .is_empty()
        );
        assert!(matches!(
            a.handle(Input::Frame(reply())).unwrap().as_slice(),
            [Output::Event(Event::SampleUsage { .. })]
        ));
        assert!(a.can_steer());
    }
}

#[test]
fn steer_and_interrupt_prevent_stale_offers() {
    for input in [
        Input::Steer {
            session: "session".into(),
            turn: "t".into(),
            id: "n".into(),
            text: "New scope".into(),
            attachments: vec![],
        },
        Input::Interrupt {
            session: "session".into(),
            turn: "t".into(),
        },
    ] {
        let mut a = sampling();
        let out = a.handle(input).unwrap();
        assert!(
            matches!(out.first(),Some(Output::Send(v)) if v["method"]=="turn/steer" || v["method"]=="turn/interrupt")
        );
        assert!(matches!(out.last(),Some(Output::Send(v)) if v["method"]=="thread/sample/cancel"));
        assert!(matches!(
            a.handle(Input::Frame(reply())).unwrap().as_slice(),
            [Output::Event(Event::SampleUsage { .. })]
        ));
    }
}

fn ended() -> Adapter {
    let mut a = sampling();
    let out = a
        .notify(
            "turn/completed",
            &json!({"threadId":"session","turn":{"id":"t","status":"completed"}}),
        )
        .unwrap();
    assert!(matches!(out.as_slice(),[Output::Send(read)] if read["method"]=="thread/read"));
    let events = a
        .session_response(Rpc::Background, &json!({"data":[],"nextCursor":null}))
        .unwrap();
    assert!(matches!(
        events.as_slice(),
        [Output::Event(Event::Ended {
            status: End::Completed,
            ..
        })]
    ));
    assert!(a.awaiting_suggestion());
    a
}

#[test]
fn verified_completion_precedes_optional_read_only_tail() {
    let mut a = ended();
    assert!(matches!(a.trailing_suggestion(&reply()).as_slice(),[
        Event::SampleUsage{turn,..},Event::PromptSuggestion{turn:hint,..}] if turn=="t" && hint=="t"));
    assert!(!a.awaiting_suggestion());
    assert!(a.trailing_suggestion(&reply()).is_empty());
}

#[test]
fn matching_startup_idle_and_usage_after_completion_do_not_lose_the_response() {
    let mut a = ended();
    let deadline = a.suggestion.deadline;
    for frame in [
        json!({"method":"warning","params":{"threadId":null,"message":"Marketplace unavailable"}}),
        json!({"method":"mcpServer/startupStatus/updated","params":{"threadId":"session","name":"fixture","status":"ready"}}),
        json!({"method":"thread/status/changed","params":{"threadId":"session","status":{"type":"idle"}}}),
        json!({"method":"thread/tokenUsage/updated","params":{"threadId":"session","turnId":"t","tokenUsage":{"total":{}}}}),
    ] {
        assert!(a.trailing_suggestion(&frame).is_empty());
        assert_eq!(a.suggestion.deadline, deadline);
    }
    assert!(matches!(
        a.trailing_suggestion(&reply()).as_slice(),
        [Event::SampleUsage { .. }, Event::PromptSuggestion { .. }]
    ));
}

#[test]
fn malformed_or_crossed_trailer_never_authorizes_output() {
    for frame in [
        json!({"method":"mcpServer/startupStatus/updated","params":{"threadId":"other"}}),
        json!({"method":"mcpServer/startupStatus/updated","params":{"threadId":"session","turnId":"other"}}),
        json!({"method":"mcpServer/startupStatus/updated","id":2,"params":{"threadId":"session"}}),
        json!({"method":"thread/status/changed","params":{"threadId":"other","status":{"type":"idle"}}}),
        json!({"method":"thread/status/changed","params":{"threadId":"session","status":{"type":"active"}}}),
        json!({"method":"thread/tokenUsage/updated","params":{"threadId":"session","turnId":"other","tokenUsage":{}}}),
        json!({"id":2,"method":"thread/status/changed","params":{"threadId":"session","status":{"type":"idle"}}}),
        json!({"method":"turn/started","params":{"threadId":"another"}}),
        json!({"id":2,"method":"item/tool/call","result":reply()["result"]}),
        json!({"id":12,"result":reply()["result"]}),
        json!({"id":2,"error":{"code":-32603}}),
    ] {
        let mut a = ended();
        assert!(a.trailing_suggestion(&frame).is_empty());
        assert!(!a.awaiting_suggestion());
        assert!(a.trailing_suggestion(&reply()).is_empty());
    }
}

#[test]
fn tools_deltas_and_whitespace_do_not_start_a_sample() {
    let mut a = start(true, true, "Question");
    receipt(&mut a, "message");
    assert_eq!(delta(&mut a).len(), 1);
    let out = a
        .notify(
            "item/completed",
            &json!({"threadId":"session","turnId":"t",
        "item":{"type":"agentMessage","id":"spacer","text":" "}}),
        )
        .unwrap();
    assert_eq!(out.len(), 1);
    a.tools.insert("id".into(), "webSearch".into());
    assert_eq!(answer(&mut a).len(), 1);
    a.tools.clear();
    assert_eq!(a.next, 1);
    assert_eq!(answer(&mut a).len(), 2);
    assert_eq!(answer(&mut a).len(), 1);
    assert_eq!(a.next, 2);
}

#[test]
fn ordinary_references_allowed_but_real_skills_and_attachments_skipped() {
    for input in [
        "/tmp/example.txt looks wrong",
        "$15 budget",
        "!important in CSS",
    ] {
        let mut a = start(true, true, input);
        receipt(&mut a, "message");
        assert_eq!(answer(&mut a).len(), 2);
    }
    for kind in ["skill", "image", "text"] {
        let mut a = start(true, true, " ");
        a.arm_suggestion(
            "message",
            &[json!({"type":"text","text":"$skill"}), json!({"type":kind})],
        );
        receipt(&mut a, "message");
        assert_eq!(answer(&mut a).len(), 1);
    }
}

#[test]
fn generated_skill_invocations_are_metered_but_never_offered_as_drafts() {
    for (text, allowed) in [
        ("  $review the patch", false),
        ("$review-extra the patch", true),
        ("$15 budget", true),
        ("Use $review here", true),
    ] {
        let mut a = sampling();
        a.skills
            .insert("review".into(), Some("/review/SKILL.md".into()));
        let mut frame = reply();
        frame["result"]["text"] = json!(text);
        let out = a.handle(Input::Frame(frame)).unwrap();
        assert!(matches!(
            out.first(),
            Some(Output::Event(Event::SampleUsage { .. }))
        ));
        assert_eq!(out.len(), if allowed { 2 } else { 1 });
        assert_eq!(
            matches!(
                out.get(1),
                Some(Output::Event(Event::PromptSuggestion { .. }))
            ),
            allowed
        );
    }
}

#[test]
fn revoked_unsent_sample_never_grants_an_accounting_or_cancellation_id() {
    let mut a = sampling();
    a.discard_unsent_sample();
    assert!(a.cancel_prompt_suggestion().is_empty());
    assert!(a.sample_reply(2, &reply()).is_none());
    assert!(!a.awaiting_suggestion());
    assert!(a.sample().is_none());
}

#[test]
fn extended_follow_up_keeps_the_complete_provider_text_and_title_limits() {
    let message = "Can you verify the tax calculation on the incomplete invoice? Run the same checks on the other two cases. Then show me the differences.";
    let mut a = sampling();
    let mut frame = reply();
    frame["result"]["text"] = json!(message);
    assert!(a.handle(Input::Frame(frame)).unwrap().iter().any(
        |o| matches!(o, Output::Event(Event::PromptSuggestion { text, .. }) if text == message)
    ));
    assert!(title_text(message).is_none());
    let exact = "Predict the human user's next message in their own words, under 20 words. Never mimic automatic notifications. If there's no clear follow-up, reply with nothing. Output only the message. Do not use tools.";
    assert_eq!(PROMPT, exact);
    assert_eq!(BOTH.matches(exact).count(), 1);
}
