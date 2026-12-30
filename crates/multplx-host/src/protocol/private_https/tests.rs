use crate::protocol::{Request, VERSION};
use serde_json::{Value, json};

const URL: &str = "https://api.example.org/v1/status";
const REVISION: &str = "d865b969-8e3a-4a43-b467-519842a438e4";

fn frame() -> Value {
    let target = json!({
        "home_id":"workspace", "owner_id":"owner", "epoch":1,
        "conversation_id":"main", "task_id":"main", "attempt_id":"attempt",
        "generation":1, "revision":1, "execution_id":"execution",
        "session_id":"session", "turn_id":"turn"
    });
    json!({
        "v":VERSION, "id":"frame", "op":"private_https_execute", "target":target,
        "request":{
            "id":"a".repeat(32), "actor":target, "claim_id":"b".repeat(32),
            "credential_revision":REVISION, "url":URL, "bearer":"x".repeat(23)
        }
    })
}

fn decode(frame: &Value) -> Result<Request, String> {
    Request::decode(&serde_json::to_vec(frame).unwrap())
}

fn denied(frame: &Value) {
    let Err(message) = decode(frame) else {
        panic!("accepted invalid private input")
    };
    assert!(!message.contains(URL) && !message.contains(&"x".repeat(23)));
}

#[test]
fn only_the_private_command_accepts_an_inbound_credential() {
    let mut frame = frame();
    let request = decode(&frame).unwrap();
    assert!(serde_json::to_vec(&request).is_err());
    let debug = format!("{request:?}");
    for term in [URL, REVISION, &"x".repeat(23), &"b".repeat(32)] {
        assert!(!debug.contains(term));
    }
    assert!(log::STATIC_MAX_LEVEL <= log::LevelFilter::Info);

    // The same data cannot be placed in an arbitrary settings action.
    let payload = frame.as_object_mut().unwrap().remove("request").unwrap();
    frame["op"] = json!("settings");
    frame["action"] = json!({"kind":"private_https_execute","request":payload});
    denied(&frame);
    frame["action"] = json!({"kind":"widgets","request":payload});
    denied(&frame);
}

#[test]
fn closed_schema_validates_destination_credential_revision_and_actor() {
    for (key, value) in [
        ("id", json!("a".repeat(31))),
        ("claim_id", json!("A".repeat(32))),
        ("credential_revision", json!(REVISION.to_ascii_uppercase())),
        ("credential_revision", json!(REVISION.replace('-', "0"))),
        ("actor", json!({})),
        ("url", json!("http://example.org/")),
        ("url", json!("https://127.0.0.1/")),
        ("url", json!(format!("{URL}?q=1"))),
        ("url", json!(format!("{URL}/{}", "x".repeat(23)))),
        ("bearer", json!("short")),
        ("bearer", json!(format!("{}\n", "x".repeat(23)))),
        ("method", json!("POST")),
        ("headers", json!({})),
        ("body", json!([])),
        ("fields", json!(["n"])),
        ("alias", json!("another")),
        ("viewer", json!(REVISION)),
    ] {
        let mut invalid = frame();
        invalid["request"][key] = value;
        denied(&invalid);
    }
    let mut side = frame();
    side["request"]["actor"]["task_id"] = json!("side_chat");
    side["request"]["actor"]["conversation_id"] = json!("side-conversation");
    denied(&side);
}
