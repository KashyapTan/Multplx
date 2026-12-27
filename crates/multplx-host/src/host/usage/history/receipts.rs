//! No raw session, response or account identifiers enter the history.
//! The day of a validated result is canonical, even across midnight.
use super::{BTreeMap, BTreeSet, Deserialize, History, Serialize, key};

// Bound the private matching index independently of the 30-day cutoff.
// Evicted totals remain available; only their attribution is uncertain.
const LIMIT: usize = 8192;

#[derive(Default, Clone, Serialize, Deserialize)]
pub(super) struct Index {
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    messages: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    counters: BTreeMap<String, Range>,
    pub(super) incomplete: bool,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
struct Range {
    start: [u64; 2],
    end: [u64; 2],
}

impl Range {
    fn covers(&self, [input, output]: [u64; 2]) -> bool {
        (self.start[0]..=self.end[0]).contains(&input)
            && (self.start[1]..=self.end[1]).contains(&output)
            && ([input, output] != self.start || self.start == self.end)
    }
}

fn pin(provider: &str, session: &str, id: &str) -> String {
    // Length-delimited, 128 bits of the existing SHA-256 matching digest.
    let digest = key("usage", &[provider, session, id]);
    digest[6..38].to_owned()
}

impl History {
    pub(super) fn bind(
        &mut self,
        provider: &str,
        day: i64,
        session: Option<&str>,
        messages: &[String],
        current: [u64; 2],
        delta: [u64; 2],
    ) {
        if !matches!(provider, "codex" | "claude") {
            return;
        }
        let Some(row) = self.0.get_mut(&day).and_then(|rows| rows.get_mut(provider)) else {
            return;
        };
        let index = row.index.get_or_insert_with(Index::default);
        let Some(session) = session.filter(|s| !s.is_empty() && s.len() <= 160) else {
            index.incomplete = true;
            return;
        };
        if provider == "codex" {
            // One native high-water delta may cover multiple log records.
            // Never infer membership from per-request token quantities.
            let start = [current[0] - delta[0], current[1] - delta[1]];
            let range = index
                .counters
                .entry(pin(provider, session, ""))
                .or_insert(Range { start, end: start });
            if range.end == start {
                range.end = current;
            } else {
                index.incomplete = true;
            }
        } else if messages.is_empty()
            || messages.len() > 4096
            || messages.iter().any(|m| m.is_empty() || m.len() > 160)
        {
            index.incomplete = true;
        } else {
            index
                .messages
                .extend(messages.iter().map(|id| pin(provider, session, id)));
        }
        let mut remaining = LIMIT;
        for row in self
            .0
            .values_mut()
            .rev()
            .filter_map(|rows| rows.get_mut(provider))
        {
            let Some(index) = row.index.as_mut() else {
                continue;
            };
            let size = index.messages.len() + index.counters.len();
            if size > remaining {
                index.messages.clear();
                index.counters.clear();
                index.incomplete = true;
            }
            remaining = remaining.saturating_sub(size);
        }
    }

    pub(in crate::host) fn receipt_lookup(
        &self,
    ) -> impl Fn(&str, &str, &str) -> Option<i64> + Send + Sync + 'static {
        let mut messages = BTreeMap::new();
        let mut counters = BTreeMap::<String, Vec<(i64, Range)>>::new();
        for (&day, rows) in &self.0 {
            if let Some(index) = rows.get("claude").and_then(|d| d.index.as_ref()) {
                for digest in &index.messages {
                    messages.entry(digest.clone()).or_insert(day);
                }
            }
            if let Some(index) = rows.get("codex").and_then(|d| d.index.as_ref()) {
                for (digest, range) in &index.counters {
                    counters
                        .entry(digest.clone())
                        .or_default()
                        .push((day, *range));
                }
            }
        }
        move |provider, session, message| match provider {
            "claude" => messages.get(&pin(provider, session, message)).copied(),
            "codex" => {
                let (i, o) = message.split_once(':')?;
                let channels = [i.parse().ok()?, o.parse().ok()?];
                counters
                    .get(&pin(provider, session, ""))?
                    .iter()
                    .find_map(|(day, range)| range.covers(channels).then_some(*day))
            }
            _ => None,
        }
    }
}
