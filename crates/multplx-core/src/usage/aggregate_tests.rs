use super::*;

fn scan(workspace: Option<bool>, tokens: u64) -> Report {
    let now = OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap();
    let mut scan = Scan::new("codex", 30, now);
    scan.workspace = Some(std::sync::Arc::new(|_, _| false));
    for (key, flag, input) in [("member", workspace, tokens), ("external", Some(false), 50)] {
        scan.events.insert(
            key.into(),
            Event {
                binding: Default::default(),
                at: now,
                workspace: flag,
                has_tokens: true,
                tokens: Tokens {
                    input,
                    output: 10,
                    ..Default::default()
                },
                estimated: Some(0.25),
                reported: None,
                tools: 1,
            },
        );
    }
    Report {
        days: 30,
        generated_at: now.unix_timestamp(),
        providers: vec![scan.finish("Device usage")],
    }
}

#[test]
fn device_day_merges_distinct_threads_and_deduplicates_workspace_estimates() {
    let mut report = scan(Some(true), 100);
    let day = report.generated_at.div_euclid(86_400);
    report.include_activity(
        "codex",
        day,
        Activity {
            input: 100,
            output: 10,
            unpriced: 110,
            ..Default::default()
        },
    );
    let p = &report.providers[0];
    assert_eq!(p.scope, "device");
    assert_eq!(p.daily[0].total_tokens, 170);
    assert_eq!(p.daily[0].estimated_usd, Some(0.50));
    assert_eq!(p.daily[0].unpriced_tokens, 0);
    assert_eq!(p.workspace_daily.as_ref().unwrap()[0].total_tokens, 110);
    assert_eq!(p.daily[0].tools, 2);
    assert!(!p.read_incomplete);
    let wire = serde_json::to_string(&report).unwrap();
    assert!(!wire.contains("external") && !wire.contains("member"));
}

#[test]
fn device_day_keeps_disjoint_cli_work_and_prices_only_known_observations() {
    let mut report = scan(Some(false), 100);
    let day = report.generated_at.div_euclid(86_400);
    report.include_activity(
        "codex",
        day,
        Activity {
            input: 100,
            output: 10,
            unpriced: 110,
            ..Default::default()
        },
    );
    let p = &report.providers[0];
    assert_eq!(p.daily[0].total_tokens, 280);
    assert_eq!(p.daily[0].estimated_usd, Some(0.50));
    assert_eq!(p.daily[0].unpriced_tokens, 110);
    assert!(!p.read_incomplete);
}

#[test]
fn unmatched_or_partial_workspace_history_never_adds_both_sides_of_an_overlap() {
    for workspace in [None, Some(true)] {
        let mut report = scan(workspace, 80);
        let day = report.generated_at.div_euclid(86_400);
        report.include_activity(
            "codex",
            day,
            Activity {
                input: 100,
                output: 10,
                cache_read: 30,
                reported_usd: Some(0.5),
                ..Default::default()
            },
        );
        let p = &report.providers[0];
        assert_eq!(p.daily[0].total_tokens, 170);
        assert_eq!(p.daily[0].input_tokens, 120);
        assert_eq!(p.daily[0].cache_read_tokens, 30);
        assert_eq!(p.daily[0].estimated_usd, Some(0.25));
        assert_eq!(p.daily[0].reported_usd, Some(0.5));
        assert!(p.read_incomplete);
    }
}

#[test]
fn older_host_rows_keep_partial_estimates_from_identified_workspace_log_events() {
    let mut report = scan(Some(true), 80);
    let day = report.generated_at.div_euclid(86_400);
    report.include_activity(
        "codex",
        day,
        Activity {
            input: 100,
            output: 15,
            unpriced: 115,
            ..Default::default()
        },
    );
    let p = &report.providers[0];
    // 90 priced workspace tokens inside 115 old host tokens, plus 60 external.
    assert_eq!(p.daily[0].total_tokens, 175);
    assert_eq!(p.daily[0].unpriced_tokens, 25);
    assert_eq!(p.daily[0].estimated_usd, Some(0.5));
    assert!(p.read_incomplete);
    let baseline = &p.workspace_daily.as_ref().unwrap()[0];
    assert_eq!(baseline.total_tokens, 115);
    assert_eq!(baseline.unpriced_tokens, 115);
    assert!(baseline.estimated_usd.is_none());
}

fn receive(days: u16, logs: &[(&str, &str, &str, u64)], ids: &'static [&'static str]) -> Report {
    use serde_json::json;
    use time::format_description::well_known::Rfc3339;
    let now = OffsetDateTime::parse("2026-12-27T00:02:00Z", &Rfc3339).unwrap();
    let day = now.unix_timestamp().div_euclid(86_400);
    let mut scan = Scan::new("claude", days, now);
    scan.workspace = Some(std::sync::Arc::new(|_, session| session != "cli"));
    scan.receipt = Some(std::sync::Arc::new(move |_, session, message| {
        (session == "private" && ids.contains(&message)).then_some(day)
    }));
    let mut session = records::Session::default();
    for (at, thread, id, input) in logs {
        let row = json!({"type":"assistant","timestamp":at,"sessionId":thread,
            "message":{"model":"claude-sonnet-4-5","id":id,"usage":{"input_tokens":input,"output_tokens":10}}});
        session
            .parse(&mut scan, row.to_string().as_bytes())
            .unwrap();
    }
    Report {
        days,
        generated_at: now.unix_timestamp(),
        providers: vec![scan.finish("Device usage")],
    }
}

const BEFORE: &str = "2026-12-26T23:59:59Z";
const AFTER: &str = "2026-12-27T00:01:00Z";

#[test]
fn receipts_join_midnight_result_once_and_preserve_distinct_equal_requests() {
    for days in [7, 30] {
        for amount in [0., 0.5] {
            let mut report = receive(
                days,
                &[
                    (BEFORE, "private", "first", 100),
                    (BEFORE, "private", "first", 100),
                    (AFTER, "private", "second", 20),
                    (AFTER, "cli", "other", 100),
                    (BEFORE, "private", "different", 100),
                    (AFTER, "worker", "worker-message", 100),
                ],
                &["first", "second"],
            );
            report.include_activity(
                "claude",
                report.generated_at.div_euclid(86_400),
                Activity {
                    input: 120,
                    output: 20,
                    reported_usd: Some(amount),
                    ..Default::default()
                },
            );
            let p = &report.providers[0];
            let [yesterday, today] = p.daily.as_slice() else {
                panic!()
            };
            assert_eq!(yesterday.total_tokens, 110);
            assert_eq!(today.total_tokens, 360);
            assert_eq!(today.reported_usd, Some(amount));
            assert_eq!(today.estimated_usd, yesterday.estimated_usd.map(|x| x * 2.));
            let [baseline] = p.workspace_daily.as_ref().unwrap().as_slice() else {
                panic!()
            };
            assert_eq!(baseline.total_tokens, 140);
            assert_eq!(baseline.date, today.date);
            assert_eq!(baseline.reported_usd, Some(amount));
            assert!(p.pending_receipts);
            let wire = serde_json::to_string(&report).unwrap();
            assert!(!wire.contains("private") && !wire.contains("worker-message"));
        }
    }
}

#[test]
fn receipt_replaces_estimate_even_when_reported_cost_is_zero() {
    for amount in [0., 0.5] {
        for date in [BEFORE, AFTER] {
            let mut report = receive(30, &[(date, "private", "known", 100)], &["known"]);
            report.include_activity(
                "claude",
                report.generated_at.div_euclid(86_400),
                Activity {
                    input: 100,
                    output: 10,
                    reported_usd: Some(amount),
                    ..Default::default()
                },
            );
            let p = &report.providers[0];
            assert_eq!(p.daily.len(), 1);
            assert_eq!(p.daily[0].total_tokens, 110);
            assert_eq!(p.daily[0].reported_usd, Some(amount));
            assert!(p.daily[0].estimated_usd.is_none());
            assert!(!p.pending_receipts);
        }
    }
}

#[test]
fn ambiguous_old_workspace_rows_are_partial_and_never_sum_both_sides_of_midnight() {
    let mut report = receive(
        7,
        &[(BEFORE, "private", "old", 100), (BEFORE, "cli", "ext", 100)],
        &[],
    );
    report.include_unindexed_activity(
        "claude",
        report.generated_at.div_euclid(86_400),
        Activity {
            input: 100,
            output: 10,
            unpriced: 110,
            ..Default::default()
        },
    );
    let p = &report.providers[0];
    assert!(p.read_incomplete);
    assert_eq!(p.daily.iter().map(|d| d.total_tokens).sum::<u64>(), 220);
}

#[test]
fn partial_unpriced_legacy_prefix_never_erases_a_fuller_workspace_log() {
    let mut report = receive(
        7,
        &[
            (BEFORE, "private", "old", 100),
            (AFTER, "worker", "distinct", 200),
        ],
        &[],
    );
    report.include_unindexed_activity(
        "claude",
        report.generated_at.div_euclid(86_400),
        Activity {
            input: 200,
            output: 10,
            unpriced: 210,
            ..Default::default()
        },
    );
    let p = &report.providers[0];
    assert!(p.read_incomplete);
    assert_eq!(p.daily.len(), 2);
    assert_eq!(p.daily[0].total_tokens, 110);
    assert_eq!(p.daily[1].total_tokens, 210);
    assert!(p.daily.iter().all(|d| d.estimated_usd.is_some()));
    assert_eq!(p.workspace_daily.as_ref().unwrap()[0].total_tokens, 210);
}
