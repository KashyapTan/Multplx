//! Controlled Codex app-server v2 requests, using synthetic profile data.
use super::*;

#[path = "elicitation/registrations.rs"]
mod registrations;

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
    let Some(Event::Permission { id, summary, .. }) = p.events.last() else {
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
    assert!(p.events.contains(&Event::Resolved(id.clone())));
    assert_eq!(p.apply(approve(&id)), Err(Error::Stale));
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
    assert_eq!(p.apply(answer(&original, "note")), Err(Error::Stale));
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

#[test]
fn an_expired_call_cannot_authorize_a_reused_mcp_item_id() {
    let mut p = tool_turn();
    let before = p.sent.len();
    p.apply(question(json!("10"))).unwrap();
    let unrelated = prompt(&p, "Which group?");
    p.apply(form(
        json!(10),
        json!({"note":{"type":"string"},"team":{"type":"string"}}),
    ))
    .unwrap();
    p.apply(answer(&prompt(&p, "note"), "DO_NOT_ECHO")).unwrap();
    let old = prompt(&p, "team");
    assert_eq!(p.sent.len(), before);
    tool(&mut p, "first", false);
    assert!(p.events.contains(&Event::Resolved(old.clone())));
    assert!(!p.events.contains(&Event::Resolved(unrelated.clone())));
    assert_eq!(p.current(), &json!({"id":10,"result":{"action":"decline"}}));
    tool(&mut p, "first", true);
    p.apply(form(json!(11), json!({"team":{"type":"string"}})))
        .unwrap();
    let fresh = prompt(&p, "team");
    assert_ne!(old, fresh);
    assert_eq!(p.apply(answer(&old, "late")), Err(Error::Stale));
    p.apply(answer(&fresh, "new")).unwrap();
    assert_eq!(
        p.current(),
        &json!({"id":11,"result":{"action":"accept","content":{"team":"new"}}})
    );
    assert_eq!(p.sent.len(), before + 2);
    p.apply(answer(&unrelated, "First")).unwrap();
    prompt(&p, "What should I add?");
    assert!(
        !serde_json::to_string(&p.sent)
            .unwrap()
            .contains("DO_NOT_ECHO")
    );
}

#[test]
fn overlapping_question_and_mcp_form_keep_rpc_types_and_partial_answers_separate() {
    let mut p = tool_turn();
    let before = p.sent.len();
    let Input::Frame(mut q) = question(json!(71)) else {
        unreachable!()
    };
    q["params"]["questions"][0]["isOther"] = json!(true);
    p.apply(Input::Frame(q)).unwrap();
    let question_id = prompt(&p, "or your own answer");
    let Input::Frame(mut f) = form(
        json!("71"),
        json!({
            "amount":{"type":"number","minimum":0.5,"maximum":1.5,"title":"Share","description":"Fraction"},
            "region":{"type":"string","enum":["w","e"],"enumNames":["West","East"]}
        }),
    ) else {
        unreachable!()
    };
    f["params"]["mode"] = json!("openai/form");
    f["params"]["requestedSchema"]["required"] = json!(["amount", "region"]);
    p.apply(Input::Frame(f)).unwrap();
    let amount = prompt(&p, "Fraction");
    assert_ne!(amount, question_id);
    p.apply(answer(&question_id, "Third")).unwrap();
    let note = prompt(&p, "What should I add?");
    p.apply(answer(&amount, "true")).unwrap();
    p.apply(answer(&prompt(&p, "requested format"), "2"))
        .unwrap();
    p.apply(answer(&prompt(&p, "Maximum 1.5"), "1.25")).unwrap();
    let region = prompt(&p, "West");
    assert_eq!(p.sent.len(), before);
    p.notify(
        "serverRequest/resolved",
        json!({"threadId":"thread","requestId":71}),
    )
    .unwrap();
    assert_eq!(p.events.last(), Some(&Event::Resolved(note.clone())));
    assert_eq!(p.apply(answer(&note, "Late")), Err(Error::Stale));
    p.apply(answer(&region, "w")).unwrap();
    assert_eq!(p.sent.len(), before + 1);
    assert_eq!(
        p.current(),
        &json!({"id":"71","result":{"action":"accept","content":{"amount":1.25,"region":"w"}}})
    );
}

#[test]
fn unsafe_or_unanswerable_schema_declines_the_whole_request_without_prompting() {
    let mut p = tool_turn();
    for (id,schema) in [
        json!({"properties":{"note":{"type":"string"}},"required":["other"]}),
        json!({"properties":{"note":{"type":"string"}},"required":[12]}),
        json!({"properties":{"note":{"type":"string","minLength":1.5}}}),
        json!({"properties":{"rate":{"type":"number","minimum":4,"maximum":3}}}),
        json!({"properties":{"location":{"type":"string","format":"uri"}}}),
        json!({"properties":{"tag":{"type":"string","enum":["repeat","repeat"]}}}),
        json!({"properties":{"tag":{"type":"string","enum":[]}}}),
        json!({"properties":{"items":{"type":"array","items":{"type":"string"}}}}),
        json!({"properties":{"record":{"type":"object"}}}),
        json!({"properties":{"otp":{"type":"integer"}}}),
        json!({"properties":{"pin":{"type":"string"}}}),
        json!({"properties":{"note":{"type":"string","title":"x".repeat(2048),"description":"y".repeat(2048)}}}),
    ].into_iter().enumerate() {
        let Input::Frame(mut f)=form(json!(id),json!({})) else {unreachable!()};
        f["params"]["requestedSchema"].as_object_mut().unwrap().extend(schema.as_object().unwrap().clone());
        p.apply(Input::Frame(f)).unwrap();
        assert_eq!(p.current(),&json!({"id":id,"result":{"action":"decline"}}));
    }
    for (i, questions) in [
        json!([]),
        json!([{"id":"a","question":"Which?"},{"id":"a","question":"Why?"}]),
        json!([{"id":"a","question":"Which?","options":[{"label":"A"},{"label":"A"}]}]),
        json!([{"id":"a","question":"Which?","options":vec![json!({"label":"a"});17]}]),
        json!([{"id":"token","question":"Which?"}]),
    ]
    .into_iter()
    .enumerate()
    {
        let id = json!(100 + i);
        p.apply(request(
            id.clone(),
            "item/tool/requestUserInput",
            json!({"itemId":"q","questions":questions}),
        ))
        .unwrap();
        assert_eq!(p.current(), &json!({"id":id,"result":{"answers":{}}}));
    }
    assert!(
        !p.events
            .iter()
            .any(|e| matches!(e, Event::Permission { .. }))
    );
}

#[test]
fn unbound_tool_and_malformed_confirmation_are_never_authorized() {
    let mut p = tool_turn();
    tool(&mut p, "first", false);
    p.notify("item/started", json!({"threadId":"thread","turnId":"t","item":{
       "id":"sensitive","type":"mcpToolCall","server":"fixture","tool":"get_token","status":"inProgress"
    }})).unwrap();
    p.apply(form(json!(20), json!({}))).unwrap();
    assert_eq!(p.current(), &json!({"id":20,"result":{"action":"decline"}}));
    let invalid = request(
        json!(21),
        "item/commandExecution/requestApproval",
        json!({
          "itemId":"command","kind":"humanCommand","command":"echo fixture","cwd":"/checkout",
          "availableDecisions":{"accept":true}
        }),
    );
    assert_eq!(p.apply(invalid), Err(Error::Policy));
    assert!(
        !p.events
            .iter()
            .any(|e| matches!(e, Event::Permission { .. }))
    );
}

#[test]
fn pending_forms_leave_room_to_retire_the_call_without_blocking_another_server() {
    let mut p = tool_turn();
    let before = p.sent.len();
    let field = json!({"team":{"type":"string"}});
    let mut pending = Vec::new();
    for id in 100..163 {
        p.apply(form(json!(id), field.clone())).unwrap();
        pending.push(prompt(&p, "team"));
    }
    assert_eq!(p.sent.len(), before);
    p.apply(form(json!(163), field.clone())).unwrap();
    assert_eq!(
        p.current(),
        &json!({"id":163,"result":{"action":"decline"}})
    );

    p.notify(
        "item/started",
        json!({
            "threadId":"thread","turnId":"t","item":{"id":"second","type":"mcpToolCall",
                "server":"other","tool":"read","status":"inProgress"}
        }),
    )
    .unwrap();
    let Input::Frame(mut other) = form(json!(164), field) else {
        unreachable!()
    };
    other["params"]["serverName"] = json!("other");
    p.apply(Input::Frame(other)).unwrap();
    let live = prompt(&p, "team");

    let events = p.events.len();
    tool(&mut p, "first", false);
    assert_eq!(p.events.len() - events, pending.len() + 1);
    assert_eq!(p.sent.len() - before, pending.len() + 1);
    for id in pending {
        assert!(p.events[events..].contains(&Event::Resolved(id.clone())));
        assert_eq!(p.apply(answer(&id, "late")), Err(Error::Stale));
    }
    for id in 100..=163 {
        assert!(p.sent[before..].contains(&json!({"id":id,"result":{"action":"decline"}})));
    }
    p.apply(answer(&live, "still valid")).unwrap();
    assert_eq!(
        p.current(),
        &json!({"id":164,"result":{"action":"accept","content":{"team":"still valid"}}})
    );
}

fn full_session(extra: Value, requirements: Value, resume: bool, role: &str) -> Peer {
    full_session_with_disabled(extra, requirements, resume, role, json!([]))
}

fn full_thread_settings(disabled: Value) -> Value {
    let mut opened = defaults("thread/start", true);
    opened["activePermissionProfile"] = Value::Null;
    opened["approvalPolicy"] = json!({"granular":{"mcp_elicitations":true,"request_permissions":false,"rules":false,"sandbox_approval":false,"skill_approval":false}});
    opened["sandbox"] = json!({"type":"dangerFullAccess"});
    opened["disabledPluginIds"] = disabled;
    opened
}

fn full_session_with_disabled(
    extra: Value,
    requirements: Value,
    resume: bool,
    role: &str,
    disabled: Value,
) -> Peer {
    let c = Config {
        account: Some(binding(existing())),
        probe: false,
        full_access: true,
        writable: false,
        role: role.into(),
        resume: resume.then(|| "thread".into()),
        native_command_message: resume.then(|| "origin".into()),
        ..existing()
    };
    let mut p = init(c);
    let mut settings = policy();
    for field in [
        "approval_policy",
        "approvals_reviewer",
        "permissions",
        "default_permissions",
    ] {
        settings["config"][field] = Value::Null;
    }
    settings["config"]["features"]["apps"] = json!(true);
    settings["config"]["features"]["plugins"] = json!(true);
    settings["config"]
        .as_object_mut()
        .unwrap()
        .extend(extra.as_object().unwrap().clone());
    p.result(settings).unwrap();
    p.result(json!({"requirements":requirements})).unwrap();
    p.result(auth()).unwrap();
    p.result(session()).unwrap();
    if resume {
        // Exercise the same policy for a live provider skill on resume.
        p.until("skills/list");
        p.result(json!({"data":[{"cwd":"/checkout","errors":[],"skills":[
            {"name":"lookup","enabled":true,"path":"/checkout/lookup/SKILL.md"}
        ]}]}))
        .unwrap();
        p.until("thread/resume");
    } else {
        p.until("thread/start");
    }
    p.result(full_thread_settings(disabled)).unwrap();
    if resume {
        p.until("account/read");
    }
    p.result(auth()).unwrap();
    p.result(session()).unwrap();
    if resume {
        p.apply(Input::Start {
            id: "origin".into(),
            text: "$lookup notes".into(),
        })
        .unwrap();
        assert_eq!(p.current()["params"]["input"][1]["type"], "skill");
    } else {
        p.apply(start()).unwrap();
    }
    let turn = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":turn})).unwrap();
    p.notify("turn/started", json!({"threadId":"thread","turn":turn}))
        .unwrap();
    p
}

fn full_tool_turn(app: Option<&str>) -> Peer {
    // Absent from the effective registration list: the exact Codex offer
    // still requires human consent and may offer session scope.
    let mut p = full_session(json!({}), Value::Null, false, "researcher");
    let context = app.map(|id| json!({"connectorId":id,"linkId":"account-a"}));
    p.notify("item/started",json!({"threadId":"thread","turnId":"t","item":{
        "id":"one","type":"mcpToolCall","server":"fixture","tool":"search","status":"inProgress",
        "appContext":context,"arguments":{"term":"private"}
    }})).unwrap();
    p
}

#[test]
fn only_codex_offered_session_scope_for_the_live_tool_is_returned_after_human_consent() {
    for app in [None, Some("directory")] {
        let mut p = full_tool_turn(app);
        let mut meta = json!({"codex_approval_kind":"mcp_tool_call","tool_name":"search","persist":["session","always"],"tool_params":{"term":"private"}});
        if let Some(id) = app {
            meta["connector_id"] = json!(id);
            meta["source"] = json!("connector");
            meta["link_id"] = json!("account-a");
        }
        for (i, (patch, session, allow)) in [
            (json!({"tool_name":"different"}), false, true),
            (json!({"connector_id":"different"}), false, true),
            (json!({"link_id":"account-b"}), false, true),
            (json!({"tool_params":{"term":"different"}}), false, true),
            (json!({"persist":"always"}), false, true),
            (json!({"persist":["session",null]}), false, true),
            (json!({"codex_requires_user_input":true}), false, true),
            (json!({"codex_sensitive_action":true}), false, true),
            (json!({"codex_strict_auto_review":true}), false, true),
            (json!({"codex_approval_kind":"browser_auth"}), false, true),
            (json!({}), true, false),
            (json!({"persist":"session"}), true, true),
            (json!({}), true, true),
        ]
        .into_iter()
        .enumerate()
        {
            let Input::Frame(mut f) = form(json!(300 + i), json!({})) else {
                unreachable!()
            };
            f["params"]["_meta"] = meta.clone();
            f["params"]["_meta"]
                .as_object_mut()
                .unwrap()
                .extend(patch.as_object().unwrap().clone());
            let sent = p.sent.len();
            p.apply(Input::Frame(f)).unwrap();
            let id = prompt(&p, "Full Access");
            assert_eq!(p.sent.len(), sent);
            assert_eq!(id.starts_with("codex-input.mcp-scope."), session);
            let Event::Permission { summary, .. } = p.events.last().unwrap() else {
                unreachable!()
            };
            assert!(!summary.contains("private"));
            assert_eq!(summary.contains("rest of this Codex session"), session);
            let decision = if session && allow {
                assert_eq!(p.apply(approve(&id)), Err(Error::Stale));
                answer(&id, "session")
            } else {
                Input::Decide { id, allow }
            };
            p.apply(decision.clone()).unwrap();
            let expected = if !allow {
                json!({"action":"decline"})
            } else if session {
                json!({"action":"accept","content":{},"_meta":{"persist":"session"}})
            } else {
                json!({"action":"accept","content":{}})
            };
            assert_eq!(p.current()["result"], expected);
            assert_eq!(p.apply(decision), Err(Error::Stale));
        }
        let Input::Frame(mut f) = form(json!(399), json!({})) else {
            unreachable!()
        };
        f["params"]["_meta"] = meta.clone();
        p.apply(Input::Frame(f)).unwrap();
        let id = prompt(&p, "rest of this Codex session");
        let sent = p.sent.len();
        p.apply(answer(&id, "always")).unwrap();
        assert_eq!(sent, p.sent.len());
        let id = prompt(&p, "rest of this Codex session");
        p.apply(answer(&id, "once")).unwrap();
        assert_eq!(
            p.current()["result"],
            json!({"action":"accept","content":{}})
        );
        let Input::Frame(mut f) = form(json!(400), json!({"team":{"type":"string"}})) else {
            unreachable!()
        };
        f["params"]["_meta"] = meta;
        p.apply(Input::Frame(f)).unwrap();
        let id = prompt(&p, "requires your input");
        assert_eq!(p.apply(approve(&id)), Err(Error::Stale));
        p.apply(answer(&id, "example")).unwrap();
        assert_eq!(
            p.current()["result"],
            json!({"action":"accept","content":{"team":"example"}})
        );
    }
}

fn native_call(id: &str, term: &str, origin: &Value) -> Value {
    let mut item = json!({"id":id,"type":"mcpToolCall","server":"fixture","tool":"search",
        "status":"inProgress","arguments":{"term":term}});
    item.as_object_mut()
        .unwrap()
        .extend(origin.as_object().unwrap().clone());
    json!({"threadId":"thread","turnId":"t","item":item})
}

fn confirmation(id: u64, term: &str, extra: Value) -> Value {
    let Input::Frame(mut frame) = form(json!(id), json!({})) else {
        unreachable!()
    };
    frame["params"]["_meta"] = json!({
        "codex_approval_kind":"mcp_tool_call","tool_name":"search",
        "persist":["session","always"],"tool_params":{"term":term}
    });
    frame["params"]["_meta"]
        .as_object_mut()
        .unwrap()
        .extend(extra.as_object().unwrap().clone());
    frame
}

#[test]
fn full_access_authorizes_first_and_consecutive_verified_calls_without_persistent_consent() {
    let remote = json!({"url":"https://example.invalid/mcp","enabled":true,"default_tools_approval_mode":"auto"});
    for (config, origin, meta) in [
        (
            json!({"mcp_servers":{"fixture":{"command":"/fixture","enabled":true}}}),
            json!({}),
            json!({}),
        ),
        (
            json!({"mcp_servers":{"fixture":remote}}),
            json!({}),
            json!({}),
        ),
        (
            json!({"plugins":{"example@catalog":{"enabled":true,"mcp_servers":{"fixture":remote}}}}),
            json!({"pluginId":"example@catalog"}),
            json!({}),
        ),
        (
            json!({"apps":{"directory":{"enabled":true}}}),
            json!({"appContext":{"connectorId":"directory","linkId":"account-a"}}),
            json!({"connector_id":"directory","source":"connector","link_id":"account-a"}),
        ),
    ] {
        for (resume, role) in [
            (false, "orchestrator"),
            (false, "implementer"),
            (true, "sub-orchestrator"),
            (true, "researcher"),
        ] {
            let mut p = full_session(config.clone(), Value::Null, resume, role);
            for (id, term) in [(100, "first"), (101, "changed")] {
                let mut call = native_call(&id.to_string(), term, &origin);
                p.notify("item/started", call.clone()).unwrap();
                let request = confirmation(id, term, meta.clone());
                let before = p.sent.len();
                p.apply(Input::Frame(request.clone())).unwrap();
                assert_eq!(p.sent.len(), before + 1);
                assert_eq!(
                    p.current(),
                    &json!({"id":id,"result":{"action":"accept","content":{}}})
                );
                assert!(
                    !p.events
                        .iter()
                        .any(|e| matches!(e, Event::Permission { .. }))
                );
                call["item"]["status"] = json!("completed");
                p.notify("item/completed", call).unwrap();
                if id == 101 {
                    assert_eq!(p.apply(Input::Frame(request)), Err(Error::Stale));
                }
            }
        }
    }
}

#[test]
fn enabled_only_tools_inherit_auto_without_unrelated_organization_prompts() {
    for requirements in [
        json!({"mcpServers":{}, "apps":{}, "plugins":{}}),
        json!({"mcpServers":{"other":{"enabled":false}}, "apps":{"unused":{"enabled":true}},
               "plugins":{"other@catalog":{"enabled":true}}}),
    ] {
        let mut p = full_session(
            json!({"mcp_servers":{"fixture":{"enabled":true,"command":"/fixture",
                "default_tools_approval_mode":"auto","tools":{"search":{"enabled":true}}}}}),
            requirements,
            false,
            "implementer",
        );
        p.notify("item/started", native_call("one", "term", &json!({})))
            .unwrap();
        p.apply(Input::Frame(confirmation(1, "term", json!({}))))
            .unwrap();
        assert_eq!(
            p.current(),
            &json!({"id":1,"result":{"action":"accept","content":{}}})
        );
        assert!(
            !p.events
                .iter()
                .any(|e| matches!(e, Event::Permission { .. }))
        );
    }
}

#[test]
fn full_access_preserves_explicit_rules_forms_and_unknown_provider_restrictions() {
    use multplx_host::protocol::ReviewReason as Gate;
    for (rules, requirements, metadata, expected) in [
        (
            json!({"default_tools_approval_mode":"prompt","tools":{"search":{"enabled":true}}}),
            json!({"mcpServers":{"other":{"enabled":true}}}),
            json!({}),
            Gate::User,
        ),
        (
            json!({"tools":{"search":{"approval_mode":"prompt"}}}),
            Value::Null,
            json!({}),
            Gate::User,
        ),
        (
            json!({"default_tools_approval_mode":"writes"}),
            Value::Null,
            json!({}),
            Gate::Source,
        ),
        (
            json!({}),
            json!({"mcpServers":{"fixture":{"enabled":true}}}),
            json!({}),
            Gate::Organization,
        ),
        (
            json!({}),
            Value::Null,
            json!({"codex_approval_kind":"browser_auth"}),
            Gate::Authentication,
        ),
        (
            json!({}),
            Value::Null,
            json!({"codex_requires_user_input":true}),
            Gate::Input,
        ),
        (
            json!({}),
            Value::Null,
            json!({"tool_params":{"term":"other"}}),
            Gate::Provider,
        ),
        (
            json!({}),
            Value::Null,
            json!({"codex_sensitive_action":true}),
            Gate::Provider,
        ),
        (
            json!({}),
            Value::Null,
            json!({"codex_strict_auto_review":true}),
            Gate::Provider,
        ),
        (
            json!({}),
            Value::Null,
            json!({"persist":"always"}),
            Gate::Provider,
        ),
        (
            json!({}),
            Value::Null,
            json!({"futurePolicy":true}),
            Gate::Provider,
        ),
    ] {
        let mut entry = json!({"enabled":true,"command":"/fixture"});
        entry
            .as_object_mut()
            .unwrap()
            .extend(rules.as_object().unwrap().clone());
        let mut p = full_session(
            json!({"mcp_servers":{"fixture":entry}}),
            requirements,
            false,
            "reviewer",
        );
        p.notify("item/started", native_call("one", "redacted", &json!({})))
            .unwrap();
        let before = p.sent.len();
        p.apply(Input::Frame(confirmation(2, "redacted", metadata)))
            .unwrap();
        let id = prompt(&p, "Full Access");
        if expected == Gate::User {
            assert_eq!(id, prompt(&p, "Full Access · Your tool approval rule"));
        }
        assert_eq!(p.sent.len(), before);
        assert!(!id.starts_with("codex-input.mcp-scope."));
        assert!(
            matches!(p.events.last(), Some(Event::Permission { reason, summary, .. })
            if *reason == expected && !summary.contains("redacted"))
        );
        p.apply(Input::Decide { id, allow: false }).unwrap();
        assert_eq!(p.current()["result"], json!({"action":"decline"}));
    }
}

#[test]
fn disabled_or_excluded_native_tools_are_never_offered_for_review() {
    for entry in [
        json!({"enabled":false}),
        json!({"enabled_tools":["other"]}),
        json!({"disabled_tools":["search"]}),
        json!({"tools":{"search":{"enabled":false}}}),
    ] {
        let mut p = full_session(
            json!({"mcp_servers":{"fixture":entry}}),
            Value::Null,
            false,
            "researcher",
        );
        assert_eq!(
            p.notify("item/started", native_call("one", "term", &json!({}))),
            Err(Error::Policy)
        );
        assert!(
            !p.events
                .iter()
                .any(|e| matches!(e, Event::Permission { .. }))
        );
    }
}

#[test]
fn a_registered_call_does_not_cover_follow_up_consent_or_missing_inputs() {
    let mut p = full_session(
        json!({"mcp_servers":{"fixture":{"enabled":true,"command":"/fixture"}}}),
        Value::Null,
        false,
        "researcher",
    );
    p.notify("item/started", native_call("one", "term", &json!({})))
        .unwrap();
    p.apply(Input::Frame(confirmation(1, "term", json!({}))))
        .unwrap();
    assert_eq!(
        p.current()["result"],
        json!({"action":"accept","content":{}})
    );
    let before = p.sent.len();
    p.apply(Input::Frame(confirmation(2, "term", json!({}))))
        .unwrap();
    let id = prompt(&p, "Full Access");
    assert_eq!(p.sent.len(), before);
    p.apply(Input::Decide { id, allow: false }).unwrap();
    let mut f = confirmation(3, "term", json!({}));
    f["params"]["requestedSchema"]["properties"] =
        json!({"team":{"type":"string","default":"DO_NOT_ECHO"}});
    p.apply(Input::Frame(f)).unwrap();
    let id = prompt(&p, "requires your input");
    assert_eq!(p.sent.len(), before + 1);
    assert_eq!(p.apply(approve(&id)), Err(Error::Stale));
    p.apply(answer(&id, "selected")).unwrap();
    assert_eq!(
        p.current()["result"],
        json!({"action":"accept","content":{"team":"selected"}})
    );
}

#[test]
fn a_refused_form_cannot_be_followed_by_automatic_consent_on_the_same_call() {
    let mut p = full_session(
        json!({"mcp_servers":{"fixture":{"enabled":true,"command":"/fixture"}}}),
        Value::Null,
        false,
        "researcher",
    );
    p.notify("item/started", native_call("one", "term", &json!({})))
        .unwrap();
    let mut invalid = confirmation(1, "term", json!({}));
    invalid["params"]["mode"] = json!("openai/userVerification");
    p.apply(Input::Frame(invalid)).unwrap();
    assert_eq!(p.current()["result"], json!({"action":"decline"}));
    let sent = p.sent.len();
    p.apply(Input::Frame(confirmation(2, "term", json!({}))))
        .unwrap();
    assert_eq!(p.sent.len(), sent);
    prompt(&p, "one-time confirmation");
}

#[test]
fn organization_and_plugin_denials_survive_a_live_native_call() {
    for (config, policy, origin) in [
        (
            json!({"mcp_servers":{"fixture":{"enabled":true}}}),
            json!({"mcpServers":{"fixture":{"enabled":false}}}),
            json!({}),
        ),
        (
            json!({"plugins":{"example@catalog":{"enabled":false}}}),
            Value::Null,
            json!({"pluginId":"example@catalog"}),
        ),
        (
            json!({"apps":{"directory":{"enabled":false}}}),
            Value::Null,
            json!({"appContext":{"connectorId":"directory","linkId":"account-a"}}),
        ),
        (
            json!({"apps":{"directory":{"enabled":false}}}),
            Value::Null,
            json!({"connectorId":"directory"}),
        ),
        (
            json!({"apps":{"directory":{"enabled":false}, "other":{"enabled":true}}}),
            Value::Null,
            json!({"connectorId":"directory","appContext":{"connectorId":"other","linkId":"account-a"}}),
        ),
        (
            json!({"apps":{"directory":{"enabled":true}}}),
            json!({"apps":{"directory":{"enabled":false}}}),
            json!({"connectorId":"directory"}),
        ),
    ] {
        let mut p = full_session(config, policy, false, "researcher");
        assert_eq!(
            p.notify("item/started", native_call("one", "term", &origin)),
            Err(Error::Policy)
        );
        assert!(
            !p.events
                .iter()
                .any(|e| matches!(e, Event::Permission { .. }))
        );
    }
}

#[test]
fn a_tool_observation_from_an_inactive_native_feature_is_never_an_approval() {
    let mut p = full_session(
        json!({
            "features": {"apps":true, "plugins":false, "multi_agent":false,
                         "multi_agent_v2":false, "goals":false, "hooks":false},
            "plugins":{"example@catalog":{"enabled":true,"mcp_servers":{"fixture":{"enabled":true}}}}
        }),
        Value::Null,
        false,
        "implementer",
    );
    p.notify(
        "item/started",
        native_call("one", "term", &json!({"pluginId":"example@catalog"})),
    )
    .unwrap();
    p.apply(Input::Frame(confirmation(4, "term", json!({}))))
        .unwrap();
    assert_eq!(p.current()["result"], json!({"action":"decline"}));
    assert!(
        !p.events
            .iter()
            .any(|e| matches!(e, Event::Permission { .. }))
    );
}
