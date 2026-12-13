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
        r#"Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost
2025-01-01T15:00:00Z,secret,10,20,30,40,100,$0.35
2025-01-01T15:01:00Z,secret,10,20,"1,000",40,1070,Included
2025-01-01T15:02:00Z,secret,10,20,30,40,200,$200
2024-12-31T15:03:00Z,secret,10,20,30,40,100,$0.35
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
fn bounded_inputs_and_cli() {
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
    assert_eq!(run(&["--help".into()]), 0);
    for d in ["0", "366", "-2", "x"] {
        assert_eq!(run(&["--days".into(), d.into()]), 2);
    }
    let opts = Options::try_parse_from(["usage", "--days", "90", "--json"]).unwrap();
    assert_eq!(opts.days, 90);
    assert!(opts.json);
}

#[test]
fn cli_uses_only_its_configured_sources() {
    let tmp = tempdir().unwrap();
    let home = tmp.path();
    write(home, "custom/sessions/live.jsonl", CODEX);
    let configured = |key: &str| match key {
        "HOME" => Some(home.to_owned()),
        "CODEX_HOME" => Some(home.join("custom")),
        _ => None,
    };
    assert_eq!(run_with(&["--json".into()], configured), 0);
    assert_eq!(run_with(&[], configured), 0);
    assert_eq!(run_with(&[], |_| None), 1);
}

#[test]
fn standard_price_tables_have_positive_input_prices_and_exact_model_names() {
    let t = Tokens {
        input: 1_000_000,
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
        ("claude-haiku-5-5", 0.5),
    ] {
        for model in models.split_whitespace() {
            close(t.estimate(model, 0), input);
        }
    }
    close(
        Tokens {
            input: 100_000,
            ..t
        }
        .estimate("claude-haiku-5-5", 0),
        0.01,
    );
    assert_eq!(t.estimate("gpt-5.4-unlisted", 0), None);
    assert_eq!(Tokens { write: 1, ..t }.estimate("gpt-5.4", 0), None);
    close(
        Tokens {
            write: 1_000_000,
            ..t
        }
        .estimate("gpt-6.3-astra", 0),
        18.,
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
fn selected_cursor_csv_is_read_once_in_isolation_and_never_copied() {
    let tmp = tempdir().unwrap();
    let home = tmp.path();
    let file = home.join("Private name.CSV");
    let command = || {
        run_with(
            &["--cursor-only".into(), "--json".into()],
            |name| match name {
                "HOME" => Some(home.to_owned()),
                "MX_USAGE_CURSOR_CSV" => Some(file.clone()),
                _ => panic!("unrelated provider read"),
            },
        )
    };
    assert_eq!(command(), 1);
    fs::write(&file, "Date,Model\n2025-01-01T00:00:00Z,secret").unwrap();
    assert_eq!(command(), 1);
    let data = "Date,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output,Cost\n2025-01-01T00:00:00Z,1,2,3,4,0.01";
    fs::write(&file, data).unwrap();
    assert_eq!(command(), 0);
    assert_eq!(fs::read_to_string(&file).unwrap(), data);
    assert_eq!(fs::read_dir(home).unwrap().count(), 1);
    fs::rename(&file, home.join("original.csv")).unwrap();
    symlink(home.join("original.csv"), &file).unwrap();
    assert_eq!(command(), 1);
    assert_eq!(
        run_with(&["--cursor-only".into()], |name| if name == "HOME" {
            Some(home.to_owned())
        } else {
            Some("relative.csv".into())
        }),
        1
    );
}
