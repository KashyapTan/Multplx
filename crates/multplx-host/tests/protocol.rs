//! The Swift and Rust implementations consume the same language-neutral examples.

use multplx_host::protocol::*;
use serde_json::{Value, json};
use std::collections::HashSet;

const REQUESTS: &str = include_str!("fixtures/requests.ndjson");
const FRAMES: &str = include_str!("fixtures/frames.ndjson");

fn request(name: &str) -> Value {
    REQUESTS
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap())
        .find(|item| item["op"] == name)
        .unwrap()
}

fn decode(input: Value) -> Result<Request, String> {
    Request::decode(&serde_json::to_vec(&input).unwrap())
}

#[test]
fn request_goldens_are_lossless_and_only_reads_omit_targets() {
    let mut ids = HashSet::new();
    for line in REQUESTS.lines() {
        let req = Request::decode(line.as_bytes()).unwrap();
        assert!(ids.insert(req.id.clone()));
        assert_eq!(serde_json::to_string(&req).unwrap(), line);
        assert_eq!(
            req.command.target().is_none(),
            matches!(
                req.command,
                Command::Hello | Command::Snapshot | Command::Health
            )
        );
    }
    assert_eq!(ids.len(), 47);
}

#[test]
fn app_frames_round_trip_with_exact_wire_spelling() {
    for line in FRAMES.lines() {
        let frame: Frame = serde_json::from_str(line).unwrap();
        assert_eq!(frame.encode().unwrap(), line.as_bytes());
    }
}

#[test]
fn prompt_suggestions_distinguish_legacy_snapshots_from_explicit_settings() {
    let legacy: Frame = serde_json::from_str(FRAMES.lines().next().unwrap()).unwrap();
    for enabled in [false, true] {
        let mut current = legacy.clone();
        let Reply::Snapshot { snapshot, .. } = &mut current.body else {
            panic!("expected a snapshot fixture")
        };
        assert_eq!(snapshot.prompt_suggestions_enabled, None);
        snapshot.prompt_suggestions_enabled = Some(enabled);
        let encoded = current.encode().unwrap();
        let wire: Value = serde_json::from_slice(&encoded).unwrap();
        assert_eq!(wire["snapshot"]["prompt_suggestions_enabled"], enabled);
        assert_eq!(serde_json::from_slice::<Frame>(&encoded).unwrap(), current);
    }
}

#[test]
fn cold_start_does_not_retarget_a_previous_attempt() {
    let frame: Frame = serde_json::from_str(FRAMES.lines().next().unwrap()).unwrap();
    let Reply::Snapshot { snapshot, .. } = frame.body else {
        panic!()
    };
    let [_, old, live] = snapshot.agents.as_slice() else {
        panic!()
    };
    assert_eq!(old.name, live.name);
    assert_eq!(old.target.task_id, live.target.task_id);
    assert_ne!(old.target.home_id, live.target.home_id);
    assert_ne!(old.target.owner_id, snapshot.owner_id);
    assert_eq!(live.target.owner_id, snapshot.owner_id);
    for op in [
        "open",
        "stop",
        "cancel",
        "retire",
        "cleanup",
        "archive",
        "hide_from_graph",
        "restore_to_graph",
        "complete",
    ] {
        let req = decode(request(op)).unwrap();
        assert_eq!(req.command.target(), Some(&old.target));
        assert_ne!(req.command.target(), Some(&live.target));
    }
    assert_eq!(
        decode(request("send")).unwrap().command.target(),
        Some(&live.target)
    );
}

#[test]
fn send_inspection_uses_a_distinct_correlation_on_the_original_conversation() {
    let send = request("send");
    let mut lookup = request("inspect_send");
    assert_eq!(lookup["target"], send["target"]);
    assert_eq!(lookup["request_id"], send["id"]);
    let valid = decode(lookup.clone()).unwrap();
    assert!(matches!(valid.command, Command::InspectSend { .. }));
    for invalid in [json!(""), json!("inspect_send"), json!("invalid id")] {
        lookup["request_id"] = invalid;
        assert!(decode(lookup.clone()).is_err());
    }
    lookup["request_id"] = send["id"].clone();
    lookup["text"] = send["text"].clone();
    assert!(decode(lookup).is_err());
}

#[test]
fn current_snapshot_keeps_visibility_queue_and_recovery_distinct() {
    let snapshot = FRAMES
        .lines()
        .find_map(
            |line| match serde_json::from_str::<Frame>(line).unwrap().body {
                Reply::Snapshot { id, snapshot } if id == "snapshot" => Some(snapshot),
                _ => None,
            },
        )
        .unwrap();
    assert_eq!(snapshot.native_revision, Some(7));
    let agent = &snapshot.agents[1];
    assert!(agent.graph_hidden && !agent.archived);
    assert!(
        agent.retirement_blocker.is_some()
            && agent.completion_blocker.is_some()
            && agent.cancellation_blocker.is_some()
    );
    assert_eq!(agent.queue[0].client_message_id.as_deref(), Some("send"));
    assert_eq!(agent.queue[0].routed, Some(false));
    let provider = &snapshot.providers[0];
    assert!(provider.execution_blocked);
    assert_eq!(
        provider.execution_block_reason.as_deref(),
        Some("workspace_changed")
    );
    assert_eq!(provider.recovery_expected.as_deref(), Some("fixture-token"));
    assert!(!format!("{provider:?}").contains("fixture-token"));
}

#[test]
fn omitted_optional_session_and_turn_match_explicit_null() {
    let mut input = request("resume");
    let expected = decode(input.clone()).unwrap();
    let target = input["target"].as_object_mut().unwrap();
    target.remove("session_id");
    target.remove("turn_id");
    assert_eq!(decode(input).unwrap(), expected);
}

#[test]
fn reject_invalid_or_ambiguous_inputs_without_echoing_user_text() {
    for raw in [
        r#"{"v":1,"id":"a","op":"hello","text":"secret"}"#,
        r#"{"v":1,"id":"a","op":"hello","op":"snapshot"}"#,
        r#"{"v":1,"id":"a","id":"secret","op":"hello"}"#,
        r#"{"v":1,"id":"a","op":"secret"}"#,
        r#"{"v":1,"id":"a","op":"stop"}"#,
        r#"{"v":1,"id":"a","op":"hello"}{}"#,
        r#"{"v":1,"id":"a","op":"hello","target":null}"#,
        r#"{"v":1,"id":"a","op":"health","target":null}"#,
        r#"{"v":1,"id":"a","op":"health","text":"secret"}"#,
        r#"{"v":0,"id":"a","op":"hello"}"#,
        r#"{"v":2,"id":"a","op":"hello"}"#,
        r#"{"v":1,"id":"","op":"snapshot"}"#,
        r#"{"v":1,"id":"\u0000","op":"snapshot"}"#,
    ] {
        let result = Request::decode(raw.as_bytes());
        assert!(result.is_err(), "{raw}");
        assert!(!result.unwrap_err().contains("secret"));
    }
    assert!(Request::decode(&[0xff]).is_err());
}

#[test]
fn binding_rejects_synthetic_address_only_and_ambiguous_targets() {
    let input = request("send");
    for field in [
        "home_id",
        "owner_id",
        "conversation_id",
        "task_id",
        "attempt_id",
        "execution_id",
        "session_id",
        "turn_id",
    ] {
        let mut bad = input.clone();
        bad["target"][field] = json!("");
        assert!(decode(bad).is_err(), "{field}");
    }
    for field in ["epoch", "generation", "revision"] {
        for invalid in [json!(0), json!(-1), json!("1"), json!(1.25), Value::Null] {
            let mut bad = input.clone();
            bad["target"][field] = invalid;
            assert!(decode(bad).is_err(), "{field}");
        }
    }
    for field in ["pid", "address", "recipient", "path"] {
        let mut bad = input.clone();
        bad["target"][field] = json!("default:w1:p2");
        assert!(decode(bad).is_err(), "{field}");
        let mut bad = input.clone();
        bad[field] = json!("default:w1:p2");
        assert!(decode(bad).is_err(), "{field}");
    }
}

#[test]
fn bound_encoded_bytes_and_artifacts_separately() {
    let mut raw = REQUESTS.lines().next().unwrap().as_bytes().to_vec();
    raw.resize(MAX_FRAME_BYTES, b' ');
    Request::decode(&raw).unwrap();
    raw.push(b' ');
    assert!(Request::decode(&raw).is_err());
    let artifact = |text| {
        Frame::new(Reply::Artifact {
            id: "r".into(),
            evidence_id: "proof".into(),
            text,
            truncated: true,
        })
    };
    artifact("a".repeat(MAX_ARTIFACT_BYTES)).encode().unwrap();
    assert!(
        artifact("a".repeat(MAX_ARTIFACT_BYTES + 1))
            .encode()
            .is_err()
    );
    assert!(artifact("\0".repeat(MAX_ARTIFACT_BYTES)).encode().is_err());
    let mut frame = artifact("preview".into());
    frame.v += 1;
    assert!(frame.encode().is_err());
}

#[test]
fn pending_edits_and_permissions_cannot_be_replaced_by_conversation_text() {
    for op in ["hold", "edit", "delete", "cancel_edit"] {
        let mut input = request(op);
        input["item_id"] = json!("");
        assert!(decode(input).is_err());
    }
    for op in ["answer", "decide"] {
        let mut input = request(op);
        input["question_id"] = json!("");
        assert!(decode(input).is_err());
    }
    let mut input = request("answer");
    input["op"] = json!("decide");
    assert!(decode(input).is_err());
    let mut send = request("send");
    send["mode"] = json!("steer");
    assert!(matches!(
        decode(send.clone()).unwrap().command,
        Command::Send {
            mode: BusyMode::Steer,
            ..
        }
    ));
    send["mode"] = json!("inject");
    assert!(decode(send).is_err());
}

#[test]
fn refuse_empty_and_duplicate_batch_slots() {
    let mut input = request("batch");
    input["items"][0]["model"] = json!("");
    decode(input.clone()).unwrap();
    let item = input["items"][0].clone();
    for items in [json!([]), json!([item, item])] {
        input["items"] = items;
        assert!(decode(input.clone()).is_err());
    }
}

#[test]
fn instructions_require_an_explicit_profile_and_cannot_select_other_files() {
    let mut connect = request("connect");
    connect["provider"] = json!("codex");
    connect["inherit_personal_instructions"] = json!(true);
    connect.as_object_mut().unwrap().remove("auth_source");
    assert!(decode(connect.clone()).is_err());
    connect["auth_source"] = json!("cli");
    assert!(decode(connect.clone()).is_ok());
    connect["provider"] = json!("claude");
    assert!(decode(connect).is_err());
    let mut req = request("settings");
    let digest = "ab".repeat(32);
    req["action"] = json!({"kind":"personal_instructions","auth_source":"private"});
    let Command::Settings { action, .. } = decode(req.clone()).unwrap().command else {
        panic!()
    };
    assert!(action.is_read());
    req["action"]["path"] = json!("/other/file");
    assert!(decode(req.clone()).is_err());
    req["action"] = json!({"kind":"save_personal_instructions","auth_source":"cli","expected":digest,"text":"fixture-only draft"});
    let valid = decode(req.clone()).unwrap();
    assert!(!format!("{valid:?}").contains("fixture-only draft"));
    let Command::Settings { action, .. } = valid.command else {
        panic!()
    };
    assert!(!action.is_read());
    for (field, value) in [
        ("auth_source", json!("other")),
        ("text", json!("bad\u{7f}")),
        ("text", json!("x".repeat(65537))),
        ("expected", json!("wrong")),
        ("path", json!("/other/file")),
    ] {
        let mut invalid = req.clone();
        invalid["action"][field] = value;
        assert!(decode(invalid).is_err());
    }
    req["target"] = request("send")["target"].clone();
    assert!(decode(req).is_err());
}

#[test]
fn settings_require_main_and_validate_paths_and_digest() {
    let mut input = request("settings");
    let digest = "ab".repeat(32);
    for (action, is_read) in [
        (json!({"kind":"native_progress"}), true),
        (json!({"kind":"mcp_page","cursor":"page.1"}), true),
        (
            json!({"kind":"usage","days":365,"cursor_csv":"/fixture/cost.csv"}),
            true,
        ),
        (
            json!({"kind":"import_skill","path":"/fixture/skill"}),
            false,
        ),
        (
            json!({"kind":"review_skill","skill_id":digest,"revision":digest}),
            true,
        ),
        (
            json!({"kind":"edit_skill","skill_id":digest,"revision":digest,"instructions":"private draft"}),
            false,
        ),
        (
            json!({"kind":"remove_skill","skill_id":digest,"revision":digest}),
            false,
        ),
        (
            json!({"kind":"inspect_legacy","path":"/fixture/archive"}),
            true,
        ),
        (
            json!({"kind":"import_legacy","path":"/fixture/archive","digest":digest}),
            false,
        ),
        (json!({"kind":"legacy_status","digest":digest}), true),
        (json!({"kind":"rollback_legacy","digest":digest}), false),
    ] {
        input["action"] = action;
        let Command::Settings { action, .. } = decode(input.clone()).unwrap().command else {
            panic!()
        };
        assert_eq!(action.is_read(), is_read);
        assert!(!format!("{action:?}").contains("private draft"));
    }
    for action in [
        json!({"kind":"native_progress","provider":"unknown"}),
        json!({"kind":"mcp_page","cursor":""}),
        json!({"kind":"mcp_page","cursor":"not a cursor"}),
        json!({"kind":"mcp_page","cursor":"page.1","path":"/fixture/other"}),
        json!({"kind":"usage","days":0}),
        json!({"kind":"usage","days":366}),
        json!({"kind":"usage","days":1,"cursor_csv":"relative"}),
        json!({"kind":"import_skill","path":"../not-absolute"}),
        json!({"kind":"review_skill","skill_id":"../secret","revision":digest}),
        json!({"kind":"edit_skill","skill_id":digest,"revision":"bad","instructions":"text"}),
        json!({"kind":"remove_skill","skill_id":digest,"revision":digest,"path":"/other"}),
        json!({"kind":"import_legacy","path":"relative","digest":digest}),
        json!({"kind":"rollback_legacy","digest":"a"}),
        json!({"kind":"legacy_status","digest":"AA".repeat(32)}),
    ] {
        input["action"] = action;
        assert!(decode(input.clone()).is_err());
    }
    for name in [
        "add_attachment",
        "adopt_provider",
        "add_project",
        "locate_project",
    ] {
        let mut input = request(name);
        input["path"] = json!("relative");
        assert!(decode(input).is_err());
    }
    for name in ["settings", "update"] {
        let mut input = request(name);
        input["target"] = request("send")["target"].clone();
        assert!(decode(input).is_err());
    }
}

#[test]
fn update_is_scoped_to_known_components() {
    let mut input = request("update");
    input["action"] = json!({"kind":"recover","component":"codex","expected":"snapshot-01","approve_codex_hooks":true});
    decode(input.clone()).unwrap();
    input["action"]["component"] = json!("runtime");
    assert!(decode(input.clone()).is_err());
    for kind in ["defer", "recover", "rollback"] {
        input["action"] = json!({"kind":kind,"component":"runtime"});
        assert!(decode(input.clone()).is_err());
        input["action"]["expected"] = json!("snapshot-01");
        decode(input.clone()).unwrap();
        input["action"]["component"] = json!("/tmp/unknown");
        assert!(decode(input.clone()).is_err());
    }
}

#[test]
fn debug_never_contains_login_url_or_account() {
    let provider: ProviderInfo = serde_json::from_value(json!({
        "id":"codex","state":"connecting","login_url":"https://example.invalid/private-url",
        "account":"private-account","connect_id":"private-id"
    }))
    .unwrap();
    assert!(!format!("{provider:?}").contains("private"));
}

#[test]
fn uncertain_batch_lookup_keeps_the_original_recipient_across_owner_changes() {
    for field in ["home_id", "task_id", "conversation_id"] {
        let mut input = request("inspect_batch");
        assert_ne!(
            input["target"]["owner_id"],
            input["original_target"]["owner_id"]
        );
        decode(input.clone()).unwrap();
        input["original_target"][field] = json!("another");
        assert!(decode(input).is_err());
    }
}

#[test]
fn project_commit_identity_is_main_only_and_clear_is_explicit() {
    let mut input = request("set_commit_identity");
    for field in ["task_id", "conversation_id"] {
        let mut bad = input.clone();
        bad["target"][field] = json!("child");
        assert!(decode(bad).is_err());
    }
    for field in ["name", "email", "project_id"] {
        let mut bad = input.clone();
        bad[field] = json!("");
        assert!(decode(bad).is_err());
    }
    input["name"] = json!("");
    input["email"] = json!("");
    decode(input).unwrap();
    let mut read = request("read_work");
    read["path"] = json!("/fixture/foreign");
    assert!(decode(read).is_err());
}

#[test]
fn history_truncation_is_explicit_and_legacy_snapshots_decode() {
    let frame: Frame = serde_json::from_str(FRAMES.lines().next().unwrap()).unwrap();
    let Reply::Snapshot { snapshot, .. } = frame.body else {
        panic!()
    };
    let mut agent = snapshot.agents[0].clone();
    assert!(!agent.history_truncated);
    assert_eq!(agent.has_pending_effects, None);
    agent.has_pending_effects = Some(false);
    agent.history_truncated = true;
    let wire = serde_json::to_value(&agent).unwrap();
    assert_eq!(wire["history_truncated"], true);
    assert_eq!(wire["has_pending_effects"], false);
    assert_eq!(serde_json::from_value::<Agent>(wire).unwrap(), agent);
}

#[test]
fn codex_consents_are_scoped_to_explicit_profile_connections() {
    for key in ["approve_codex_workspace", "approve_codex_hooks"] {
        let mut connect = request("connect");
        connect["provider"] = json!("codex");
        connect[key] = json!(true);
        connect.as_object_mut().unwrap().remove("auth_source");
        assert!(decode(connect.clone()).is_err());
        connect["auth_source"] = json!("private");
        assert_eq!(
            decode(connect.clone()).is_ok(),
            key == "approve_codex_hooks"
        );
        connect["auth_source"] = json!("cli");
        assert!(decode(connect.clone()).is_ok());
        connect["provider"] = json!("claude");
        assert!(decode(connect).is_err());
    }
}

#[test]
fn claude_retry_requires_explicit_private_source() {
    let mut connect = request("connect");
    connect["provider"] = json!("claude");
    connect["retry_private_login"] = json!(true);
    connect.as_object_mut().unwrap().remove("auth_source");
    assert!(decode(connect.clone()).is_err());
    connect["auth_source"] = json!("cli");
    assert!(decode(connect.clone()).is_err());
    connect["auth_source"] = json!("private");
    assert!(decode(connect.clone()).is_ok());
    for id in ["cursor", "codex"] {
        connect["provider"] = json!(id);
        assert!(decode(connect.clone()).is_err());
    }
}

#[test]
fn native_setup_keeps_install_preview_and_migration_distinct() {
    let mut install = request("adopt_provider");
    install["install_with_homebrew"] = json!(true);
    assert!(decode(install.clone()).is_err());
    install["path"] = json!("");
    assert!(decode(install.clone()).is_ok());
    install["expected_version"] = json!("0.179.0");
    assert!(decode(install).is_err());

    let mut connect = request("connect");
    connect["auth_source"] = json!("cli");
    connect["preview"] = json!(true);
    assert!(decode(connect.clone()).is_ok());
    connect["migrate_from"] = json!("previous");
    assert!(decode(connect.clone()).is_err());
    connect["preview"] = json!(false);
    assert!(decode(connect.clone()).is_ok());
    connect["expected_account"] = json!("cli:verified");
    assert!(decode(connect.clone()).is_ok());
    connect["expected_account"] = json!("");
    assert!(decode(connect).is_err());
}

#[test]
fn provider_questions_limit_answer_bytes_without_limiting_assignment_replies() {
    let mut answer = request("answer");
    answer["question_id"] = json!("codex-input.1");
    answer["text"] = json!("é".repeat(1024));
    assert!(decode(answer.clone()).is_ok());
    answer["text"] = json!("é".repeat(1025));
    assert!(decode(answer.clone()).is_err());
    answer["question_id"] = json!("inbox");
    assert!(decode(answer).is_ok());
}

#[test]
fn old_usage_has_no_inferred_spending_or_credit_state() {
    let mut usage: AccountUsage =
        serde_json::from_value(json!({"observed_at_ms": 1, "allowed": null})).unwrap();
    assert_eq!(usage.details, UsageDetails::default());
    assert!(
        serde_json::to_value(&usage)
            .unwrap()
            .get("details")
            .is_none()
    );
    usage.details.remaining_percent = Some(68);
    usage.details.spend_limit_reached = Some(false);
    let wire = serde_json::to_value(&usage).unwrap();
    assert_eq!(wire["details"]["remaining_percent"], 68);
    assert!(wire["allowed"].is_null());
    assert_eq!(serde_json::from_value::<AccountUsage>(wire).unwrap(), usage);
}

#[test]
fn cursor_trust_requires_a_reviewed_token_and_never_accepts_a_path() {
    let mut input = request("settings");
    input["action"] = json!({
        "kind":"review_workspace", "provider":"cursor", "conversation_id":"writer"
    });
    let Command::Settings { action, .. } = decode(input.clone()).unwrap().command else {
        panic!();
    };
    assert!(action.is_read());
    input["action"]["kind"] = json!("trust_workspace");
    assert!(decode(input.clone()).is_err());
    input["action"]["token"] = json!("x".repeat(64));
    assert!(decode(input.clone()).is_err());
    input["action"]["token"] = json!("ab".repeat(32));
    let Command::Settings { action, .. } = decode(input.clone()).unwrap().command else {
        panic!();
    };
    assert!(!action.is_read());
    input["action"]["path"] = json!("/other/project");
    assert!(decode(input).is_err());
}

#[test]
fn provider_settings_keep_native_choices_and_reject_ambiguous_identifiers() {
    let mut input = json!({
        "op":"set_preferences", "id":"save", "target":request("connect")["target"], "v":VERSION,
        "provider":"cursor","account":"cli:fixture","model":"fixture","revision":1,
        "options":{"thinking":"extended","speed":"standard"}, "permission":"read_only"
    });
    let wire = serde_json::to_value(decode(input.clone()).unwrap()).unwrap();
    assert_eq!(wire["options"], input["options"]);
    input["options"]["speed"] = json!("");
    assert!(decode(input.clone()).is_err());
    input["options"] = json!({"\nbad":"value"});
    assert!(decode(input.clone()).is_err());
    input["options"] = Value::Object(
        (0..129)
            .map(|n| (format!("control{n}"), json!("value")))
            .collect(),
    );
    assert!(decode(input).is_err());
}

#[test]
fn prediction_read_accepts_only_a_target_and_bounded_answer_id() {
    let mut wire = request("read_work");
    wire["op"] = json!("read_prompt_suggestion");
    wire["answer_id"] = json!("answer");
    assert!(decode(wire.clone()).is_ok());
    for bad in [json!(""), json!("a\nb"), json!("x".repeat(1025))] {
        wire["answer_id"] = bad;
        assert!(decode(wire.clone()).is_err());
    }
    wire["answer_id"] = json!("answer");
    wire["prompt"] = json!("not a chat command");
    assert!(decode(wire).is_err());
}
