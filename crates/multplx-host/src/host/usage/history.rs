//! Durable day totals retain bounded, one-way request matching keys. Prices are computed
//! on the actual execution model before aggregation. The report contains no
//! account, conversation, project, provider thread or model identifiers.
use crate::{
    coordinator::key,
    host::{State, Target, Usage},
    providers::UsageDetail,
};
use multplx_core::usage::{Activity, Report, estimate_usd_at};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use time::OffsetDateTime;

const MAX_TOTAL: u64 = i64::MAX as u64 / 10_000;
const NANOS: f64 = 1_000_000_000.;
mod receipts;
mod samples;
use receipts::Index;
use samples::{SAMPLE, SampleCounts};

#[derive(Clone, Default, Serialize, Deserialize)]
pub(in crate::host) struct History(BTreeMap<i64, BTreeMap<String, Daily>>);

#[derive(Clone, Default, Serialize, Deserialize)]
struct Daily {
    // Preserve the prior two-field layout, including when reserializing
    // an old store for verification. Old input already includes cache.
    input_tokens: u64,
    output_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    breakdown: Option<Breakdown>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    index: Option<Index>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    samples: Option<SampleCounts>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Breakdown {
    read: u64,
    write: u64,
    unpriced: u64,
    estimated: Option<u64>,
    reported: Option<u64>,
}

impl State {
    /// Retired or replaced threads still belong to the workspace. Only
    /// non-reversible matching keys cross into the background reader.
    pub(in crate::host) fn usage_threads(&self) -> BTreeSet<String> {
        let mut threads: BTreeSet<_> = self.retained_threads.keys().cloned().collect();
        for chat in self.chats.values() {
            if let Some(session) = &chat.agent.target.session_id {
                threads.insert(key("thread", &[&chat.agent.provider, session]));
            }
        }
        threads
    }

    pub(in crate::host) fn usage_summary(&self, days: u16) -> Result<serde_json::Value, String> {
        if !(1..=30).contains(&days) {
            return Err("Invalid usage interval.".into());
        }
        let mut report = Report::workspace(days, OffsetDateTime::now_utc());
        self.usage_history.include_in(&mut report);
        crate::settings::bounded(
            serde_json::to_value(report).map_err(|_| "Could not prepare usage.")?,
        )
    }

    pub(in crate::host) fn record_tokens(
        &mut self,
        target: &Target,
        provider: &str,
        input: u64,
        output: u64,
        mut detail: UsageDetail,
    ) -> Result<(), String> {
        let chat = self.chat(target)?;
        let Some(dispatch) = chat
            .execution
            .as_ref()
            .filter(|d| d.submitted && d.terminal.is_none())
        else {
            return Ok(());
        };
        if provider != chat.agent.provider
            || input.checked_add(output).is_none_or(|n| n > MAX_TOTAL)
        {
            return Ok(());
        }
        let usage = Usage {
            input_tokens: input,
            output_tokens: output,
        };
        let prior = chat.agent.usage.as_ref();
        let fresh = dispatch.new_session;
        let delta = delta(provider, &usage, prior, fresh);
        if provider == "codex" {
            // A delayed observation cannot roll the high-water mark back.
            // A genuinely new thread has no saved agent usage.
            if prior.is_some() && delta.is_none() {
                return Ok(());
            }
            let current = detail
                .cached_input
                .zip(detail.cache_write)
                .filter(|(r, w)| r.checked_add(*w).is_some_and(|n| n <= input));
            let previous = if prior.is_some() {
                chat.usage_cache
            } else {
                Some((0, 0))
            };
            let cache = current
                .zip(previous)
                .and_then(|((r, w), (r0, w0))| Some((r.checked_sub(r0)?, w.checked_sub(w0)?)));
            detail.cached_input = cache.map(|(r, _)| r);
            detail.cache_write = cache.map(|(_, w)| w);
            chat.usage_cache = current;
        }
        let session = chat.agent.target.session_id.clone();
        let current = [input, output];
        chat.agent.usage = Some(usage);
        let Some((input, output)) = delta else {
            return Ok(());
        };
        let model = dispatch.actual_model.clone();
        let at = super::now() as i64;
        let messages = std::mem::take(&mut detail.message_ids);
        if self
            .usage_history
            .add(provider, at, model.as_deref(), input, output, detail)
        {
            self.usage_history.bind(
                provider,
                at.div_euclid(86_400_000),
                session.as_deref(),
                &messages,
                current,
                [input, output],
            );
            self.usage_revision = Some(self.usage_revision.unwrap_or_default().saturating_add(1));
        }
        Ok(())
    }
}

fn delta(provider: &str, usage: &Usage, prior: Option<&Usage>, fresh: bool) -> Option<(u64, u64)> {
    match (provider, prior) {
        ("codex", Some(old)) if old != usage => Some((
            usage.input_tokens.checked_sub(old.input_tokens)?,
            usage.output_tokens.checked_sub(old.output_tokens)?,
        )),
        ("codex", None) if fresh => Some((usage.input_tokens, usage.output_tokens)),
        // Guarded result frames, including distinct batches within a steered
        // Claude execution. Equal token counts do not identify a replay.
        ("claude" | "cursor", _) => Some((usage.input_tokens, usage.output_tokens)),
        _ => None,
    }
}

impl Daily {
    fn activity(&self) -> Activity {
        let detail = self.breakdown.as_ref();
        Activity {
            input: self.input_tokens,
            output: self.output_tokens,
            cache_read: detail.map_or(0, |d| d.read),
            cache_write: detail.map_or(0, |d| d.write),
            estimated_usd: detail.and_then(|d| d.estimated).map(|n| n as f64 / NANOS),
            reported_usd: detail.and_then(|d| d.reported).map(|n| n as f64 / NANOS),
            unpriced: detail.map_or_else(
                || self.input_tokens.saturating_add(self.output_tokens),
                |d| d.unpriced,
            ),
        }
    }
}

impl History {
    pub(in crate::host) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    fn add(
        &mut self,
        provider: &str,
        at: i64,
        model: Option<&str>,
        input: u64,
        output: u64,
        detail: UsageDetail,
    ) -> bool {
        let day = at.div_euclid(86_400_000);
        let Some(total) = input.checked_add(output) else {
            return false;
        };
        let prior = self.0.get(&day).and_then(|rows| rows.get(provider));
        let prior_total = prior.map_or(0, |s| s.input_tokens.saturating_add(s.output_tokens));
        if prior_total.checked_add(total).is_none_or(|n| n > MAX_TOTAL) {
            return false;
        }
        self.0.retain(|d, _| *d > day - 30 && *d <= day);
        let row = self
            .0
            .entry(day)
            .or_default()
            .entry(provider.into())
            .or_default();
        if prior_total != 0 && row.index.is_none() && matches!(provider, "codex" | "claude") {
            row.index.get_or_insert_with(Index::default).incomplete = true;
        }
        row.input_tokens += input;
        row.output_tokens += output;
        let d = row.breakdown.get_or_insert_with(|| Breakdown {
            unpriced: prior_total,
            ..Default::default()
        });
        let cache = detail
            .cached_input
            .zip(detail.cache_write)
            .filter(|(read, write)| read.checked_add(*write).is_some_and(|n| n <= input));
        if provider == SAMPLE {
            let counts = row.samples.get_or_insert_with(SampleCounts::default);
            counts.responses = counts.responses.saturating_add(1);
            if cache.is_none() {
                counts.unknown_cache += input;
            }
        }
        if let Some((read, write)) = cache {
            d.read += read;
            d.write += write;
        }
        let estimated = || {
            let (read, write) = cache?;
            let long = if write == 0 {
                0
            } else {
                let long = detail.cache_write_1h?;
                if long.checked_add(detail.cache_write_5m?)? != write {
                    return None;
                }
                long
            };
            let usd = estimate_usd_at(
                if provider == SAMPLE {
                    "codex"
                } else {
                    provider
                },
                model?,
                at,
                [input - read - write, output, read, write, long],
            )?;
            let nanos = (usd * NANOS).round();
            (1.0..u64::MAX as f64)
                .contains(&nanos)
                .then_some(nanos as u64)
        };
        let amount = if let Some(n) = detail.reported_usd_nanos {
            Some((&mut d.reported, n))
        } else if !detail.mixed_model {
            estimated().map(|n| (&mut d.estimated, n))
        } else {
            None
        };
        if let Some((slot, n)) = amount
            && let Some(sum) = slot.unwrap_or_default().checked_add(n)
        {
            *slot = Some(sum);
        } else {
            d.unpriced += total;
        }
        true
    }

    pub(in crate::host) fn include_in(&self, report: &mut Report) {
        for (day, rows) in &self.0 {
            for (id, usage) in rows {
                if id == SAMPLE {
                    continue;
                }
                if usage.index.as_ref().is_none_or(|index| index.incomplete) {
                    report.include_unindexed_activity(id, *day, usage.activity());
                } else {
                    report.include_activity(id, *day, usage.activity());
                }
            }
        }
        // Keep samples separate from the log/turn receipt join. They do
        // not appear in the rollout and must not move its high-water mark.
        for (day, rows) in &self.0 {
            if let Some(row) = rows.get(SAMPLE)
                && let Some(counts) = &row.samples
            {
                report.include_samples(
                    *day,
                    row.activity(),
                    counts.responses,
                    counts.unknown_cache,
                );
            }
        }
    }

    #[cfg(test)]
    fn record(
        &mut self,
        provider: &str,
        day: i64,
        usage: &Usage,
        prior: Option<&Usage>,
        fresh: bool,
    ) {
        if let Some((i, o)) = delta(provider, usage, prior, fresh) {
            self.add(
                provider,
                day * 86_400_000,
                None,
                i,
                o,
                UsageDetail::default(),
            );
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
        assert_eq!(loaded.0[&1]["codex"].input_tokens, a.input_tokens);
        let row = &loaded.0[&2]["codex"];
        assert_eq!((row.input_tokens, row.output_tokens), (150, 10));
        let row = &loaded.0[&2]["claude"];
        assert_eq!((row.input_tokens, row.output_tokens), (950, 110));
        let row = &loaded.0[&2]["cursor"];
        assert_eq!((row.input_tokens, row.output_tokens), (400, 50));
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

#[cfg(test)]
mod aggregate_tests;
