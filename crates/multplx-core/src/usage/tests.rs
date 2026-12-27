use super::*;
use std::{fs, os::unix::fs::symlink, path::Path};
use tempfile::tempdir;
use time::format_description::well_known::Rfc3339;

fn write(root: &Path, relative: &str, data: impl AsRef<[u8]>) {
    let path = root.join(relative);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, data).unwrap();
}

fn fixture(home: &Path) -> Report {
    let at = OffsetDateTime::parse("2025-01-02T12:00:00Z", &Rfc3339).unwrap();
    report(2, at, |_, dir| home.join(dir))
}

fn close(v: Option<f64>, expected: f64) {
    assert!((v.unwrap() - expected).abs() < 1e-9, "{v:?} != {expected}");
}

const CODEX: &str = r#"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}
{"timestamp":"2025-01-01T19:00:00-05:00","type":"response_item","payload":{"type":"function_call","call_id":"secret","arguments":"secret"}}
{"timestamp":"2025-01-02T00:00:01Z","type":"response_item","payload":{"type":"function_call_output","output":"secret"}}
{"timestamp":"2025-01-02T00:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"output_tokens":500,"total_tokens":5500},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":600,"output_tokens":100,"reasoning_output_tokens":75,"total_tokens":1100}},"rate_limits":{"plan_type":"plus","primary":{"window_minutes":300,"used_percent":30}}}}
{"timestamp":"2025-01-02T00:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"output_tokens":500,"total_tokens":5500},"last_token_usage":{"input_tokens":1000,"output_tokens":100,"total_tokens":1100}},"rate_limits":{"limit_id":"codex","plan_type":"prolite","primary":{"window_minutes":300,"used_percent":42.5,"resets_at":1735822000},"secondary":{"window_minutes":10080,"used_percent":5}}}}
{"timestamp":"2025-01-02T00:00:03Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"other","plan_type":"secret","primary":{"window_minutes":300,"used_percent":3}}}}
{"timestamp":"2025-01-03T00:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":5000000}}}}
"#;

#[test]
fn codex_archive_and_live_replays_use_last_usage_and_newest_plan() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    write(h, ".codex/sessions/2025/01/01/live.jsonl", CODEX);
    write(
        h,
        ".codex/archived_sessions/archive.jsonl.zst",
        zstd::encode_all(CODEX.as_bytes(), 1).unwrap(),
    );
    let r = fixture(h);
    let p = &r.providers[0];
    assert_eq!(p.status, "available");
    assert_eq!(p.plan, Some("Pro"));
    assert_eq!(p.limits.len(), 2);
    assert_eq!(p.limits[0].used_percent, 42.5);
    assert_eq!(p.limits[0].resets_at, Some(1735822000));
    assert_eq!(p.limits[1].resets_at, None);
    assert_eq!(p.daily.len(), 1);
    let d = &p.daily[0];
    assert_eq!(d.date, "2025-01-02");
    assert_eq!(
        (
            d.input_tokens,
            d.output_tokens,
            d.cache_read_tokens,
            d.total_tokens,
            d.tools
        ),
        (400, 100, 600, 1100, 1)
    );
    close(d.estimated_usd, 0.00744);
    assert!(r.text().contains("42.5%"));
    assert!(!serde_json::to_string(&r).unwrap().contains("secret"));
}

#[test]
fn baseline_outside_range_and_unknown_prices() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    write(
        h,
        ".codex/sessions/file.jsonl",
        r#"{"timestamp":"2024-12-31T23:59:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"output_tokens":10}}}}
{"timestamp":"2025-01-01T23:59:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":200,"output_tokens":20}}}}
{"timestamp":"2025-01-02T00:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":3,"cached_input_tokens":4}}}}
{"timestamp":"2025-01-02T00:02:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"output_tokens":0,"total_tokens":40000}}}}
{"timestamp":"2025-01-02T00:03:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":15}}}}
broken"#,
    );
    let r = fixture(h);
    let p = &r.providers[0];
    assert_eq!(p.status, "partial");
    assert_eq!(p.daily.len(), 2);
    assert_eq!(p.daily[0].unpriced_tokens, 110);
    assert_eq!(p.daily[0].estimated_usd, None);
    assert_eq!(p.daily[1].total_tokens, 15);
}

#[test]
fn claude_streamed_blocks_and_pi_forks_are_counted_once() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    write(
        h,
        ".claude/projects/a/agents/sub.jsonl",
        r#"{"type":"user","message":"secret"}
{"timestamp":"2025-01-01T11:30:00Z","type":"assistant","message":{"id":"a","model":"claude-sonnet-4-5-20250929","content":[{"type":"tool_use","id":"t"}],"usage":{"input_tokens":100,"output_tokens":10}}}
{"timestamp":"2025-01-01T11:30:01Z","type":"assistant","message":{"id":"a","model":"claude-sonnet-4-5-20250929","content":[{"type":"tool_use","id":"t"},{"type":"server_tool_use","id":"s"}],"usage":{"input_tokens":100,"output_tokens":20,"cache_creation_input_tokens":100,"cache_creation":{"ephemeral_1h_input_tokens":40},"cache_read_input_tokens":500}}}
{"timestamp":"2025-01-01T11:30:01Z","type":"assistant","message":{"id":"a","usage":{"input_tokens":100}}}
"#,
    );
    let rows = r#"{"type":"message","id":"aaa","timestamp":"2025-01-01T11:30:00Z","message":{"role":"assistant","model":"claude-opus-4-6","content":[{"type":"toolCall"}],"usage":{"input":100,"output":10,"cacheRead":13,"cacheWrite":7,"totalTokens":130,"cost":{"total":0.12}}}}
{"type":"usage","id":"bbb","timestamp":"2025-01-01T11:30:01Z","model":"gpt-5.4","usage":{"input":100,"cacheRead":100,"cost":{"total":0}}}
{"type":"compaction","id":"ccc","timestamp":"2025-01-01T11:30:02Z","usage":{"output":10}}
{"type":"branch_summary","id":"ddd","timestamp":"2025-01-01T11:30:03Z","usage":{"output":20}}
"#;
    write(h, ".pi/agent/sessions/p/first.jsonl", rows);
    write(h, ".pi/agent/sessions/p/fork.jsonl", rows);
    let r = fixture(h);
    let claude = &r.providers[1].daily[0];
    assert_eq!((claude.total_tokens, claude.tools), (720, 2));
    close(claude.estimated_usd, 0.001215);
    let pi = &r.providers[3].daily[0];
    assert_eq!(
        (pi.total_tokens, pi.tools, pi.unpriced_tokens),
        (360, 1, 30)
    );
    close(pi.reported_usd, 0.12);
    close(pi.estimated_usd, 0.000275);
}

#[test]
fn cursor_export_requires_consistent_accounting_and_omits_tools() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    write(
        h,
        ".cursor/usage.csv",
        r#"Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost,Currency
2025-01-01T15:00:00Z,secret,10,20,30,40,100,$0.35,USD
2025-01-01T15:01:00Z,secret,10,20,"1,000",40,1070,Included,USD
2025-01-01T15:02:00Z,secret,10,20,30,40,200,$200,USD
2024-12-31T15:03:00Z,secret,10,20,30,40,100,$0.35,USD
"#,
    );
    let r = fixture(h);
    let p = &r.providers[2];
    assert_eq!(p.status, "partial");
    assert!(!p.has_tools);
    assert_eq!(p.daily[0].total_tokens, 1170);
    assert_eq!(p.daily[0].unpriced_tokens, 1070);
    close(p.daily[0].reported_usd, 0.35);
    assert!(!r.text().contains("secret"));
}

#[test]
fn bounded_inputs() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    assert!(
        fixture(h)
            .providers
            .iter()
            .all(|p| p.status == "unavailable")
    );
    write(h, ".codex/sessions/bad.jsonl.zst", "broken");
    write(
        h,
        ".codex/sessions/file.jsonl",
        format!("{}\n{CODEX}", "x".repeat(2 * 1024 * 1024 + 4)),
    );
    write(h, ".cursor/usage.csv", "");
    fs::File::create(h.join(".cursor/usage.csv"))
        .unwrap()
        .set_len(17 * 1024 * 1024)
        .unwrap();
    symlink(
        h.join(".codex/sessions"),
        h.join(".codex/archived_sessions"),
    )
    .unwrap();
    let r = fixture(h);
    assert_eq!(r.providers[0].status, "partial");
    assert_eq!(r.providers[0].daily[0].total_tokens, 1100);
    assert_eq!(r.providers[2].status, "unavailable");
}

#[test]
fn standard_price_tables_have_positive_input_prices_and_exact_model_names() {
    let t = Tokens {
        input: 100_000,
        ..Tokens::default()
    };
    for (models, input) in [
        (
            "gpt-6.3-astra gpt-6.2-astra claude-fable-5-2 claude-mythos-5-2",
            8.,
        ),
        ("gpt-6-astra claude-mythos-5 claude-mythos-5-1", 10.),
        (
            "gpt-6.2-sol gpt-6.1-sol gpt-6-sol gpt-5.6-terra claude-sonnet-5-5 claude-sonnet-5",
            2.,
        ),
        ("gpt-6.1-terra claude-haiku-4-5", 1.),
        ("gpt-6-luna", 0.1),
        ("gpt-5.6-sol gpt-5.5 claude-opus-4-6", 5.),
        ("gpt-5.6-luna", 0.2),
        ("gpt-5.4", 2.5),
        ("gpt-5.4-mini", 0.75),
        ("gpt-5.2", 1.75),
        ("claude-opus-5-5", 4.),
        ("claude-opus-4-1", 15.),
        ("claude-sonnet-4-6", 3.),
        ("claude-haiku-5-5", 0.1),
    ] {
        for model in models.split_whitespace() {
            close(t.estimate(model, 0, None), input / 10.);
        }
    }
    close(
        Tokens {
            input: 1_000_000,
            ..t
        }
        .estimate("claude-haiku-5-5", 0, None),
        0.5,
    );
    assert_eq!(t.estimate("gpt-5.4-unlisted", 0, None), None);
    assert_eq!(Tokens { write: 1, ..t }.estimate("gpt-5.4", 0, None), None);
    close(
        Tokens {
            write: 100_000,
            ..t
        }
        .estimate("gpt-6.3-astra", 0, None),
        1.8,
    );
}

#[test]
fn limit_only_snapshot_keeps_observation_without_inventing_activity() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    write(
        h,
        ".codex/sessions/live.jsonl",
        r#"{"timestamp":"2025-01-02T00:01:00Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"plan_type":"secret","primary":{"window_minutes":300,"used_percent":10}}}}
{"timestamp":"2025-01-02T00:01:01Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"plan_type":"plus","primary":{"window_minutes":300,"used_percent":110}}}}"#,
    );
    let report = fixture(h);
    let p = &report.providers[0];
    assert!(!p.has_tokens && !p.has_tools);
    assert_eq!(p.plan, None);
    assert_eq!(p.status, "partial");
    assert_eq!(p.limits[0].used_percent, 10.);
    assert!(!report.text().contains("secret"));
}

#[test]
fn resumed_log_snapshot_at_different_time_belongs_to_original_day() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    let first = r#"{"type":"session_meta","payload":{"id":"session"}}
{"type":"turn_context","payload":{"model":"gpt-5.4"}}
{"timestamp":"2025-01-01T00:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"output_tokens":5,"total_tokens":105},"last_token_usage":{"input_tokens":100,"output_tokens":5}}}}"#;
    write(h, ".codex/sessions/2025/01/01/original.jsonl", first);
    write(
        h,
        ".codex/sessions/2025/01/02/resumed.jsonl",
        first.replace("01-01T", "01-02T"),
    );
    let r = fixture(h);
    assert_eq!(r.providers[0].daily.len(), 1);
    assert_eq!(r.providers[0].daily[0].date, "2025-01-01");
    assert_eq!(r.providers[0].daily[0].total_tokens, 105);
    write(
        h,
        ".codex/sessions/2024/12/original.jsonl",
        first.replace("2025-01-01T", "2024-12-31T"),
    );
    assert!(fixture(h).providers[0].daily.is_empty());
}

#[test]
fn cursor_cost_requires_explicit_currency_and_does_not_sum_other_dollars() {
    let tmp = tempdir().unwrap();
    let h = tmp.path();
    let header = "Date,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output,Cost";
    let row = "2025-01-01T15:00:00Z,10,20,30,40";
    write(
        h,
        ".cursor/usage.csv",
        format!("{header}\n{row},$1.00\n{row},0.50\n"),
    );
    let day = &fixture(h).providers[2].daily[0];
    assert_eq!(day.reported_usd, None);
    assert_eq!(day.unpriced_tokens, 200);
    write(
        h,
        ".cursor/usage.csv",
        format!("{header},Currency\n{row},$1.00,CAD\n{row},0.50,USD\n"),
    );
    let day = &fixture(h).providers[2].daily[0];
    close(day.reported_usd, 0.50);
    assert_eq!(day.unpriced_tokens, 100);
    assert_eq!(day.total_tokens, 200);
}

#[test]
fn failed_read_without_usable_events_is_distinct_from_clean_empty_history() {
    let tmp = tempdir().unwrap();
    let home = tmp.path();
    write(
        home,
        ".codex/sessions/incomplete.jsonl",
        r#"{"type":"event_msg","payload":"#,
    );
    write(home, ".claude/projects/bad.jsonl.zst", "not compressed");
    write(home, ".cursor/usage.csv", "invalid\nrecord");
    let report = fixture(home);
    let wire = serde_json::to_value(&report).unwrap();
    for (index, provider) in report.providers.iter().take(3).enumerate() {
        assert!(provider.daily.is_empty());
        assert!(!provider.has_tokens);
        assert_eq!(provider.status, "unavailable");
        assert_eq!(wire["providers"][index]["read_incomplete"], true);
        assert!(!provider.note.contains("No recorded usage"));
    }
    assert_eq!(wire["providers"][3]["read_incomplete"], false);
    assert!(report.providers[3].daily.is_empty());
}

#[test]
fn explicit_zeroes_survive_real_ingestion_without_pricing_or_inventing_missing_days() {
    let tmp = tempdir().unwrap();
    let home = tmp.path();
    write(
        home,
        ".codex/sessions/live.jsonl",
        r#"{"timestamp":"2025-01-01T09:00:00Z","type":"response_item","payload":{"type":"function_call","call_id":"t1"}}
{"timestamp":"2025-01-02T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"output_tokens":0}}}}
{"timestamp":"2025-01-02T10:00:01Z","type":"response_item","payload":{"type":"function_call","call_id":"t2"}}
broken"#,
    );
    write(
        home,
        ".claude/projects/a/live.jsonl",
        r#"{"timestamp":"2025-01-01T10:00:00Z","type":"assistant","message":{"id":"a","usage":{}}}
{"timestamp":"2025-01-02T10:00:00Z","type":"assistant","message":{"id":"b","usage":{"input_tokens":0,"output_tokens":0}}}"#,
    );
    write(
        home,
        ".cursor/usage.csv",
        "Date,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output\n2025-01-02T10:00:00Z,0,0,0,0\n",
    );
    write(
        home,
        ".pi/agent/sessions/p.jsonl",
        r#"{"timestamp":"2025-01-02T10:00:00Z","type":"usage","id":"x","usage":{"input":0,"output":0}}"#,
    );
    let report = fixture(home);
    let codex = &report.providers[0];
    assert_eq!(codex.status, "partial");
    assert!(codex.read_incomplete);
    assert_eq!(codex.daily.len(), 2);
    assert!(!codex.daily[0].has_tokens);
    assert_eq!(codex.daily[0].tools, 1);
    assert_eq!(codex.daily[1].tools, 1);
    for provider in &report.providers {
        assert!(provider.has_tokens, "{}", provider.id);
        let day = provider.daily.last().unwrap();
        assert!(day.has_tokens);
        assert_eq!(day.date, "2025-01-02");
        assert_eq!(day.total_tokens, 0);
        assert_eq!(day.reported_usd, None);
        assert_eq!(day.estimated_usd, None);
        assert_eq!(day.unpriced_tokens, 0);
        if provider.id != "codex" {
            assert_eq!(provider.daily.len(), 1);
            assert_eq!(provider.status, "available");
            assert!(!provider.read_incomplete);
        }
    }
}

#[test]
fn synthetic_context_size_and_empty_token_object_are_not_zero_activity() {
    let tmp = tempdir().unwrap();
    write(
        tmp.path(),
        ".codex/sessions/live.jsonl",
        r#"{"timestamp":"2025-01-01T08:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{}}}}
{"timestamp":"2025-01-02T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"output_tokens":0,"total_tokens":40000}}}}"#,
    );
    let report = fixture(tmp.path());
    assert!(!report.providers[0].has_tokens);
    assert!(report.providers[0].daily.is_empty());
}

#[test]
fn request_tiers_include_cache_and_never_reprice_the_entire_day() {
    let astra = |read| estimate_usd("gpt-6.3-astra", 100_000, 1000, read, 2000, 1000);
    close(astra(170_000), 0.938);
    close(astra(170_001), 1.8560008);
    close(
        estimate_usd("claude-haiku-5-5", 99_900, 1000, 90, 10, 0),
        0.01049215,
    );
    close(
        estimate_usd("claude-haiku-5-5", 99_900, 1000, 91, 10, 0),
        0.0524608,
    );
    close(estimate_usd("claude-opus-5-6", 100, 20, 10, 5, 2), 0.000833);
    close(
        estimate_usd("gpt-5.4-2026-03-05", 0, 100, 300_000, 0, 0),
        0.15225,
    );
    close(estimate_usd("gpt-5.4-mini", 300_000, 0, 0, 0, 0), 0.225);

    let tmp = tempdir().unwrap();
    write(
        tmp.path(),
        ".codex/sessions/mixed.jsonl",
        r#"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}
{"timestamp":"2025-01-02T00:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":200000}}}}
{"timestamp":"2025-01-02T00:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":200000}}}}
{"type":"turn_context","payload":{"model":"gpt-5.3-codex"}}
{"timestamp":"2025-01-02T00:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"output_tokens":100000}}}}
{"type":"turn_context","payload":{"model":"unknown"}}
{"timestamp":"2025-01-02T00:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"output_tokens":50000}}}}"#,
    );
    let report = fixture(tmp.path());
    let day = &report.providers[0].daily[0];
    close(day.estimated_usd, 4.6);
    assert_eq!((day.total_tokens, day.unpriced_tokens), (550_000, 50_000));
}

#[test]
fn published_price_changes_apply_on_the_utc_observation_date() {
    let at = |model, date: &str, counts| {
        let ms = OffsetDateTime::parse(date, &Rfc3339)
            .unwrap()
            .unix_timestamp()
            * 1000;
        estimate_usd_at("codex", model, ms, counts)
    };
    let counts = [1000, 50, 1000, 100, 0];
    let before = "2026-07-29T23:59:59Z";
    let after = "2026-07-29T17:00:00-07:00";
    close(at("gpt-5.6-terra", before, counts), 0.0038125);
    close(at("gpt-5.6-terra", after, counts), 0.00305);
    close(at("gpt-5.6-luna", before, counts), 0.001525);
    close(at("gpt-5.6-luna", after, counts), 0.000305);
    let sol = |date| at("gpt-5.6-sol", date, [1000, 100, 100, 100, 0]);
    close(sol("2026-08-20T23:59:59Z"), 0.008675);
    close(sol("2026-08-21T00:00:00Z"), 0.00654);
    close(sol("2026-11-29T23:59:59Z"), 0.00654);
    close(sol("2026-11-30T00:00:00Z"), 0.008675);
}

#[test]
fn pricing_keeps_unresolved_routes_and_inconsistent_counters_unknown() {
    for (provider, model) in [
        ("codex", "gpt-6.3"),
        ("codex", "gpt-6.3-astra-experimental"),
        ("claude", "gpt-5.4"),
        ("codex", "claude-opus-5-6"),
        ("cursor", "auto"),
        ("cursor", "composer"),
        ("other", "gpt-5.4"),
    ] {
        assert_eq!(estimate_usd_at(provider, model, 0, [20, 30, 0, 0, 0]), None);
    }
    for parts in [
        [0; 5],
        [10, 1, 0, 1, 2],
        [u64::MAX, 0, 1, 0, 0],
        [1, u64::MAX, 0, 0, 0],
    ] {
        assert_eq!(estimate_usd_at("claude", "claude-opus-5-6", 0, parts), None);
    }
    assert_eq!(estimate_usd("composer-2.5", 5, 10, 0, 1, 0), None);
    close(
        estimate_usd_at("cursor", "composer-2.5-fast", 0, [100, 10, 50, 0, 0]),
        0.000475,
    );
}

#[test]
fn cursor_model_estimates_fill_only_rows_without_reported_usd() {
    let tmp = tempdir().unwrap();
    write(
        tmp.path(),
        ".cursor/usage.csv",
        r#"Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Cost (USD)
2025-01-01T16:00:00Z,composer-2.5,0,100,50,10,Included
2025-01-01T16:01:00Z,claude-sonnet-5-6,4,100,50,10,
2025-01-01T16:02:00Z,claude-sonnet-5-6,4,100,50,10,0.25
2025-01-01T16:03:00Z,composer-2.5-fast,0,100,50,10,0
2025-01-01T16:04:00Z,auto,0,100,50,10,
"#,
    );
    let report = fixture(tmp.path());
    let day = &report.providers[2].daily[0];
    close(day.reported_usd, 0.25);
    close(day.estimated_usd, 0.0004);
    assert_eq!(day.unpriced_tokens, 160);
}
