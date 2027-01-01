use super::*;
use crate::protocol::MAX_FRAME_BYTES;
use serde_json::json;
use std::os::unix::fs::PermissionsExt;

fn frame(id: &str, name: &str, args: Value) -> Value {
    json!({"method":"session/update","params":{"sessionId":"selected","update":{
        "sessionUpdate":"tool_call","status":"pending","kind":"other","toolCallId":id,
        "rawInput":{"providerIdentifier":"multplx","toolName":name,"args":args}
    }}})
}

fn config() -> Config {
    Config {
        provider: "cursor".into(),
        role: "researcher".into(),
        tools: schemas("researcher"),
        ..Default::default()
    }
}

#[test]
fn only_exact_role_schemas_get_a_private_one_launch_server() {
    let helper = Path::new("/trusted/helper");
    let mut c = config();
    assert!(mcp_servers(&c).is_err());
    let bridge = Bridge::bind(helper, &mut c).unwrap().unwrap();
    assert!(!bridge.ready());
    assert!(Bridge::bind(helper, &mut c).is_err());
    let servers = mcp_servers(&c).unwrap();
    let server = &servers[0];
    assert_eq!(servers.len(), 1);
    assert_eq!(server["args"], json!(["--cursor-mcp"]));
    let socket = Path::new(server["env"][0]["value"].as_str().unwrap());
    assert_eq!(
        socket
            .parent()
            .unwrap()
            .metadata()
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o700
    );
    assert!(socket.exists());
    assert!(!format!("{c:?}").contains(server["env"][1]["value"].as_str().unwrap()));
    drop(bridge);
    assert!(!socket.parent().unwrap().exists());
    for mut forbidden in [
        Config {
            probe: true,
            ..config()
        },
        Config {
            bridge: Some("/arbitrary".into()),
            ..config()
        },
        Config {
            role: "orchestrator".into(),
            ..config()
        },
        Config {
            tools: vec![json!({"name":"mx_self_grant"})],
            ..config()
        },
        Config {
            provider: "claude".into(),
            cursor_mcp: Some(json!({})),
            ..config()
        },
    ] {
        assert!(Bridge::bind(helper, &mut forbidden).is_err());
    }
    assert!(
        Bridge::bind(
            helper,
            &mut Config {
                provider: "codex".into(),
                ..config()
            }
        )
        .unwrap()
        .is_none()
    );
    assert!(
        Bridge::bind(
            helper,
            &mut Config {
                tools: vec![],
                ..config()
            }
        )
        .unwrap()
        .is_none()
    );
}

#[test]
fn a_denied_permission_cannot_be_bypassed_on_the_separate_mcp_channel() {
    let args = json!({"id":"a".repeat(64)});
    for allowed in [false, true] {
        let mut calls = Calls::default();
        calls
            .observe(&json!({"id":3,"method":"session/request_permission",
            "params":{"toolCall":{"toolCallId":"read"}}}))
            .unwrap();
        calls
            .observe(&frame("read", "mx_read_skill", args.clone()))
            .unwrap();
        calls
            .receive(json!(7), "mx_read_skill".into(), args.clone(), 128)
            .unwrap();
        assert_eq!(calls.next(true), Ok(None));
        assert_eq!(calls.decide("str-3", true), Err(Error::Stale));
        calls.decide("num-3", allowed).unwrap();
        if allowed {
            assert!(matches!(calls.next(true), Ok(Some(Event::Call { .. }))));
        } else {
            assert_eq!(calls.next(true), Err(Error::Policy));
        }
    }
}

#[test]
fn composite_cursor_tool_ids_stay_bound_to_the_permission_and_private_rpc() {
    let mut calls = Calls::default();
    let wire = "call-a-1\nfc_b_0";
    let args = json!({"text":"Which?"});
    let permission = json!({"id":42,"method":"session/request_permission",
        "params":{"toolCall":{"toolCallId":wire}}});
    calls.observe(&permission).unwrap();
    let mut update = frame(wire, "mx_ask", args.clone());
    update["params"]["update"]["sessionUpdate"] = json!("tool_call_update");
    calls.observe(&update).unwrap();
    calls.receive(json!(17), "mx_ask".into(), args, 73).unwrap();
    assert_eq!(calls.next(true), Ok(None));
    calls.decide("num-42", true).unwrap();
    let Some(Event::Call { id, .. }) = calls.next(true).unwrap() else {
        panic!()
    };
    assert!(!id.chars().any(char::is_control));
    assert_eq!(calls.reply(&id), Ok(json!(17)));
    for invalid in [
        "bad\ncommand",
        "\nfc_b",
        "call-1\r\nfc_b",
        "call-1\nfc_b\nfc_b",
    ] {
        assert_eq!(
            Calls::default().observe(&frame(invalid, "mx_ask", json!({}))),
            Err(Error::Protocol)
        );
    }
}

#[test]
fn rpc_order_is_independent_of_active_acp_call_ids() {
    let mut calls = Calls::default();
    let ask = json!({"text":"Which?", "choices":["one","two"]});
    let report = json!({"status":"progress","text":"ready"});
    calls
        .receive(json!(2), "mx_ask".into(), ask.clone(), 50)
        .unwrap();
    calls
        .receive(json!("2"), "mx_report_status".into(), report.clone(), 50)
        .unwrap();
    assert_eq!(calls.next(true), Ok(None));
    calls
        .observe(&frame(
            "report",
            "mx_report_status",
            json!(report.to_string()),
        ))
        .unwrap();
    assert_eq!(calls.next(false), Ok(None));
    assert_eq!(
        calls.next(true),
        Ok(Some(Event::Call {
            id: "mcp.report".into(),
            name: "mx_report_status".into(),
            args: report
        }))
    );
    calls
        .observe(&frame("question", "mx_ask", ask.clone()))
        .unwrap();
    assert_eq!(
        calls.next(true),
        Ok(Some(Event::Call {
            id: "mcp.question".into(),
            name: "mx_ask".into(),
            args: ask.clone()
        }))
    );
    assert_eq!(calls.reply("mcp.question"), Ok(json!(2)));
    assert_eq!(calls.reply("mcp.question"), Err(Error::Stale));
    assert_eq!(calls.reply("mcp.report"), Ok(json!("2")));
    assert_eq!(
        calls.receive(json!(2), "mx_ask".into(), ask.clone(), 50),
        Err(Error::Stale)
    );
    calls.receive(json!(3), "mx_ask".into(), ask, 50).unwrap();
    assert_eq!(calls.next(true), Ok(None));
}

#[test]
fn stale_ambiguous_changed_and_oversized_intents_never_dispatch() {
    let mut calls = Calls::default();
    let args = json!({"text":"a"});
    let request = frame("q", "mx_ask", args.clone());
    calls
        .receive(json!(1), "mx_ask".into(), args.clone(), 12)
        .unwrap();
    assert_eq!(
        calls.receive(json!(2), "mx_ask".into(), args.clone(), MAX_FRAME_BYTES),
        Err(Error::Oversize)
    );
    let mut reverse_rpc = request.clone();
    reverse_rpc["id"] = json!(1);
    calls.observe(&reverse_rpc).unwrap();
    assert_eq!(calls.next(true), Ok(None));
    let mut wrong = request.clone();
    wrong["params"]["update"]["rawInput"]["providerIdentifier"] = json!("other");
    calls.observe(&wrong).unwrap();
    calls
        .observe(&frame("wrong", "mx_ask", json!({"text":"b"})))
        .unwrap();
    calls
        .observe(&frame("different", "mx_report_status", args.clone()))
        .unwrap();
    assert_eq!(calls.next(true), Ok(None));
    calls.observe(&request).unwrap();
    let mut stale = request.clone();
    stale["params"]["update"]["status"] = json!("cancelled");
    calls.observe(&stale).unwrap();
    assert_eq!(calls.next(true), Ok(None));
    calls.observe(&frame("q1", "mx_ask", args.clone())).unwrap();
    calls.observe(&frame("q2", "mx_ask", args)).unwrap();
    assert_eq!(calls.next(true), Err(Error::Uncertain));
    assert_eq!(
        calls.observe(&frame("q1", "mx_ask", json!({"text":"altered"}))),
        Err(Error::Policy)
    );
}

#[test]
fn image_selection_matches_an_authenticated_acp_tool_call() {
    let tool = "mx_images";
    let mut calls = Calls::default();
    for (i, args) in [
        json!({"action":"list"}),
        json!({"action":"show","images":[{"id":"a".repeat(64)}]}),
    ]
    .into_iter()
    .enumerate()
    {
        let id = format!("images-{i}");
        calls.observe(&frame(&id, tool, args.clone())).unwrap();
        assert_eq!(calls.next(true), Ok(None));
        calls
            .receive(json!(i), tool.into(), args.clone(), 128)
            .unwrap();
        assert_eq!(
            calls.next(true),
            Ok(Some(Event::Call {
                id: format!("mcp.{id}"),
                name: tool.into(),
                args
            }))
        );
        assert_eq!(calls.reply(&format!("mcp.{id}")), Ok(json!(i)));
    }
}
