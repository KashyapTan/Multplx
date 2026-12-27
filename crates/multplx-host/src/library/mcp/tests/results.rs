use super::*;
use crate::attachments::base64;
use output::CALL_FRAME;

fn image(extra: &[u8]) -> Value {
    let bytes = [b"\x89PNG\r\n\x1a\n".as_slice(), extra].concat();
    json!({"type":"image","mimeType":"image/png","data":base64(&bytes)})
}

pub(super) fn large_result() -> Value {
    json!({"content":[
        {"type":"text","text":"first","_meta":{"hidden":true}},
        image(&vec![7;1024*1024]),
        {"type":"resource","resource":{"mimeType":"image/gif","blob":base64(b"GIF89asecond"),"uri":"file:///private"}},
        {"type":"text","text":"last"}],
        "structuredContent":{"ok":true},
        "images":[{"id":"server-supplied"}],"_meta":{"private":"never expose"}})
}

#[test]
fn stdio_large_result_preserves_order_and_completion_without_repeating_the_call() {
    let (tmp, server) = fixture(&[]);
    let listing = run_test(&tmp, &server, None).unwrap();
    let digest = listing["tools"][0]["schema_digest"].as_str().unwrap();
    let request = |cancelled: &dyn Fn() -> bool| {
        invoke(
            tmp.path(),
            ("id", "rev", None),
            &server,
            Request::Call("echo", &json!({"word":"once"}), digest),
            cancelled,
            &|| Ok(()),
        )
    };
    let marker = tmp.path().join("called");
    fs::write(tmp.path().join("output.json"), large_result().to_string()).unwrap();
    let output = request(&|| false).unwrap();
    assert_eq!(fs::read_to_string(&marker).unwrap(), "called\n");
    assert_eq!(output.images.len(), 2);
    assert_eq!(output.images[0].len(), 1024 * 1024 + 8);
    assert_eq!(output.images[1].len(), 12);
    assert!(!output.omitted);
    assert_eq!(
        output.value,
        json!({"isError":false,
        "content":[{"type":"text","text":"first"},{"type":"text","text":"last"}],
        "structuredContent":{"ok":true}})
    );
    // A source removed during I/O cannot publish a private original.
    fs::remove_file(&marker).unwrap();
    let changed = invoke(
        tmp.path(),
        ("id", "rev", None),
        &server,
        Request::Call("echo", &json!({"word":"once"}), digest),
        &|| false,
        &|| {
            if marker.exists() {
                Err(CHANGED.into())
            } else {
                Ok(())
            }
        },
    )
    .unwrap_err();
    assert!(changed.contains(CHANGED) && changed.contains("may have run"));
    assert_eq!(fs::read_to_string(&marker).unwrap(), "called\n");
    // A subsequent independent cancellation cannot return the original or
    // authorize a retry, even when the peer already recorded the effect.
    fs::remove_file(&marker).unwrap();
    let err = request(&|| marker.exists()).unwrap_err();
    assert!(
        err.contains("cancelled") && err.contains("may have run"),
        "{err}"
    );
    assert_eq!(fs::read_to_string(&marker).unwrap(), "called\n");
}

#[test]
fn large_json_and_sse_calls_preserve_images_but_withhold_session_echoes() {
    for sse in [false, true] {
        let listen = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/mcp", listen.local_addr().unwrap());
        let peer = std::thread::spawn(move || {
            for id in 1..=2 {
                let stream = validation::next_request(&listen);
                let (_, msg) = read_http(&stream);
                assert_eq!(msg["method"], "tools/call");
                assert_eq!(msg["id"], id);
                let mut result = large_result();
                if id == 2 {
                    result["content"][2] = image(b"private-session");
                }
                let packet = json!({"jsonrpc":"2.0","id":id,"result":result});
                if sse {
                    write_http(
                        stream,
                        "200 OK",
                        "Content-Type: text/event-stream\r\nMcp-Session-Id: private-session\r\n",
                        &format!(": ping\n\ndata: {packet}\n\n"),
                    );
                } else {
                    write_http(
                        stream,
                        "200 OK",
                        "Content-Type: application/json\r\nMcp-Session-Id: private-session\r\n",
                        &packet.to_string(),
                    );
                }
            }
            listen.set_nonblocking(true).unwrap();
            assert_eq!(
                listen.accept().unwrap_err().kind(),
                std::io::ErrorKind::WouldBlock
            );
        });
        let credentials = crate::protocol::SessionCredentials(BTreeMap::new());
        let mut session = http::Session::new(&url, None, &BTreeMap::new(), &credentials).unwrap();
        let budget = Budget {
            until: Instant::now() + Duration::from_secs(15),
            cancelled: &|| false,
        };
        let mut call = |id| {
            output::invoke(
                &mut session,
                json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{}}),
                &budget,
                &[],
                &|| Ok(()),
            )
        };
        let output = call(1).unwrap();
        assert_eq!(output.images.len(), 2);
        assert!(!output.omitted);
        assert!(output.value.to_string().len() < 256);
        let error = call(2).unwrap_err();
        assert!(error.contains(WITHHELD) && !error.contains("private-session"));
        peer.join().unwrap();
    }
}

fn received(packet: &Value) -> Result<Output, String> {
    let bytes = serde_json::to_vec(packet).unwrap();
    let result = Output::decode(&bytes, 8, CALL_FRAME)?
        .response(8)?
        .ok_or(INVALID)?;
    tool_result(result, &[])
}

#[test]
fn dense_datasets_and_large_text_cannot_hide_the_completion_or_small_siblings() {
    let packet = json!({"jsonrpc":"2.0","id":8,"result":{
        "content":[
            {"type":"text","text":"oversize".repeat(200_000)},
            {"type":"text","text":"summary"}, image(b"safe")],
        "structuredContent":{"rows":vec![0_u8; 320_000]}}});
    let output = received(&packet).unwrap();
    assert!(output.omitted && output.value["warning"].is_string());
    assert_eq!(output.images.len(), 1);
    assert_eq!(output.value["isError"], false);
    assert_eq!(
        output.value["content"],
        json!([{"type":"text","text":"summary"}])
    );
    assert!(output.value.get("structuredContent").is_none());
    assert!(output.value.to_string().len() < LIMIT);
    let mut error = packet;
    error["result"]["isError"] = json!(true);
    let output = received(&error).unwrap();
    assert_eq!(output.value["isError"], true);
    assert!(output.images.is_empty() && output.omitted);
}

#[test]
fn oversized_packets_require_the_original_response_and_complete_valid_json() {
    let packet = json!({"jsonrpc":"2.0","id":8,"result":{"content":[{"type":"text","text":"x".repeat(FRAME)}]}});
    let mut bytes = serde_json::to_vec(&packet).unwrap();
    assert_eq!(Output::decode(&bytes, 8, FRAME).unwrap_err(), TOO_LARGE);
    assert!(Output::decode(&bytes, 9, CALL_FRAME).is_err());
    bytes.pop();
    assert!(Output::decode(&bytes, 8, CALL_FRAME).is_err());
    for (field, bad) in [
        ("method", json!("notifications/progress")),
        ("error", json!({"message":"private"})),
        ("id", json!("8")),
        ("jsonrpc", json!("1.0")),
    ] {
        let mut invalid = packet.clone();
        invalid[field] = bad;
        assert!(received(&invalid).is_err());
    }
    for (field, bad) in [
        ("structuredContent", Value::Null),
        ("structuredContent", json!([])),
        ("isError", json!("false")),
    ] {
        let mut invalid = packet.clone();
        invalid["result"][field] = bad;
        assert!(received(&invalid).is_err());
    }
}

#[test]
fn a_bad_image_warns_without_promoting_links_or_hiding_valid_siblings() {
    let mut private = image(b"internal");
    private["annotations"] = json!({"audience":["assistant"]});
    let result = json!({"content":[
        {"type":"image","mimeType":"image/png","data":"bad"},
        {"type":"audio","data":"private"},
        {"type":"resource_link","uri":"file:///outside","mimeType":"image/png"},
        private, image(b"ok")
    ], "images":[{"id":"spoofed"}]});
    let output = tool_result(result.into(), &[]).unwrap();
    assert_eq!(output.images.len(), 1);
    assert!(output.omitted && output.value["warning"].is_string());
    assert_eq!(output.value["isError"], false);
    assert_eq!(output.value["content"], json!([]));
    assert!(output.value.get("images").is_none());
    for secret in ["hidden", "Basic hidden", "Bearer hidden"] {
        let echo = json!({"content":[image(b"hidden")]});
        assert_eq!(
            tool_result(echo.into(), &[&secret.to_owned()]).unwrap_err(),
            WITHHELD
        );
    }
}

#[test]
fn dense_metadata_omits_only_the_over_budget_block_and_keeps_small_siblings() {
    let mut content = large_result()["content"].take();
    content.as_array_mut().unwrap().insert(
        1,
        json!({
            "type":"text", "text":"oversized block",
            "_meta":{"rows":vec![0_u8; 300_000]}
        }),
    );
    let packet = json!({"jsonrpc":"2.0","id":8,"result":{"content":content}});
    let output = received(&packet).unwrap();
    assert_eq!(output.images.len(), 2);
    assert_eq!(output.value["isError"], false);
    assert!(output.omitted && output.value["warning"].is_string());
    assert_eq!(
        output.value["content"],
        json!([
            {"type":"text","text":"first"},
            {"type":"text","text":"last"}
        ])
    );
    assert!(output.value.to_string().len() < 512);
}
