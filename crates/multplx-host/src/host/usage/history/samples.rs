//! A sample has a verified source turn but no effect on that turn's
//! context. Persist only UTC counters and the per-observation estimate.
use super::{Deserialize, Serialize, State, Target, UsageDetail};
use crate::queue::Outcome;

// A private meter within the same rolling history. Never a provider ID
// in an API response or a conversation usage counter.
pub(super) const SAMPLE: &str = "codex_sample";

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct SampleCounts {
    pub(super) responses: u64,
    pub(super) unknown_cache: u64,
}

impl State {
    pub(in crate::host) fn record_sample(
        &mut self,
        target: &Target,
        turn: &str,
        response: &str,
        model: Option<&str>,
        [input, output]: [u64; 2],
        cached_input: Option<u64>,
    ) -> bool {
        if target.turn_id.as_deref() != Some(turn)
            || target.session_id.is_none()
            || [turn, response].iter().any(|id| {
                id.is_empty() || id.len() > 256 || !id.bytes().all(|b| b.is_ascii_graphic())
            })
        {
            return false;
        }
        let Some(chat) = self
            .chats
            .get_mut(&target.conversation_id)
            .filter(|c| c.agent.target == *target && c.agent.provider == "codex")
        else {
            return false;
        };
        // A single thread/sample is allowed per source execution. The
        // adapter verifies source and request IDs. A repeated frame can
        // never post twice, even if its usage or response ID changes.
        // A verified response can arrive in the bounded post-completion
        // tail before the provider process exits and retires the dispatch.
        let Some(dispatch) = chat.execution.as_mut().filter(|d| {
            d.submitted
                && !d.compact
                && matches!(d.terminal, None | Some(Outcome::Completed))
                && !d.sample_recorded
        }) else {
            return false;
        };
        let at = crate::host::now() as i64;
        let cached_input = cached_input.filter(|n| *n <= input);
        let detail = UsageDetail {
            cached_input,
            cache_write: Some(0),
            ..Default::default()
        };
        if !self
            .usage_history
            .add(SAMPLE, at, model, input, output, detail)
        {
            return false;
        }
        dispatch.sample_recorded = true;
        self.usage_revision = Some(self.usage_revision.unwrap_or_default().saturating_add(1));
        true
    }
}
