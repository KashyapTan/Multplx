use super::*;
use crate::{
    host::{Host, MAIN, provider::Dispatch},
    protocol::{Command, Reply, Request, SettingsAction, VERSION},
    store::Lease,
};
use serde_json::{Value, json};

fn observed() -> (State, Target) {
    let mut state = State::initial(&Lease {
        root_id: "root".into(),
        owner_id: "owner".into(),
        epoch: 1,
    });
    let chat = state.chats.get_mut(MAIN).unwrap();
    chat.agent.target.session_id = Some("private-session".into());
    chat.agent.requested_model = Some("secret-request".into());
    chat.account = Some("secret-identity".into());
    chat.execution = Some(Dispatch {
        actual_model: Some("gpt-5.4".into()),
        submitted: true,
        new_session: true,
        ..Default::default()
    });
    let target = chat.agent.target.clone();
    (state, target)
}

fn detail(read: u64) -> UsageDetail {
    UsageDetail {
        cached_input: Some(read),
        cache_write: Some(0),
        ..Default::default()
    }
}

fn day(state: &State) -> Value {
    state.usage_summary(30).unwrap()["providers"][0]["daily"][0].clone()
}

#[test]
fn model_and_cache_deltas_are_priced_before_aggregation_and_survive_restart() {
    let (mut state, target) = observed();
    state
        .record_tokens(&target, "codex", 1000, 20, detail(600))
        .unwrap();
    // Ignore repeated callbacks and out-of-order lower counts, including
    // a replay after the lower counter. They must not decrease a baseline.
    for (i, o, r) in [(1000, 20, 600), (990, 18, 590), (1000, 20, 600)] {
        state
            .record_tokens(&target, "codex", i, o, detail(r))
            .unwrap();
    }
    assert_eq!(state.usage_revision, Some(1));
    let mut state: State = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
    state
        .chat(&target)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .actual_model = Some("gpt-5.4-mini".into());
    state
        .record_tokens(&target, "codex", 1100, 30, detail(660))
        .unwrap();
    assert_eq!(state.usage_revision, Some(2));
    let row = day(&state);
    assert_eq!(row["input_tokens"], 440);
    assert_eq!(row["cache_read_tokens"], 660);
    assert_eq!(row["output_tokens"], 30);
    assert_eq!(row["total_tokens"], 1130);
    assert_eq!(row["unpriced_tokens"], 0);
    let first = 400. * 2.5 + 600. * 0.25 + 20. * 15.;
    let second = 40. * 0.75 + 60. * 0.075 + 10. * 4.5;
    assert!((row["estimated_usd"].as_f64().unwrap() - (first + second) / 1_000_000.).abs() < 1e-12);
    let s = state.usage_summary(30).unwrap().to_string();
    for secret in [
        "secret-identity",
        "private-session",
        "secret-request",
        "gpt-5.4",
    ] {
        assert!(!s.contains(secret));
    }
}

#[test]
fn old_rows_and_unknown_models_stay_unpriced_without_losing_later_estimates() {
    let (mut state, target) = observed();
    let today = OffsetDateTime::now_utc()
        .unix_timestamp()
        .div_euclid(86_400);
    let old = json!({(today.to_string()): {"codex":{"input_tokens":150,"output_tokens":9}}});
    state.usage_history = serde_json::from_value(old.clone()).unwrap();
    assert_eq!(serde_json::to_value(&state.usage_history).unwrap(), old);
    assert_eq!(day(&state)["unpriced_tokens"], 159);
    assert!(day(&state)["estimated_usd"].is_null());
    let chat = state.chat(&target).unwrap();
    chat.agent.usage = Some(Usage {
        input_tokens: 150,
        output_tokens: 9,
    });
    // A legacy baseline lacks its previous cache count. Charge a token
    // delta but never price it as entirely uncached.
    state
        .record_tokens(&target, "codex", 160, 10, detail(50))
        .unwrap();
    state
        .record_tokens(&target, "codex", 170, 11, detail(52))
        .unwrap();
    state
        .chat(&target)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .actual_model = None;
    state
        .record_tokens(&target, "codex", 180, 12, detail(54))
        .unwrap();
    let row = day(&state);
    assert_eq!(row["total_tokens"], 192);
    assert_eq!(row["unpriced_tokens"], 181);
    assert!(row["estimated_usd"].as_f64().unwrap() > 0.);
    assert!(row["reported_usd"].is_null());
}

#[test]
fn provider_results_are_additive_but_billing_and_estimates_are_disjoint() {
    let mut history = History::default();
    let t = OffsetDateTime::now_utc();
    let at = t.unix_timestamp() * 1000;
    let detail = UsageDetail {
        cached_input: Some(40),
        cache_write: Some(20),
        cache_write_1h: Some(5),
        cache_write_5m: Some(15),
        ..Default::default()
    };
    for event in [
        detail.clone(),
        UsageDetail {
            reported_usd_nanos: Some(150_000_000),
            ..detail.clone()
        },
        UsageDetail {
            mixed_model: true,
            ..detail
        },
    ] {
        assert!(history.add("claude", at, Some("claude-sonnet-4-5"), 100, 3, event));
    }
    let mut report = Report::workspace(30, t);
    history.include_in(&mut report);
    let row = &serde_json::to_value(report).unwrap()["providers"][1]["daily"][0];
    assert_eq!(row["input_tokens"], 120);
    assert_eq!(row["cache_read_tokens"], 120);
    assert_eq!(row["cache_write_tokens"], 60);
    assert_eq!(row["total_tokens"], 309);
    assert_eq!(row["unpriced_tokens"], 103);
    assert_eq!(row["reported_usd"], 0.15);
    assert_eq!(row["estimated_usd"], 0.00026325);
}

#[test]
fn sessions_and_workers_are_not_filtered_by_the_selected_chat_or_active_account() {
    let (mut state, target) = observed();
    state
        .record_tokens(&target, "codex", 120, 10, detail(30))
        .unwrap();
    let mut worker = state.chat(&target).unwrap().clone();
    worker.agent.target.conversation_id = "archived-worker".into();
    worker.agent.target.task_id = "worker".into();
    worker.agent.target.session_id = Some("other-private-thread".into());
    worker.agent.project_id = Some("another-project".into());
    worker.agent.usage = None;
    worker.account = Some("second-private-account".into());
    let other = worker.agent.target.clone();
    state.chats.insert(other.conversation_id.clone(), worker);
    state
        .record_tokens(&other, "codex", 120, 10, detail(30))
        .unwrap();
    state.retain_thread(&other);
    state.chats.remove(&other.conversation_id);
    let hashes = state.usage_threads();
    for sid in ["private-session", "other-private-thread"] {
        assert!(hashes.contains(&key("thread", &["codex", sid])));
    }
    let summary = state.usage_summary(30).unwrap();
    assert_eq!(summary["providers"][0]["scope"], "local");
    assert_eq!(day(&state)["total_tokens"], 260);
    assert_eq!(summary["providers"][0]["limits"], json!([]));
    assert!(!summary.to_string().contains("private"));
    assert!(state.usage_summary(0).is_err());
    assert!(state.usage_summary(31).is_err());
}

#[test]
fn summary_is_read_only_and_does_not_confuse_missing_with_recorded_zero() {
    let tmp = tempfile::tempdir().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let req = Request {
        v: VERSION,
        id: "summary".into(),
        command: Command::Settings {
            target: target.clone(),
            action: SettingsAction::UsageSummary { days: 30 },
        },
    };
    req.validate().unwrap();
    assert!(matches!(
        host.handle(&req),
        Err(crate::host::Fault("hello_required", _))
    ));
    let hello = Request {
        v: VERSION,
        id: "connect".into(),
        command: Command::Hello,
    };
    assert!(matches!(host.handle(&hello), Ok(Reply::Snapshot { .. })));
    let cursor = host.store.cursor();
    let Ok(Reply::Settings { value, .. }) = host.handle(&req) else {
        panic!()
    };
    assert!(
        value["providers"]
            .as_array()
            .unwrap()
            .iter()
            .all(|p| p["daily"] == json!([]) && p["has_tokens"] == false)
    );
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(host.snapshot().usage_revision, Some(0));
    assert!(host.snapshot_for(MAIN).usage_revision.is_none());
    for days in [0, 31] {
        let mut invalid = req.clone();
        invalid.command = Command::Settings {
            target: target.clone(),
            action: SettingsAction::DeviceUsage { days },
        };
        assert!(invalid.validate().is_err());
    }
    let (mut state, t) = observed();
    state.record_tokens(&t, "codex", 0, 0, detail(0)).unwrap();
    assert_eq!(day(&state)["has_tokens"], true);
    assert!(day(&state)["estimated_usd"].is_null());
}

#[test]
fn receipt_keys_are_scoped_bounded_and_private_and_explicit_zero_survives_restart() {
    let (mut state, target) = observed();
    state.chat(&target).unwrap().agent.provider = "claude".into();
    let mut usage = detail(20);
    usage.reported_usd_nanos = Some(0);
    usage.message_ids = vec!["private-message".into(), "second-message".into()];
    state
        .record_tokens(&target, "claude", 100, 10, usage)
        .unwrap();
    let saved = serde_json::to_string(&state.usage_history).unwrap();
    for id in ["private-message", "private-session", "second-message"] {
        assert!(!saved.contains(id));
    }
    let history: History = serde_json::from_str(&saved).unwrap();
    let lookup = history.receipt_lookup();
    let day = *history.0.keys().next().unwrap();
    for message in ["private-message", "second-message"] {
        assert_eq!(lookup("claude", "private-session", message), Some(day));
        assert_eq!(lookup("claude", "other", message), None);
        assert_eq!(lookup("codex", "private-session", message), None);
    }
    let summary = state.usage_summary(30).unwrap();
    let row = &summary["providers"][1]["daily"][0];
    assert_eq!(row["reported_usd"], 0.);
    assert!(row["estimated_usd"].is_null());
    assert!(!summary.to_string().contains("index"));
}

#[test]
fn codex_receipts_cover_only_observed_cumulative_channels_on_the_receipt_day() {
    let mut history = History::default();
    for (day, counter, delta) in [
        (10, [300, 30], [100, 10]),
        (10, [400, 40], [100, 10]),
        (11, [600, 60], [200, 20]),
    ] {
        assert!(history.add(
            "codex",
            day * 86_400_000,
            None,
            delta[0],
            delta[1],
            detail(0)
        ));
        history.bind("codex", day, Some("session"), &[], counter, delta);
    }
    let lookup = history.receipt_lookup();
    for (key, expected) in [
        ("200:20", None),
        ("300:30", Some(10)),
        ("400:40", Some(10)),
        ("500:50", Some(11)),
        ("600:60", Some(11)),
        ("600:61", None),
    ] {
        assert_eq!(lookup("codex", "session", key), expected);
        assert_eq!(lookup("codex", "another", key), None);
    }
}

#[test]
fn sample_usage_is_a_private_subset_without_moving_thread_or_context_counters() {
    use crate::protocol::ContextWindow;
    use multplx_core::usage::device_report_with_receipts;
    use std::{fs, os::unix::fs::MetadataExt};
    use time::format_description::well_known::Rfc3339;

    let (mut state, target) = observed();
    let chat = state.chat(&target).unwrap();
    chat.agent.target.turn_id = Some("source".into());
    let target = chat.agent.target.clone();
    let context = ContextWindow {
        used_tokens: 120,
        capacity_tokens: 4000,
    };
    chat.agent.context_window = Some(context);
    // Ordinary total 122, one separate sample 244, then another 366
    // ordinary tokens. Only the ordinary requests are in native history.
    state
        .record_tokens(&target, "codex", 110, 12, detail(25))
        .unwrap();
    let ordinary = state.chats[MAIN].agent.usage.clone();
    let sample = |state: &mut State, response: &str| {
        state.record_sample(
            &target,
            "source",
            response,
            Some("gpt-5.4"),
            [220, 24],
            Some(50),
        )
    };
    assert!(sample(&mut state, "private-response"));
    assert!(!sample(&mut state, "private-response"));
    assert!(!sample(&mut state, "unexpected-second-response"));
    assert_eq!(state.usage_revision, Some(2));
    assert_eq!(state.chats[MAIN].agent.usage, ordinary);
    assert_eq!(state.chats[MAIN].usage_cache, Some((25, 0)));
    assert_eq!(state.chats[MAIN].agent.context_window, Some(context));
    state
        .record_tokens(&target, "codex", 440, 48, detail(100))
        .unwrap();
    assert_eq!(state.usage_revision, Some(3));

    let serialized = serde_json::to_string(&state.usage_history).unwrap();
    for secret in ["private-response", "source", "gpt-5.4", "private-session"] {
        assert!(!serialized.contains(secret));
    }
    let history: History = serde_json::from_str(&serialized).unwrap();
    let summary = state.usage_summary(30).unwrap();
    let codex = &summary["providers"][0];
    assert_eq!(codex["daily"][0]["total_tokens"], 732);
    assert_eq!(codex["daily"][0]["cache_read_tokens"], 150);
    assert!((codex["daily"][0]["estimated_usd"].as_f64().unwrap() - 0.0023925).abs() < 1e-12);
    let sample = &codex["sample_daily"][0];
    assert_eq!(sample["responses"], 1);
    assert_eq!(sample["total_input_tokens"], 220);
    assert_eq!(sample["known_cached_input_tokens"], 50);
    assert_eq!(sample["output_tokens"], 24);
    assert_eq!(sample["estimated_usd"], 0.0007975);
    assert_eq!(sample["unpriced_tokens"], 0);
    assert!(summary["providers"][1].get("sample_daily").is_none());

    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let meta = fs::metadata(&root).unwrap();
    fs::create_dir(root.join("sessions")).unwrap();
    let now = OffsetDateTime::now_utc();
    let at = now.format(&Rfc3339).unwrap();
    let mut logs = vec![
        json!({"type":"session_meta","payload":{"id":"private-session"}}),
        json!({"type":"turn_context","payload":{"model":"gpt-5.4"}}),
    ];
    for (i, o, r, cumulative_i, cumulative_o, cumulative_r) in
        [(110, 12, 25, 110, 12, 25), (330, 36, 75, 440, 48, 100)]
    {
        logs.push(
            json!({"type":"token_usage_record","timestamp":at,"payload":{
                "thread_id":"private-session","response_id":format!("ordinary-{i}"),
                "usage":{"input_tokens":i,"output_tokens":o,"cached_input_tokens":r},
                "thread_token_usage":{"input_tokens":cumulative_i,"output_tokens":cumulative_o,
                "cached_input_tokens":cumulative_r}
            }}),
        );
    }
    fs::write(
        root.join("sessions/test.jsonl"),
        logs.iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n"),
    )
    .unwrap();
    let mut report = device_report_with_receipts(
        30,
        now,
        |id| {
            if id == "codex" {
                (vec![(root.clone(), meta.dev(), meta.ino())], false)
            } else {
                (vec![], false)
            }
        },
        |_, session| session == "private-session",
        history.receipt_lookup(),
    );
    history.include_in(&mut report);
    let device = serde_json::to_value(report).unwrap();
    let provider = &device["providers"][0];
    assert_eq!(provider["scope"], "device");
    assert_eq!(provider["pending_receipts"], false);
    assert_eq!(provider["read_incomplete"], false);
    assert_eq!(provider["daily"], codex["daily"]);
    assert_eq!(provider["workspace_daily"], codex["daily"]);
    assert_eq!(provider["sample_daily"], codex["sample_daily"]);
}

#[test]
fn sample_usage_missing_prices_do_not_invent_cache_hits_or_charges() {
    let (mut state, target) = observed();
    assert!(!state.record_sample(&target, "source", "r", None, [12, 3], None));
    for (turn, model, cache) in [
        ("a", None, Some(7)),
        ("b", Some("gpt-5.4"), None),
        ("c", Some("gpt-5.4"), Some(13)),
    ] {
        let chat = state.chats.get_mut(MAIN).unwrap();
        chat.agent.target.turn_id = Some(turn.into());
        chat.execution = Some(Dispatch {
            submitted: true,
            ..Default::default()
        });
        let target = chat.agent.target.clone();
        assert!(!state.record_sample(&target, "stale", "r", model, [12, 3], cache));
        assert!(!state.record_sample(&target, turn, "", model, [12, 3], cache));
        assert!(!state.record_sample(&target, turn, "r", model, [u64::MAX, 3], cache));
        assert!(state.record_sample(&target, turn, &format!("r-{turn}"), model, [12, 3], cache));
    }
    assert_eq!(state.usage_revision, Some(3));
    assert!(state.chats[MAIN].agent.usage.is_none());
    let summary = state.usage_summary(30).unwrap();
    let codex = &summary["providers"][0];
    let sample = &codex["sample_daily"][0];
    assert_eq!(sample["responses"], 3);
    assert_eq!(sample["known_cached_input_tokens"], 7);
    assert_eq!(sample["input_without_cache_detail"], 24);
    assert_eq!(sample["unpriced_tokens"], 45);
    assert!(sample["estimated_usd"].is_null());
    assert_eq!(codex["daily"][0]["total_tokens"], 45);
    assert!(codex["daily"][0]["estimated_usd"].is_null());
}

#[test]
fn sample_usage_allows_only_the_completed_turn_tail_until_retirement() {
    use crate::queue::Outcome;
    let (mut state, target) = observed();
    let chat = state.chat(&target).unwrap();
    chat.agent.target.turn_id = Some("source".into());
    let target = chat.agent.target.clone();
    let sample = |state: &mut State| {
        state.record_sample(
            &target,
            "source",
            "response",
            Some("gpt-5.4"),
            [220, 24],
            Some(50),
        )
    };
    for outcome in [Outcome::Interrupted, Outcome::Failed, Outcome::Completed] {
        state
            .chat(&target)
            .unwrap()
            .execution
            .as_mut()
            .unwrap()
            .terminal = Some(outcome);
        assert_eq!(sample(&mut state), outcome == Outcome::Completed);
    }
    assert!(!sample(&mut state));
    state.chat(&target).unwrap().execution = None;
    assert!(!sample(&mut state));
    assert_eq!(state.usage_revision, Some(1));
    assert_eq!(day(&state)["total_tokens"], 244);
}
