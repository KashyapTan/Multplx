use super::{Event, Limit, Scan, Tokens};
use csv::StringRecord;
use serde_json::Value;
use time::{OffsetDateTime, UtcOffset, format_description::well_known::Rfc3339};

#[derive(Default)]
pub(super) struct Session {
    model: String,
    id: Option<String>,
    cumulative: Option<(u64, Tokens)>,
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
            self.id = short(&p["id"]).map(str::to_owned);
            return Some(());
        }
        if scan.id == "codex" && kind == "turn_context" {
            self.model = short(&p["model"]).unwrap_or_default().to_owned();
            return Some(());
        }
        let msg = &row["message"];
        match (scan.id, kind) {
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
        if scan.id == "codex" && kind == "event_msg" {
            if at >= scan.start {
                scan.snapshot(at, &p["rate_limits"]);
            }
            let info = &p["info"];
            if info.is_null() {
                return Some(());
            }
            self.codex(scan, at, info)
        } else if at < scan.start {
            Some(())
        } else if scan.id == "codex" {
            scan.tool(at, short(&p["call_id"]).or_else(|| short(&p["id"]))?);
            Some(())
        } else if scan.id == "claude" {
            scan.claude(at, msg)
        } else {
            scan.pi(at, &row, if kind == "message" { msg } else { &row })
        }
    }

    fn codex(&mut self, scan: &mut Scan, at: OffsetDateTime, info: &Value) -> Option<()> {
        let total = &info["total_token_usage"];
        let last = &info["last_token_usage"];
        let previous = self.cumulative;
        let mut serial = 0;
        if total.is_object() {
            let current = Tokens::codex(total)?;
            serial = total["total_tokens"]
                .as_u64()
                .unwrap_or_else(|| current.total());
            // Codex re-emits the latest usage when only the rate limit changes.
            if previous.is_some_and(|(n, _)| n == serial) {
                return Some(());
            }
            self.cumulative = Some((serial, current));
        }
        if at < scan.start {
            if let Some(id) = &self.id
                && serial > 0
            {
                let key = scan.codex_counters.entry((id.clone(), serial)).or_default();
                scan.events.remove(key);
                key.clear();
            }
            return Some(());
        }
        let tokens = if last.is_object() {
            Tokens::codex(last)?
        } else {
            // Only compute a delta with a known baseline. A resumed thread's
            // first total might represent days of unrelated historical usage.
            let (_, before) = previous?;
            let (_, after) = self.cumulative.filter(|_| total.is_object())?;
            Tokens {
                input: after.input.checked_sub(before.input)?,
                output: after.output.checked_sub(before.output)?,
                read: after.read.checked_sub(before.read)?,
                write: after.write.checked_sub(before.write)?,
            }
        };
        if tokens.total() == 0 && last["total_tokens"].as_u64().unwrap_or_default() > 0 {
            // Synthetic context-size updates have no billable breakdown.
            return Some(());
        }
        let key = format!(
            "{}:{serial}:{}:{}:{}:{}",
            at.unix_timestamp_nanos(),
            tokens.input,
            tokens.output,
            tokens.read,
            tokens.write
        );
        // A resumed rollout can repeat a snapshot with a newer timestamp.
        // Attribute it to the earliest observation regardless of traversal order.
        if let Some(id) = &self.id
            && serial > 0
        {
            let previous = scan
                .codex_counters
                .entry((id.clone(), serial))
                .or_insert_with(|| key.clone());
            if previous.is_empty() {
                return Some(());
            }
            if let Some(event) = scan.events.get(previous) {
                if event.at <= at {
                    return Some(());
                }
                scan.events.remove(previous);
                previous.clone_from(&key);
            }
        }
        scan.events.entry(key).or_insert(Event {
            at,
            tokens,
            // Missing counters and synthetic updates do not establish zero.
            has_tokens: tokens.total() > 0
                || measured_zero(last, "input_tokens", "output_tokens", "total_tokens"),
            estimated: tokens.estimate(&self.model, 0),
            reported: None,
            tools: 0,
        });
        Some(())
    }
}

impl Tokens {
    fn codex(value: &Value) -> Option<Self> {
        let read = count(&value["cached_input_tokens"])?;
        let write = count(&value["cache_write_input_tokens"])?;
        // Cache hits and reasoning are already in the input and output totals.
        let input = count(&value["input_tokens"])?.checked_sub(read + write)?;
        Some(Self {
            input,
            output: count(&value["output_tokens"])?,
            read,
            write,
        })
    }
}

impl Scan {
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
        if !v.is_object()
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
            at,
            tools: 1,
            has_tokens: false,
            tokens: Tokens::default(),
            estimated: None,
            reported: None,
        });
    }

    fn claude(&mut self, at: OffsetDateTime, msg: &Value) -> Option<()> {
        for block in msg["content"].as_array().into_iter().flatten() {
            if matches!(block["type"].as_str(), Some("tool_use" | "server_tool_use")) {
                self.tool(at, short(&block["id"])?);
            }
        }
        let u = &msg["usage"];
        if !u.is_object() {
            return Some(());
        }
        let tokens = Tokens {
            input: count(&u["input_tokens"])?,
            output: count(&u["output_tokens"])?,
            read: count(&u["cache_read_input_tokens"])?,
            write: count(&u["cache_creation_input_tokens"])?,
        };
        let long = count(&u["cache_creation"]["ephemeral_1h_input_tokens"])?;
        let key = format!("assistant:{}", short(&msg["id"])?);
        // Streamed content blocks share one assistant message and usage.
        // Keep the fullest snapshot even if copied files arrive out of order.
        if self
            .events
            .get(&key)
            .is_none_or(|e| tokens.total() > e.tokens.total())
        {
            self.events.insert(
                key,
                Event {
                    at,
                    tokens,
                    has_tokens: tokens.total() > 0
                        || measured_zero(u, "input_tokens", "output_tokens", "total_tokens"),
                    estimated: tokens.estimate(short(&msg["model"]).unwrap_or_default(), long),
                    reported: None,
                    tools: 0,
                },
            );
        }
        Some(())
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
            at,
            tokens,
            reported,
            has_tokens: tokens.total() > 0 || measured_zero(u, "input", "output", "totalTokens"),
            estimated: tokens.estimate(short(&msg["model"]).unwrap_or_default(), 0),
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
                at,
                tokens,
                has_tokens: true,
                reported,
                estimated: None,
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
