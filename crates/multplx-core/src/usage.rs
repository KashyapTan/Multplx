//! Local provider telemetry. Only aggregates leave the process. Never log
//! source records, paths, model identifiers or parse errors.
mod ingest;
mod rates;
mod records;
#[cfg(test)]
mod tests;

use serde::Serialize;
use std::{
    collections::{BTreeMap, HashMap},
    path::PathBuf,
};
use time::{Date, OffsetDateTime};

#[derive(Serialize)]
pub struct Report {
    generated_at: i64,
    days: u16,
    providers: Vec<Provider>,
}

#[derive(Serialize)]
struct Provider {
    id: &'static str,
    source: &'static str,
    status: &'static str,
    // Independent of whether any usable rows survived the scan.
    read_incomplete: bool,
    note: String,
    plan: Option<&'static str>,
    observed_at: Option<i64>,
    has_tools: bool,
    has_tokens: bool,
    limits: Vec<Limit>,
    daily: Vec<Day>,
}

#[derive(Serialize)]
struct Limit {
    window_minutes: u64,
    used_percent: f64,
    resets_at: Option<i64>,
    observed_at: i64,
}

#[derive(Default, Serialize)]
struct Day {
    date: String,
    has_tokens: bool,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    total_tokens: u64,
    estimated_usd: Option<f64>,
    reported_usd: Option<f64>,
    unpriced_tokens: u64,
    tools: u64,
}

impl Report {
    /// Fill gaps from guarded host observations without combining possibly
    /// overlapping logs and counters, or fabricating prices or tool counts.
    pub fn include_activity(&mut self, id: &str, day: i64, input: u64, output: u64) {
        let today = self.generated_at.div_euclid(86_400);
        if day > today || day <= today - i64::from(self.days) {
            return;
        }
        let Some(provider) = self.providers.iter_mut().find(|p| p.id == id) else {
            return;
        };
        let Ok(at) = OffsetDateTime::from_unix_timestamp(day * 86_400) else {
            return;
        };
        let date = at.date().to_string();
        let index = provider.daily.partition_point(|row| row.date < date);
        if provider
            .daily
            .get(index)
            .is_some_and(|d| d.date == date && d.has_tokens)
        {
            return;
        }
        let Some(total) = input.checked_add(output) else {
            return;
        };
        if provider.daily.get(index).is_none_or(|d| d.date != date) {
            provider.daily.insert(
                index,
                Day {
                    date,
                    ..Day::default()
                },
            );
        }
        let row = &mut provider.daily[index];
        row.has_tokens = true;
        row.input_tokens = input;
        row.output_tokens = output;
        row.total_tokens = total;
        row.unpriced_tokens = total;
        provider.has_tokens = true;
        provider.status = "partial";
        provider.note =
            "Includes tokens observed by Multplx. Earlier activity may be missing.".into();
    }

    pub fn text(&self) -> String {
        use std::fmt::Write;
        let usd = |cost: Option<f64>| cost.map_or_else(|| "—".into(), |x| format!("${:.4}", x));
        let mut out = String::from(
            "Local history · UTC · API equivalents and reported usage are not invoices\n",
        );
        for p in &self.providers {
            let _ = writeln!(
                out,
                "\n{} · {} · {}\n{}",
                p.source,
                p.plan.unwrap_or("plan unknown"),
                p.status,
                p.note
            );
            for l in &p.limits {
                let _ = writeln!(
                    out,
                    "{} min · {}% used · observed {} · reset {} (Unix seconds)",
                    l.window_minutes,
                    l.used_percent,
                    l.observed_at,
                    l.resets_at
                        .map_or_else(|| "unknown".into(), |v| v.to_string())
                );
            }
            if !p.daily.is_empty() {
                out.push_str("Date        Tokens  Unpriced  API estimate  Reported  Tool calls\n");
            }
            for d in &p.daily {
                let _ = writeln!(
                    out,
                    "{}  {}  {}  {}  {}  {}",
                    d.date,
                    if d.has_tokens {
                        d.total_tokens.to_string()
                    } else {
                        "—".into()
                    },
                    d.unpriced_tokens,
                    usd(d.estimated_usd),
                    usd(d.reported_usd),
                    if p.has_tools {
                        d.tools.to_string()
                    } else {
                        "—".into()
                    }
                );
            }
        }
        out
    }
}

/// Read just the selected export, without opening any provider profile.
pub fn cursor_export(
    days: u16,
    now: OffsetDateTime,
    file: &std::path::Path,
) -> std::io::Result<Report> {
    let mut scan = Scan::new("cursor", days, now);
    scan.selected_cursor(file)?;
    Ok(Report {
        generated_at: now.unix_timestamp(),
        days,
        providers: vec![scan.finish("Cursor usage export")],
    })
}

pub fn report(days: u16, now: OffsetDateTime, root: impl Fn(&str, &str) -> PathBuf) -> Report {
    report_for(days, now, |_, key, fallback| Some(root(key, fallback)))
}

/// An absent profile is excluded entirely and never resolved through environment variables.
pub fn report_for(
    days: u16,
    now: OffsetDateTime,
    root: impl Fn(&str, &str, &str) -> Option<PathBuf>,
) -> Report {
    let mut providers = Vec::new();
    for (id, source, key, fallback) in [
        ("codex", "Codex session logs", "CODEX_HOME", ".codex"),
        (
            "claude",
            "Claude Code session logs",
            "CLAUDE_CONFIG_DIR",
            ".claude",
        ),
        (
            "cursor",
            "Cursor usage export",
            "CURSOR_CONFIG_DIR",
            ".cursor",
        ),
        ("pi", "Pi session logs", "PI_CODING_AGENT_DIR", ".pi/agent"),
    ] {
        let Some(home) = root(id, key, fallback) else {
            continue;
        };
        let mut scan = Scan::new(id, days, now);
        scan.read(&home);
        providers.push(scan.finish(source));
    }
    Report {
        generated_at: now.unix_timestamp(),
        days,
        providers,
    }
}

struct Scan {
    id: &'static str,
    start: OffsetDateTime,
    now: OffsetDateTime,
    partial: bool,
    latest_limit: Option<OffsetDateTime>,
    valid_export: bool,
    observed_at: Option<i64>,
    plan: Option<&'static str>,
    limits: Vec<Limit>,
    events: BTreeMap<String, Event>,
    codex_counters: HashMap<(String, u64), String>,
}

#[derive(Default, Copy, Clone)]
struct Tokens {
    input: u64,
    output: u64,
    read: u64,
    write: u64,
}

impl Tokens {
    fn total(self) -> u64 {
        self.input + self.output + self.read + self.write
    }
}

struct Event {
    at: OffsetDateTime,
    has_tokens: bool,
    tokens: Tokens,
    reported: Option<f64>,
    estimated: Option<f64>,
    tools: u64,
}

impl Scan {
    fn new(id: &'static str, days: u16, now: OffsetDateTime) -> Self {
        Self {
            id,
            start: (now.date() - time::Duration::days(i64::from(days) - 1))
                .midnight()
                .assume_utc(),
            now,
            partial: false,
            latest_limit: None,
            valid_export: false,
            observed_at: None,
            plan: None,
            limits: vec![],
            events: BTreeMap::new(),
            codex_counters: HashMap::new(),
        }
    }

    fn observe(&mut self, at: OffsetDateTime) {
        self.observed_at = self.observed_at.max(Some(at.unix_timestamp()));
    }

    fn finish(mut self, source: &'static str) -> Provider {
        let mut daily = BTreeMap::<Date, Day>::new();
        for e in std::mem::take(&mut self.events).into_values() {
            let t = e.tokens;
            if !e.has_tokens && e.tools == 0 && e.reported.is_none() {
                continue;
            }
            self.observe(e.at);
            let d = daily.entry(e.at.date()).or_default();
            d.has_tokens |= e.has_tokens;
            d.input_tokens += t.input;
            d.output_tokens += t.output;
            d.cache_read_tokens += t.read;
            d.cache_write_tokens += t.write;
            d.total_tokens += t.total();
            d.tools += e.tools;
            if let Some(cost) = e.reported {
                *d.reported_usd.get_or_insert(0.) += cost;
            } else if let Some(cost) = e.estimated {
                *d.estimated_usd.get_or_insert(0.) += cost;
            } else {
                d.unpriced_tokens += t.total();
            }
        }
        let has_tokens = daily.values().any(|d| d.has_tokens);
        let has_tools = self.id != "cursor" && !daily.is_empty();
        let mut note = match self.id {
            _ if daily.is_empty() && self.partial => "Activity could not be verified.",
            "cursor" if daily.is_empty() && self.valid_export => {
                "No exported events in this period."
            }
            "cursor" if daily.is_empty() => "Import a dashboard usage CSV to see Cursor activity.",
            "cursor" => "Only exported events are included. Cursor exports omit tool calls.",
            _ if self.observed_at.is_none() => "No recorded usage in this period.",
            "codex" if !self.limits.is_empty() => {
                "Limits reflect the last recorded snapshot. Local history may span accounts."
            }
            _ => "Local history may span accounts. No subscription limits recorded.",
        }
        .to_owned();
        if self.partial {
            note.push_str(" Some records could not be included.");
        }
        let status = if self.observed_at.is_none() {
            "unavailable"
        } else if self.partial || !has_tokens {
            "partial"
        } else {
            "available"
        };
        Provider {
            id: self.id,
            source,
            status,
            read_incomplete: self.partial,
            note,
            plan: self.plan,
            observed_at: self.observed_at,
            has_tools,
            has_tokens,
            limits: self.limits,
            daily: daily
                .into_iter()
                .map(|(date, mut d)| {
                    d.date = date.to_string();
                    d
                })
                .collect(),
        }
    }
}
