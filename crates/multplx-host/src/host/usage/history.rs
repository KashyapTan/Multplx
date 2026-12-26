//! Only provider totals by UTC day enter the durable aggregate. Never look
//! outside the private workspace for logs, even for a verified CLI profile.
use crate::host::{State, Target, Usage};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use time::OffsetDateTime;

#[derive(Clone, Default, Serialize, Deserialize)]
pub(in crate::host) struct History(BTreeMap<i64, BTreeMap<String, Usage>>);

impl State {
    pub(in crate::host) fn record_tokens(
        &mut self,
        target: &Target,
        provider: &str,
        input: u64,
        output: u64,
    ) -> Result<(), String> {
        let chat = self.chat(target)?;
        let fresh = chat.execution.as_ref().is_some_and(|d| d.new_session);
        let usage = Usage {
            input_tokens: input,
            output_tokens: output,
        };
        let previous = chat.agent.usage.replace(usage.clone());
        let day = OffsetDateTime::now_utc()
            .unix_timestamp()
            .div_euclid(86_400);
        self.usage_history
            .record(provider, day, &usage, previous.as_ref(), fresh);
        Ok(())
    }
}

impl History {
    pub(in crate::host) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    fn record(
        &mut self,
        provider: &str,
        day: i64,
        usage: &Usage,
        prior: Option<&Usage>,
        fresh: bool,
    ) {
        let (input, output) = match provider {
            // Codex reports a cumulative thread counter. A first value
            // without a known baseline on resume is historical, as is a
            // counter reset. Save the new baseline but charge neither.
            "codex" => match prior {
                Some(old) if old == usage => return,
                Some(old) => {
                    let (Some(input), Some(output)) = (
                        usage.input_tokens.checked_sub(old.input_tokens),
                        usage.output_tokens.checked_sub(old.output_tokens),
                    ) else {
                        return;
                    };
                    (input, output)
                }
                None if fresh => (usage.input_tokens, usage.output_tokens),
                None => return,
            },
            // Both adapters emit once for the result of this execution.
            "claude" | "cursor" => (usage.input_tokens, usage.output_tokens),
            _ => return,
        };
        // Validate before creating a date bucket. An overflow is missing
        // data, while an explicit zero-token result is a real observation.
        let Some(delta) = input.checked_add(output) else {
            return;
        };
        let previous = self.0.get(&day).and_then(|rows| rows.get(provider));
        let sum = previous.map_or(Some(delta), |row| {
            row.input_tokens
                .checked_add(row.output_tokens)?
                .checked_add(delta)
        });
        if sum.is_none_or(|n| n > i64::MAX as u64 / 10_000) {
            return;
        }
        self.0.retain(|d, _| *d > day - 30 && *d <= day);
        let rows = self.0.entry(day).or_default();
        let row = rows.entry(provider.into()).or_insert(Usage {
            input_tokens: 0,
            output_tokens: 0,
        });
        row.input_tokens += input;
        row.output_tokens += output;
    }

    pub(in crate::host) fn include_in(&self, report: &mut multplx_core::usage::Report) {
        for (day, rows) in &self.0 {
            for (id, usage) in rows {
                report.include_activity(id, *day, usage.input_tokens, usage.output_tokens);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn usage(input_tokens: u64, output_tokens: u64) -> Usage {
        Usage {
            input_tokens,
            output_tokens,
        }
    }

    #[test]
    fn resumed_counters_never_charge_historical_totals_or_replays() {
        let mut history = History::default();
        let a = usage(400, 50);
        let b = usage(550, 60);
        history.record("codex", 1, &a, None, false);
        history.record("codex", 1, &a, Some(&a), false);
        history.record("codex", 1, &a, Some(&b), false);
        assert!(history.is_empty());
        history.record("codex", 1, &a, None, true);
        history.record("codex", 2, &b, Some(&a), false);
        history.record("claude", 2, &a, Some(&a), false);
        history.record("claude", 2, &b, Some(&a), false);
        history.record("cursor", 2, &a, None, true);
        history.record("cursor", 2, &usage(u64::MAX, 2), None, true);
        let saved = serde_json::to_vec(&history).unwrap();
        let mut loaded: History = serde_json::from_slice(&saved).unwrap();
        assert_eq!(loaded.0[&1]["codex"], a);
        assert_eq!(loaded.0[&2]["codex"], usage(150, 10));
        assert_eq!(loaded.0[&2]["claude"], usage(950, 110));
        assert_eq!(loaded.0[&2]["cursor"], a);
        loaded.record("cursor", 31, &a, None, true);
        assert!(!loaded.0.contains_key(&1));
        assert!(loaded.0.contains_key(&2));
    }

    #[test]
    fn observed_zero_does_not_turn_replays_or_invalid_counters_into_new_days() {
        let mut history = History::default();
        let now = OffsetDateTime::now_utc();
        let today = now.unix_timestamp().div_euclid(86_400);
        let zero = usage(0, 0);
        history.record("codex", today - 2, &zero, None, false);
        history.record("codex", today - 2, &zero, Some(&zero), false);
        history.record("claude", today - 2, &usage(u64::MAX, 1), None, true);
        assert!(history.is_empty());
        history.record("codex", today - 1, &zero, None, true);
        history.record("codex", today, &zero, Some(&zero), false);
        history.record("claude", today - 1, &zero, None, false);
        history.record("cursor", today - 1, &zero, None, false);
        let temp = tempfile::tempdir().unwrap();
        let mut report = multplx_core::usage::report_for(7, now, |id, _, _| {
            (id != "pi").then(|| temp.path().to_owned())
        });
        history.include_in(&mut report);
        let value = serde_json::to_value(report).unwrap();
        for p in value["providers"].as_array().unwrap() {
            assert_eq!(p["has_tokens"], true);
            assert_eq!(p["daily"].as_array().unwrap().len(), 1);
            assert_eq!(p["daily"][0]["has_tokens"], true);
            assert_eq!(p["daily"][0]["total_tokens"], 0);
            assert!(p["daily"][0]["reported_usd"].is_null());
        }
    }

    #[test]
    fn host_fills_missing_days_without_double_counting_or_inventing_limits() {
        let tmp = tempfile::tempdir().unwrap();
        let now = OffsetDateTime::now_utc();
        let day = now.unix_timestamp().div_euclid(86_400);
        let sessions = tmp.path().join("sessions");
        std::fs::create_dir(&sessions).unwrap();
        let at = now
            .format(&time::format_description::well_known::Rfc3339)
            .unwrap();
        let row = json!({"timestamp":at,"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":10,"output_tokens":20}}}});
        std::fs::write(sessions.join("private.jsonl"), row.to_string()).unwrap();
        let mut report = multplx_core::usage::report_for(7, now, |id, _, _| {
            (id == "codex").then(|| tmp.path().to_owned())
        });
        let mut history = History::default();
        for offset in [7, 1, 0] {
            history.record("codex", day - offset, &usage(60, 40), None, true);
        }
        history.include_in(&mut report);
        let value = serde_json::to_value(report).unwrap();
        let provider = &value["providers"][0];
        assert_eq!(provider["status"], "partial");
        assert_eq!(provider["limits"], json!([]));
        let days = provider["daily"].as_array().unwrap();
        assert_eq!(days.len(), 2);
        assert_eq!(days[0]["total_tokens"], 100);
        assert_eq!(days[0]["unpriced_tokens"], 100);
        assert!(days[0]["reported_usd"].is_null());
        assert_eq!(days[1]["total_tokens"], 30);
    }
}
