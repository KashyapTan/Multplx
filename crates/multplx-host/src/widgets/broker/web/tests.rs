use super::*;
use serde_json::json;
use ureq::http::Response;

fn response(status: u16, mime: &str, data: impl Into<Vec<u8>>) -> Response<ureq::Body> {
    Response::builder()
        .status(status)
        .header("content-type", mime)
        .body(ureq::Body::builder().data(data))
        .unwrap()
}

#[test]
fn public_destinations_are_plain_canonical_credential_free_and_direct() {
    for valid in [
        "https://api.example.org/weather?city=denver",
        "https://api.example.org/v1/forecast?latitude=50.2&longitude=-89.5&daily=max,min",
        "https://data.example.org/",
        "https://data.example.org/v1/current.json",
    ] {
        validate_source(valid).unwrap();
    }
    for invalid in [
        "file:///etc/hosts",
        "http://example.org/",
        "https://127.0.0.1/",
        "https://[::1]/",
        "https://127.1/",
        "https://2130706433/",
        "https://user@example.org/a",
        "https://example.org:443/",
        "https://example.org:9443/",
        "https://printer.local/",
        "https://localhost/",
        "https://metadata.google.internal/",
        "https://127.0.0.1.nip.io./",
        "https://EXAMPLE.org/",
        "https://example.org",
        "https://éxample.org/",
        "https://example.org/a/../b",
        "https://example.org//x",
        "https://example.org/%2e",
        "https://example.org/a#x",
        "https://example.org/?k=a&k=b",
        "https://example.org/a?token=test",
        "https://example.org/?api-key=private",
        "https://example.org/?accessKey=private",
        "https://example.org/?sig=private",
        "https://example.org/?url=https://example.com",
        "https://example.org/?bad",
        "https://example.org/?q=%2F",
        "https://example.org/Authorization/private",
        "https://example.org/12345678901234567890123456789012.json",
    ] {
        assert!(validate_source(invalid).is_err(), "{invalid}");
    }
    assert!(validate_source(&format!("https://example.org/{}", "a/".repeat(120))).is_err());
    let agent = library::mcp::widget_agent();
    assert!(agent.config().https_only());
    assert_eq!(agent.config().max_redirects(), 0);
    assert!(agent.config().proxy().is_none());
    // The production resolver rejects the actual destination before opening
    // a socket, independently of the manifest validation above.
    assert!(matches!(
        agent.get("https://127.0.0.1/").call(),
        Err(ureq::Error::HostNotFound)
    ));
    assert!(
        fetch(
            "https://localhost/",
            &|| false,
            &Cell::new(Dispatch::Checking)
        )
        .unwrap_err()
        .stop
    );
    assert!(
        fetch(
            "https://data.example.org/",
            &|| true,
            &Cell::new(Dispatch::Checking)
        )
        .is_err()
    );
}

#[test]
fn public_json_has_bounded_structure_size_status_and_backoff() {
    let decode_body = |data: String| decode(response(200, "application/json; charset=utf-8", data));
    assert_eq!(
        decode_body(r#"{"rows":[1,2]}"#.to_owned()).unwrap(),
        (json!({"rows":[1,2]}), 300)
    );
    for bad in [
        "[1".to_owned(),
        "null".to_owned(),
        "[]".repeat(MAX_JSON),
        format!("{}0{}", "[".repeat(17), "]".repeat(17)),
        json!(vec![0; 8193]).to_string(),
        json!({"fields":[{"access_token":"sample"}]}).to_string(),
    ] {
        assert!(decode_body(bad).is_err());
    }
    assert!(decode(response(200, "text/html", "{}")).is_err());
    for status in [301, 302, 401, 403, 404] {
        let error = decode(response(
            status,
            "application/json",
            "private upstream body",
        ))
        .unwrap_err();
        assert!(error.stop);
        assert!(!error.message.contains("private upstream"));
    }
    for status in [429, 503] {
        let mut reply = response(status, "application/json", "{}");
        reply
            .headers_mut()
            .insert("retry-after", "7200".parse().unwrap());
        assert_eq!(decode(reply).unwrap_err().after, 7200);
    }
    assert!(
        !decode(response(500, "application/json", "{}"))
            .unwrap_err()
            .stop
    );
}

#[test]
fn arbitrary_public_array_data_is_preserved_at_the_size_boundary() {
    let data = json!([{"metric": "a", "samples":[true, null, -1.25]}]);
    let mut exact = data.to_string();
    exact.push_str(&" ".repeat(MAX_JSON - exact.len()));
    assert_eq!(
        decode(response(200, "application/json", exact.clone())).unwrap(),
        (data, 300)
    );
    exact.push(' ');
    assert!(decode(response(200, "application/json", exact)).is_err());
}
