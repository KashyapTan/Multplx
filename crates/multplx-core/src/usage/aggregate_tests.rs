use super::*;

fn scan(workspace: Option<bool>, tokens: u64) -> Report {
    let now = OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap();
    let mut scan = Scan::new("codex", 30, now);
    scan.workspace = Some(std::sync::Arc::new(|_, _| false));
    for (key, flag, input) in [("member", workspace, tokens), ("external", Some(false), 50)] {
        scan.events.insert(
            key.into(),
            Event {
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
