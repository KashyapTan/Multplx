//! Synthetic Claude stream-json frames. No provider, network or home.
use super::*;
use multplx_host::protocol::ReviewReason;
use sha2::{Digest, Sha256};

fn launch(
    role: &str,
    resume: bool,
    mut settings: Value,
    hooks: Value,
    server: Option<(Value, Option<Value>)>,
) -> (Adapter, String) {
    let mut c = Config {
        full_access: settings["applied"]["outsideFileToolReadsBlocked"] == false,
        role: role.into(),
        tools: multplx_host::tools::schemas(role),
        resume: resume.then(|| SESSION.into()),
        ..config()
    };
    let mut info = init();
    let mode = if c.full_access {
        "bypassPermissions"
    } else {
        "default"
    };
    info["current_permission_mode"] = json!(mode);
    let mut list = inventory(&c);
    let mut tools: Vec<_> = c
        .tools
        .iter()
        .map(|s| format!("mcp__multplx__{}", s["name"].as_str().unwrap()))
        .collect();
    tools.push("Read".into());
    let mut later = None;
    if let Some((server, update)) = server {
        later = update;
        let origin = json!([server["source"], server["name"]]);
        c.native_capabilities = vec![
            format!("mcp:{:x}", Sha256::digest(origin.to_string())),
            "skill:lookup".into(),
        ];
        info["skills"] = json!(["lookup"]);
        settings["effective"]["permissions"]["ask"]
            .as_array_mut()
            .unwrap()
            .push(json!("Skill"));
        settings["sources"][0]["settings"] = settings["effective"].clone();
        tools.extend(["Skill".to_owned(), "mcp__Example__find".to_owned()]);
        list["mcpServers"].as_array_mut().unwrap().push(server);
    }
    let mut a = signed(&c);
    a.handle(Input::Open).unwrap();
    frame(&mut a, reply("init", info)).unwrap();
    sdk_list(&mut a, &c);
    for (key, data) in [
        ("settings", settings),
        ("hooks", hooks),
        ("usage", usage()),
        ("inventory-0", list.clone()),
    ] {
        frame(&mut a, reply(key, data)).unwrap();
    }
    let Output::Send(user) = a.handle(start()).unwrap().remove(0) else {
        panic!()
    };
    let turn = user["uuid"].as_str().unwrap().to_owned();
    assert_eq!(user["session_id"] == SESSION, resume);
    frame(&mut a, lifecycle(&turn, "started")).unwrap();
    if let Some(update) = later {
        list["mcpServers"][1] = update;
    }
    frame(
        &mut a,
        json!({"type":"system","subtype":"init","model":MODEL,"cwd":c.cwd,
        "permissionMode":mode,"tools":tools,
        "mcp_servers":list["mcpServers"],"claude_code_version":c.version,
        "capabilities":["interrupt_receipt_v1","msg_lifecycle_v1"]}),
    )
    .unwrap();
    (a, turn)
}

fn request(a: &mut Adapter, id: &str, name: &str, args: &Value, extra: Value) -> Vec<Output> {
    frame(
        a,
        json!({"type":"assistant","message":{"id":id,"model":MODEL,
        "content":[{"type":"tool_use","name":name,"id":id,"input":args}]}}),
    )
    .unwrap();
    let mut r = json!({"subtype":"can_use_tool","tool_name":name,"tool_use_id":id,"input":args});
    r.as_object_mut()
        .unwrap()
        .extend(extra.as_object().unwrap().clone());
    frame(
        a,
        json!({"type":"control_request","request_id":id,"request":r}),
    )
    .unwrap()
}

fn call(id: &str, name: &str, args: &Value) -> Value {
    rpc(
        &format!("rpc-{id}"),
        json!({"id":id,"jsonrpc":"2.0","method":"tools/call",
        "params":{"name":name,"arguments":args,"_meta":{"claudecode/toolUseId":id}}}),
    )
}

fn authorized(out: &[Output], args: &Value) {
    assert!(
        matches!(out, [Output::Send(v)] if v["response"]["response"]==json!({"behavior":"allow","updatedInput":args})),
        "{out:?}"
    );
}

// Actual 2.1.332 wire shapes from an isolated SDK tool. The display name
// is only presentation. The source and launch rule are independently bound.
fn host_rule(server: &str, source: &str) -> Value {
    json!({
        "mcp_server":{"name":server,"source":source},
        "display_name":"Lookup",
        "decision_reason_type":"rule",
        "decision_reason_rule_source":"flagSettings",
        "server_policy_ask_only":false
    })
}

#[test]
fn live_flag_rule_must_not_shadow_an_identical_user_or_organization_rule() {
    for (source, rule, expected) in [
        ("", "", None),
        ("userSettings", "mcp__*", Some(ReviewReason::User)),
        (
            "projectSettings",
            "mcp__Example__find",
            Some(ReviewReason::User),
        ),
        ("policySettings", "mcp__*", Some(ReviewReason::Organization)),
    ] {
        let mut settings = full_settings();
        if !source.is_empty() {
            settings["sources"].as_array_mut().unwrap().push(json!({
                "source":source,"settings":{"permissions":{"ask":[rule]}}
            }));
        }
        let server = json!({"name":"Example","source":"plugin","status":"connected",
            "tools":[{"name":"find"}]});
        let (mut a, _) = launch(
            "implementer",
            false,
            settings,
            hooks(),
            Some((server, None)),
        );
        let args = json!({"query":"fixture"});
        let out = request(&mut a, "lookup", "mcp__Example__find", &args, {
            let mut rule = host_rule("Example", "plugin");
            rule["ask_only_false_cause"] = json!("other");
            rule
        });
        match expected {
            None => authorized(&out, &args),
            Some(reason) => assert!(
                matches!(&out[..], [Output::Event(Event::Permission {reason: actual, ..})] if *actual == reason)
            ),
        }
    }
}

#[test]
fn full_access_distinguishes_a_personal_listener_from_a_hook_approval() {
    for (source, event, extra, allow) in [
        ("userSettings", "PreToolUse", json!({}), true),
        (
            "userSettings",
            "PreToolUse",
            json!({"hook_asked":true,"hook_ask_reason":""}),
            false,
        ),
        (
            "userSettings",
            "PreToolUse",
            json!({"ask_only_false_cause":null}),
            false,
        ),
        ("userSettings", "PermissionRequest", json!({}), false),
        ("policySettings", "PreToolUse", json!({}), false),
        ("projectSettings", "PreToolUse", json!({}), false),
    ] {
        let listing = json!({"policy":{"allDisabled":false,"policyHookCount":u8::from(source=="policySettings")},
            "hooks":[{"source":source,"event":event,"matcher":"*","type":"command"},
                {"source":"userSettings","event":"PreModelSwitch"},
                {"source":"userSettings","event":"PostModelSwitch"}]});
        let (mut a, _) = launch("reviewer", false, full_settings(), listing, None);
        let mut rule = host_rule("multplx", "sdk");
        rule["ask_only_false_cause"] = json!("other");
        rule.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let args = json!({"summary":"Recorded the test result","artifact":"Test passed"});
        let out = request(
            &mut a,
            "record",
            "mcp__multplx__mx_record_evidence",
            &args,
            rule,
        );
        if allow {
            authorized(&out, &args);
        } else {
            assert!(
                matches!(&out[..], [Output::Event(Event::Permission { .. })]),
                "{out:?}"
            );
        }
    }
}

#[test]
fn only_the_complete_attested_rule_is_an_ordinary_sdk_check() {
    for patch in [
        json!({}),
        json!({"ask_only_false_cause":"other"}),
        json!({"ask_only_false_cause":"unknown"}),
        json!({"ask_only_false_cause":"other","server_policy_ask_only":true}),
        json!({"decision_reason_type":"safetyCheck"}),
        json!({"decision_reason_rule_source":"userSettings"}),
        json!({"decision_reason_rule_source":null}),
        json!({"server_policy_ask_only":true}),
        json!({"server_policy_ask_only":null}),
        json!({"requires_user_interaction":null}),
        json!({"suppress_always_allow_rule":true}),
        json!({"matched_ask_rule":{"source":"flagSettings","tool_name":"mcp__*"}}),
        json!({"matched_ask_rule":{"source":"policySettings","tool_name":"mcp__*"}}),
        json!({"decision_reason":"Check with the user"}),
        json!({"display_name":"\u{001b}untrusted"}),
        json!({"unknown":true}),
        json!({"mcp_server":null}),
    ] {
        let (mut a, _) = launch("reviewer", false, full_settings(), hooks(), None);
        let mut rule = host_rule("multplx", "sdk");
        rule.as_object_mut()
            .unwrap()
            .extend(patch.as_object().unwrap().clone());
        if patch.get("mcp_server").is_some() {
            rule.as_object_mut().unwrap().remove("mcp_server");
        }
        let args = json!({});
        let out = request(
            &mut a,
            "host-policy",
            "mcp__multplx__mx_list_capabilities",
            &args,
            rule,
        );
        if patch == json!({}) || patch == json!({"ask_only_false_cause":"other"}) {
            authorized(&out, &args);
        } else {
            assert!(
                matches!(&out[..], [Output::Event(Event::Permission { .. })]),
                "{patch}"
            );
        }
    }
}

#[test]
fn a_required_interactive_card_cannot_be_replaced_by_generic_approval() {
    for (name, server, source) in [
        ("mcp__multplx__mx_list_capabilities", "multplx", "sdk"),
        ("mcp__Example__find", "Example", "plugin"),
    ] {
        let native = json!({"name":"Example","source":"plugin","status":"connected",
            "tools":[{"name":"find"}]});
        let (mut a, _) = launch(
            "reviewer",
            true,
            full_settings(),
            hooks(),
            Some((native, None)),
        );
        let out = request(
            &mut a,
            "card",
            name,
            &json!({}),
            json!({
                "mcp_server":{"name":server,"source":source},"display_name":"Lookup",
                "server_policy_ask_only":false,
                "matched_ask_rule":{"source":"flagSettings","tool_name":"mcp__*"},
                "suppress_always_allow_rule":true,"requires_user_interaction":true
            }),
        );
        assert!(
            matches!(&out[..],[Output::Send(v), Output::Event(Event::Progress(note))] if
            v["response"]["response"]["behavior"] == "deny" &&
            v["response"]["response"]["message"] == note.as_str() &&
            note.contains("Open Claude Code"))
        );
        assert_eq!(
            a.handle(Input::Decide {
                id: "card".into(),
                allow: true
            }),
            Err(Error::Stale)
        );
        if source == "sdk" {
            assert_eq!(
                frame(&mut a, call("card", "mx_list_capabilities", &json!({}))),
                Err(Error::Policy)
            );
        }
    }
}

fn conclude(a: &mut Adapter, id: &str) {
    frame(
        a,
        json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":id}]}}),
    )
    .unwrap();
}

fn submit(a: &mut Adapter, id: &str, name: &str, args: Value, result: Value) {
    let output = request(a, id, &format!("mcp__multplx__{name}"), &args, json!({}));
    authorized(&output, &args);
    assert_eq!(
        frame(a, call(id, name, &args)).unwrap(),
        [Output::Event(Event::Call {
            id: id.into(),
            name: name.into(),
            args
        })]
    );
    a.handle(Input::ToolResult {
        id: id.into(),
        result,
        error: false,
    })
    .unwrap();
    conclude(a, id);
}

#[test]
fn new_and_resumed_workers_can_finish_a_greeting_despite_unrelated_hooks() {
    for role in [
        "researcher",
        "reviewer",
        "coordinator",
        "sub-orchestrator",
        "implementer",
    ] {
        for resume in [false, true] {
            let mut settings = full_settings();
            settings["sources"]
                .as_array_mut()
                .unwrap()
                .push(json!({"source":"policySettings","settings":{
                "permissions":{"ask":["Bash"],"deny":["Read(private)"]}}}));
            let listing = json!({"policy":{"policyHookCount":1},"hooks":[
                {"event":"PreToolUse","matcher":"Read|Write","source":"policySettings"},
                {"event":"SessionStart"},{"event":"PostToolUse"},{"event":"Notification"}]});
            let (mut a, turn) = launch(role, resume, settings, listing, None);
            submit(&mut a, "inspect", "mx_inspect", json!({}), json!({}));
            submit(
                &mut a,
                "progress",
                "mx_report_status",
                json!({"status":"progress","text":"Sending greeting"}),
                json!({}),
            );
            let record = if role == "implementer" {
                json!({"summary":"Greeting","checks":["passed: greeting"],"commit":"a".repeat(40)})
            } else {
                json!({"summary":"Greeting","artifact":"Hello!"})
            };
            submit(
                &mut a,
                "record",
                "mx_record_evidence",
                record,
                json!({"evidence_id":"current"}),
            );
            submit(
                &mut a,
                "done",
                "mx_report_status",
                json!({"status":"done","text":"Hello!","evidence_id":"current"}),
                json!({}),
            );
            frame(&mut a, result(&turn, "completed")).unwrap();
            assert!(matches!(
                frame(&mut a, lifecycle(&turn, "completed"))
                    .unwrap()
                    .as_slice(),
                [Output::Event(Event::Ended {
                    status: End::Completed,
                    ..
                })]
            ));
        }
    }
}

#[test]
fn assigned_native_servers_and_skill_use_the_same_grant_for_repeated_calls() {
    for source in ["local", "project", "plugin", "user", "managed"] {
        let server = json!({"name":"Example","source":source,"status":"connected","tools":[{"name":"find"},{"name":"find__details"}]});
        let (mut a, _) = launch(
            "reviewer",
            true,
            full_settings(),
            hooks(),
            Some((server, None)),
        );
        for (id, name, args) in [
            ("skill", "Skill", json!({"skill":"lookup"})),
            ("first", "mcp__Example__find", json!({"query":"first"})),
            ("second", "mcp__Example__find", json!({"query":"second"})),
            (
                "third",
                "mcp__Example__find__details",
                json!({"query":"third"}),
            ),
        ] {
            authorized(&request(&mut a, id, name, &args, json!({})), &args);
            conclude(&mut a, id);
        }
        let output = request(
            &mut a,
            "spoof",
            "mcp__Elsewhere__mx_inspect",
            &json!({}),
            json!({}),
        );
        assert!(
            matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
        );
    }
}

#[test]
fn independent_approval_reasons_and_denials_cannot_be_replaced_with_a_call() {
    let full = "mcp__multplx__mx_inspect";
    for (source, rule, listing, extra, reason) in [
        (
            "userSettings",
            json!({"ask":[full]}),
            hooks(),
            json!({}),
            Some(ReviewReason::User),
        ),
        (
            "policySettings",
            json!({"ask":["mcp__*"]}),
            hooks(),
            json!({}),
            Some(ReviewReason::Organization),
        ),
        (
            "policySettings",
            json!({}),
            json!({"policy":{"policyHookCount":1},"hooks":[
            {"event":"PermissionRequest","matcher":full,"source":"policySettings"}]}),
            json!({}),
            Some(ReviewReason::Organization),
        ),
        (
            "userSettings",
            json!({}),
            hooks(),
            json!({"decision_reason":"Independent check"}),
            Some(ReviewReason::Provider),
        ),
        (
            "userSettings",
            json!({}),
            hooks(),
            json!({"decision_reason":{"type":"hook","behavior":"deny"}}),
            None,
        ),
        (
            "userSettings",
            json!({"deny":[full]}),
            hooks(),
            json!({}),
            None,
        ),
        (
            "policySettings",
            json!({"deny":["mcp__multplx__*"]}),
            hooks(),
            json!({}),
            None,
        ),
    ] {
        let mut settings = full_settings();
        settings["sources"]
            .as_array_mut()
            .unwrap()
            .push(json!({"source":source,"settings":{"permissions":rule}}));
        let (mut a, _) = launch("researcher", true, settings, listing, None);
        let output = request(&mut a, "check", full, &json!({}), extra);
        if let Some(expected) = reason {
            assert!(
                matches!(&output[..], [Output::Event(Event::Permission{reason,..})] if *reason==expected)
            );
            a.handle(Input::Decide {
                id: "check".into(),
                allow: false,
            })
            .unwrap();
        } else {
            assert!(
                matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
            );
            assert_eq!(
                a.handle(Input::Decide {
                    id: "check".into(),
                    allow: true
                }),
                Err(Error::Stale)
            );
        }
        assert_eq!(
            frame(&mut a, call("check", "mx_inspect", &json!({}))),
            Err(Error::Policy)
        );
    }
}

#[test]
fn side_chat_sdk_allows_live_reads_but_no_other_application_requests() {
    for resume in [false, true] {
        let (mut a, _) = launch("side_chat", resume, full_settings(), hooks(), None);
        let live = json!({"action":"inspect","operation":"read_chat_reference","arguments":{"handle":"source"}});
        submit(
            &mut a,
            "live",
            "mx_application",
            json!({"request":live.to_string()}),
            json!({"messages":[]}),
        );
        for (i, blocked) in [
            json!({"action":"discover"}),
            json!({"action":"inspect","operation":"list_peers"}),
            json!({"action":"inspect","operation":"read_chat_reference","arguments":{"handle":"other"}}),
            json!({"action":"inspect","operation":"peer_status"}),
            json!({"action":"invoke","operation":"send_peer","arguments":{}}),
            json!({"action":"invoke","operation":"read_chat_reference","arguments":{}}),
            json!({"action":"invoke","operation":"chat_images","arguments":{"action":"list"}}),
            json!({"action":"inspect","operation":"agents"}),
            json!({"action":"set","revision":1,"values":{}}),
        ]
        .into_iter()
        .enumerate()
        {
            let id = format!("blocked-{i}");
            let output = request(
                &mut a,
                &id,
                "mcp__multplx__mx_application",
                &json!({"request":blocked.to_string()}),
                json!({}),
            );
            assert!(
                matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny"),
                "{blocked}"
            );
            frame(&mut a, json!({"type":"user","message":{"content":[
                {"type":"tool_result","tool_use_id":id,"is_error":true}
            ]}})).unwrap();
        }
    }
}

#[test]
fn sdk_rejects_foreign_targets_and_unregistered_role_operations() {
    let (mut a, _) = launch("researcher", false, full_settings(), hooks(), None);
    let output = request(
        &mut a,
        "spoof",
        "mcp__multplx__mx_report_status",
        &json!({"target":"sibling","text":"spoof","status":"done"}),
        json!({}),
    );
    assert!(
        matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
    );
    let (mut a, _) = launch("orchestrator", true, full_settings(), hooks(), None);
    assert_eq!(
        frame(
            &mut a,
            json!({"type":"assistant","message":{"id":"wrong","model":MODEL,
        "content":[{"type":"tool_use","name":"mcp__multplx__mx_record_evidence","id":"wrong","input":{}}]}})
        ),
        Err(Error::Policy)
    );
}

#[test]
fn absent_callback_cannot_skip_a_separate_mandatory_check() {
    for permissions in [json!({"ask":["mcp__multplx"]}), json!({"deny":["mcp__*"]})] {
        let mut settings = full_settings();
        settings["sources"]
            .as_array_mut()
            .unwrap()
            .push(json!({"source":"policySettings","settings":{"permissions":permissions}}));
        let (mut a, _) = launch("researcher", true, settings, hooks(), None);
        frame(&mut a,json!({"type":"assistant","message":{"id":"inspect","model":MODEL,
            "content":[{"type":"tool_use","name":"mcp__multplx__mx_inspect","id":"inspect","input":{}}]}})).unwrap();
        assert_eq!(
            frame(&mut a, call("inspect", "mx_inspect", &json!({}))),
            Err(Error::Policy)
        );
    }
}

#[test]
fn submission_can_request_owner_review_but_cannot_decide_it() {
    let (mut a, _) = launch("orchestrator", false, full_settings(), hooks(), None);
    submit(
        &mut a,
        "question",
        "mx_ask",
        json!({"text":"Select a format"}),
        json!({"status":"pending"}),
    );
    submit(
        &mut a,
        "proposal",
        "mx_application",
        json!({
            "request":json!({"action":"invoke","operation":"retire","arguments":{}}).to_string()
        }),
        json!({"status":"pending"}),
    );
    let output = request(
        &mut a,
        "decision",
        "mcp__multplx__mx_application",
        &json!({
            "request":json!({"action":"decide","id":"proposal","allow":true}).to_string()
        }),
        json!({}),
    );
    assert!(
        matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
    );
}

#[test]
fn scoped_file_denials_leave_unrelated_reads_reviewable_and_invalid_sdk_calls_blocked() {
    let mut options = settings(false);
    options["sources"].as_array_mut().unwrap().push(json!({
        "source":"userSettings","settings":{"permissions":{"deny":["Read(private)"]}}
    }));
    let (mut a, _) = launch("reviewer", false, options, hooks(), None);
    let other = request(
        &mut a,
        "other",
        "Read",
        &json!({"file_path":"public"}),
        json!({}),
    );
    assert!(matches!(
        other.as_slice(),
        [Output::Event(Event::Permission {
            reason: ReviewReason::Multplx,
            ..
        })]
    ));
    a.handle(Input::Decide {
        id: "other".into(),
        allow: true,
    })
    .unwrap();
    conclude(&mut a, "other");
    for (id, name, args, extra) in [
        ("private", "Read", json!({"file_path":"private"}), json!({})),
        (
            "explicit",
            "Read",
            json!({"file_path":"elsewhere"}),
            json!({"decision_reason":{"behavior":"deny"}}),
        ),
        (
            "forged",
            "mcp__multplx__mx_application",
            json!({"request":json!({"action":"decide","id":"q","allow":true}).to_string()}),
            json!({}),
        ),
        (
            "invalid",
            "mcp__multplx__mx_call_mcp",
            json!({"id":"invalid"}),
            json!({}),
        ),
    ] {
        let output = request(&mut a, id, name, &args, extra);
        assert!(
            matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
        );
    }
}

#[test]
fn later_native_restrictions_and_server_denials_override_earlier_confirmations() {
    let server = json!({"name":"Example","source":"user","status":"connected","tools":[{"name":"find__details"}]});
    for later in [
        json!({"name":"Example","status":"disabled"}),
        json!({"name":"Example","restricted":true}),
        json!({"name":"Example","source":"project"}),
        json!({"name":"Example","tools":[{"name":"find__details","enabled":false}]}),
        Value::Null,
    ] {
        let mut settings = full_settings();
        if later.is_null() {
            settings["sources"]
                .as_array_mut()
                .unwrap()
                .push(json!({"source":"policySettings","settings":{
                "permissions":{"deny":["mcp__Example"]}}}));
        }
        let update = (!later.is_null()).then_some(later);
        let (mut a, _) = launch(
            "reviewer",
            true,
            settings,
            hooks(),
            Some((server.clone(), update)),
        );
        let output = request(
            &mut a,
            "lookup",
            "mcp__Example__find__details",
            &json!({}),
            json!({}),
        );
        assert!(
            matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
        );
    }
}

#[test]
fn full_access_does_not_turn_an_unexpected_file_challenge_into_a_host_check() {
    let (mut a, _) = launch("reviewer", false, full_settings(), hooks(), None);
    let output = request(
        &mut a,
        "file",
        "Read",
        &json!({"file_path":"public"}),
        json!({}),
    );
    assert!(matches!(
        output.as_slice(),
        [Output::Event(Event::Permission {
            reason: ReviewReason::Provider,
            ..
        })]
    ));
    let result = a
        .handle(Input::Decide {
            id: "file".into(),
            allow: false,
        })
        .unwrap();
    assert!(
        matches!(&result[0], Output::Send(frame) if frame["response"]["response"]["behavior"]=="deny")
    );
}

#[test]
fn inactive_personal_hooks_do_not_block_checked_or_direct_sdk_calls() {
    let mut listing = hooks();
    listing["hooks"] = json!([
        {"event":"PreToolUse","source":"userSettings"},
        {"event":"PermissionRequest","source":"localSettings"}
    ]);
    let (mut a, _) = launch("researcher", true, full_settings(), listing, None);
    submit(&mut a, "inspect", "mx_inspect", json!({}), json!({}));
    let args = json!({"summary":"Greeting","artifact":"Hello!"});
    frame(&mut a,json!({"type":"assistant","message":{"id":"record","model":MODEL,
        "content":[{"type":"tool_use","name":"mcp__multplx__mx_record_evidence","id":"record","input":args}]}})).unwrap();
    assert_eq!(
        frame(&mut a, call("record", "mx_record_evidence", &args)).unwrap(),
        [Output::Event(Event::Call {
            id: "record".into(),
            name: "mx_record_evidence".into(),
            args
        })]
    );
    a.handle(Input::ToolResult {
        id: "record".into(),
        result: json!({"evidence_id":"current"}),
        error: false,
    })
    .unwrap();
    conclude(&mut a, "record");
    let denied = request(
        &mut a,
        "denied",
        "mcp__multplx__mx_inspect",
        &json!({}),
        json!({"decision_reason":{"type":"hook","behavior":"deny"}}),
    );
    assert!(
        matches!(&denied[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
    );
}

#[test]
fn managed_override_still_requires_review_when_personal_hooks_are_disabled() {
    let listing = json!({
        "safeMode":{"managedHooksStillApply":true},
        "policy":{"allDisabled":true,"policyHookCount":1},
        "hooks":[{"event":"PermissionRequest","source":"userSettings"},
                 {"event":"PermissionRequest","source":"policySettings"}]
    });
    let (mut a, _) = launch("reviewer", true, full_settings(), listing, None);
    let review = request(
        &mut a,
        "managed",
        "mcp__multplx__mx_inspect",
        &json!({}),
        json!({}),
    );
    assert!(matches!(
        &review[..],
        [Output::Event(Event::Permission {
            reason: ReviewReason::Organization,
            ..
        })]
    ));
    assert_eq!(
        frame(&mut a, call("managed", "mx_inspect", &json!({}))),
        Err(Error::Policy)
    );
}

#[test]
fn image_inventory_and_selection_use_the_exact_sdk_call() {
    for resume in [false, true] {
        let (mut a, _) = launch("researcher", resume, full_settings(), hooks(), None);
        let id = "a".repeat(64);
        submit(
            &mut a,
            "images",
            "mx_images",
            json!({"action":"list"}),
            json!({"images":[{"id":id,"mime":"image/png","size":68}]}),
        );
        submit(
            &mut a,
            "display",
            "mx_images",
            json!({"action":"show","images":[{"id":id}]}),
            json!({"status":"shown"}),
        );
        let output = request(
            &mut a,
            "foreign",
            "mcp__multplx__mx_images",
            &json!({"action":"show","images":[{"id":id,"target":"another"}]}),
            json!({}),
        );
        assert!(
            matches!(&output[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
        );
        let alternate = request(
            &mut a,
            "alternate",
            "mcp__multplx__mx_application",
            &json!({"request":json!({
                "action":"invoke","operation":"chat_images","arguments":{"action":"list"}
            }).to_string()}),
            json!({}),
        );
        assert!(
            matches!(&alternate[..],[Output::Send(v)] if v["response"]["response"]["behavior"]=="deny")
        );
    }
}
