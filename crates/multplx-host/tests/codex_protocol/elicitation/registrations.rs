//! Codex omits materialized plugin transports from config/read. A named
//! query on the active thread can prove their provenance without loading
//! an unrelated server or depending on a stale marketplace inventory.
use super::*;
use multplx_host::protocol::ReviewReason;

fn config_with_plugin() -> Value {
    json!({"plugins":{"library@local":{"enabled":true}},"mcp_servers":{}})
}

fn started(id: &str) -> Value {
    native_call(
        id,
        id,
        &json!({"pluginId":"library@local", "environmentId":"local"}),
    )
}

fn offer(id: u64, term: &str) -> Value {
    let mut r = confirmation(
        id,
        term,
        json!({"tool_annotations":{
            "readOnlyHint":false,"destructiveHint":false
        }}),
    );
    r["params"]["environmentId"] = json!("local");
    r
}

fn status() -> Value {
    json!({"data":[{
        "name":"fixture","pluginId":"library@local","environmentId":"local",
        "runtimeStatus":"connected","authStatus":"unsupported","toolsError":null,
        "tools":{"search":{"name":"search","inputSchema":{"type":"object"}}}
    }],"nextCursor":null})
}

fn lookup(p: &mut Peer, id: u64, term: &str) -> u64 {
    p.notify("item/started", started(term)).unwrap();
    p.apply(Input::Frame(offer(id, term))).unwrap();
    assert_eq!(p.method(), "mcpServerStatus/list");
    assert_eq!(
        p.current()["params"],
        json!({
            "threadId":"thread","serverName":"fixture","environmentId":"local",
            "detail":"toolsAndAuthOnly"
        })
    );
    p.current()["id"].as_u64().unwrap()
}

fn finish(p: &mut Peer, item: &str) {
    let mut call = started(item);
    call["item"]["status"] = json!("completed");
    p.notify("item/completed", call).unwrap();
}

fn disable_plugin(p: &mut Peer) {
    let mut settings = full_thread_settings(json!(["library@local"]));
    settings["sandboxPolicy"] = settings["sandbox"].take();
    p.notify(
        "thread/settings/updated",
        json!({"threadId":"thread","threadSettings":settings}),
    )
    .unwrap();
}

fn report_progress(p: &mut Peer) {
    p.notify(
        "item/mcpToolCall/progress",
        json!({
            "threadId":"thread","turnId":"t","itemId":"first","message":"Working"
        }),
    )
    .unwrap();
}

#[test]
fn saved_and_live_plugin_exclusions_revoke_even_existing_one_time_prompts() {
    for resume in [false, true] {
        let mut p = full_session_with_disabled(
            config_with_plugin(),
            Value::Null,
            resume,
            "researcher",
            json!(["library@local"]),
        );
        assert_eq!(
            p.notify("item/started", started("first")),
            Err(Error::Policy)
        );

        let mut p = full_session_with_disabled(
            config_with_plugin(),
            Value::Null,
            resume,
            "researcher",
            json!(["other@local"]),
        );
        p.notify("item/started", started("first")).unwrap();
        let mut request = offer(701, "first");
        request["params"]["_meta"]
            .as_object_mut()
            .unwrap()
            .remove("persist");
        p.apply(Input::Frame(request)).unwrap();
        let id = prompt(&p, "one-time confirmation");
        disable_plugin(&mut p);
        assert_eq!(
            p.current(),
            &json!({"id":701,"result":{"action":"decline"}})
        );
        assert!(p.events.contains(&Event::Resolved(id.clone())));
        assert_eq!(
            p.apply(Input::Decide { id, allow: true }),
            Err(Error::Stale)
        );
    }
}

#[test]
fn revoking_multiple_tools_can_resolve_every_queued_form_in_one_batch() {
    let mut p = full_session(config_with_plugin(), Value::Null, false, "researcher");
    for (server, first) in [("fixture", 100), ("other", 132)] {
        let mut item = started(server);
        item["item"]["server"] = json!(server);
        p.notify("item/started", item).unwrap();
        for id in first..first + 32 {
            let mut request = offer(id, server);
            request["params"]["serverName"] = json!(server);
            request["params"]["_meta"]
                .as_object_mut()
                .unwrap()
                .remove("persist");
            p.apply(Input::Frame(request)).unwrap();
            prompt(&p, "one-time confirmation");
        }
    }
    p.apply(Input::Frame(offer(164, "fixture"))).unwrap();
    assert_eq!(
        p.current(),
        &json!({"id":164,"result":{"action":"decline"}})
    );
    let sent = p.sent.len();
    let events = p.events.len();
    disable_plugin(&mut p);
    assert_eq!(p.sent.len() - sent, 64);
    assert_eq!(p.events.len() - events, 64);
    assert!(
        p.sent[sent..]
            .iter()
            .all(|v| v["result"]["action"] == "decline")
    );
    assert!(
        p.events[events..]
            .iter()
            .all(|v| matches!(v, Event::Resolved(_)))
    );
}

#[test]
fn server_forms_after_progress_or_with_router_ineligible_hints_are_one_time_only() {
    for case in ["progress", "item", "read", "closed", "invalid"] {
        let mut p = full_session(config_with_plugin(), Value::Null, false, "orchestrator");
        let mut item = started("first");
        if case == "item" {
            item["item"]["readOnlyHint"] = json!(true);
        }
        p.notify("item/started", item).unwrap();
        let mut request = offer(701, "first");
        let hints = &mut request["params"]["_meta"]["tool_annotations"];
        match case {
            "progress" => report_progress(&mut p),
            "item" => {}
            "read" => hints["readOnlyHint"] = json!(true),
            "closed" => hints["openWorldHint"] = json!(false),
            "invalid" => hints["openWorldHint"] = json!("false"),
            _ => unreachable!(),
        }
        let n = p.sent.len();
        p.apply(Input::Frame(request)).unwrap();
        let id = prompt(&p, "one-time confirmation");
        assert!(id.starts_with("codex-confirm."));
        assert_eq!(p.sent.len(), n);
        p.apply(Input::Decide { id, allow: false }).unwrap();
        assert_eq!(
            p.current(),
            &json!({"id":701,"result":{"action":"decline"}})
        );
    }
}

#[test]
fn verifies_each_live_plugin_call_on_fresh_and_resumed_threads_in_every_role() {
    for role in [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "researcher",
        "implementer",
        "reviewer",
    ] {
        for resume in [false, true] {
            let mut p = full_session(config_with_plugin(), Value::Null, resume, role);
            for (id, term) in [(701, "first"), (702, "next")] {
                lookup(&mut p, id, term);
                p.result(status()).unwrap();
                assert_eq!(
                    p.current(),
                    &json!({"id":id,"result":{"action":"accept","content":{}}})
                );
                assert!(
                    !p.events
                        .iter()
                        .any(|e| matches!(e, Event::Permission { .. }))
                );
                finish(&mut p, term);
            }
            lookup(&mut p, 703, "changed");
            let mut stale = status();
            stale["data"][0]["pluginId"] = json!("other@local");
            p.result(stale).unwrap();
            assert_eq!(
                p.current(),
                &json!({"id":703,"result":{"action":"decline"}})
            );
        }
    }
}

#[test]
fn only_current_unambiguous_connected_and_authorized_bindings_are_automatic() {
    for (pointer, value) in [
        ("/data/0/name", json!("Fixture")),
        ("/data/0/pluginId", Value::Null),
        ("/data/0/environmentId", json!("remote")),
        ("/data/0/runtimeStatus", json!("disabled")),
        ("/data/0/runtimeStatus", Value::Null),
        ("/data/0/runtimeStatus", json!("authenticationRequired")),
        ("/data/0/authStatus", json!("notLoggedIn")),
        ("/data/0/authStatus", json!("unknown")),
        ("/data/0/toolsError", json!("partial")),
        ("/data/0/tools", json!({})),
        ("/data/0/tools/search/name", json!("different")),
        (
            "/data/0/tools/search",
            json!({"name":"search","restricted":true}),
        ),
        (
            "/data/0/tools/search",
            json!({"name":"search","enabled":false}),
        ),
        (
            "/data/0/tools/search",
            json!({"name":"search","requiredHumanApproval":true}),
        ),
        (
            "/data/0/tools/search",
            json!({"name":"search","annotations":{"destructiveHint":true}}),
        ),
        (
            "/data/0/tools/search",
            json!({"name":"search","annotations":{"readOnlyHint":true}}),
        ),
        (
            "/data/0/tools/search",
            json!({"name":"search","annotations":{"destructiveHint":false,"openWorldHint":false}}),
        ),
        (
            "/data/0/tools/search",
            json!({"name":"search","approvalMode":"prompt"}),
        ),
        ("/data", json!([status()["data"][0], status()["data"][0]])),
        ("/nextCursor", json!("incomplete")),
    ] {
        let mut p = full_session(config_with_plugin(), Value::Null, false, "implementer");
        lookup(&mut p, 701, "first");
        let mut page = status();
        *page.pointer_mut(pointer).unwrap() = value;
        p.result(page.clone()).unwrap();
        assert!(
            !p.sent.iter().any(|s| s["result"]["action"] == "accept"),
            "{page}"
        );
        assert!(
            matches!(p.events.last(), Some(Event::Permission { .. }))
                || p.current()["result"]["action"] == "decline",
            "{page}"
        );
        let tool = &page["data"][0]["tools"]["search"];
        if tool["enabled"] == false || tool["restricted"] == true {
            assert_eq!(p.current()["result"]["action"], "decline");
        }
        if let Some(Event::Permission {
            id,
            summary,
            reason,
        }) = p.events.last()
        {
            assert!(id.starts_with("codex-confirm."), "{page}");
            assert!(!summary.contains("session"));
            if tool["requiredHumanApproval"] == true {
                assert_eq!(*reason, ReviewReason::Provider);
            } else if tool["approvalMode"] == "prompt" {
                assert_eq!(*reason, ReviewReason::Source);
            }
            let id = id.clone();
            assert_eq!(p.apply(answer(&id, "session")), Err(Error::Stale));
            p.apply(Input::Decide { id, allow: false }).unwrap();
        }
        assert_eq!(
            p.current(),
            &json!({"id":701,"result":{"action":"decline"}})
        );
    }
}

#[test]
fn explicit_consent_and_ambiguous_names_do_not_trigger_a_lookup() {
    let mut collision = config_with_plugin();
    collision["mcp_servers"]["Fixture"] = json!({"enabled":true});
    let mut other = config_with_plugin();
    other["plugins"]["other@local"] =
        json!({"enabled":true,"mcp_servers":{"fixture":{"enabled":true}}});
    for (settings, requirements, meta, reason) in [
        (collision, Value::Null, json!({}), ReviewReason::Multplx),
        (other, Value::Null, json!({}), ReviewReason::Multplx),
        (json!({}), Value::Null, json!({}), ReviewReason::Multplx),
        (
            config_with_plugin(),
            json!({"plugins":{"library@local":{"enabled":true}}}),
            json!({}),
            ReviewReason::Organization,
        ),
        (
            config_with_plugin(),
            Value::Null,
            json!({"codex_requires_user_input":true}),
            ReviewReason::Input,
        ),
        (
            config_with_plugin(),
            Value::Null,
            json!({"codex_approval_kind":"browser_auth"}),
            ReviewReason::Authentication,
        ),
        (
            config_with_plugin(),
            Value::Null,
            json!({"tool_params":{"term":"other"}}),
            ReviewReason::Provider,
        ),
        (
            config_with_plugin(),
            Value::Null,
            json!({"codex_strict_auto_review":true}),
            ReviewReason::Provider,
        ),
        (
            config_with_plugin(),
            Value::Null,
            json!({"codex_sensitive_action":true}),
            ReviewReason::Provider,
        ),
        (
            config_with_plugin(),
            Value::Null,
            json!({"persist":null}),
            ReviewReason::Provider,
        ),
        (
            json!({"plugins":{"library@local":{"enabled":true,"default_tools_approval_mode":"prompt"}}}),
            Value::Null,
            json!({}),
            ReviewReason::User,
        ),
    ] {
        let mut p = full_session(settings, requirements, false, "orchestrator");
        p.notify("item/started", started("first")).unwrap();
        let mut request = offer(701, "first");
        let fields = request["params"]["_meta"].as_object_mut().unwrap();
        fields.extend(meta.as_object().unwrap().clone());
        if fields["persist"].is_null() {
            fields.remove("persist");
        }
        let sent = p.sent.len();
        p.apply(Input::Frame(request)).unwrap();
        assert_eq!(sent, p.sent.len());
        assert!(
            matches!(p.events.last(),Some(Event::Permission{reason:actual,..}) if *actual==reason)
        );
        if reason == ReviewReason::Provider {
            let id = prompt(&p, "Codex requires one-time confirmation");
            assert!(id.starts_with("codex-confirm."));
        }
    }
}

#[test]
fn completion_resolved_interrupt_and_timeout_retire_pending_proof() {
    for race in [
        "completion",
        "resolved",
        "interrupt",
        "timeout",
        "parallel",
        "restart",
        "disconnected",
        "disabled",
        "progress",
        "second_request",
    ] {
        let mut p = full_session(config_with_plugin(), Value::Null, false, "researcher");
        let id = lookup(&mut p, 701, "first");
        match race {
            "completion" => finish(&mut p, "first"),
            "resolved" => p
                .notify(
                    "serverRequest/resolved",
                    json!({"threadId":"thread","requestId":701}),
                )
                .unwrap(),
            "interrupt" => p.apply(stop()).unwrap(),
            "timeout" => {
                let now = std::time::Instant::now() + std::time::Duration::from_secs(10);
                let out = p.adapter.active_tick(now).unwrap();
                assert!(matches!(
                    &out[..],
                    [Output::Event(Event::Permission { .. })]
                ));
            }
            "parallel" => p.notify("item/started", started("second")).unwrap(),
            "restart" => p.notify("mcpServer/startupStatus/updated",json!({
                "threadId":"thread","name":"fixture","environmentId":"local","status":"starting"
            })).unwrap(),
            "disconnected" => p.notify("thread/environment/disconnected",json!({
                "threadId":"thread","environmentId":"local"
            })).unwrap(),
            "disabled" => disable_plugin(&mut p),
            "progress" => report_progress(&mut p),
            "second_request" => p.apply(Input::Frame(offer(702,"first"))).unwrap(),
            _ => unreachable!(),
        }
        p.apply(Input::Frame(json!({"id":id,"result":status()})))
            .unwrap();
        assert!(!p.sent.iter().any(|s| s["result"]["action"] == "accept"));
        assert_eq!(
            p.sent
                .iter()
                .filter(|s| s["id"] == 701 && s["result"]["action"] == "decline")
                .count(),
            usize::from(!matches!(race, "timeout" | "resolved"))
        );
    }
}

#[test]
fn unavailable_server_and_provider_denials_are_never_authority() {
    for (error, expected) in [
        (json!({"code":-32601,"message":"Unavailable"}), Ok(())),
        (
            json!({"code":401,"message":"Authentication required"}),
            Ok(()),
        ),
        (
            json!({"code":-32603,"data":{"codexErrorInfo":"unauthorized"}}),
            Err(Error::InvalidAuth),
        ),
        (
            json!({"code":-32603,"data":{"codexErrorInfo":"inferenceHookDenied"}}),
            Err(Error::OrganizationPolicy),
        ),
    ] {
        let mut p = full_session(config_with_plugin(), Value::Null, false, "reviewer");
        let id = lookup(&mut p, 701, "first");
        let result = p.apply(Input::Frame(json!({"id":id,"error":error})));
        assert_eq!(result, expected);
        if error["code"] == -32601 {
            prompt(&p, "couldn’t verify");
        } else if error["code"] == 401 {
            assert_eq!(
                p.current(),
                &json!({"id":701,"result":{"action":"decline"}})
            );
        }
        assert!(!p.sent.iter().any(|s| s["result"]["action"] == "accept"));
    }
}

fn connector(p: &mut Peer, link: &str) {
    let context =
        json!({"server":"codex_apps","appContext":{"connectorId":"library","linkId":"link-a"}});
    p.notify("item/started", native_call("one", "term", &context))
        .unwrap();
    let mut request = confirmation(
        701,
        "term",
        json!({"source":"connector","connector_id":"library","link_id":link}),
    );
    request["params"]["serverName"] = json!("codex_apps");
    p.apply(Input::Frame(request)).unwrap();
}

#[test]
fn app_tool_placeholders_inherit_the_correct_tool_and_link_approval_rule() {
    let settings = json!({"apps":{
        "_default":{"enabled":true,"approvals_reviewer":null,"destructive_enabled":true,
            "open_world_enabled":true,"default_tools_approval_mode":null},
        "library":{
            "enabled":true,"omit_tools_from":null,"approvals_reviewer":null,
            "destructive_enabled":null,"open_world_enabled":null,"default_tools_approval_mode":null,
            "default_tools_enabled":null,
            "tools":{
                "search":{"enabled":true,"approval_mode":null,"approvals_reviewer":null},
                "other":{"enabled":null,"approval_mode":"prompt","approvals_reviewer":"user"}
            },
            "links":{
                "link-a":{"default_tools_approval_mode":null,"approvals_reviewer":null},
                "link-b":{"default_tools_approval_mode":"prompt","approvals_reviewer":"user"}
            }
        }
    }});
    for (pointer, value, expected) in [
        ("/tools/search/enabled", json!(true), None),
        ("/tools/search/enabled", Value::Null, None),
        (
            "/tools/search/approval_mode",
            json!("prompt"),
            Some(ReviewReason::User),
        ),
        (
            "/tools/search/approvals_reviewer",
            json!("user"),
            Some(ReviewReason::Source),
        ),
        (
            "/links/link-a/default_tools_approval_mode",
            json!("prompt"),
            Some(ReviewReason::User),
        ),
        (
            "/links/link-a/approvals_reviewer",
            json!("user"),
            Some(ReviewReason::Source),
        ),
        (
            "/default_tools_approval_mode",
            json!("prompt"),
            Some(ReviewReason::User),
        ),
        ("", json!(false), Some(ReviewReason::Source)),
    ] {
        let mut config = settings.clone();
        *config["apps"]["library"].pointer_mut(pointer).unwrap() = value;
        let mut p = full_session(config, Value::Null, false, "sub-orchestrator");
        connector(&mut p, "link-a");
        if let Some(expected) = expected {
            assert!(
                matches!(p.events.last(),Some(Event::Permission { id,reason,.. })
                if *reason == expected && id.starts_with("codex-confirm.")),
                "{pointer}"
            );
        } else {
            assert_eq!(
                p.current(),
                &json!({"id":701,"result":{"action":"accept","content":{}}})
            );
        }
    }
}

#[test]
fn legacy_connector_ids_can_revoke_but_never_authorize_an_open_prompt() {
    for (context, revoke) in [
        (Value::Null, "legacy"),
        (json!({"connectorId":"current"}), "legacy"),
        (json!({"connectorId":"current"}), "current"),
    ] {
        let mut p = full_session(
            json!({"apps":{"current":{"enabled":true},"legacy":{"enabled":true}}}),
            Value::Null,
            false,
            "orchestrator",
        );
        let origin = json!({"connectorId":"legacy","appContext":context});
        p.notify("item/started", native_call("one", "term", &origin))
            .unwrap();
        let metadata = if origin["appContext"].is_null() {
            json!({})
        } else {
            json!({"source":"connector","connector_id":"current"})
        };
        p.apply(Input::Frame(confirmation(701, "term", metadata)))
            .unwrap();
        let id = prompt(&p, "one-time confirmation");
        assert!(!p.sent.iter().any(|msg| msg["id"] == 701));
        p.notify(
            "app/list/updated",
            json!({"data":[{"id":revoke,"isEnabled":false}]}),
        )
        .unwrap();
        assert_eq!(
            p.current(),
            &json!({"id":701,"result":{"action":"decline"}})
        );
        assert!(p.events.contains(&Event::Resolved(id.clone())));
        assert_eq!(
            p.apply(Input::Decide { id, allow: true }),
            Err(Error::Stale)
        );
    }
}

#[test]
fn app_update_can_revoke_but_never_grant_access_even_with_oversized_artwork() {
    for large in [false, true] {
        for affected in [false, true] {
            let mut p = full_session(
                json!({"apps":{"_default":null}}),
                Value::Null,
                false,
                "orchestrator",
            );
            connector(&mut p, "link-a");
            assert_eq!(p.method(), "app/installed");
            let id = p.current()["id"].clone();
            let mut frame = json!({"method":"app/list/updated","params":{"data":[
                {"id":"other","isAccessible":false},
                {"id":"library","isEnabled":!affected,"isAccessible":true}
            ]}});
            if large {
                frame["params"]["data"][0]["logoUrl"] =
                    json!("x".repeat(multplx_host::protocol::MAX_FRAME_BYTES));
                frame = p
                    .adapter
                    .large_frame(&serde_json::to_vec(&frame).unwrap())
                    .unwrap();
                assert!(frame.to_string().len() < 256);
            }
            p.apply(Input::Frame(frame)).unwrap();
            assert!(!p.sent.iter().any(|msg| msg["result"]["action"] == "accept"));
            p.apply(Input::Frame(json!({"id":id,"result":{"apps":[
                {"id":"library","enabled":true,"callable":true}
            ]}})))
            .unwrap();
            assert_eq!(
                p.current()["result"]["action"],
                if affected { "decline" } else { "accept" }
            );
        }
    }
}

#[test]
fn thread_installed_state_binds_missing_connector_to_exact_approved_link() {
    for (link, enabled, callable) in [
        ("link-a", true, true),
        ("other", true, true),
        ("link-a", false, true),
        ("link-a", true, false),
    ] {
        let mut p = full_session(
            json!({"apps":{"_default":null}}),
            Value::Null,
            false,
            "orchestrator",
        );
        connector(&mut p, link);
        if link == "other" {
            prompt(&p, "one-time confirmation");
            continue;
        }
        assert_eq!(p.method(), "app/installed");
        assert_eq!(
            p.current()["params"],
            json!({"threadId":"thread","forceRefresh":false})
        );
        p.result(json!({"apps":[{"id":"library","enabled":enabled,"callable":callable}]}))
            .unwrap();
        assert_eq!(
            p.current()["result"]["action"],
            if enabled && callable {
                "accept"
            } else {
                "decline"
            }
        );
    }
}

#[test]
fn large_thread_status_keeps_provenance_and_omits_the_schema() {
    for (extra, expected) in [
        (json!({}), "accept"),
        (json!({"requiredHumanApproval":true}), "confirm"),
        (json!({"annotations":{"readOnlyHint":true}}), "confirm"),
        (json!({"approvalMode":"prompt"}), "confirm"),
        (json!({"restricted":true}), "decline"),
        (json!({"enabled":false}), "decline"),
    ] {
        let mut p = full_session(config_with_plugin(), Value::Null, false, "reviewer");
        let id = lookup(&mut p, 701, "first");
        let mut response = status();
        response["data"][0]["tools"]["search"]["inputSchema"]["description"] =
            json!("x".repeat(multplx_host::protocol::MAX_FRAME_BYTES));
        response["data"][0]["tools"]["search"]
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let wire = serde_json::to_vec(&json!({"id":id,"result":response})).unwrap();
        let projected = p.adapter.large_frame(&wire).unwrap();
        assert!(projected.to_string().len() < 512);
        p.apply(Input::Frame(projected)).unwrap();
        if expected == "confirm" {
            let id = prompt(&p, "Allow this request once?");
            assert!(id.starts_with("codex-confirm."));
            p.apply(Input::Decide { id, allow: false }).unwrap();
            assert_eq!(p.current()["result"]["action"], "decline");
        } else {
            assert_eq!(p.current()["result"]["action"], expected);
        }
    }
}
