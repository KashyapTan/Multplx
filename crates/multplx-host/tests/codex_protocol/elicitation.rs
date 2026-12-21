//! Controlled Codex app-server v2 requests, using synthetic profile data.
use super::*;

fn tool_turn() -> Peer {
    let mut c = existing();
    c.account = Some(binding(c.clone()));
    c.probe = false;
    let mut p = account(c);
    p.result(session()).unwrap();
    p.until("thread/start");
    p.result(defaults("thread/start", true)).unwrap();
    assert_eq!(p.method(), "account/read");
    p.result(auth()).unwrap();
    p.result(session()).unwrap();
    p.apply(start()).unwrap();
    let turn = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":turn})).unwrap();
    p.notify("turn/started", json!({"threadId":"thread","turn":turn}))
        .unwrap();
    tool(&mut p, "first", true);
    p
}

fn tool(p: &mut Peer, id: &str, active: bool) {
    p.notify(
        if active {
            "item/started"
        } else {
            "item/completed"
        },
        json!({
            "threadId":"thread","turnId":"t","item":{"id":id,"type":"mcpToolCall",
            "server":"fixture","tool":"search","status":if active {"inProgress"} else {"completed"}}
        }),
    )
    .unwrap();
}

fn prompt(p: &Peer, text: &str) -> String {
    let Some(Event::Permission { id, summary }) = p.events.last() else {
        panic!("missing permission")
    };
    assert!(summary.contains(text));
    assert!(!summary.contains("DO_NOT_ECHO"));
    id.clone()
}

fn answer(id: &str, text: &str) -> Input {
    Input::AnswerPrompt {
        id: id.into(),
        text: text.into(),
    }
}

fn form(id: Value, properties: Value) -> Input {
    request(
        id,
        "mcpServer/elicitation/request",
        json!({
            "mode":"form","serverName":"fixture","message":"Share with the selected team?",
            "_meta":{"sensitive":"DO_NOT_ECHO"},
            "requestedSchema":{"type":"object","properties":properties}
        }),
    )
}

fn question(id: Value) -> Input {
    request(
        id,
        "item/tool/requestUserInput",
        json!({"itemId":"q","isBlocking":true,"questions":[
            {"id":"a","header":"Destination","question":"Which group?","options":[
                {"label":"First","description":"Primary team"},{"label":"Second","description":"Secondary team"}]},
            {"id":"b","header":"Note","question":"What should I add?","options":null}
        ]}),
    )
}

#[test]
fn real_answers_only_once_and_never_a_binary_allow() {
    let mut p = Peer::active();
    let sent = p.sent.len();
    p.apply(question(json!("live"))).unwrap();
    let first = prompt(&p, "Primary team");
    assert!(first.starts_with("codex-input."));
    assert_eq!(p.apply(approve(&first)), Err(Error::Stale));
    p.apply(answer(&first, "Not an option")).unwrap();
    let retry = prompt(&p, "requested format");
    assert_ne!(first, retry);
    assert_eq!(p.apply(answer(&first, "First")), Err(Error::Stale));
    p.apply(answer(&retry, "Second")).unwrap();
    let last = prompt(&p, "What should I add?");
    assert_eq!(p.sent.len(), sent);
    p.apply(answer(&last, "Project notes")).unwrap();
    assert_eq!(
        p.current(),
        &json!({"id":"live","result":{"answers":{"a":{"answers":["Second"]},"b":{"answers":["Project notes"]}}}})
    );
    assert_eq!(p.apply(answer(&last, "Again")), Err(Error::Stale));
    assert_eq!(p.sent.len(), sent + 1);
}

#[test]
fn decline_resolution_interruption_and_wrong_turn_discard_answers() {
    for i in 0..3 {
        let mut p = Peer::active();
        let sent = p.sent.len();
        p.apply(question(json!(23))).unwrap();
        p.apply(answer(&prompt(&p, "Which group?"), "First"))
            .unwrap();
        let last = prompt(&p, "What should I add?");
        match i {
            0 => {
                p.apply(Input::Decide {
                    id: last.clone(),
                    allow: false,
                })
                .unwrap();
                assert_eq!(p.current(), &json!({"id":23,"result":{"answers":{}}}));
            }
            1 => {
                p.notify(
                    "serverRequest/resolved",
                    json!({"threadId":"thread","requestId":23}),
                )
                .unwrap();
                assert_eq!(p.events.last(), Some(&Event::Resolved(last.clone())));
                assert_eq!(p.sent.len(), sent);
            }
            _ => {
                p.apply(stop()).unwrap();
                assert_eq!(p.method(), "turn/interrupt");
            }
        }
        assert_eq!(p.apply(answer(&last, "No")), Err(Error::Stale));
    }
    let mut p = Peer::active();
    let Input::Frame(mut f) = question(json!(24)) else {
        unreachable!()
    };
    f["params"]["turnId"] = json!("other");
    p.apply(Input::Frame(f)).unwrap();
    assert_eq!(p.current()["error"]["code"], -32600);
}

#[test]
fn type_checked_mcp_form_preserves_rpc_and_ignores_defaults() {
    let mut p = tool_turn();
    let sent = p.sent.len();
    p.apply(form(
        json!("7"),
        json!({
            "count":{"type":"integer"},"send":{"type":"boolean","default":true},
            "team":{"type":"string","enum":["a","b"],"default":"DO_NOT_ECHO"}
        }),
    ))
    .unwrap();
    let count = prompt(&p, "count");
    p.apply(answer(&count, "2.5")).unwrap();
    p.apply(answer(&prompt(&p, "whole number"), "3")).unwrap();
    p.apply(answer(&prompt(&p, "true or false"), "false"))
        .unwrap();
    let team = prompt(&p, "team");
    assert_eq!(p.sent.len(), sent);
    p.apply(answer(&team, "b")).unwrap();
    assert_eq!(
        p.current(),
        &json!({"id":"7","result":{"action":"accept","content":{"count":3,"send":false,"team":"b"}}})
    );
}

#[test]
fn empty_form_requires_explicit_approval_and_an_active_server() {
    let mut p = tool_turn();
    for (i, allow) in [(1, false), (2, true)] {
        let sent = p.sent.len();
        p.apply(form(json!(i), json!({}))).unwrap();
        let id = prompt(&p, "MCP request from fixture");
        assert_eq!(p.sent.len(), sent);
        assert_eq!(p.apply(answer(&id, "yes")), Err(Error::Stale));
        p.apply(Input::Decide {
            id: id.clone(),
            allow,
        })
        .unwrap();
        let result = if allow {
            json!({"action":"accept","content":{}})
        } else {
            json!({"action":"decline"})
        };
        assert_eq!(p.current(), &json!({"id":i,"result":result}));
        assert_eq!(p.apply(approve(&id)), Err(Error::Stale));
    }
    p.apply(form(json!(3), json!({}))).unwrap();
    let id = prompt(&p, "fixture");
    tool(&mut p, "first", false);
    p.apply(approve(&id)).unwrap();
    assert_eq!(p.current()["result"]["action"], "decline");
    p.apply(form(json!(4), json!({}))).unwrap();
    assert_eq!(p.current()["id"], 4);
    assert_eq!(p.current()["result"]["action"], "decline");
}

#[test]
fn secret_unsupported_or_unbound_prompts_never_reach_history() {
    let mut p = tool_turn();
    for (i,extra) in [
        json!({"mode":"openai/userVerification","challenge":"DO_NOT_ECHO"}),
        json!({"mode":"url","url":"https://example.invalid/?token=DO_NOT_ECHO"}),
        json!({"mode":"form","serverName":"other"}),
        json!({"mode":"form","environmentId":"other"}),
        json!({"mode":"form","message":"Enter your API key"}),
        json!({"mode":"form","requestedSchema":{"type":"object","properties":{"password":{"type":"string"}}}})
    ].into_iter().enumerate() {
        let Input::Frame(mut f)=form(json!(i),json!({})) else {unreachable!()};
        f["params"].as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        p.apply(Input::Frame(f)).unwrap();
        assert_eq!(p.current(), &json!({"id":i,"result":{"action":"decline"}}));
    }
    let Input::Frame(mut f) = question(json!("secret")) else {
        unreachable!()
    };
    f["params"]["questions"][1]["isSecret"] = json!(true);
    p.apply(Input::Frame(f)).unwrap();
    assert_eq!(p.current()["result"], json!({"answers":{}}));
    assert!(
        !p.events
            .iter()
            .any(|e| matches!(e, Event::Permission { .. }))
    );
}

#[test]
fn managed_human_command_needs_a_fresh_choice_even_for_same_item() {
    let mut p = Peer::active();
    for (i, allow) in [(1, true), (2, false)] {
        let before = p.sent.len();
        p.apply(request(
            json!(i),
            "item/commandExecution/requestApproval",
            json!({
                "itemId":"command","kind":"humanCommand","command":"echo fixture","cwd":"/checkout",
                "availableDecisions":["accept","decline","cancel"]
            }),
        ))
        .unwrap();
        let id = prompt(&p, "echo fixture");
        assert_eq!(p.sent.len(), before);
        assert_eq!(p.apply(answer(&id, "yes")), Err(Error::Stale));
        p.apply(Input::Decide {
            id: id.clone(),
            allow,
        })
        .unwrap();
        assert_eq!(
            p.current(),
            &json!({"id":i,"result":{"decision":if allow{"accept"}else{"decline"}}})
        );
        assert_eq!(p.apply(approve(&id)), Err(Error::Stale));
    }
}

#[test]
fn mcp_bounds_titled_choices_and_replacement_are_checked_on_reply() {
    let mut p = tool_turn();
    let sent = p.sent.len();
    p.apply(form(
        json!(31),
        json!({
            "count":{"type":"integer","minimum":1,"maximum":5},
            "locations":{"type":"array","minItems":2,"items":{"anyOf":[
                    {"const":"a","title":"East"},{"const":"b","title":"West"}]}}
        }),
    ))
    .unwrap();
    p.apply(answer(&prompt(&p, "Minimum 1"), "6")).unwrap();
    p.apply(answer(&prompt(&p, "Maximum 5"), "2")).unwrap();
    p.apply(answer(&prompt(&p, "East"), "a")).unwrap();
    p.apply(answer(&prompt(&p, "West"), "a\na")).unwrap();
    assert_eq!(p.sent.len(), sent);
    p.apply(answer(&prompt(&p, "West"), "a\nb")).unwrap();
    assert_eq!(
        p.current()["result"],
        json!({"action":"accept","content":{"count":2,"locations":["a","b"]}})
    );

    p.apply(form(
        json!(32),
        json!({"note":{"type":"string","maxLength":8}}),
    ))
    .unwrap();
    let original = prompt(&p, "Maximum 8");
    tool(&mut p, "first", false);
    tool(&mut p, "replacement", true);
    p.apply(answer(&original, "note")).unwrap();
    assert_eq!(p.current(), &json!({"id":32,"result":{"action":"decline"}}));
    tool(&mut p, "concurrent", true);
    p.apply(form(json!(33), json!({}))).unwrap();
    assert_eq!(p.current(), &json!({"id":33,"result":{"action":"decline"}}));
}

#[test]
fn sensitive_commands_and_answers_are_never_echoed() {
    let mut p = Peer::active();
    for (i, (kind, command)) in [
        ("humanCommand", "example --token=DO_NOT_ECHO"),
        ("unrecognized", "echo fixture"),
        ("command", "echo \u{202e}hidden"),
    ]
    .into_iter()
    .enumerate()
    {
        p.apply(request(
            json!(i),
            "item/commandExecution/requestApproval",
            json!({
                "itemId":"command","kind":kind,"command":command,"cwd":"/checkout",
                "availableDecisions":["accept","decline"]
            }),
        ))
        .unwrap();
        assert_eq!(p.current()["result"]["decision"], "decline");
    }
    assert!(
        !p.events
            .iter()
            .any(|e| matches!(e, Event::Permission { .. }))
    );
    p.apply(question(json!(30))).unwrap();
    p.apply(answer(&prompt(&p, "Which group?"), "First"))
        .unwrap();
    let before = p.sent.len();
    p.apply(answer(&prompt(&p, "add?"), "Bearer DO_NOT_ECHO"))
        .unwrap();
    let retry = prompt(&p, "omit sensitive data");
    assert_eq!(before, p.sent.len());
    p.apply(Input::Decide {
        id: retry,
        allow: false,
    })
    .unwrap();
    assert_eq!(p.current(), &json!({"id":30,"result":{"answers":{}}}));
}
