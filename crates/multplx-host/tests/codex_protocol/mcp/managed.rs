use super::*;
use std::time::{Duration, Instant};

fn submit(p: &mut Peer) {
    p.apply(start()).unwrap();
    assert_eq!(p.method(), "turn/start");
    assert_eq!(p.current()["params"]["input"][0]["text"], "hello");
    let turn = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":turn})).unwrap();
    p.notify("turn/started", json!({"threadId":"thread","turn":turn}))
        .unwrap();
}

fn invoke(p: &mut Peer, server: &str, tool: &str) -> Result<(), Error> {
    p.notify(
        "item/started",
        json!({"threadId":"thread","turnId":"t",
        "item":{"type":"mcpToolCall","id":server,"server":server,"tool":tool}}),
    )
}

pub(super) fn assert_isolated(mut p: Peer, expected: &str) {
    let [.., Event::McpStatus(rows), Event::Ready { .. }] = p.events.as_slice() else {
        panic!("missing isolated MCP status")
    };
    assert_eq!(rows[0].status, expected);
    assert!(rows[0].tools.is_empty());
    submit(&mut p);
    assert_eq!(invoke(&mut p, "example", "sample"), Err(Error::Policy));
}

fn page(range: std::ops::Range<usize>, next: Option<&str>) -> Value {
    let mut result = status();
    let mut tools = json!({});
    for i in range {
        let name = format!("query_{i}");
        tools[&name] = json!({"name":name});
    }
    result["data"][0]["tools"] = tools;
    result["nextCursor"] = json!(next);
    result
}

fn opening() -> Peer {
    let mut p = checked(approved());
    p.until("mcpServerStatus/list");
    p
}

#[test]
fn paged_catalog_retains_the_last_tool_and_honors_server_and_thread_scope() {
    for count in [10, 100, 500, 1301] {
        let mut p = opening();
        for first in (0..count).step_by(250) {
            let end = count.min(first + 250);
            let cursor = end.to_string();
            if first > 0 {
                assert_eq!(
                    p.current()["params"],
                    json!({
                        "threadId":"thread","serverName":"example","detail":"toolsAndAuthOnly","cursor":first.to_string()
                    })
                );
            }
            assert!(!p.events.iter().any(|e| matches!(e, Event::Ready { .. })));
            p.result(page(first..end, (end < count).then_some(cursor.as_str())))
                .unwrap();
        }
        let [.., Event::McpStatus(rows), Event::Ready { .. }] = p.events.as_slice() else {
            panic!()
        };
        assert_eq!(rows[0].status, "active");
        assert_eq!(rows[0].tools.len(), count);
        submit(&mut p);
        invoke(&mut p, "example", &format!("query_{}", count - 1)).unwrap();
    }
}

#[test]
fn an_incomplete_catalog_never_releases_first_page_tools() {
    for second in [
        page(1..2, Some("repeated")),
        status(),
        page(0..1, Some(&"x".repeat(4097))),
    ] {
        let mut p = opening();
        let mut first = status();
        first["nextCursor"] = json!("repeated");
        p.result(first).unwrap();
        p.result(second).unwrap();
        assert_isolated(p, "incomplete");
    }
    let mut p = opening();
    p.result(page(0..1, Some("next"))).unwrap();
    let mut switched = status();
    switched["data"][0]["httpUrl"] = json!("https://example.invalid/other");
    p.result(switched).unwrap();
    blocked(&p, "changed");
}

#[test]
fn unavailable_and_expired_requests_do_not_mask_an_out_of_order_healthy_reply() {
    let mut c = approved();
    for name in ["unavailable", "healthy"] {
        let mut server = c.mcp_servers[0].clone();
        server.name = name.into();
        c.mcp_servers.push(server);
    }
    let mut p = checked(c);
    p.until("mcpServerStatus/list");
    let ids: Vec<_> = p
        .sent
        .iter()
        .filter(|v| v["method"] == "mcpServerStatus/list")
        .map(|v| v["id"].clone())
        .collect();
    assert_eq!(ids.len(), 3);
    let mut healthy = page(0..1201, None);
    healthy["data"][0]["name"] = json!("healthy");
    p.apply(Input::Frame(json!({"id":ids[2],"result":healthy})))
        .unwrap();
    p.apply(Input::Frame(
        json!({"id":ids[1],"error":{"code":-32000,"message":"private error"}}),
    ))
    .unwrap();
    assert!(p.adapter.discovery_tick(Instant::now()).is_empty());
    let timeout = Instant::now() + Duration::from_secs(60);
    let outputs = p.adapter.discovery_tick(timeout);
    let [
        Output::Event(Event::McpStatus(rows)),
        Output::Event(Event::Ready { .. }),
    ] = outputs.as_slice()
    else {
        panic!()
    };
    assert_eq!(rows[0].status, "slow");
    assert_eq!(rows[1].status, "unavailable");
    assert!(rows[0].tools.is_empty() && rows[1].tools.is_empty());
    assert_eq!(rows[2].tools.len(), 1201);
    assert!(p.adapter.discovery_tick(timeout).is_empty());
    submit(&mut p);
    let late = json!({"id":ids[0],"result":status()});
    assert!(p.adapter.handle(Input::Frame(late)).unwrap().is_empty());
    invoke(&mut p, "healthy", "query_1200").unwrap();
    assert_eq!(invoke(&mut p, "example", "sample"), Err(Error::Policy));
}

#[test]
fn oversized_managed_tool_schemas_are_discarded_only_for_the_bound_request() {
    let mut p = opening();
    let mut v = page(0..1100, Some("next"));
    v["data"][0]["tools"]["query_0"]["inputSchema"] =
        json!({"description":"x".repeat(9*1024*1024)});
    let mut reply = json!({"id":9999,"result":v});
    assert_eq!(
        p.adapter.large_frame(&serde_json::to_vec(&reply).unwrap()),
        Err(Error::Oversize)
    );
    reply["id"] = p.current()["id"].clone();
    let compact = p
        .adapter
        .large_frame(&serde_json::to_vec(&reply).unwrap())
        .unwrap();
    assert!(compact.to_string().len() < 100_000);
    p.apply(Input::Frame(compact)).unwrap();
    assert_eq!(p.current()["params"]["cursor"], "next");
    p.result(page(1100..1101, None)).unwrap();
    submit(&mut p);
    invoke(&mut p, "example", "query_1099").unwrap();
}

#[test]
fn catalog_limits_and_invalid_rows_discard_partial_authority() {
    let mut p = opening();
    p.result(page(0..8192, Some("last"))).unwrap();
    p.result(status()).unwrap();
    assert_isolated(p, "incomplete");

    let mut p = opening();
    for index in 0..128 {
        p.result(page(index..index + 1, Some(&index.to_string())))
            .unwrap();
    }
    assert_isolated(p, "incomplete");

    let mut p = opening();
    p.result(json!({"data":[null],"nextCursor":null})).unwrap();
    assert_isolated(p, "unavailable");
}

#[test]
fn large_frames_keep_transport_and_error_checks() {
    for (field, value, reason) in [
        ("httpUrl", json!("https://example.invalid/other"), "changed"),
        ("pluginId", json!("foreign"), "changed"),
        ("environmentId", json!("remote"), "changed"),
        ("toolsError", json!("private diagnostic"), "unavailable"),
    ] {
        let mut p = opening();
        let mut result = status();
        result["data"][0][field] = value;
        let mut bytes =
            serde_json::to_vec(&json!({"id":p.current()["id"],"result":result})).unwrap();
        bytes.resize(multplx_host::protocol::MAX_FRAME_BYTES + 1, b' ');
        let projected = p.adapter.large_frame(&bytes).unwrap();
        assert!(!projected.to_string().contains("private diagnostic"));
        p.apply(Input::Frame(projected)).unwrap();
        if reason == "changed" {
            blocked(&p, reason);
        } else {
            assert_isolated(p, reason);
        }
    }
}

#[test]
fn server_login_failure_is_local_but_explicit_provider_denials_stop_the_turn() {
    let mut p = opening();
    p.apply(Input::Frame(
        json!({"id":p.current()["id"], "error":{"code":-32000, "message":"HTTP 401 Unauthorized"}}),
    ))
    .unwrap();
    assert_isolated(p, "auth_required");
    for (reason, expected) in [
        ("unauthorized", Error::InvalidAuth),
        ("inferenceHookDenied", Error::OrganizationPolicy),
    ] {
        for large in [false, true] {
            let mut p = opening();
            let mut reply = json!({"id":p.current()["id"],"error":{"code":-32000,"data":{"codexErrorInfo":reason}}});
            if large {
                let mut bytes = serde_json::to_vec(&reply).unwrap();
                bytes.resize(multplx_host::protocol::MAX_FRAME_BYTES + 1, b' ');
                reply = p.adapter.large_frame(&bytes).unwrap();
            }
            assert_eq!(p.apply(Input::Frame(reply)), Err(expected));
            assert_eq!(p.apply(start()), Err(Error::Busy));
            assert!(!p.events.iter().any(|e| matches!(e, Event::Ready { .. })));
        }
    }
}
