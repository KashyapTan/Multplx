use multplx_host::tools::{Mcp, McpEvent, mcp_result, schemas};
use serde_json::json;

#[test]
fn embedded_sdk_uses_role_schemas_and_preserves_request_identity() {
    let tools = schemas("researcher");
    let mut mcp = Mcp::default();
    let mut init = json!({"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"unknown"}});
    let list = json!({"jsonrpc":"2.0","id":2,"method":"tools/list"});
    let ready = json!({"jsonrpc":"2.0","method":"notifications/initialized"});
    let McpEvent::Reply(early) = mcp.receive(list.clone(), &tools).unwrap() else {
        panic!()
    };
    assert_eq!(early["error"]["code"], -32002);
    assert!(mcp.receive(ready.clone(), &tools).is_err());
    let McpEvent::Reply(unsupported) = mcp.receive(init.clone(), &tools).unwrap() else {
        panic!()
    };
    assert_eq!(unsupported["error"]["code"], -32602);
    init["params"]["protocolVersion"] = json!("2025-11-25");
    let McpEvent::Reply(result) = mcp.receive(init, &tools).unwrap() else {
        panic!()
    };
    assert_eq!(result["result"]["protocolVersion"], "2025-11-25");
    assert_eq!(mcp.receive(ready, &tools).unwrap(), McpEvent::Notification);
    let McpEvent::Reply(result) = mcp.receive(list, &tools).unwrap() else {
        panic!()
    };
    assert_eq!(result["result"]["tools"], json!(tools));
    let call = json!({"jsonrpc":"2.0","method":"tools/call","id":"rpc-1","params":{"name":"mx_ask","arguments":{"text":"Which?"}}});
    assert_eq!(
        mcp.receive(call, &tools).unwrap(),
        McpEvent::Call {
            id: json!("rpc-1"),
            name: "mx_ask".into(),
            args: json!({"text":"Which?"})
        }
    );
    let result = mcp_result(json!("rpc-1"), json!({"status":"saved"}), false);
    assert_eq!(result["id"], "rpc-1");
    assert_eq!(
        result["result"]["content"][0]["text"],
        r#"{"status":"saved"}"#
    );
    assert_eq!(
        mcp_result(json!(1), json!("denied"), true)["result"]["isError"],
        true
    );
    for (method, code) in [("tools/call", -32602), ("unavailable", -32601)] {
        let msg = json!({"jsonrpc":"2.0","method":method,"id":5,"params":{"name":"mx_approve"}});
        let McpEvent::Reply(reply) = mcp.receive(msg, &tools).unwrap() else {
            panic!()
        };
        assert_eq!(reply["error"]["code"], code);
    }
}

#[test]
fn malformed_requests_cannot_call_tools() {
    let mut mcp = Mcp::default();
    for msg in [
        json!({"jsonrpc":"2.0","id":1,"result":{}}),
        json!({"jsonrpc":"1.0","method":"ping","id":3}),
        json!({"jsonrpc":"2.0","method":"ping","id":null}),
        json!({"jsonrpc":"2.0","method":"ping","id":{}}),
        json!({"jsonrpc":"2.0","method":"tools/call","params":{"name":"mx_inspect"}}),
    ] {
        assert!(mcp.receive(msg, &[]).is_err());
    }
    assert!(matches!(
        mcp.receive(json!({"jsonrpc":"2.0","method":"ping","id":2}), &[]),
        Ok(McpEvent::Reply(_))
    ));
}
