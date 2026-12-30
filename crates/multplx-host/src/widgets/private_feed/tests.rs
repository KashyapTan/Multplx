use super::*;
use serde_json::json;
use std::cell::Cell;
use ureq::{Body, http::Method};

const URL: &str = "https://api.example.org/v1/metrics";
const JSON: &str = "application/json; charset=utf-8";

fn sample() -> String {
    "a".repeat(19)
}

fn response(status: u16, mime: &str, data: impl Into<Vec<u8>>) -> Response<Body> {
    Response::builder()
        .status(status)
        .header("content-type", mime)
        .body(Body::builder().data(data))
        .unwrap()
}

fn project(reply: Response<Body>, bearer: &str) -> Result<Value, ()> {
    read_with(URL, &["n".into()], bearer, &|| false, |_| Ok(reply))
}

fn rejected(data: impl Into<Vec<u8>>) -> bool {
    project(response(200, JSON, data), &sample()).is_err()
}

// Host unit fixtures traverse the real private command, claim, worker and
// outbound request construction. Substitute only the final HTTP exchange.
pub(super) fn private_https_response(request: Request<()>) -> ResponseResult {
    let auth = request.headers().get("authorization").ok_or(())?;
    if request.method() != Method::GET
        || !auth.is_sensitive()
        || auth.as_bytes() != format!("Bearer {}", "x".repeat(23)).as_bytes()
    {
        return Err(());
    }
    let code = match request.uri().to_string().as_str() {
        "https://api.example.org/v1/status" => 200,
        "https://api.example.org/v1/denied" => 403,
        _ => return Err(()),
    };
    Ok(response(code, JSON, "{}"))
}

#[test]
fn private_https_fixture_fails_closed_for_every_other_recipient_or_input() {
    let url = "https://api.example.org/v1/status";
    let bearer = "x".repeat(23);
    assert!(status(url, &bearer, &|| false) == Status::Succeeded);
    assert!(status(url, &sample(), &|| false) == Status::Unavailable);
    assert!(status(URL, &bearer, &|| false) == Status::Unavailable);
    assert!(status(url, &bearer, &|| true) == Status::Unavailable);
    assert!(status("https://api.example.org/v1/denied", &bearer, &|| false) == Status::Failed);
}

#[test]
fn only_canonical_public_https_and_approved_selectors_are_dispatchable() {
    let fields = ["n".into()];
    assert!(validate(URL, &fields));
    for invalid in [
        "http://example.org/",
        "https://localhost/",
        "https://10.0.0.1/",
        "https://[::1]/",
        "https://metadata.google.internal/",
        "https://user@example.org/",
        "https://example.org:443/",
        "https://example.org:9443/",
        "https://EXAMPLE.org/a",
        "https://example.org/a/../b",
        "https://example.org/%2f",
        "https://example.org/a#b",
        "https://example.org/a?q=1",
        "https://example.org/a?",
        "https://example.org/secret",
    ] {
        assert!(!validate(invalid, &fields));
    }
    assert!(valid_fields(&["b_2".into(), "B_2".into(), "n".repeat(32)]));
    assert!(valid_fields(
        &(0..8).map(|i| format!("f{i}")).collect::<Vec<_>>()
    ));
    for invalid in [
        vec![],
        vec!["".into()],
        vec!["1x".into()],
        vec!["a.b".into()],
        vec!["__proto__".into()],
        vec!["name".into(), "name".into()],
        vec!["n".repeat(33)],
        vec!["a\n".into()],
        vec!["Δ".into()],
        (0..9).map(|i| format!("f{i}")).collect(),
    ] {
        assert!(!validate(URL, &invalid));
    }
    assert!(valid_bearer(&"x".repeat(16)));
    assert!(valid_bearer(&"x".repeat(4096)));
    assert!(valid_bearer(&format!("{}~-._+/==", sample())));
    for invalid in [
        "".to_owned(),
        "x".repeat(15),
        "x".repeat(4097),
        "=".repeat(16),
        format!("{}\r\n", sample()),
        format!("{}=X", sample()),
        format!("{} custom", sample()),
        format!("{}é", sample()),
    ] {
        assert!(!valid_bearer(&invalid));
    }
    let secret = sample();
    for (url, fields, token) in [
        (format!("{URL}/{secret}"), fields.clone(), secret.as_str()),
        (URL.to_owned(), [secret.clone()], &secret),
        (URL.to_owned(), fields.clone(), ""),
        (format!("{URL}?a=1"), fields.clone(), &secret),
        (URL.to_owned(), ["*.n".into()], &secret),
    ] {
        assert!(
            read_with(&url, &fields, token, &|| false, |_| panic!(
                "invalid dispatch"
            ))
            .is_err()
        );
    }
}

#[test]
fn a_single_fixed_get_projects_only_selected_integer_and_boolean_fields() {
    let bearer = sample();
    let fields = ["n".into(), "open".into(), "change".into()];
    let projected = read_with(URL, &fields, &bearer, &|| false, |request| {
        assert!(request.method() == Method::GET);
        assert!(request.uri() == URL);
        let headers = request.headers();
        assert!(headers.len() == 4);
        assert!(headers["accept"] == "application/json");
        assert!(headers["accept-encoding"] == "identity");
        assert!(headers["cache-control"] == "no-store");
        assert!(headers["authorization"].is_sensitive());
        assert!(headers["authorization"] == format!("Bearer {bearer}"));
        assert!(!format!("{request:?}").contains(&bearer));
        Ok(response(
            200,
            JSON,
            r#"{
            "ignored":[{"n":1,"text":"unused"},null,0.25],
            "n":9007199254740991, "change":-9007199254740991, "open":false
        }"#,
        ))
    })
    .unwrap();
    assert!(
        projected
            == json!({"n":9007199254740991_i64, "change":-9007199254740991_i64, "open":false})
    );
}

#[test]
fn raw_escaped_numeric_and_header_echoes_fail_even_in_discarded_values() {
    let bearer = sample();
    assert!(rejected(format!(r#"{{"n":"{bearer}"}}"#)));
    assert!(rejected(format!(r#"{{"n":1,"other":"Bearer {bearer}"}}"#)));
    let escaped = format!(r#"\u0061{}"#, &bearer[1..]);
    assert!(rejected(format!(r#"{{"n":1,"other":["{escaped}"]}}"#)));
    assert!(rejected(format!(r#"{{"n":1,"{escaped}":0}}"#)));
    let numeric = "7".repeat(16);
    let echoed = response(200, JSON, format!(r#"{{"n":{numeric}}}"#));
    assert!(project(echoed, &numeric).is_err());
    let mut echoed = response(200, JSON, r#"{"n":1}"#);
    echoed
        .headers_mut()
        .insert("x-test", bearer.parse().unwrap());
    assert!(project(echoed, &bearer).is_err());
}

#[test]
fn invalid_ambiguous_or_oversized_responses_never_yield_partial_data() {
    for data in [
        "",
        "null",
        "[]",
        "{}",
        r#"[{"n":1}]"#,
        r#"{"unselected":{"n":1}}"#,
        r#"{"n":1,"n":2}"#,
        r#"{"n":true,"\u006e":false}"#,
        r#"{"n":1}{}"#,
        r#"{"n":null}"#,
        r#"{"n":"1"}"#,
        r#"{"n":1.0}"#,
        r#"{"n":1e2}"#,
        r#"{"n":[1]}"#,
        r#"{"n":{"$serde_json::private::RawValue":"1"}}"#,
        r#"{"n":9007199254740992}"#,
        r#"{"n":-9007199254740992}"#,
    ] {
        assert!(rejected(data));
    }
    assert!(rejected(format!(
        r#"{{"n":1,"other":{}0{}}}"#,
        "[".repeat(17),
        "]".repeat(17)
    )));
    assert!(rejected(json!({"n":1,"other":vec![0;8193]}).to_string()));
    let mut data = br#"{"n":1}"#.to_vec();
    data.resize(MAX_BODY, b' ');
    assert!(!rejected(data.clone()));
    data.push(b' ');
    assert!(rejected(data));
}

#[test]
fn only_complete_unencoded_successful_json_is_accepted() {
    let body = r#"{"n":1}"#;
    for status in [204, 206, 301, 302, 307, 308, 401, 403, 429, 500, 503] {
        let mut reply = response(status, JSON, body);
        reply.headers_mut().insert(
            "location",
            "https://elsewhere.example.org/".parse().unwrap(),
        );
        assert!(project(reply, &sample()).is_err());
    }
    for (name, value) in [
        ("content-type", "text/html"),
        ("content-encoding", "gzip"),
        ("content-range", "bytes 1-2/3"),
    ] {
        let mut reply = response(200, JSON, body);
        reply.headers_mut().append(name, value.parse().unwrap());
        assert!(project(reply, &sample()).is_err());
    }
    assert!(project(response(200, "text/html", body), &sample()).is_err());
    assert!(project(Response::new(Body::builder().data(body)), &sample()).is_err());
}

#[test]
fn cancellation_and_io_failures_drop_the_result() {
    let fields = ["n".into()];
    let bearer = sample();
    assert!(
        read_with(URL, &fields, &bearer, &|| true, |_| panic!(
            "cancelled dispatch"
        ))
        .is_err()
    );
    assert!(read_with(URL, &fields, &bearer, &|| false, |_| Err(())).is_err());
    let revoked = Cell::new(false);
    assert!(
        read_with(URL, &fields, &bearer, &|| revoked.get(), |_| {
            revoked.set(true);
            Ok(response(200, JSON, r#"{"n":1}"#))
        })
        .is_err()
    );
    struct FailedRead;
    impl Read for FailedRead {
        fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
            Err(std::io::Error::other("fixture read failed"))
        }
    }
    let mut reply = response(200, JSON, "");
    *reply.body_mut() = Body::builder().reader(FailedRead);
    assert!(project(reply, &bearer).is_err());
}

#[test]
fn private_https_action_never_reads_a_body_or_follows_a_redirect() {
    struct Unread;
    impl Read for Unread {
        fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
            panic!("unexpected response body access")
        }
    }
    let bearer = sample();
    for code in [200, 204, 206, 301, 302, 307, 308, 401, 403, 429, 503] {
        let result = status_with(URL, &bearer, &|| false, |request| {
            assert!(request.uri() == URL && request.method() == Method::GET);
            assert!(request.headers()["authorization"].is_sensitive());
            assert!(request.headers()["authorization"] == format!("Bearer {bearer}"));
            assert!(!format!("{request:?}").contains(&bearer));
            Ok(Response::builder()
                .status(code)
                .header("location", "https://elsewhere.example.org/")
                .body(Body::builder().reader(Unread))
                .unwrap())
        });
        assert!(
            result
                == if code == 200 || code == 204 {
                    Status::Succeeded
                } else {
                    Status::Failed
                }
        );
    }
}

#[test]
fn private_https_action_rejects_unapproved_or_uncertain_dispatch() {
    let bearer = sample();
    let never = |_: Request<()>| -> ResponseResult { panic!("unexpected dispatch") };
    for invalid in [
        format!("{URL}?q=1"),
        format!("{URL}/{bearer}"),
        "http://example.org/".into(),
    ] {
        assert!(status_with(&invalid, &bearer, &|| false, never) == Status::Unavailable);
    }
    assert!(status_with(URL, "", &|| false, never) == Status::Unavailable);
    assert!(status_with(URL, &bearer, &|| true, never) == Status::Unavailable);
    assert!(status_with(URL, &bearer, &|| false, |_| Err(())) == Status::Unavailable);
    let revoked = Cell::new(false);
    let outcome = status_with(URL, &bearer, &|| revoked.get(), |_| {
        revoked.set(true);
        Ok(response(200, JSON, "{}"))
    });
    assert!(outcome == Status::Unavailable);
    let outcome = status_with(URL, &bearer, &|| false, |_| {
        let mut echoed = response(200, JSON, "{}");
        echoed
            .headers_mut()
            .insert("x-test", bearer.parse().unwrap());
        Ok(echoed)
    });
    assert!(outcome == Status::Unavailable);
}
