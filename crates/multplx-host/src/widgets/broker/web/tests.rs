use super::*;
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
        SCOREBOARD,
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
            Some("https://localhost/"),
            &|| false,
            &Cell::new(Dispatch::Checking)
        )
        .unwrap_err()
        .stop
    );
    assert!(fetch(None, &|| true, &Cell::new(Dispatch::Checking)).is_err());
}

#[test]
fn public_json_has_bounded_structure_size_status_and_backoff() {
    let decode_body = |data: String| {
        decode(
            response(200, "application/json; charset=utf-8", data),
            false,
        )
    };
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
    assert!(decode(response(200, "text/html", "{}"), false).is_err());
    for status in [301, 302, 401, 403, 404] {
        let error = decode(
            response(status, "application/json", "private upstream body"),
            false,
        )
        .unwrap_err();
        assert!(error.stop);
        assert!(!error.message.contains("private upstream"));
    }
    for status in [429, 503] {
        let mut reply = response(status, "application/json", "{}");
        reply
            .headers_mut()
            .insert("retry-after", "7200".parse().unwrap());
        assert_eq!(decode(reply, false).unwrap_err().after, 7200);
    }
    assert!(
        !decode(response(500, "application/json", "{}"), false)
            .unwrap_err()
            .stop
    );
}

#[test]
fn scoreboard_projects_only_scores_status_clock_and_the_source_date() {
    let game = json!({
        "gameId":"0012500001","gameStatus":2,"gameStatusText":" Q4 1:03 ",
        "period":4,"gameClock":"PT01M03.00S",
        "homeTeam":{"teamTricode":"BOS","score":104,"extra":"ignored"},
        "awayTeam":{"teamTricode":"NYK","score":106},
        "links":"ignored"
    });
    let read = |games: Value| {
        decode(
            response(
                200,
                "application/json",
                json!({"scoreboard":{"gameDate":"2026-02-13","games":games}}).to_string(),
            ),
            true,
        )
    };
    let (board, delay) = read(json!([game])).unwrap();
    assert_eq!(
        board,
        json!({"date":"2026-02-13","games":[{
            "id":"0012500001","period":4,"clock":"PT01M03.00S","status":"Q4 1:03",
            "home":{"team":"BOS","score":104},"away":{"team":"NYK","score":106}
        }]})
    );
    assert_eq!(delay, 30);
    assert_eq!(read(json!([])).unwrap().1, 300);
    assert!(read(json!(vec![&game; 33])).is_err());
    let mut broken = game.clone();
    broken["homeTeam"]["teamTricode"] = json!("<x>");
    assert!(read(json!([broken])).is_err());
    let mut broken = game;
    broken["gameStatusText"] = json!("<iframe>");
    assert!(read(json!([broken])).is_err());
}
