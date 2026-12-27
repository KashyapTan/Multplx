use super::*;

fn page(
    tmp: &tempfile::TempDir,
    server: &Server,
    query: Option<&str>,
    cursor: Option<&str>,
) -> Result<Value, String> {
    invoke(
        tmp.path(),
        ("id", "rev", None),
        server,
        Request::List { query, cursor },
        &|| false,
        &|| Ok(()),
    )
    .map(|output| output.value)
}

#[test]
fn small_and_medium_catalogs_use_the_same_bounds() {
    for count in [10, 100, 500] {
        let (tmp, server) = fixture(&["--large", "61", &count.to_string()]);
        let mut cursor = None;
        let mut total = 0;
        loop {
            let view = page(&tmp, &server, Some("read_"), cursor.as_deref()).unwrap();
            assert_eq!(view["total"], count);
            assert!(view["unavailable"].as_array().unwrap().is_empty());
            total += view["tools"].as_array().unwrap().len();
            cursor = view["next_cursor"].as_str().map(str::to_owned);
            if cursor.is_none() {
                break;
            }
            assert!(total < count);
        }
        assert_eq!(total, count);
    }
}

#[test]
fn large_catalog_walks_every_page_and_calls_a_late_selection() {
    let (tmp, server) = fixture(&["--large", "79"]);
    let mut cursor = None;
    let mut count = 0;
    let mut unavailable = vec![];
    let mut last = None;
    loop {
        let view = page(&tmp, &server, None, cursor.as_deref()).unwrap();
        assert!(view.to_string().len() <= LIMIT);
        assert_eq!(view["total"], 1003);
        for tool in view["tools"].as_array().unwrap() {
            assert_eq!(tool["name"], format!("read_{count}"));
            last = Some(tool.clone());
            count += 1;
        }
        for row in view["unavailable"].as_array().unwrap() {
            unavailable.push(row["name"].as_str().unwrap().to_owned());
        }
        if view["next_cursor"].is_null() {
            assert_eq!(view["status"], "complete");
            break;
        }
        assert_eq!(view["status"], "partial");
        let next = view["next_cursor"].as_str().unwrap();
        assert_ne!(cursor.as_deref(), Some(next));
        cursor = Some(next.to_owned());
    }
    assert_eq!(count, 1001);
    assert_eq!(unavailable, ["huge", "unsupported"]);
    let filtered = page(&tmp, &server, Some("READ_1000"), None).unwrap();
    assert_eq!(filtered["tools"], json!([last.unwrap()]));
    let digest = filtered["tools"][0]["schema_digest"].as_str().unwrap();
    let args = json!({"word":"confirmed"});
    let call = Some(("read_1000", &args, digest));
    let called = tmp.path().join("called");
    assert!(run_test(&tmp, &server, Some(("read_1000", &json!({}), digest))).is_err());
    fs::write(tmp.path().join("changed"), []).unwrap();
    assert_eq!(run_test(&tmp, &server, call).unwrap_err(), CHANGED);
    assert!(!called.exists());
    fs::remove_file(tmp.path().join("changed")).unwrap();
    assert_eq!(
        run_test(&tmp, &server, call).unwrap()["content"][0]["text"],
        "confirmed"
    );
    assert_eq!(fs::read_to_string(called).unwrap(), "called\n");
}

#[test]
fn single_large_frame_and_stale_continuations_keep_the_grant_boundary() {
    let (tmp, server) = fixture(&["--large", "1001"]);
    let view = page(&tmp, &server, None, None).unwrap();
    let token = view["next_cursor"].as_str().unwrap();
    let digest = view["tools"][0]["schema_digest"].as_str().unwrap();
    let next = page(&tmp, &server, None, Some(token)).unwrap();
    let index = view["tools"].as_array().unwrap().len();
    assert_eq!(next["tools"][0]["name"], format!("read_{index}"));
    assert_eq!(
        page(&tmp, &server, Some("read"), Some(token)).unwrap_err(),
        CHANGED
    );
    fs::write(tmp.path().join("changed"), []).unwrap();
    assert_eq!(page(&tmp, &server, None, Some(token)).unwrap_err(), CHANGED);
    // A duplicate after the selected tool invalidates the entire call.
    fs::write(tmp.path().join("duplicate"), []).unwrap();
    let args = json!({"word":"private"});
    let err = run_test(&tmp, &server, Some(("read_0", &args, digest))).unwrap_err();
    assert!(err.contains("duplicate"));
    assert!(!tmp.path().join("called").exists());
}

#[test]
fn only_list_and_correlated_calls_get_extra_wire_space_and_large_structures_stay_bounded() {
    use super::super::catalog::{decode, frame};
    assert_eq!(frame(&json!({"method":"tools/call"})), FRAME);
    assert_eq!(frame(&json!({"method":"initialize"})), FRAME);
    assert_eq!(
        frame(&json!({"method":"tools/call","id":5})),
        output::CALL_FRAME
    );
    assert!(frame(&json!({"method":"tools/list"})) > FRAME);
    assert_eq!(decode(&vec![b','; FRAME + 1]).unwrap_err(), TOO_LARGE);
    let text = json!({"text":"\",,,".repeat(FRAME/3)});
    assert_eq!(decode(text.to_string().as_bytes()).unwrap(), text);
    let large = tool_result(
        json!({"content":[{"type":"text","text":"x".repeat(LIMIT)}]}).into(),
        &[],
    )
    .unwrap();
    assert_eq!(large.value["isError"], false);
    assert!(large.value["warning"].is_string());
    assert!(large.value.to_string().len() < LIMIT);
}
