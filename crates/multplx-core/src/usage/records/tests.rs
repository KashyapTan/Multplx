use super::*;

fn scan(id: &'static str) -> Scan {
    Scan::new(id, 2, timestamp("2026-12-26T12:00:00Z").unwrap())
}

fn log(scan: &mut Scan, rows: &str) {
    let mut session = Session::default();
    for line in rows.trim().lines() {
        if session.parse(scan, line.as_bytes()).is_none() {
            scan.partial = true;
        }
    }
}

const LEDGER: &str = r#"
{"type":"session_meta","payload":{"id":"secret-thread","creator_account_id":"secret-account"}}
{"type":"turn_context","payload":{"model":"gpt-6.2-sol"}}
{"type":"token_usage_record","timestamp":"2026-12-25T10:00:00Z","payload":{"thread_id":"secret-thread","response_id":"secret-one","model":"gpt-6.3-astra","usage":{"input_tokens":10000,"cached_input_tokens":7000,"cache_write_input_tokens":1000,"output_tokens":500,"reasoning_output_tokens":250,"total_tokens":10500},"turn_token_usage":{"input_tokens":10000,"output_tokens":500},"thread_token_usage":{"input_tokens":20000,"output_tokens":1000}}}
{"type":"event_msg","timestamp":"2026-12-25T10:00:01Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20000,"output_tokens":1000},"last_token_usage":{"input_tokens":10000,"output_tokens":500}},"rate_limits":{"limit_id":"codex","primary":{"used_percent":12,"window_minutes":300}}}}
{"type":"token_usage_record","timestamp":"2026-12-25T10:00:02Z","payload":{"response_id":"secret-two","usage":{"input_tokens":2000,"output_tokens":100}}}
"#;

#[test]
fn codex_prices_each_response_once_under_its_own_model() {
    let mut s = scan("codex");
    s.workspace = Some(std::sync::Arc::new(|id, thread| {
        id == "codex" && thread == "secret-thread"
    }));
    log(&mut s, &LEDGER.replace("-25T", "-26T"));
    log(&mut s, LEDGER);
    assert!(s.events.values().all(|e| e.workspace == Some(true)));
    let p = s.finish("Device usage");
    assert!(!p.read_incomplete);
    assert!(p.limits.is_empty());
    assert_eq!(p.daily.len(), 1);
    let d = &p.daily[0];
    assert_eq!(d.date, "2026-12-25");
    assert_eq!(
        (
            d.input_tokens,
            d.cache_read_tokens,
            d.cache_write_tokens,
            d.output_tokens,
            d.total_tokens
        ),
        (4000, 7000, 1000, 600, 12600)
    );
    assert!((d.estimated_usd.unwrap() - 0.0538).abs() < 1e-10);
    assert!(!serde_json::to_string(&p).unwrap().contains("secret"));
}

#[test]
fn codex_response_identity_is_scoped_to_the_thread_across_window_boundaries() {
    for old_first in [true, false] {
        let mut s = scan("codex");
        let old = LEDGER.replace("-25T", "-24T");
        if old_first {
            log(&mut s, &old);
        }
        log(&mut s, LEDGER);
        log(&mut s, &LEDGER.replace("secret-thread", "another-thread"));
        if !old_first {
            log(&mut s, &old);
        }
        let p = s.finish("Device usage");
        assert_eq!(p.daily.len(), 1);
        assert_eq!(p.daily[0].total_tokens, 12600);
    }
}

#[test]
fn codex_fork_uses_copied_counters_as_a_baseline_only() {
    let mut s = scan("codex");
    log(
        &mut s,
        r#"
{"type":"session_meta","timestamp":"2026-12-26T01:00:00Z","payload":{"id":"child","forked_from_id":"parent"}}
{"type":"session_meta","payload":{"id":"parent"}}
{"type":"token_usage_record","timestamp":"2026-12-26T01:00:00.020Z","payload":{"thread_id":"parent","response_id":"old","usage":{"input_tokens":900,"output_tokens":90}}}
{"type":"event_msg","timestamp":"2026-12-26T01:00:00.030Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":900,"output_tokens":90},"last_token_usage":{"input_tokens":900,"output_tokens":90}}}}
{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}
{"type":"event_msg","timestamp":"2026-12-26T01:00:03Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":100}}}}
{"type":"event_msg","timestamp":"2026-12-26T01:00:04Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":100}}}}
{"type":"token_usage_record","timestamp":"2026-12-26T01:00:05Z","payload":{"thread_id":"child","response_id":"new","usage":{"input_tokens":10,"output_tokens":1}}}
"#,
    );
    let p = s.finish("Device usage");
    assert!(!p.read_incomplete);
    assert_eq!(p.daily[0].total_tokens, 121);
}

#[test]
fn codex_overlapping_snapshots_do_not_replace_explicit_requests() {
    let mut s = scan("codex");
    let old = r#"
{"type":"session_meta","payload":{"id":"secret-thread"}}
{"type":"event_msg","timestamp":"2026-12-25T10:00:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20000,"output_tokens":1000},"last_token_usage":{"input_tokens":10000,"output_tokens":500}}}}
"#;
    log(&mut s, old);
    log(&mut s, LEDGER);
    log(&mut s, old);
    let d = &s.finish("Device usage").daily[0];
    assert_eq!((d.total_tokens, d.unpriced_tokens), (12600, 0));
}

#[test]
fn codex_invalid_channels_never_become_zeroes_or_estimates() {
    let mut s = scan("codex");
    log(
        &mut s,
        r#"
{"type":"token_usage_record","timestamp":"2026-12-26T01:00:00Z","payload":{"response_id":"a","usage":{"input_tokens":1,"cached_input_tokens":1,"cache_write_input_tokens":1,"output_tokens":5}}}
{"type":"token_usage_record","timestamp":"2026-12-26T01:00:01Z","payload":{"response_id":"b","usage":{"input_tokens":2,"output_tokens":1,"reasoning_output_tokens":5}}}
{"type":"token_usage_record","timestamp":"2026-12-26T01:00:02Z","payload":{"response_id":"c","usage":{"input_tokens":2,"output_tokens":5,"total_tokens":3}}}
{"type":"token_usage_record","timestamp":"2026-12-26T01:00:03Z","payload":{"response_id":"d","usage":{"input_tokens":0,"output_tokens":0,"total_tokens":42000}}}
{"type":"token_usage_record","timestamp":"2026-12-26T01:00:04Z","payload":{"response_id":"e","usage":{"input_tokens":2,"output_tokens":5}}}
"#,
    );
    let p = s.finish("Device usage");
    assert!(p.read_incomplete);
    assert_eq!(
        (p.daily[0].total_tokens, p.daily[0].unpriced_tokens),
        (7, 7)
    );
    assert_eq!(p.daily[0].estimated_usd, None);
}

#[test]
fn claude_merge_is_order_independent_and_preserves_request_and_advisor_models() {
    let start = r#"{"type":"assistant","timestamp":"2026-12-25T23:59:50Z","sessionId":"secret-session","requestId":"secret-first","message":{"id":"m","model":"claude-opus-5-6","content":[{"type":"text","text":"secret prompt"}],"usage":{"input_tokens":100,"cache_read_input_tokens":80,"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":30},"output_tokens":1}}}"#;
    let end = r#"{"type":"assistant","timestamp":"2026-12-26T00:00:01Z","sessionId":"secret-session","requestId":"secret-first","message":{"id":"m","usage":{"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":20,"ephemeral_1h_input_tokens":10},"output_tokens":10,"output_tokens_details":{"thinking_tokens":8},"iterations":[{"type":"message","input_tokens":100},{"type":"advisor_message","model":"claude-sonnet-5-6","input_tokens":5,"output_tokens":2}]}}}"#;
    let next = r#"{"type":"assistant","timestamp":"2026-12-26T00:00:03Z","sessionId":"secret-session","requestId":"secret-second","message":{"id":"m","model":"claude-opus-5-6","usage":{"input_tokens":1,"output_tokens":2}}}"#;
    for rows in [[start, end, next], [next, end, start]] {
        let mut s = scan("claude");
        s.workspace = Some(std::sync::Arc::new(|_, id| id == "secret-session"));
        for row in rows {
            log(&mut s, row);
        }
        log(&mut s, end);
        assert!(s.events.values().all(|e| e.workspace == Some(true)));
        let p = s.finish("Device usage");
        assert!(!p.read_incomplete);
        assert_eq!(p.daily.len(), 2);
        let d = &p.daily[0];
        assert_eq!(
            (
                d.input_tokens,
                d.cache_read_tokens,
                d.cache_write_tokens,
                d.output_tokens
            ),
            (100, 80, 30, 10)
        );
        assert!((d.estimated_usd.unwrap() - 0.000796).abs() < 1e-10);
        assert_eq!(p.daily[1].total_tokens, 10);
        assert!((p.daily[1].estimated_usd.unwrap() - 0.000074).abs() < 1e-10);
        assert!(!serde_json::to_string(&p).unwrap().contains("secret"));
    }
}

#[test]
fn claude_excludes_synthetic_and_malformed_blocks_but_accepts_request_only_identity() {
    let mut s = scan("claude");
    log(
        &mut s,
        r#"
{"type":"assistant","timestamp":"2026-12-26T01:00:00Z","requestId":"a","message":{"model":"<synthetic>","usage":{"input_tokens":500,"output_tokens":300}}}
{"type":"assistant","timestamp":"2026-12-26T01:00:00Z","requestId":"b","message":{"model":"claude-opus-5-6","usage":{"cache_creation_input_tokens":10,"cache_creation":{"ephemeral_1h_input_tokens":30}}}}
{"type":"assistant","timestamp":"2026-12-26T01:00:00Z","requestId":"c","message":{"model":"claude-opus-5-6","usage":{"input_tokens":100,"cache_creation":{"ephemeral_1h_input_tokens":10,"ephemeral_5m_input_tokens":5},"output_tokens":20}}}
"#,
    );
    let p = s.finish("Device usage");
    assert!(p.read_incomplete);
    assert_eq!(p.daily[0].total_tokens, 135);
}

#[test]
fn quota_only_updates_are_visible_to_the_cli_but_not_device_history() {
    let quota = r#"{"type":"event_msg","timestamp":"2026-12-26T01:00:00Z","payload":{"type":"token_count","info":null,"rate_limits":{"plan_type":"team","primary":{"used_percent":99,"window_minutes":300}}}}"#;
    let mut local = scan("codex");
    log(&mut local, quota);
    assert_eq!(local.limits[0].used_percent, 99.);
    let mut device = scan("codex");
    device.workspace = Some(std::sync::Arc::new(|_, _| false));
    log(&mut device, quota);
    let p = device.finish("Device usage");
    assert!(p.limits.is_empty() && p.plan.is_none());
    assert!(p.observed_at.is_none() && p.daily.is_empty());
}

const REQUEST: &str = r#"{"type":"token_usage_record","timestamp":"2026-12-26T01:00:00Z","payload":{"thread_id":"a","response_id":"r","usage":{"input_tokens":10000,"cached_input_tokens":7000,"cache_write_input_tokens":1000,"output_tokens":500}}}"#;
const RICH: &str = r#"{"type":"session_meta","payload":{"id":"a"}}
{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}"#;

#[test]
fn codex_reconciles_exact_cross_profile_observations_without_a_thread_total() {
    let legacy = format!(
        r#"{RICH}
{{"type":"event_msg","timestamp":"2026-12-26T01:00:00Z","payload":{{"type":"token_count","info":{{"total_token_usage":{{"input_tokens":10000,"output_tokens":500}},"last_token_usage":{{"input_tokens":10000,"cached_input_tokens":7000,"cache_write_input_tokens":1000,"output_tokens":500}}}}}}}}"#
    );
    let identified = format!("{RICH}\n{REQUEST}");
    for rows in [[&legacy, &identified], [&identified, &legacy]] {
        let mut s = scan("codex");
        for row in rows {
            log(&mut s, row);
        }
        assert_eq!(s.events.len(), 1);
        // Matching time and all token channels must never coalesce two
        // independently identified responses or two distinct threads.
        log(&mut s, &identified.replace("\"r\"", "\"second\""));
        log(&mut s, &legacy.replace("\"a\"", "\"b\""));
        let p = s.finish("Device usage");
        assert!(!p.read_incomplete);
        assert_eq!(p.daily[0].total_tokens, 31500);
        assert!((p.daily[0].estimated_usd.unwrap() - 3. * 0.0488).abs() < 1e-10);
    }
}

#[test]
fn codex_duplicate_model_evidence_is_independent_of_file_order() {
    let rich = format!("{RICH}\n{REQUEST}");
    for rows in [[REQUEST, rich.as_str()], [rich.as_str(), REQUEST]] {
        let mut s = scan("codex");
        for row in rows {
            log(&mut s, row);
        }
        let p = s.finish("Device usage");
        let d = &p.daily[0];
        assert!(!p.read_incomplete);
        assert_eq!((d.total_tokens, d.unpriced_tokens), (10500, 0));
        assert!((d.estimated_usd.unwrap() - 0.0488).abs() < 1e-10);
    }
}

#[test]
fn codex_conflicting_duplicate_models_keep_unpriced_tokens() {
    let mut s = scan("codex");
    let rich = format!("{RICH}\n{REQUEST}");
    log(&mut s, &rich);
    log(&mut s, &rich.replace("gpt-6.3-astra", "gpt-6.2-sol"));
    let p = s.finish("Device usage");
    assert!(p.read_incomplete);
    assert_eq!(p.daily[0].unpriced_tokens, 10500);
    assert_eq!(p.daily[0].estimated_usd, None);
}
