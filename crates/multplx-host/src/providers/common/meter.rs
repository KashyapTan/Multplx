//! Normalize usage reported by a provider. Never infer costs from a plan,
//! interpret context occupancy as usage or add reasoning to output twice.
use super::{Error, Event, Value};

/// Optional components of the same counters as Event::Usage. Input already
/// includes both reads and writes. Codex reports cumulative thread counters.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct UsageDetail {
    pub cached_input: Option<u64>,
    pub cache_write: Option<u64>,
    pub cache_write_5m: Option<u64>,
    pub cache_write_1h: Option<u64>,
    pub reported_usd_nanos: Option<u64>,
    /// A single negotiated model cannot price the result's aggregate.
    pub mixed_model: bool,
    /// Ephemeral Claude correlation only. Never serialize, log or store these IDs.
    pub message_ids: Vec<String>,
}

fn usd(value: &Value) -> Option<u64> {
    let amount = value.as_f64().filter(|n| *n >= 0.)?;
    let nanos = (amount * 1_000_000_000.).round();
    (0.0..u64::MAX as f64)
        .contains(&nanos)
        .then_some(nanos as u64)
}

impl UsageDetail {
    pub(in crate::providers) fn codex(total: &Value) -> Result<Event, Error> {
        let input = total["inputTokens"].as_u64().ok_or(Error::Protocol)?;
        let output = total["outputTokens"].as_u64().ok_or(Error::Protocol)?;
        let cached_input = total["cachedInputTokens"].as_u64().filter(|v| *v <= input);
        let cache_write = total
            .get("cacheWriteInputTokens")
            .map_or(Some(0), Value::as_u64)
            .filter(|v| *v <= input - cached_input.unwrap_or_default());
        Ok(Event::Usage {
            input,
            output,
            detail: Self {
                cached_input,
                cache_write,
                ..Self::default()
            },
        })
    }

    pub(in crate::providers) fn claude(
        result: &Value,
        model: &str,
        first: bool,
    ) -> Result<Event, Error> {
        let usage = &result["usage"];
        let raw = usage["input_tokens"].as_u64().ok_or(Error::Protocol)?;
        let output = usage["output_tokens"].as_u64().ok_or(Error::Protocol)?;
        // total_cost_usd and modelUsage can include previous executions
        // of a resumed conversation. Prefer per-result counters, which
        // also capture compaction when top-level usage is zero.
        if let Some(event) = Self::claude_delta(&result["model_usage_since_last_result"], model) {
            return Ok(event);
        }
        let cached_input = usage["cache_read_input_tokens"].as_u64();
        let cache_write = usage["cache_creation_input_tokens"].as_u64();
        let Some(input) = raw
            .checked_add(cached_input.unwrap_or_default())
            .and_then(|n| n.checked_add(cache_write.unwrap_or_default()))
        else {
            // Optional corrupt cache counters cannot invalidate an otherwise
            // complete result. Retain only the required provider counters.
            return Ok(Event::Usage {
                input: raw,
                output,
                detail: Self::default(),
            });
        };
        let creation = &usage["cache_creation"];
        let mut short = creation["ephemeral_5m_input_tokens"].as_u64();
        let mut long = creation["ephemeral_1h_input_tokens"].as_u64();
        if short
            .unwrap_or_default()
            .checked_add(long.unwrap_or_default())
            .is_none_or(|n| n > cache_write.unwrap_or_default())
        {
            (short, long) = (None, None);
        }
        let mixed_model = result["modelUsage"]
            .as_object()
            .is_some_and(|models| models.keys().any(|id| id != model));
        Ok(Event::Usage {
            input,
            output,
            detail: Self {
                cached_input,
                cache_write,
                cache_write_5m: short,
                cache_write_1h: long,
                reported_usd_nanos: first.then(|| usd(&result["total_cost_usd"])).flatten(),
                mixed_model,
                message_ids: Vec::new(),
            },
        })
    }

    fn claude_delta(models: &Value, model: &str) -> Option<Event> {
        let rows = models.as_object().filter(|m| (1..=64).contains(&m.len()))?;
        let sum = |key: &str| {
            rows.values()
                .try_fold(0u64, |acc, row| acc.checked_add(row[key].as_u64()?))
        };
        let read = sum("cacheReadInputTokens")?;
        let writes = sum("cacheCreationInputTokens")?;
        let input = sum("inputTokens")?.checked_add(read)?.checked_add(writes)?;
        let output = sum("outputTokens")?;
        let short = sum("cacheCreationEphemeral5mInputTokens");
        let long = sum("cacheCreationEphemeral1hInputTokens");
        if short
            .unwrap_or_default()
            .checked_add(long.unwrap_or_default())?
            > writes
        {
            return None;
        }
        let cost = rows
            .values()
            .try_fold(0u64, |acc, row| acc.checked_add(usd(&row["costUSD"])?));
        Some(Event::Usage {
            input,
            output,
            detail: Self {
                cached_input: Some(read),
                cache_write: Some(writes),
                cache_write_5m: short,
                cache_write_1h: long,
                reported_usd_nanos: cost,
                mixed_model: rows.keys().any(|id| id != model),
                message_ids: Vec::new(),
            },
        })
    }

    pub(in crate::providers) fn cursor(usage: &Value) -> Option<Event> {
        let mut input = usage["inputTokens"].as_u64()?;
        let output = usage["outputTokens"].as_u64()?;
        let mut detail = Self::default();
        // ACP implementations differ on cache inclusion. Require a total
        // that reconciles the breakdown before using any optional fields.
        if let (Some(read), Some(write), Some(total)) = (
            usage["cachedReadTokens"].as_u64(),
            usage["cachedWriteTokens"].as_u64(),
            usage["totalTokens"].as_u64(),
        ) && let Some(cache) = read.checked_add(write)
            && let Some(all_input) = total.checked_sub(output)
            && ((all_input == input && cache <= input)
                || input.checked_add(cache) == Some(all_input))
        {
            input = all_input;
            detail.cached_input = Some(read);
            detail.cache_write = Some(write);
        }
        Some(Event::Usage {
            input,
            output,
            detail,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn read(event: Event) -> (u64, u64, UsageDetail) {
        let Event::Usage {
            input,
            output,
            detail,
        } = event
        else {
            panic!()
        };
        (input, output, detail)
    }

    #[test]
    fn usage_detail_codex_counters_are_inclusive() {
        let total = json!({"inputTokens":600,"cachedInputTokens":240,"cacheWriteInputTokens":40,
            "outputTokens":80,"reasoningOutputTokens":55});
        let (input, output, detail) = read(UsageDetail::codex(&total).unwrap());
        assert_eq!((input, output), (600, 80));
        assert_eq!(
            (detail.cached_input, detail.cache_write),
            (Some(240), Some(40))
        );
        let total = json!({"inputTokens":6,"outputTokens":1,"cachedInputTokens":42});
        assert_eq!(
            read(UsageDetail::codex(&total).unwrap()).2.cached_input,
            None
        );
    }

    #[test]
    fn usage_detail_claude_cumulative_result_never_prices_a_resumed_turn() {
        let mut result = json!({"total_cost_usd":0.036,
            "usage":{"input_tokens":50,"output_tokens":6,"cache_read_input_tokens":24,
                "cache_creation_input_tokens":10,"cache_creation":{"ephemeral_5m_input_tokens":8,"ephemeral_1h_input_tokens":2}}});
        let read_result =
            |v: &Value, first| read(UsageDetail::claude(v, "verified", first).unwrap());
        let (input, output, detail) = read_result(&result, true);
        assert_eq!((input, output), (84, 6));
        assert_eq!(detail.reported_usd_nanos, Some(36_000_000));
        assert_eq!(
            (detail.cache_write_5m, detail.cache_write_1h),
            (Some(8), Some(2))
        );
        assert_eq!(read_result(&result, false).2.reported_usd_nanos, None);
        result["usage"] = json!({"input_tokens":0,"output_tokens":0});
        let row = json!({"inputTokens":5000,"outputTokens":600,
            "cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":0.024});
        result["model_usage_since_last_result"] = json!({"verified":row});
        let (input, output, detail) = read_result(&result, false);
        assert_eq!(
            (input, output, detail.reported_usd_nanos),
            (5000, 600, Some(24_000_000))
        );
        assert!(!detail.mixed_model);
        result["model_usage_since_last_result"]["other"] = row;
        let (input, output, detail) = read_result(&result, false);
        assert!(detail.mixed_model);
        assert_eq!(
            (input, output, detail.reported_usd_nanos),
            (10000, 1200, Some(48_000_000))
        );
        result["model_usage_since_last_result"]["other"]["costUSD"] = json!(-1);
        assert_eq!(read_result(&result, false).2.reported_usd_nanos, None);
    }

    #[test]
    fn usage_detail_malformed_optional_cache_does_not_break_a_valid_result() {
        let result = json!({"usage":{"input_tokens":40,"output_tokens":8,
            "cache_read_input_tokens":u64::MAX,"cache_creation_input_tokens":1}});
        assert_eq!(
            read(UsageDetail::claude(&result, "verified", true).unwrap()),
            (40, 8, UsageDetail::default())
        );
        assert!(usd(&json!(-1e-12)).is_none());
        assert!(UsageDetail::claude(&Value::Null, "verified", true).is_err());
    }

    #[test]
    fn usage_detail_cursor_reconciles_cache_only_with_known_total() {
        let mut usage =
            json!({"inputTokens":40,"outputTokens":8,"cachedReadTokens":12,"cachedWriteTokens":3});
        assert_eq!(
            read(UsageDetail::cursor(&usage).unwrap()).2.cached_input,
            None
        );
        for (total, input) in [(48, 40), (63, 55)] {
            usage["totalTokens"] = json!(total);
            let (actual, output, detail) = read(UsageDetail::cursor(&usage).unwrap());
            assert_eq!((actual, output), (input, 8));
            assert_eq!(
                (detail.cached_input, detail.cache_write),
                (Some(12), Some(3))
            );
        }
        assert!(UsageDetail::cursor(&json!({"used":40,"size":100})).is_none());
    }
}
