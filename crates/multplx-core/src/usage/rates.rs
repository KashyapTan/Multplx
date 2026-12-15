//! USD per million tokens. Standard, short context, public list prices as of
//! 2026-12-13. See docs/workspace-entry.md#provider-usage for sources and scope.
use super::Tokens;

impl Tokens {
    pub(super) fn estimate(self, model: &str, long_writes: u64) -> Option<f64> {
        if self.total() == 0 || long_writes > self.write {
            return None;
        }
        let name = match model.rsplit_once('-') {
            Some((base, date)) if date.len() == 8 && date.bytes().all(|c| c.is_ascii_digit()) => {
                base
            }
            _ => model,
        };
        let (input, output, read) = match name {
            "gpt-6.3-astra" | "gpt-6.2-astra" => (8., 40., 0.40),
            "gpt-6-astra" => (10., 50., 1.),
            "gpt-6.2-sol" | "gpt-6.1-sol" => (2., 10., 0.10),
            "gpt-6-sol" => (2., 10., 0.20),
            "gpt-6.1-terra" => (1., 5., 0.05),
            "gpt-6-luna" => (0.1, 0.5, 0.01),
            "gpt-5.6-sol" | "gpt-5.5" => (5., 30., 0.50),
            "gpt-5.6-terra" => (2., 12., 0.20),
            "gpt-5.6-luna" => (0.20, 1.20, 0.02),
            "gpt-5.4" => (2.5, 15., 0.25),
            "gpt-5.4-mini" => (0.75, 4.50, 0.075),
            "gpt-5.2" => (1.75, 14., 0.175),
            "claude-fable-5-2" | "claude-mythos-5-2" => (8., 40., 0.20),
            "claude-fable-5-1" | "claude-mythos-5-1" => (10., 50., 0.25),
            "claude-fable-5" | "claude-mythos-5" => (10., 50., 1.),
            "claude-opus-5-5" => (4., 20., 0.20),
            "claude-opus-5" | "claude-opus-4-8" | "claude-opus-4-7" | "claude-opus-4-6"
            | "claude-opus-4-5" => (5., 25., 0.50),
            "claude-opus-4-1" | "claude-opus-4" => (15., 75., 1.50),
            "claude-sonnet-5-5" => (2., 10., 0.10),
            "claude-sonnet-5" => (2., 10., 0.20),
            "claude-sonnet-4-6" | "claude-sonnet-4-5" | "claude-sonnet-4" => (3., 15., 0.30),
            "claude-haiku-5-5" if self.input + self.write + self.read > 100_000 => {
                (0.50, 2.50, 0.05)
            }
            "claude-haiku-5-5" => (0.1, 0.5, 0.01),
            "claude-haiku-4-5" => (1., 5., 0.10),
            _ => return None,
        };
        if self.write > 0
            && name.starts_with("gpt-")
            && !name.starts_with("gpt-6")
            && !name.starts_with("gpt-5.6-")
        {
            return None;
        }
        let writes = (self.write - long_writes) as f64 * 1.25
            + long_writes as f64 * if name.starts_with("claude-") { 2. } else { 2.5 };
        Some(
            ((self.input as f64 + writes) * input
                + self.output as f64 * output
                + self.read as f64 * read)
                / 1_000_000.,
        )
    }
}
