//! Local provider telemetry. Only aggregates leave the process. Never log
//! source records, paths, model identifiers or parse errors.
mod ingest;
mod rates;
mod records;
#[cfg(test)]
mod tests;

use clap::Parser;
use serde::Serialize;
use std::{
    collections::{BTreeMap, HashMap},
    ffi::OsString,
    path::PathBuf,
};
use time::{Date, OffsetDateTime};

#[derive(Parser)]
#[command(
    name = "mx usage",
    bin_name = "mx usage",
    about = "Summarize local provider history by UTC day",
    long_about = "Summarize local provider history by UTC day, including the current day.
Reads Codex, Claude Code and Pi session records, plus an optional Cursor
dashboard export at ~/.cursor/usage.csv. No sign-in, network or writes.
Limits are the latest recorded snapshot. Local history may span accounts.
Dollar values are reported usage or standard API equivalents, not invoices.
See docs/workspace-entry.md#provider-usage for sources and limitations."
)]
struct Options {
    /// Number of UTC days to include (1-365).
    #[arg(long, default_value="30", value_parser=clap::value_parser!(u16).range(1..=365))]
    days: u16,
    /// Emit the aggregate report as JSON.
    #[arg(long)]
    json: bool,
    /// Read only the export selected via MX_USAGE_CURSOR_CSV (absolute path).
    #[arg(long)]
    cursor_only: bool,
}

pub(crate) fn run(args: &[OsString]) -> i32 {
    run_with(args, |key| std::env::var_os(key).map(PathBuf::from))
}

fn run_with(args: &[OsString], path: impl Fn(&str) -> Option<PathBuf>) -> i32 {
    let opts = match Options::try_parse_from(std::iter::once(&OsString::from("usage")).chain(args))
    {
        Ok(opts) => opts,
        Err(e) => {
            let _ = e.print();
            return e.exit_code();
        }
    };
    let Some(home) = path("HOME").filter(|p| p.is_absolute()) else {
        eprintln!("usage requires an absolute HOME");
        return 1;
    };
    let now = OffsetDateTime::now_utc();
    let report = if opts.cursor_only {
        let mut scan = Scan::new("cursor", opts.days, now);
        if !path("MX_USAGE_CURSOR_CSV").is_some_and(|file| scan.selected_cursor(&file).is_ok()) {
            eprintln!("Choose a readable Cursor usage CSV with dated token rows, up to 16 MiB.");
            return 1;
        }
        Report {
            generated_at: now.unix_timestamp(),
            days: opts.days,
            providers: vec![scan.finish("Cursor usage export")],
        }
    } else {
        report(opts.days, now, |name, default| {
            path(name)
                .filter(|p| p.is_absolute())
                .unwrap_or_else(|| home.join(default))
        })
    };
    if opts.json {
        println!(
            "{}",
            serde_json::to_string(&report).expect("aggregate JSON")
        );
    } else {
        println!("{}", report.text());
    }
    0
}

#[derive(Serialize)]
struct Report {
    generated_at: i64,
    days: u16,
    providers: Vec<Provider>,
}

#[derive(Serialize)]
struct Provider {
    id: &'static str,
    source: &'static str,
    status: &'static str,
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
    fn text(&self) -> String {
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
                    d.total_tokens,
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

fn report(days: u16, now: OffsetDateTime, root: impl Fn(&str, &str) -> PathBuf) -> Report {
    let mut providers = Vec::new();
    for (id, source, home) in [
        ("codex", "Codex session logs", root("CODEX_HOME", ".codex")),
        (
            "claude",
            "Claude Code session logs",
            root("CLAUDE_CONFIG_DIR", ".claude"),
        ),
        (
            "cursor",
            "Cursor usage export",
            root("CURSOR_CONFIG_DIR", ".cursor"),
        ),
        (
            "pi",
            "Pi session logs",
            root("PI_CODING_AGENT_DIR", ".pi/agent"),
        ),
    ] {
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
            if t.total() == 0 && e.tools == 0 && e.reported.is_none() {
                continue;
            }
            self.observe(e.at);
            let d = daily.entry(e.at.date()).or_default();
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
        let has_tokens = daily.values().any(|d| d.total_tokens > 0);
        let has_tools = self.id != "cursor" && !daily.is_empty();
        let mut note = match self.id {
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
