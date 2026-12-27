use super::{Event, OffsetDateTime, Scan, Tokens, Value, count, measured_zero, short, timestamp};

// Only equivalent observations from different formats can cancel each
// other. Distinct response IDs never deduplicate on counts or time alone.
pub(super) enum Source {
    Response,
    Snapshot(u64),
}

#[derive(Default)]
pub(super) struct Model {
    explicit: bool,
    name: Option<String>,
}

impl Model {
    fn merge(&mut self, explicit: Option<&str>, context: &str) -> bool {
        let name = explicit.unwrap_or(context);
        if name.is_empty() || (self.explicit && explicit.is_none()) {
            return true;
        }
        if self.name.is_none() || (explicit.is_some() && !self.explicit) {
            self.explicit = explicit.is_some();
            self.name = Some(name.to_owned());
        } else if self.name.as_deref() != Some(name) {
            // Conflicting models at the same authority have no reliable price.
            self.name = Some(String::new());
            return false;
        }
        true
    }
}

#[derive(Default)]
pub(in crate::usage) struct Session {
    model: String,
    id: Option<String>,
    identified: bool,
    fork_anchor: Option<OffsetDateTime>,
    cumulative: Option<(u64, Tokens)>,
    ledger: bool,
    last_snapshot: Option<(String, Tokens)>,
}

impl Session {
    pub(super) fn identify(&mut self, row: &Value) {
        // Forks can contain a complete copy of the ancestor, including its meta.
        if self.identified {
            return;
        }
        self.identified = true;
        let p = &row["payload"];
        self.id = short(&p["id"])
            .or_else(|| short(&p["session_id"]))
            .map(str::to_owned);
        if short(&p["forked_from_id"]).is_some()
            || short(&p["source"]["subagent"]["thread_spawn"]["parent_thread_id"]).is_some()
        {
            self.fork_anchor = row["timestamp"]
                .as_str()
                .and_then(timestamp)
                .or_else(|| p["timestamp"].as_str().and_then(timestamp));
        }
    }

    pub(super) fn turn(&mut self, p: &Value) {
        self.model = short(&p["model"]).unwrap_or_default().to_owned();
        self.ledger = false;
        self.last_snapshot = None;
    }

    pub(super) fn copied(&mut self, at: OffsetDateTime) -> bool {
        // Older rollouts restamp inherited items in a burst right after the
        // fork. A gap of a second ends the burst permanently for this file.
        let Some(anchor) = self.fork_anchor else {
            return false;
        };
        if at - anchor < time::Duration::SECOND {
            self.fork_anchor = Some(anchor.max(at));
            return true;
        }
        self.fork_anchor = None;
        false
    }

    pub(super) fn request(&mut self, scan: &mut Scan, at: OffsetDateTime, p: &Value) -> Option<()> {
        // thread_id identifies the rollout, whereas session_id can change
        // between processes. An explicit thread takes priority over timing.
        if let Some(thread) = short(&p["thread_id"]) {
            if self.id.as_deref().is_some_and(|id| id != thread) {
                return Some(());
            }
            self.fork_anchor = None;
        } else if self.copied(at) {
            return Some(());
        }
        let usage = &p["usage"];
        let tokens = Tokens::codex(usage)?;
        if tokens.total() == 0 && !zero(usage) {
            return None;
        }
        let id = self
            .id
            .as_deref()
            .or_else(|| short(&p["thread_id"]))
            .or_else(|| short(&p["session_id"]));
        let key = if let Some(response) = short(&p["response_id"]) {
            format!("response:{id:?}:{response:?}")
        } else {
            // Anonymous rows can only be matched to exact copies.
            scan.partial = true;
            format!(
                "anonymous:{id:?}:{}:{}:{}:{}:{}",
                at.unix_timestamp_nanos(),
                tokens.input,
                tokens.output,
                tokens.read,
                tokens.write
            )
        };
        // Only usage is per-request. turn_token_usage and thread_token_usage
        // must never be charged in addition to the individual observations.
        self.ledger = true;
        if let Some(id) = id {
            let fingerprint = tokens.fingerprint(id, at);
            if let Some(Source::Snapshot(serial)) = scan
                .records
                .codex_sources
                .insert(fingerprint.clone(), Source::Response)
            {
                scan.suppress_snapshot(Some(id), serial);
                scan.events
                    .remove(&format!("snapshot:{serial}:{fingerprint}"));
            }
        }
        if let Some((legacy, old)) = self.last_snapshot.take()
            && tokens.matches(old)
        {
            scan.events.remove(&legacy);
        }
        let counter = cumulative(&p["thread_token_usage"]);
        if let Some((serial, current)) = counter {
            self.cumulative = Some((serial, current));
            scan.suppress_snapshot(id, serial);
        }
        if !scan.in_window(&key, at) {
            return Some(());
        }
        let workspace = scan.workspace(id);
        let binding = scan.counter_binding(id, counter);
        let model = scan.records.codex_models.entry(key.clone()).or_default();
        scan.partial |= !model.merge(short(&p["model"]), &self.model);
        let event = scan.events.entry(key).or_insert(Event {
            binding,
            at,
            workspace,
            tokens,
            has_tokens: true,
            estimated: None,
            reported: None,
            tools: 0,
        });
        // A copied profile may retain the response while omitting turn
        // context. Price once using the strongest evidence and original date.
        if !tokens.matches(event.tokens) {
            scan.partial = true;
            if at < event.at {
                event.tokens = tokens;
            }
        }
        event.at = event.at.min(at);
        event.binding = event.binding.max(binding);
        event.estimated = event.tokens.estimate_at(
            "codex",
            model.name.as_deref().unwrap_or_default(),
            event.at,
            0,
        );
        Some(())
    }

    pub(super) fn snapshot(
        &mut self,
        scan: &mut Scan,
        at: OffsetDateTime,
        p: &Value,
    ) -> Option<()> {
        let copied = self.copied(at);
        if !copied && at >= scan.start {
            scan.snapshot(at, &p["rate_limits"]);
        }
        let info = &p["info"];
        if info.is_null() {
            return Some(());
        }
        let total = &info["total_token_usage"];
        let last = &info["last_token_usage"];
        let previous = self.cumulative;
        let mut serial = 0;
        if !total.is_null() {
            let current = cumulative(total)?;
            self.cumulative = Some(current);
            serial = current.0;
        }
        // A fork inherits context but incurs no new usage for it. A turn
        // with request records can also emit overlapping context snapshots.
        if copied || self.ledger {
            if self.ledger && !copied && previous.is_none_or(|(n, _)| n != serial) {
                scan.suppress_snapshot(self.id.as_deref(), serial);
            }
            return Some(());
        }
        if at < scan.start {
            scan.suppress_snapshot(self.id.as_deref(), serial);
            return Some(());
        }
        if !total.is_null() && previous.is_some_and(|(n, _)| n == serial) {
            return Some(());
        }
        let tokens = if last.is_object() {
            let tokens = Tokens::codex(last)?;
            // Context window markers carry a total without billable channels.
            if tokens.total() == 0 && !zero(last) {
                return Some(());
            }
            if let (Some((old, before)), Some((_, after))) = (previous, self.cumulative)
                && serial > old
                && after.delta(before).is_some_and(|d| !d.matches(tokens))
            {
                // Missing requests cannot safely be priced as a single one.
                scan.partial = true;
            }
            if total.is_null()
                && self
                    .last_snapshot
                    .as_ref()
                    .is_some_and(|(_, t)| t.matches(tokens))
            {
                // No identity distinguishes a replay from equal new usage.
                scan.partial = true;
            }
            tokens
        } else {
            // The first total in a resumed session may span many days. Only
            // subtract against a known baseline, never bill the entire prefix.
            let (_, before) = previous?;
            let (_, after) = self.cumulative.filter(|_| total.is_object())?;
            let delta = after.delta(before)?;
            if delta.total() == 0 {
                return Some(());
            }
            delta
        };
        let fingerprint = tokens.fingerprint(self.id.as_deref().unwrap_or_default(), at);
        if let Some(id) = self.id.as_deref() {
            let source = scan
                .records
                .codex_sources
                .entry(fingerprint.clone())
                .or_insert(Source::Snapshot(serial));
            if matches!(source, Source::Response) {
                scan.suppress_snapshot(Some(id), serial);
                return Some(());
            }
        }
        let key = format!("snapshot:{serial}:{fingerprint}");
        self.last_snapshot = Some((key.clone(), tokens));
        // Replayed snapshots can carry a newer timestamp. Assign a single
        // observed serial to the earliest observation of this thread.
        if let Some(id) = &self.id
            && serial > 0
        {
            let old = scan
                .codex_counters
                .entry((id.clone(), serial))
                .or_insert_with(|| key.clone());
            if old.is_empty() || scan.events.get(old).is_some_and(|event| event.at <= at) {
                return Some(());
            }
            scan.events.remove(old);
            old.clone_from(&key);
        }
        let workspace = scan.workspace(self.id.as_deref());
        let binding = scan.counter_binding(
            self.id.as_deref(),
            self.cumulative.filter(|_| total.is_object()),
        );
        scan.events.entry(key).or_insert(Event {
            binding,
            at,
            workspace,
            tokens,
            has_tokens: true,
            estimated: tokens.estimate_at("codex", &self.model, at, 0),
            reported: None,
            tools: 0,
        });
        Some(())
    }
}

impl Scan {
    fn counter_binding(
        &self,
        thread: Option<&str>,
        counter: Option<(u64, Tokens)>,
    ) -> crate::usage::Binding {
        if self.receipt.is_some()
            && let Some((_, t)) = counter
        {
            // Native cumulative channels, including the cached part of input.
            let key = format!("{}:{}", t.total() - t.output, t.output);
            self.binding(thread, Some(&key))
        } else {
            Default::default()
        }
    }

    fn suppress_snapshot(&mut self, id: Option<&str>, serial: u64) {
        if let Some(id) = id
            && serial > 0
        {
            let old = self
                .codex_counters
                .entry((id.to_owned(), serial))
                .or_default();
            self.events.remove(old);
            old.clear();
        }
    }
}

fn zero(value: &Value) -> bool {
    measured_zero(value, "input_tokens", "output_tokens", "total_tokens")
}

fn cumulative(value: &Value) -> Option<(u64, Tokens)> {
    if value["input_tokens"].is_null() && value["output_tokens"].is_null() && !zero(value) {
        return None;
    }
    let current = Tokens::codex(value)?;
    Some((
        value["total_tokens"]
            .as_u64()
            .unwrap_or_else(|| current.total()),
        current,
    ))
}

impl Tokens {
    fn codex(value: &Value) -> Option<Self> {
        if !value.is_object() {
            return None;
        }
        let read = count(&value["cached_input_tokens"])?;
        let write = count(&value["cache_write_input_tokens"])?;
        let input = count(&value["input_tokens"])?;
        let output = count(&value["output_tokens"])?;
        if count(&value["reasoning_output_tokens"])? > output
            || (!value["total_tokens"].is_null()
                && value["total_tokens"].as_u64()? < input + output)
        {
            return None;
        }
        // Cached tokens and reasoning are already in the input and output.
        Some(Self {
            input: input.checked_sub(read + write)?,
            output,
            read,
            write,
        })
    }

    fn delta(self, before: Self) -> Option<Self> {
        Some(Self {
            input: self.input.checked_sub(before.input)?,
            output: self.output.checked_sub(before.output)?,
            read: self.read.checked_sub(before.read)?,
            write: self.write.checked_sub(before.write)?,
        })
    }

    fn fingerprint(self, id: &str, at: OffsetDateTime) -> String {
        format!(
            "{id:?}:{}:{}:{}:{}:{}",
            at.unix_timestamp_nanos(),
            self.input,
            self.output,
            self.read,
            self.write
        )
    }

    fn matches(self, other: Self) -> bool {
        self.input == other.input
            && self.output == other.output
            && self.read == other.read
            && self.write == other.write
    }
}
