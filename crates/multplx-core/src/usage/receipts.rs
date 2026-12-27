//! Join host results to identified log events before grouping UTC days.
//! Bindings are private to a scan and never enter the serialized report.
use super::{Date, Day, Event, OffsetDateTime, Provider, Scan, dated};
use std::{collections::BTreeMap, sync::Arc};

pub(super) type MatchReceipt = Arc<dyn Fn(&str, &str, &str) -> Option<i64> + Send + Sync>;

#[derive(Default, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Binding {
    #[default]
    Unknown,
    Identified,
    Received(Date),
}

impl Scan {
    pub(super) fn binding(&self, session: Option<&str>, message: Option<&str>) -> Binding {
        let (Some(lookup), Some(session), Some(message)) = (&self.receipt, session, message) else {
            return Binding::Unknown;
        };
        let Some(day) = lookup(self.id, session, message) else {
            return Binding::Identified;
        };
        if day < self.start.unix_timestamp().div_euclid(86_400)
            || day > self.now.unix_timestamp().div_euclid(86_400)
        {
            return Binding::Unknown;
        }
        match OffsetDateTime::from_unix_timestamp(day * 86_400) {
            Ok(t) => Binding::Received(t.date()),
            Err(_) => Binding::Unknown,
        }
    }
}

#[derive(Default)]
pub(super) struct Join {
    // External CLI activity is disjoint. Recognized but unbound logs can
    // precede a provider result or be the only record of a past request.
    external: BTreeMap<Date, Day>,
    matched: BTreeMap<Date, Day>,
    unmatched: BTreeMap<Date, Day>,
    unknown: BTreeMap<Date, Day>,
    pub(super) host: BTreeMap<Date, Day>,
}

impl Join {
    pub(super) fn record(&mut self, e: &Event) {
        let date = e.at.date();
        if !e.has_tokens || e.workspace == Some(false) && !matches!(e.binding, Binding::Received(_))
        {
            self.external.entry(date).or_default().add(e);
            return;
        }
        match e.binding {
            Binding::Received(day) => self.matched.entry(day).or_default().add(e),
            Binding::Identified => self.unmatched.entry(date).or_default().add(e),
            Binding::Unknown => self.unknown.entry(date).or_default().add(e),
        }
    }
}

fn agrees(a: &Day, b: &Day) -> bool {
    a.total_tokens == b.total_tokens && a.output_tokens == b.output_tokens
}

fn add(days: &mut BTreeMap<Date, Day>, date: Date, row: &Day) {
    let d = days.entry(date).or_default();
    d.add_external(row);
    d.tools += row.tools;
}

impl Provider {
    pub(super) fn reconcile(&mut self) {
        let Some(j) = &self.join else { return };
        self.workspace_daily = Some(dated(j.host.clone()));
        self.pending_receipts = !j.unmatched.is_empty() || !j.unknown.is_empty();
        let mut days = j.external.clone();
        let mut incomplete = false;
        let mut workspace = j.matched.clone();
        let mut unresolved = None;
        let mut legacy = None;
        for (&date, host) in &j.host {
            if host.ambiguous {
                legacy = Some(date);
            }
            match j.matched.get(&date) {
                Some(log) if agrees(log, host) => {
                    // The original API event can rescue an unpriced host row.
                    // A reported charge, including zero, outranks an estimate.
                    if host.reported_usd.is_some() || log.unpriced_tokens >= host.unpriced_tokens {
                        workspace.insert(date, host.clone());
                    }
                }
                log => {
                    unresolved = Some(date);
                    if let Some(log) = log {
                        incomplete = true;
                        if log.total_tokens > host.total_tokens {
                            continue;
                        }
                    }
                    workspace.insert(date, host.clone());
                }
            }
        }
        // A legacy store can contain just one unpriced day while the CLI
        // still has many. If the log is the fuller observation of that
        // uncertain prefix, use it as a whole. Keep all priced receipts
        // and all matched requests out of this fallback.
        if let Some(end) = legacy {
            let old = j.host.range(..=end).filter(|(_, row)| row.ambiguous);
            let eligible = old.clone().all(|(date, row)| {
                row.unpriced_tokens == row.total_tokens
                    && row.reported_usd.is_none()
                    && row.estimated_usd.is_none()
                    && !j.matched.contains_key(date)
            });
            let logged: u64 = j
                .unmatched
                .range(..=end)
                .map(|(_, row)| row.total_tokens)
                .sum();
            if eligible && logged > old.map(|(_, row)| row.total_tokens).sum::<u64>() {
                workspace.retain(|date, row| *date > end || !row.ambiguous);
                legacy = None;
                incomplete = true;
            }
        }
        // Without an event identity on either side, the same request may
        // have been logged before midnight and received afterwards. Do not
        // charge a second time based on a date or a matching token count.
        for (rows, cutoff) in [(&j.unmatched, legacy), (&j.unknown, unresolved)] {
            for (&date, log) in rows {
                if cutoff.is_some_and(|day| date <= day) {
                    incomplete = true;
                    // Retain richer pricing for a matching legacy day, but
                    // never overwrite a provider-reported amount.
                    if let Some(host) = workspace.get_mut(&date)
                        && host.reported_usd.is_none()
                        && host.unpriced_tokens == host.total_tokens
                        && log.total_tokens <= host.total_tokens
                        && log.output_tokens <= host.output_tokens
                        && log.total_tokens - log.output_tokens
                            <= host.total_tokens - host.output_tokens
                    {
                        host.unpriced_tokens -= log.total_tokens - log.unpriced_tokens;
                        host.estimated_usd = log.estimated_usd;
                    }
                    continue;
                }
                add(&mut days, date, log);
            }
        }
        for (date, row) in workspace {
            add(&mut days, date, &row);
        }
        self.daily = dated(days);
        self.read_incomplete |= incomplete;
        if !j.host.is_empty() {
            self.has_tokens = true;
            if self.scope != "device" {
                self.scope = "local";
            }
            self.status = "partial";
            self.note =
                "Includes tokens observed by Multplx. Earlier activity may be missing.".into();
        }
    }
}
