use super::{Event, Limit, Scan, Tokens};
use csv::StringRecord;
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use time::{OffsetDateTime, UtcOffset, format_description::well_known::Rfc3339};

mod claude;
mod codex;
#[cfg(test)]
mod tests;

pub(super) use codex::Session;

// Scan-local only. The ingest budget covers this state as well as emitted events.
#[derive(Default)]
pub(super) struct RecordState {
    before_window: HashSet<String>,
    streams: HashMap<String, claude::Stream>,
    codex_sources: HashMap<String, codex::Source>,
    codex_models: HashMap<String, codex::Model>,
}

impl RecordState {
    pub(super) fn len(&self) -> usize {
        // Cap each secondary index just like events and cumulative counters.
        (self.before_window.len() + self.streams.len())
            .max(self.codex_sources.len())
            .max(self.codex_models.len())
    }
}

fn timestamp(value: &str) -> Option<OffsetDateTime> {
    OffsetDateTime::parse(value, &Rfc3339)
        .ok()
        .map(|t| t.to_offset(UtcOffset::UTC))
}

fn short(value: &Value) -> Option<&str> {
    value.as_str().filter(|v| !v.is_empty() && v.len() <= 160)
}

fn count(value: &Value) -> Option<u64> {
    if value.is_null() {
        Some(0)
    } else {
        value.as_u64().filter(|n| *n <= 1_000_000_000)
    }
}

fn measured_zero(value: &Value, input: &str, output: &str, total: &str) -> bool {
    match value.get(total) {
        Some(n) if !n.is_null() => n.as_u64() == Some(0),
        _ => value[input].as_u64() == Some(0) && value[output].as_u64() == Some(0),
    }
}

fn cost(amount: f64) -> Option<f64> {
    (0.0..=1_000_000_000.).contains(&amount).then_some(amount)
}

impl Session {
    pub(super) fn parse(&mut self, scan: &mut Scan, line: &[u8]) -> Option<()> {
        let row: Value = serde_json::from_slice(line).ok()?;
        let kind = row["type"].as_str()?;
        let p = &row["payload"];
        if scan.id == "codex" && kind == "session_meta" {
            self.identify(&row);
            return Some(());
        }
        if scan.id == "codex" && kind == "turn_context" {
            self.turn(p);
            return Some(());
        }
        let msg = &row["message"];
        match (scan.id, kind) {
            ("codex", "token_usage_record") => {}
            ("codex", "event_msg") if p["type"] == "token_count" => {}
            ("codex", "response_item")
                if matches!(
                    p["type"].as_str(),
                    Some(
                        "function_call"
                            | "custom_tool_call"
                            | "web_search_call"
                            | "local_shell_call"
                            | "image_generation_call"
                    )
                ) => {}
            ("claude", "assistant") => {}
            ("pi", "message") if msg["role"] == "assistant" => {}
            ("pi", "usage" | "compaction" | "branch_summary") if row["usage"].is_object() => {}
            _ => return Some(()),
        }
        let at = timestamp(row["timestamp"].as_str()?)?;
        if at > scan.now {
            return Some(());
        }
        match (scan.id, kind) {
            ("codex", "token_usage_record") => self.request(scan, at, p),
            ("codex", "event_msg") => self.snapshot(scan, at, p),
            ("claude", _) => scan.claude(at, &row),
            _ if at < scan.start => Some(()),
            ("codex", _) => {
                if !self.copied(at) {
                    scan.tool(at, short(&p["call_id"]).or_else(|| short(&p["id"]))?);
                }
                Some(())
            }
            _ => scan.pi(at, &row, if kind == "message" { msg } else { &row }),
        }
    }
}

impl Scan {
    // A copied response may appear with a newer timestamp. Process files in
    // either order without moving an old request into the report window.
    fn in_window(&mut self, key: &str, at: OffsetDateTime) -> bool {
        if at < self.start {
            self.events.remove(key);
            self.records.streams.remove(key);
            self.records.codex_models.remove(key);
            self.records.before_window.insert(key.to_owned());
            return false;
        }
        !self.records.before_window.contains(key)
    }

    pub(super) fn recent_limit(&mut self, line: &[u8]) {
        if let Ok(row) = serde_json::from_slice::<Value>(line)
            && row["type"] == "event_msg"
            && row["payload"]["type"] == "token_count"
            && let Some(at) = row["timestamp"].as_str().and_then(timestamp)
            && at >= self.start
            && at <= self.now
        {
            self.snapshot(at, &row["payload"]["rate_limits"]);
        }
    }

    fn snapshot(&mut self, at: OffsetDateTime, v: &Value) {
        // A shared CLI profile cannot establish account limits or even a
        // device activity date from a quota-only update.
        if self.workspace.is_some()
            || !v.is_object()
            || !(v["limit_id"].is_null() || v["limit_id"] == "codex")
            || self.latest_limit.is_some_and(|old| old > at)
        {
            return;
        }
        let mut limits = Vec::new();
        for value in [&v["primary"], &v["secondary"]] {
            if let (Some(window_minutes), Some(used_percent)) = (
                value["window_minutes"]
                    .as_u64()
                    .filter(|n| (1..=525600).contains(n)),
                value["used_percent"]
                    .as_f64()
                    .filter(|n| (0.0..=100.).contains(n)),
            ) {
                limits.push(Limit {
                    window_minutes,
                    used_percent,
                    resets_at: value["resets_at"]
                        .as_i64()
                        .filter(|n| (1..=253402300799).contains(n)),
                    observed_at: at.unix_timestamp(),
                });
            }
        }
        if limits.is_empty() {
            return;
        }
        self.observe(at);
        self.latest_limit = Some(at);
        self.limits = limits;
        // Match the public protocol's display names. Do not echo unknown strings.
        self.plan = short(&v["plan_type"]).and_then(|kind| {
            PLAN_NAMES
                .iter()
                .find(|(key, _)| *key == kind)
                .map(|(_, name)| *name)
        });
    }

    fn tool(&mut self, at: OffsetDateTime, id: &str) {
        self.events.entry(format!("tool:{id}")).or_insert(Event {
            binding: Default::default(),
            workspace: None,
            at,
            tools: 1,
            has_tokens: false,
            tokens: Tokens::default(),
            estimated: None,
            reported: None,
        });
    }

    fn pi(&mut self, at: OffsetDateTime, row: &Value, msg: &Value) -> Option<()> {
        let u = &msg["usage"];
        let tokens = Tokens {
            input: count(&u["input"])?,
            output: count(&u["output"])?,
            read: count(&u["cacheRead"])?,
            write: count(&u["cacheWrite"])?,
        };
        let reported = u["cost"]["total"]
            .as_f64()
            .and_then(cost)
            .filter(|n| *n > 0.);
        let tools = msg["content"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|b| b["type"] == "toolCall")
            .count() as u64;
        let key = format!("{}:{}", at.unix_timestamp_nanos(), short(&row["id"])?);
        self.events.entry(key).or_insert(Event {
            binding: Default::default(),
            workspace: None,
            at,
            tokens,
            reported,
            has_tokens: tokens.total() > 0 || measured_zero(u, "input", "output", "totalTokens"),
            estimated: tokens.estimate_at("pi", short(&msg["model"]).unwrap_or_default(), at, 0),
            tools,
        });
        Some(())
    }

    pub(super) fn cursor(
        &mut self,
        h: &StringRecord,
        r: &StringRecord,
        index: usize,
    ) -> Option<()> {
        let get = |name: &str| r.get(h.iter().position(|col| col == name)?).map(str::trim);
        let at = timestamp(get("Date")?)?;
        let number = |s: &str| {
            s.replace(',', "")
                .parse::<u64>()
                .ok()
                .filter(|n| *n <= 1_000_000_000)
        };
        let tokens = Tokens {
            input: number(get("Input (w/o Cache Write)")?)?,
            write: number(get("Input (w/ Cache Write)")?)?,
            read: number(get("Cache Read")?)?,
            output: number(get("Output Tokens").or_else(|| get("Output"))?)?,
        };
        if let Some(total) = get("Total Tokens")
            && number(total) != Some(tokens.total())
        {
            return None;
        }
        if at < self.start || at > self.now {
            return Some(());
        }
        // A bare amount or a dollar sign does not identify the currency.
        // Leave unpriced rows in token totals, never sum mixed currencies.
        let reported = get("Cost (USD)")
            .or_else(|| get("Cost"))
            .filter(|v| match get("Currency") {
                Some(code) => code.eq_ignore_ascii_case("USD"),
                None => get("Cost (USD)").is_some() || v.starts_with("USD "),
            })
            .and_then(|v| {
                let n = v.strip_prefix("USD ").unwrap_or(v).trim();
                n.strip_prefix('$').unwrap_or(n).parse::<f64>().ok()
            })
            .and_then(cost);
        self.events.insert(
            index.to_string(),
            Event {
                binding: Default::default(),
                workspace: None,
                at,
                tokens,
                has_tokens: true,
                reported,
                estimated: get("Model")
                    .and_then(|model| tokens.estimate_at("cursor", model, at, 0)),
                tools: 0,
            },
        );
        Some(())
    }
}

// https://github.com/openai/codex/blob/main/codex-rs/protocol/src/auth.rs
const PLAN_NAMES: &[(&str, &str)] = &[
    ("free", "Free"),
    ("go", "Go"),
    ("plus", "Plus"),
    ("pro", "Pro (More)"),
    ("prolite", "Pro"),
    ("promax", "Pro (Max)"),
    ("team", "Team"),
    ("self_serve_business_prolite", "Self Serve Business ProLite"),
    (
        "self_serve_business_usage_based",
        "Self Serve Business Usage Based",
    ),
    ("business", "Business"),
    ("ent26", "Enterprise"),
    ("hc_consumption", "Enterprise"),
    ("law", "Enterprise"),
    ("finserv", "Enterprise"),
    ("enterprise", "Enterprise"),
    ("enterprise_cbp_automation", "Enterprise (Automation)"),
    ("enterprise_cbp_usage_based", "Enterprise CBP Usage Based"),
    ("hc", "Enterprise"),
    ("edu", "Edu"),
    ("education", "Edu"),
    ("edu_plus", "Edu Plus"),
    ("edu_pro", "Edu Pro"),
    ("sci", "Academic Researchers"),
    ("sci_plus", "Academic Researchers Plus"),
];
