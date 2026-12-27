//! Local provider telemetry. Only aggregates leave the process. Never log
//! source records, paths, model identifiers or parse errors.
mod ingest;
mod rates;
mod receipts;
use receipts::{Binding, Join, MatchReceipt};

#[doc(hidden)]
pub fn history_directory(path: &std::path::Path) -> std::io::Result<std::fs::File> {
    ingest::directory(path)
}

pub use rates::{estimate_usd, estimate_usd_at};
#[cfg(test)]
mod aggregate_tests;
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
    scope: &'static str,
    // Independent of whether any usable rows survived the scan.
    read_incomplete: bool,
    note: String,
    plan: Option<&'static str>,
    observed_at: Option<i64>,
    has_tools: bool,
    has_tokens: bool,
    limits: Vec<Limit>,
    daily: Vec<Day>,
    /// Diagnostic subset of daily. Samples are not additional UI rows.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    sample_daily: Vec<SampleDay>,
    /// The part of each device day already accounted for when applying
    /// later in-memory deltas. Never add these rows to the daily totals.
    #[serde(skip_serializing_if = "Option::is_none")]
    workspace_daily: Option<Vec<Day>>,
    #[serde(skip)]
    external: BTreeMap<Date, Day>,
    // A later host delta may already be in a cached CLI scan.
    pending_receipts: bool,
    #[serde(skip)]
    join: Option<Join>,
}

#[derive(Serialize)]
struct SampleDay {
    date: String,
    responses: u64,
    total_input_tokens: u64,
    known_cached_input_tokens: u64,
    input_without_cache_detail: u64,
    output_tokens: u64,
    estimated_usd: Option<f64>,
    unpriced_tokens: u64,
}

#[derive(Serialize)]
struct Limit {
    window_minutes: u64,
    used_percent: f64,
    resets_at: Option<i64>,
    observed_at: i64,
}

#[derive(Clone, Default, Serialize)]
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
    #[serde(skip)]
    ambiguous: bool,
}

impl Day {
    fn add(&mut self, e: &Event) {
        let t = e.tokens;
        self.has_tokens |= e.has_tokens;
        self.input_tokens += t.input;
        self.output_tokens += t.output;
        self.cache_read_tokens += t.read;
        self.cache_write_tokens += t.write;
        self.total_tokens += t.total();
        self.tools += e.tools;
        if let Some(cost) = e.reported {
            *self.reported_usd.get_or_insert(0.) += cost;
        } else if let Some(cost) = e.estimated {
            *self.estimated_usd.get_or_insert(0.) += cost;
        } else {
            self.unpriced_tokens += t.total();
        }
    }

    fn add_external(&mut self, other: &Self) {
        self.has_tokens |= other.has_tokens;
        self.input_tokens += other.input_tokens;
        self.output_tokens += other.output_tokens;
        self.cache_read_tokens += other.cache_read_tokens;
        self.cache_write_tokens += other.cache_write_tokens;
        self.total_tokens += other.total_tokens;
        self.unpriced_tokens += other.unpriced_tokens;
        if let Some(cost) = other.reported_usd {
            *self.reported_usd.get_or_insert(0.) += cost;
        }
        if let Some(cost) = other.estimated_usd {
            *self.estimated_usd.get_or_insert(0.) += cost;
        }
    }
}

fn day_mut<'a>(rows: &'a mut Vec<Day>, date: &str) -> &'a mut Day {
    let index = rows.partition_point(|row| row.date.as_str() < date);
    if rows.get(index).is_none_or(|d| d.date != date) {
        rows.insert(
            index,
            Day {
                date: date.into(),
                ..Day::default()
            },
        );
    }
    &mut rows[index]
}

fn dated(rows: BTreeMap<Date, Day>) -> Vec<Day> {
    rows.into_iter()
        .map(|(date, mut d)| {
            d.date = date.to_string();
            d
        })
        .collect()
}

/// One private workspace observation. Input includes all cache tokens.
#[derive(Default)]
pub struct Activity {
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write: u64,
    pub estimated_usd: Option<f64>,
    pub reported_usd: Option<f64>,
    pub unpriced: u64,
}

impl Provider {
    fn note_workspace_usage(&mut self) {
        self.has_tokens = true;
        if self.scope != "device" {
            self.scope = "local";
        }
        self.status = "partial";
        self.note = "Includes tokens observed by Multplx. Earlier activity may be missing.".into();
    }
}

impl Activity {
    fn to_day(&self, date: String) -> Option<Day> {
        let input = self
            .input
            .checked_sub(self.cache_read)?
            .checked_sub(self.cache_write)?;
        let total = self
            .input
            .checked_add(self.output)
            .filter(|n| *n <= i64::MAX as u64 / 10_000 && self.unpriced <= *n)?;
        Some(Day {
            date,
            has_tokens: true,
            input_tokens: input,
            output_tokens: self.output,
            cache_read_tokens: self.cache_read,
            cache_write_tokens: self.cache_write,
            total_tokens: total,
            estimated_usd: self.estimated_usd,
            reported_usd: self.reported_usd,
            unpriced_tokens: self.unpriced,
            ..Day::default()
        })
    }
}

impl Report {
    /// A bounded in-memory summary for frequently refreshed views. No logs,
    /// provider profiles or account credentials are opened here.
    pub fn workspace(days: u16, now: OffsetDateTime) -> Self {
        let providers = ["codex", "claude", "cursor"]
            .into_iter()
            .map(|id| {
                let mut p = Scan::new(id, days, now).finish("Multplx workspace");
                p.note = "No recorded workspace usage in this period.".into();
                p
            })
            .collect();
        Self {
            days,
            generated_at: now.unix_timestamp(),
            providers,
        }
    }

    /// Codex thread/sample is outside the rollout and cumulative counters.
    /// Include one aggregate per day after ordinary workspace reconciliation.
    pub fn include_samples(
        &mut self,
        day: i64,
        activity: Activity,
        responses: u64,
        unknown_cache: u64,
    ) {
        let today = self.generated_at.div_euclid(86_400);
        if responses == 0 || day > today || day <= today - i64::from(self.days) {
            return;
        }
        let Some(provider) = self.providers.iter_mut().find(|p| p.id == "codex") else {
            return;
        };
        let Ok(at) = OffsetDateTime::from_unix_timestamp(day * 86_400) else {
            return;
        };
        let date = at.date().to_string();
        let Some(sample) = activity.to_day(date.clone()) else {
            return;
        };
        if unknown_cache > sample.input_tokens
            || provider.sample_daily.iter().any(|d| d.date == date)
        {
            return;
        }
        day_mut(&mut provider.daily, &date).add_external(&sample);
        if let Some(baseline) = &mut provider.workspace_daily {
            day_mut(baseline, &date).add_external(&sample);
        }
        provider.sample_daily.push(SampleDay {
            date,
            responses,
            total_input_tokens: activity.input,
            known_cached_input_tokens: activity.cache_read,
            input_without_cache_detail: unknown_cache,
            output_tokens: activity.output,
            estimated_usd: activity.estimated_usd,
            unpriced_tokens: activity.unpriced,
        });
        provider.note_workspace_usage();
    }

    /// Never add counters to a log covering the same activity.
    pub fn include_activity(&mut self, id: &str, day: i64, activity: Activity) {
        self.include(id, day, activity, false);
    }

    /// Older stores and incomplete receipts cannot establish disjointness.
    pub fn include_unindexed_activity(&mut self, id: &str, day: i64, activity: Activity) {
        self.include(id, day, activity, true);
    }

    fn include(&mut self, id: &str, day: i64, activity: Activity, unindexed: bool) {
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
        let Some(mut incoming) = activity.to_day(date.clone()) else {
            return;
        };
        let total = incoming.total_tokens;
        let row = day_mut(&mut provider.daily, &date);
        if let Some(join) = &mut provider.join {
            incoming.ambiguous = unindexed;
            join.host.insert(at.date(), incoming);
            provider.reconcile();
            return;
        }
        if let Some(workspace) = &mut provider.workspace_daily {
            // The same provider thread can appear in private and CLI profiles
            // and in live counters. Keep the fuller workspace observation.
            // Unknown session identities may overlap. Never sum both sources.
            let logged = day_mut(workspace, &date);
            if logged.has_tokens {
                let same = logged.total_tokens == total && logged.output_tokens == activity.output;
                if !same || logged.ambiguous {
                    provider.read_incomplete = true;
                    provider.status = "partial";
                }
                if logged.total_tokens > total {
                    return;
                }
                if logged.total_tokens == total
                    && logged.unpriced_tokens <= activity.unpriced
                    && !(same && activity.reported_usd.is_some() && logged.reported_usd.is_none())
                {
                    // The aggregate keeps richer log prices. Subsequent deltas
                    // must still subtract the host's own cache and price basis.
                    if same {
                        *logged = incoming;
                    }
                    return;
                }
                if !logged.ambiguous
                    && logged.total_tokens < total
                    && logged.output_tokens <= activity.output
                    && logged.total_tokens - logged.output_tokens <= activity.input
                    && incoming.unpriced_tokens == total
                    && logged.unpriced_tokens < logged.total_tokens
                {
                    // Old stores lack prices. Keep the verified subset from
                    // recognized threads, leaving the remaining volume unpriced.
                    incoming.unpriced_tokens -= logged.total_tokens - logged.unpriced_tokens;
                    incoming.estimated_usd = logged.estimated_usd;
                    incoming.reported_usd = logged.reported_usd;
                }
            }
            *logged = Day {
                unpriced_tokens: activity.unpriced,
                estimated_usd: activity.estimated_usd,
                reported_usd: activity.reported_usd,
                ..incoming.clone()
            };
            if let Some(external) = provider.external.get(&at.date()) {
                incoming.add_external(external);
            }
        } else if row.has_tokens {
            // Legacy Settings usage: fill gaps only. Log rows are richer
            // and there is no session attribution on this older read path.
            return;
        }
        incoming.tools = row.tools;
        *row = incoming;
        provider.note_workspace_usage();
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

type ThreadMatch = std::sync::Arc<dyn Fn(&str, &str) -> bool + Send + Sync>;

/// Local logs share one event index per provider, including the private profile.
/// An explicit path and pinned device/inode are required for every root.
pub fn device_report(
    days: u16,
    now: OffsetDateTime,
    roots: impl Fn(&str) -> (Vec<(PathBuf, u64, u64)>, bool),
    workspace: impl Fn(&str, &str) -> bool + Send + Sync + 'static,
) -> Report {
    scan_device(days, now, roots, workspace, None)
}

/// Match only native provider identifiers from the same session. The callback
/// returns the UTC epoch day of the host result, never a price or token count.
pub fn device_report_with_receipts(
    days: u16,
    now: OffsetDateTime,
    roots: impl Fn(&str) -> (Vec<(PathBuf, u64, u64)>, bool),
    workspace: impl Fn(&str, &str) -> bool + Send + Sync + 'static,
    receipt: impl Fn(&str, &str, &str) -> Option<i64> + Send + Sync + 'static,
) -> Report {
    scan_device(
        days,
        now,
        roots,
        workspace,
        Some(std::sync::Arc::new(receipt)),
    )
}

fn scan_device(
    days: u16,
    now: OffsetDateTime,
    roots: impl Fn(&str) -> (Vec<(PathBuf, u64, u64)>, bool),
    workspace: impl Fn(&str, &str) -> bool + Send + Sync + 'static,
    receipt: Option<MatchReceipt>,
) -> Report {
    let workspace: ThreadMatch = std::sync::Arc::new(workspace);
    let providers = ["codex", "claude", "cursor"]
        .into_iter()
        .map(|id| {
            let (homes, incomplete) = roots(id);
            let mut scan = Scan::new(id, days, now);
            scan.workspace = Some(workspace.clone());
            scan.receipt = receipt.clone();
            scan.read_homes(&homes);
            scan.partial |= incomplete;
            // Log snapshots are never proof of the current account's quota.
            scan.limits.clear();
            scan.plan = None;
            scan.finish("Device usage")
        })
        .collect();
    Report {
        days,
        generated_at: now.unix_timestamp(),
        providers,
    }
}

struct Scan {
    records: records::RecordState,
    workspace: Option<ThreadMatch>,
    receipt: Option<MatchReceipt>,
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
    binding: Binding,
    workspace: Option<bool>,
    at: OffsetDateTime,
    has_tokens: bool,
    tokens: Tokens,
    reported: Option<f64>,
    estimated: Option<f64>,
    tools: u64,
}

impl Scan {
    fn workspace(&self, session: Option<&str>) -> Option<bool> {
        Some(self.workspace.as_ref()?(self.id, session?))
    }

    fn new(id: &'static str, days: u16, now: OffsetDateTime) -> Self {
        Self {
            id,
            records: records::RecordState::default(),
            workspace: None,
            receipt: None,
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
        let mut workspace = BTreeMap::<Date, Day>::new();
        let mut external = BTreeMap::<Date, Day>::new();
        let mut join = self.receipt.as_ref().map(|_| Join::default());
        for e in std::mem::take(&mut self.events).into_values() {
            if !e.has_tokens && e.tools == 0 && e.reported.is_none() {
                continue;
            }
            self.observe(e.at);
            let date = e.at.date();
            if let Some(j) = &mut join {
                j.record(&e);
            }
            daily.entry(date).or_default().add(&e);
            if self.workspace.is_some() && e.has_tokens {
                if e.workspace == Some(false) {
                    external.entry(date).or_default().add(&e);
                } else {
                    let d = workspace.entry(date).or_default();
                    d.ambiguous |= e.workspace.is_none();
                    d.add(&e);
                }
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
        let mut provider = Provider {
            id: self.id,
            scope: if !has_tokens {
                "unavailable"
            } else if self.workspace.is_some() {
                "device"
            } else {
                "local"
            },
            source,
            status,
            read_incomplete: self.partial,
            note,
            plan: self.plan,
            observed_at: self.observed_at,
            has_tools,
            has_tokens,
            limits: self.limits,
            daily: dated(daily),
            sample_daily: Vec::new(),
            workspace_daily: self.workspace.is_some().then(|| dated(workspace)),
            external,
            pending_receipts: false,
            join,
        };
        if provider.join.is_some() {
            provider.reconcile();
        }
        provider
    }
}
