//! Exercise Cursor extensions through the same active ACP session as the
//! provider. Only the host can deliver a later human reply.
use super::*;

fn worker(session_id: &str) -> cursor::Adapter {
    running_in(
        &Config {
            role: "researcher".into(),
            tools: multplx_host::tools::schemas("researcher"),
            cursor_mcp: Some(json!({"name":"multplx"})),
            ..config()
        },
        session_id,
    )
}

fn ask(rpc: u64, tool: &str, questions: Value) -> Input {
    Input::Frame(
        json!({"jsonrpc":"2.0","id":rpc,"method":"cursor/ask_question",
        "params":{"toolCallId":tool,"questions":questions}}),
    )
}

fn prompt() -> Value {
    json!({"id":"location","prompt":"Where?","options":[]})
}

fn queued(a: &mut cursor::Adapter, request: Input, text: &str) -> String {
    let events = a.handle(request).unwrap();
    let call = match events.as_slice() {
        [Output::Event(Event::Started { .. }), call] | [call] => call,
        _ => panic!("expected exactly one question"),
    };
    let Output::Event(Event::Call { id, name, args }) = call else {
        panic!("expected a host call")
    };
    assert_eq!(name, "mx_ask");
    assert_eq!(args, &json!({"text":text}));
    id.clone()
}

fn receipt(id: &str, error: bool) -> Input {
    Input::ToolResult {
        id: id.into(),
        result: json!({"answer":"not a user response"}),
        error,
    }
}

fn cancelled(rpc: u64) -> Vec<Output> {
    vec![Output::Send(
        json!({"jsonrpc":"2.0","id":rpc,"result":{"outcome":{"outcome":"cancelled"}}}),
    )]
}

#[test]
fn matching_rpc_and_tool_ids_in_other_sessions_cannot_take_a_reply() {
    let mut first = worker("alpha");
    let mut second = worker("beta");
    let request = ask(7, "same", json!([prompt()]));
    let Input::Frame(mut foreign) = request.clone() else {
        unreachable!()
    };
    foreign["params"]["sessionId"] = json!("beta");
    assert_eq!(first.handle(Input::Frame(foreign)), Ok(cancelled(7)));
    let one = queued(&mut first, request.clone(), "Where?");
    let two = queued(&mut second, request, "Where?");
    assert_ne!(one, two);
    assert_eq!(first.handle(receipt(&two, false)), Err(Error::Stale));
    assert_eq!(second.handle(receipt(&one, false)), Err(Error::Stale));
    assert_eq!(first.handle(receipt(&one, true)), Ok(cancelled(7)));
    assert_eq!(first.handle(receipt(&one, false)), Err(Error::Stale));
    let sent = second.handle(receipt(&two, false)).unwrap();
    assert_eq!(send(&sent)["id"], 7);
    assert_eq!(send(&sent)["result"]["outcome"]["outcome"], "skipped");
}

#[test]
fn duplicate_prompt_pending_rpc_and_replayed_tool_are_rejected() {
    let mut a = worker("saved");
    assert_eq!(
        a.handle(ask(1, "x", json!([prompt(), prompt()]))),
        Err(Error::Protocol)
    );
    let mut a = worker("saved");
    queued(&mut a, ask(1, "x", json!([prompt()])), "Where?");
    assert_eq!(a.handle(ask(1, "y", json!([prompt()]))), Err(Error::Stale));

    let mut a = worker("saved");
    let id = queued(&mut a, ask(1, "x", json!([prompt()])), "Where?");
    a.handle(receipt(&id, false)).unwrap();
    assert_eq!(a.handle(ask(2, "x", json!([prompt()]))), Err(Error::Stale));
}

#[test]
fn combined_and_multiple_choice_prompts_keep_labels_in_free_text() {
    let mut a = worker("saved");
    let mut region = json!({"id":"region","prompt":"Region?","allowMultiple":false,
        "options":[{"id":"e","label":"East"},{"id":"w","label":"West"}]});
    let one = queued(
        &mut a,
        ask(1, "both", json!([region, prompt()])),
        "Region? (East / West) Where?",
    );
    region["allowMultiple"] = json!(true);
    let two = queued(
        &mut a,
        ask(2, "many", json!([region])),
        "Region? (East / West)",
    );
    // A late successful storage receipt after Stop cannot be an approval.
    a.handle(Input::Interrupt {
        session: "saved".into(),
        turn: "prompt".into(),
    })
    .unwrap();
    assert_eq!(a.handle(receipt(&two, false)), Ok(cancelled(2)));
    assert_eq!(a.handle(receipt(&one, false)), Ok(cancelled(1)));
    assert!(matches!(
        a.handle(reply("prompt", json!({"stopReason":"cancelled"})))
            .unwrap()
            .as_slice(),
        [Output::Event(Event::Ended {
            status: End::Interrupted,
            ..
        })]
    ));
}

#[test]
fn missing_capability_and_overlong_requests_never_queue_partial_questions() {
    assert_eq!(
        running(&config()).handle(ask(1, "ask", json!([prompt()]))),
        Ok(cancelled(1))
    );
    let mut a = worker("saved");
    let mut long = prompt();
    long["prompt"] = json!("x".repeat(2048));
    let options: Vec<_> = (0..13)
        .map(|n| json!({"label":format!("Option {n}")}))
        .collect();
    for invalid in [
        json!([]),
        json!([{"id":"q","prompt":"Which?","options":options}]),
        json!([long,{"id":"second","prompt":"Why?","options":[]}]),
    ] {
        assert_eq!(a.handle(ask(1, "ask", invalid)), Ok(cancelled(1)));
    }
    queued(&mut a, ask(1, "ask", json!([prompt()])), "Where?");
}

#[test]
fn pending_questions_are_bounded_and_must_settle_before_completion() {
    let mut a = worker("saved");
    queued(&mut a, ask(1, "pending", json!([prompt()])), "Where?");
    assert_eq!(
        a.handle(reply("prompt", json!({"stopReason":"end_turn"}))),
        Err(Error::Uncertain)
    );
    let mut a = worker("saved");
    for n in 0..16 {
        queued(
            &mut a,
            ask(n, &format!("ask-{n}"), json!([prompt()])),
            "Where?",
        );
    }
    assert_eq!(
        a.handle(ask(16, "overflow", json!([prompt()]))),
        Err(Error::Oversize)
    );
}

#[test]
fn plan_review_cannot_be_approved_or_routed_as_a_question() {
    let mut a = worker("saved");
    let extension = |id: u64, method: &str| {
        Input::Frame(json!({"jsonrpc":"2.0","id":id,
        "method":method,"params":{"toolCallId":"plan","prompt":"private context"}}))
    };
    let plan = a.handle(extension(1, "cursor/create_plan")).unwrap();
    assert!(matches!(plan.as_slice(), [Output::Send(_)]));
    assert_eq!(send(&plan)["id"], 1);
    assert_eq!(send(&plan)["result"]["outcome"]["outcome"], "rejected");
    let unknown = a.handle(extension(2, "cursor/unknown")).unwrap();
    assert!(matches!(unknown.as_slice(), [Output::Send(_)]));
    assert_eq!(send(&unknown)["error"]["code"], -32601);
}
