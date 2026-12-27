//! Public standard USD per million tokens, checked 2026-12-26.
//! Sources and limitations in docs/workspace-entry.md#provider-usage.
//! Never apply a context tier to a daily sum or reuse another model's rate.
use super::Tokens;
use time::OffsetDateTime;

/// Standard API equivalent for one request using the current rate card.
/// Input excludes cache reads and writes. Output includes reasoning.
/// Long writes are a subset of all writes (Claude 1h, OpenAI 12h).
pub fn estimate_usd(
    model: &str,
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
    long_writes: u64,
) -> Option<f64> {
    Tokens {
        input,
        output,
        read: cache_read,
        write: cache_write,
    }
    .estimate(model, long_writes, None)
}

/// Price an observation before aggregation. The counts are uncached input,
/// output, cache reads, total cache writes and long-lived cache writes.
/// The provider identifies the source of the observation. Cursor and Pi
/// can report third-party models. A route such as Auto has no list price.
pub fn estimate_usd_at(
    provider: &str,
    model: &str,
    unix_ms: i64,
    [input, output, read, write, long_writes]: [u64; 5],
) -> Option<f64> {
    let at = OffsetDateTime::from_unix_timestamp(unix_ms.div_euclid(1000)).ok()?;
    Tokens {
        input,
        output,
        read,
        write,
    }
    .estimate_at(provider, model, at, long_writes)
}

fn model_name(model: &str) -> &str {
    // Only remove a dated snapshot suffix. Keep opaque IDs, variants and
    // unrecognized routes distinct, even if they start with a familiar ID.
    if let Some((base, date)) = model.rsplit_once('-')
        && date.len() == 8
        && date.bytes().all(|c| c.is_ascii_digit())
    {
        return base;
    }
    if let Some((base, date)) = model.split_at_checked(model.len().saturating_sub(11))
        && date.len() == 11
        && date.bytes().enumerate().all(|(i, c)| match i {
            0 | 5 | 8 => c == b'-',
            _ => c.is_ascii_digit(),
        })
    {
        return base;
    }
    model
}

impl Tokens {
    pub(super) fn estimate_at(
        self,
        provider: &str,
        model: &str,
        at: OffsetDateTime,
        long_writes: u64,
    ) -> Option<f64> {
        match provider {
            "codex" if model.starts_with("gpt-") => {}
            "claude" if model.starts_with("claude-") => {}
            "cursor" | "pi" => {}
            _ => return None,
        }
        self.estimate(model, long_writes, Some(at))
    }

    pub(super) fn estimate(
        self,
        model: &str,
        long_writes: u64,
        at: Option<OffsetDateTime>,
    ) -> Option<f64> {
        let prompt = self.input.checked_add(self.write)?.checked_add(self.read)?;
        if prompt.checked_add(self.output)? == 0 || long_writes > self.write {
            return None;
        }
        // Public changes are dated by UTC day. The GPT-5.6 launch and
        // July cuts, and Sol's temporary reduction, have separate cards.
        let day = at.map(|t| t.year() * 10_000 + t.month() as i32 * 100 + i32::from(t.day()));
        let launch = matches!(day, Some(20260709..=20260729));
        let promo = matches!(day, Some(20260821..=20261129));
        let name = model_name(model);
        let (input, output, read) = match name {
            "gpt-6.3-astra" | "gpt-6.2-astra" => (8., 40., 0.40),
            "gpt-6-astra" => (10., 50., 1.),
            "gpt-6.2-sol" | "gpt-6.1-sol" => (2., 10., 0.10),
            "gpt-6-sol" => (2., 10., 0.20),
            "gpt-6.1-terra" => (1., 5., 0.05),
            "gpt-6-luna" => (0.1, 0.5, 0.01),
            "gpt-5.6-sol" | "gpt-5.6" if promo => (4., 20., 0.40),
            "gpt-5.6-sol" | "gpt-5.6" | "gpt-5.5" => (5., 30., 0.50),
            "gpt-5.6-terra" if launch => (2.5, 15., 0.25),
            "gpt-5.6-terra" => (2., 12., 0.20),
            "gpt-5.6-luna" if launch => (1., 6., 0.10),
            "gpt-5.6-luna" => (0.20, 1.20, 0.02),
            "gpt-5.4" => (2.5, 15., 0.25),
            "gpt-5.4-mini" => (0.75, 4.50, 0.075),
            "gpt-5.4-nano" => (0.20, 1.25, 0.02),
            "gpt-5.3-codex" | "gpt-5.2-codex" | "gpt-5.2" => (1.75, 14., 0.175),
            "gpt-5.1-codex-max" | "gpt-5.1-codex" | "gpt-5.1" | "gpt-5-codex" | "gpt-5" => {
                (1.25, 10., 0.125)
            }
            "gpt-5.1-codex-mini" | "gpt-5-mini" => (0.25, 2., 0.025),
            "gpt-5-nano" => (0.05, 0.40, 0.005),
            "claude-fable-5-2" | "claude-mythos-5-2" => (8., 40., 0.20),
            "claude-fable-5-1" | "claude-mythos-5-1" => (10., 50., 0.25),
            "claude-fable-5" | "claude-mythos-5" => (10., 50., 1.),
            "claude-opus-5-6" | "claude-opus-5-5" => (4., 20., 0.20),
            "claude-opus-5" | "claude-opus-4-8" | "claude-opus-4-7" | "claude-opus-4-6"
            | "claude-opus-4-5" => (5., 25., 0.50),
            "claude-opus-4-1" | "claude-opus-4" => (15., 75., 1.50),
            "claude-sonnet-5-6" | "claude-sonnet-5-5" => (2., 10., 0.10),
            "claude-sonnet-5" => (2., 10., 0.20),
            "claude-sonnet-4-6" | "claude-sonnet-4-5" | "claude-sonnet-4" => (3., 15., 0.30),
            "claude-haiku-5-5" if prompt > 100_000 => (0.50, 2.50, 0.05),
            "claude-haiku-5-5" => (0.1, 0.5, 0.01),
            "claude-haiku-4-5" => (1., 5., 0.10),
            "composer-2.5" => (0.50, 2.50, 0.20),
            "composer-2.5-fast" => (3., 15., 0.50),
            _ => return None,
        };
        let explicit_cache = name.starts_with("gpt-6") || name.starts_with("gpt-5.6");
        let claude = name.starts_with("claude-");
        if self.write > 0 && !explicit_cache && !claude {
            return None;
        }
        let long = prompt > 272_000 && (explicit_cache || matches!(name, "gpt-5.4" | "gpt-5.5"));
        let writes = (self.write - long_writes) as f64 * 1.25
            + long_writes as f64 * if claude { 2. } else { 2.5 };
        let prompt_cost = (self.input as f64 + writes) * input + self.read as f64 * read;
        let output_cost = self.output as f64 * output;
        let total = if long {
            prompt_cost * 2. + output_cost * 1.5
        } else {
            prompt_cost + output_cost
        };
        Some(total / 1_000_000.)
    }
}
