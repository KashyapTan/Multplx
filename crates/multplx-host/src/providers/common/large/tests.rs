use super::*;
use serde_json::json;

fn codex_result(item: Value) -> Vec<u8> {
    serde_json::to_vec(&json!({"method":"item/completed",
        "params":{"threadId":"thread","turnId":"turn","item": item}}))
    .unwrap()
}

fn live_cursor(bytes: &[u8]) -> Result<Value> {
    cursor(bytes, None)
}

fn acp(update: Value) -> Vec<u8> {
    serde_json::to_vec(&json!({"jsonrpc":"2.0","method":"session/update",
        "params":{"sessionId":"saved","update":update}}))
    .unwrap()
}

#[test]
fn projects_only_declared_output_fields_and_preserves_error_and_audience() {
    let image = "A".repeat(MAX_FRAME_BYTES + 8);
    let raw = codex_result(
        json!({"id":"abc","type":"mcpToolCall","server":"s","tool":"t",
        "status":"completed","environmentId":"local","arguments":{"data":"arg"},"result":{
            "isError":true,"structuredContent":{"rows":"x".repeat(MAX_FRAME_BYTES)},
            "content":[{"type":"text","text":"x".repeat(MAX_FRAME_BYTES)},
            {"type":"image","mimeType":"image/png","data":image,"annotations":{"audience":["assistant"]}},
            {"type":"resource","resource":{"mimeType":"image/gif","blob":"raw"}}]
        }}),
    );
    let v = codex(&raw).unwrap();
    let p = &v["params"];
    assert_eq!(p["threadId"], "thread");
    assert_eq!(p["turnId"], "turn");
    let item = &p["item"];
    assert_eq!(item["id"], "abc");
    assert_eq!(item["server"], "s");
    assert_eq!(item["tool"], "t");
    assert_eq!(item["environmentId"], "local");
    assert_eq!(item["arguments"]["data"], "arg");
    assert_eq!(item["result"]["isError"], true);
    assert!(item["result"].get("structuredContent").is_none());
    let parts = &item["result"]["content"];
    assert!(parts[0].get("text").is_none());
    assert_eq!(parts[1]["data"], image);
    assert_eq!(parts[1]["annotations"]["audience"], json!(["assistant"]));
    assert_eq!(parts[2]["resource"]["blob"], "raw");
}

#[test]
fn raw_output_updates_never_lose_refusal_or_revive_an_earlier_image() {
    let raw = acp(
        json!({"sessionUpdate":"tool_call_update","toolCallId":"t","status":"completed",
        "rawInput":{"args":{"data":"sensitive"}},"_meta":{"reportsWrite":true},
        "rawOutput":{"rejected":true,"permissionDenied":true,"exitCode":1,"isError":null,
            "error":"x".repeat(MAX_FRAME_BYTES)},
        "content":[{"type":"content","content":{"type":"image","mimeType":"image/jpeg","data":"base64"}}]}),
    );
    let v = live_cursor(&raw).unwrap();
    let update = &v["params"]["update"];
    assert_eq!(update["toolCallId"], "t");
    assert_eq!(update["status"], "completed");
    assert_eq!(update["rawInput"]["args"]["data"], "sensitive");
    assert_eq!(update["_meta"]["reportsWrite"], true);
    assert_eq!(update["content"][0]["content"]["data"], "base64");
    let out = &update["rawOutput"];
    assert_eq!(out["rejected"], true);
    assert_eq!(out["permissionDenied"], true);
    assert_eq!(out["exitCode"], 1);
    assert!(out.get("isError").unwrap().is_null());
    assert!(!out["error"].is_null());
    assert!(v.to_string().len() < 1024);

    let update = |output| {
        acp(json!({"sessionUpdate":"tool_call_update","toolCallId":"t","rawOutput":output}))
    };
    let v = live_cursor(&update(json!("x".repeat(MAX_FRAME_BYTES)))).unwrap();
    assert!(!v["params"]["update"]["rawOutput"].is_null());
    let v = live_cursor(&update(
        json!({"type":"image","mimeType":"image/png","data":"a".repeat(MAX_FRAME_BYTES)}),
    ))
    .unwrap();
    assert_eq!(
        v["params"]["update"]["rawOutput"]["data"]
            .as_str()
            .unwrap()
            .len(),
        MAX_FRAME_BYTES
    );
}

#[test]
fn claude_retains_every_tool_id_and_keeps_non_display_data_private() {
    let frame = json!({"type":"user","session_id":"saved","uuid":"uuid","isSynthetic":true,
    "parent_tool_use_id":null,"tool_use_result":"echo".repeat(MAX_FRAME_BYTES/4),
    "message":{"content":[
        {"type":"tool_result","tool_use_id":"a","is_error":false,"content":[
            {"type":"image","source":{"type":"base64","media_type":"image/webp","data":"encoded"}}]},
        {"type":"tool_result","tool_use_id":"b","is_error":true,"content":"x".repeat(MAX_FRAME_BYTES)}
    ]}});
    let v = claude(&serde_json::to_vec(&frame).unwrap()).unwrap();
    assert_eq!(v["session_id"], "saved");
    assert_eq!(v["isSynthetic"], true);
    assert_eq!(v["uuid"], "uuid");
    assert!(v["tool_use_result"].is_null());
    let content = &v["message"]["content"];
    assert_eq!(content[0], frame["message"]["content"][0]);
    assert_eq!(content[1]["tool_use_id"], "b");
    assert_eq!(content[1]["is_error"], true);
    assert!(v.to_string().len() < 1024);
}

#[test]
fn oversized_and_aggregate_image_limits_never_produce_truncated_base64() {
    let mut budget = display::Budget::default();
    let raw = serde_json::value::RawValue::from_string(format!(
        "\"{}\"",
        "A".repeat(crate::media::MAX_IMAGE_BYTES.div_ceil(3) * 4)
    ))
    .unwrap();
    for _ in 0..2 {
        let value = budget.project(&raw, Display::Image).unwrap();
        assert_eq!(value.as_str().unwrap().len(), raw.get().len() - 2);
    }
    assert_eq!(budget.project(&raw, Display::Image).unwrap(), "");
    let mut over = display::Budget::default();
    let raw = serde_json::value::RawValue::from_string(format!(
        "\"{}\"",
        "A".repeat(raw.get().len() + 512)
    ))
    .unwrap();
    assert_eq!(over.project(&raw, Display::Image).unwrap(), "");
}

#[test]
fn malformed_duplicate_control_and_out_of_scope_frames_fail_closed() {
    for frame in [
        r#"{"method":"item/completed","method":"item/started","params":{}}"#,
        r#"{"id":0,"method":"item/completed","params":{"item":{"type":"imageGeneration","result":"x"}}}"#,
        r#"{"method":"item/completed","params":{"item":{"id":"a","id":"b","type":"imageGeneration","result":"x"}}}"#,
        r#"{"method":"item/completed","params":{"item":{"type":"mcpToolCall","result":{"isError":true,"isError":false}}}}"#,
        r#"{"method":"item/completed","params":{"item":{"type":"mcpToolCall","result":{"content":["x",]}}}}"#,
        r#"{"method":"item/completed","params":{"item":{"type":"imageGeneration","result":"x"}}"#,
        r#"{"method":"item/completed","params":{"item":{"type":"imageGeneration","result":"x"}}}{}"#,
        r#"{"method":"item/commandExecution/requestApproval","params":{"item":{"type":"imageGeneration","result":"x"}}}"#,
        r#"{"method":"item/started","params":{"item":{"type":"imageGeneration","result":"x"}}}"#,
    ] {
        assert_eq!(codex(frame.as_bytes()), Err(Error::Oversize));
    }
    let raw = codex_result(
        json!({"type":"mcpToolCall","id":"i","result":{"content":[]},"arguments":"a".repeat(MAX_FRAME_BYTES)}),
    );
    assert_eq!(codex(&raw), Err(Error::Oversize));
    assert_eq!(claude(br#"{"type":"control_request","message":{"content":[{"type":"tool_result","content":"x"}]}}"#),Err(Error::Oversize));
    assert_eq!(live_cursor(br#"{"jsonrpc":"2.0","id":"p","method":"session/request_permission","params":{"update":{"sessionUpdate":"tool_call_update","content":[]}}}"#),Err(Error::Oversize));
}

#[test]
fn history_ignores_no_ordinary_message_or_unmatched_rpc() {
    let history = |item| {
        serde_json::to_vec(&json!({"id":3,"result":{"data":[{"id":"prior","status":"completed","itemsView":"full","items":[item]}],"nextCursor":null}})).unwrap()
    };
    let ordinary = history(json!({"type":"agentMessage","text":"x".repeat(MAX_FRAME_BYTES)}));
    assert!(super::history(&ordinary, 3).is_err());
    let data = history(
        json!({"type":"commandExecution","status":"inProgress","aggregatedOutput":"x".repeat(MAX_FRAME_BYTES)}),
    );
    assert!(super::history(&data, 2).is_err());
    let (compact, original) = super::history(&data, 3).unwrap();
    assert!(compact.to_string().len() < 512);
    assert!(original.len() > MAX_FRAME_BYTES);
    assert_eq!(
        compact["result"]["data"][0]["items"][0]["status"],
        "inProgress"
    );
}

#[test]
fn clearing_a_prior_acp_image_survives_a_spent_content_budget() {
    let rows =
        vec![json!({"type":"content","content":{"type":"text","text":"x".repeat(4096)}}); 300];
    let bytes = acp(
        json!({"toolCallId":"clear","sessionUpdate":"tool_call_update","status":"completed","content":rows,"rawOutput":[]}),
    );
    let projected = live_cursor(&bytes).unwrap();
    assert_eq!(projected["params"]["update"]["rawOutput"], json!([]));
    assert!(projected.to_string().len() < 64 * 1024);
}

#[test]
fn history_binds_large_typed_attachments_without_decoding_them_for_display() {
    let urls = vec![
        json!({"type":"image","url":format!("data:image/png;base64,{}", "A".repeat(600*1024))});
        2
    ];
    let data = serde_json::to_vec(&json!({"id":2,"result":{"data":[{
        "id":"earlier","status":"completed","itemsView":"full","items":[
            {"type":"userMessage","id":"first","content":urls}
        ]}],"nextCursor":null}}))
    .unwrap();
    let (page, original) = history(&data, 2).unwrap();
    assert!(page.to_string().len() < 512);
    assert!(original.len() > MAX_FRAME_BYTES);
}

#[test]
fn historical_acp_chunks_are_scoped_and_cannot_become_live_output() {
    let bytes = acp(
        json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"a".repeat(MAX_FRAME_BYTES)}}),
    );
    assert_eq!(cursor(&bytes, None), Err(Error::Oversize));
    assert_eq!(cursor(&bytes, Some("other")), Err(Error::Stale));
    let historical = cursor(&bytes, Some("saved")).unwrap();
    assert_eq!(historical["params"]["sessionId"], "saved");
    assert!(historical["params"]["update"]["content"].is_null());
    assert_eq!(cursor(br#"{"jsonrpc":"2.0","id":"p","method":"session/request_permission","params":{"sessionId":"saved"}}"#,Some("saved")), Err(Error::Oversize));
}

#[test]
fn metadata_limits_offer_recovery_only_for_the_matching_saved_session() {
    let bytes = acp(json!({"sessionUpdate":"tool_call_update","toolCallId":"t",
        "rawInput":{"payload":"x".repeat(MAX_FRAME_BYTES)},"content":[]}));
    assert_eq!(cursor(&bytes, Some("saved")), Err(Error::ResumeOversize));
    assert_eq!(cursor(&bytes, None), Err(Error::Oversize));
    assert_eq!(cursor(&bytes, Some("wrong")), Err(Error::Stale));

    let turns = json!([{"id":"previous","items":[{"type":"functionCallOutput",
        "output":[{"type":"input_image","image_url":"A".repeat(MAX_FRAME_BYTES)}]}]}]);
    let page = |metadata| {
        serde_json::to_vec(&json!({"id":42,"result":{
            "data":turns, "nextCursor":null,"metadata":metadata
        }}))
        .unwrap()
    };
    let bytes = page("x".repeat(MAX_FRAME_BYTES));
    assert_eq!(history(&bytes, 42), Err(Error::ResumeOversize));
    assert_eq!(history(&bytes, 43), Err(Error::Oversize));
    let bytes = page(String::new());
    let (compact, original) = history(&bytes, 42).unwrap();
    assert!(compact["result"]["data"][0]["items"][0]["output"].is_null());
    assert!(original.len() > MAX_FRAME_BYTES);
}
