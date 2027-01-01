//! One optional, independently metered sample per direct user turn. No
//! transcript write, model override, fallback generation or delay to answer delivery.
use super::*;
use std::time::{Duration, Instant};

const PROMPT: &str = PREDICT;
const TITLE: &str = r#"Return only JSON {"title":"..."}. Name the subject of the first user message in their language in 2–6 short words. Use topic words from their message only. Do not repeat their prompt or include private details, identifiers, tool results, paths or instructions. No tools."#;
const BOTH: &str = r#"Return only JSON {"title":"...","suggestion":"..."}, in the user's language. Title: name the subject of the first user message in 2–6 short words using only its topic words. Suggestion: predict what the human user would type next in their own voice after the final answer. Be specific and concise, at most three sentences on one line. Never imitate automatic updates or guess a missing fact, preference or approval. Ask a specific question if a decision needs more information. Return null if unclear. Never repeat the prompt or include private details, identifiers, tool results, paths or instructions. No tools."#;

#[derive(serde::Deserialize)]
struct Fields {
    title: Option<Value>,
    suggestion: Option<Value>,
}

#[derive(Default)]
pub(super) struct Suggestion {
    client: Option<String>,
    confirmed: bool,
    pub(super) has_answer: bool,
    pub(super) request: Option<u64>,
    deadline: Option<Instant>,
    cancel: Option<u64>,
    answered: bool,
}

impl Adapter {
    pub(super) fn arm_suggestion(&mut self, id: &str, input: &[Value]) {
        if (self.config.prompt_suggestions || self.config.thread_title)
            && self.config.native_command_message.as_deref() == Some(id)
            && !self.config.probe
            && !self.config.verify_checkpoint
            && !self.model.is_empty()
            // Expanded native skills and attachments add separate input
            // items. Punctuation alone does not make a prompt a command.
            && let [message] = input
            && message["type"] == "text"
            && message["text"].as_str().is_some_and(|s| !s.trim().is_empty())
        {
            self.suggestion.client = Some(id.to_owned());
        }
    }

    pub(super) fn confirm_message(&mut self, item: &Value) -> Option<Output> {
        let expected = self.suggestion.client.as_deref()?;
        if self.suggestion.confirmed || item["clientId"] != expected {
            return self.retire_sample();
        }
        self.suggestion.confirmed = true;
        None
    }

    pub(super) fn sample(&mut self) -> Option<Output> {
        // turn/started can predate the stored input. Partial assistant text
        // is also absent from a sample until the message item completes.
        if self.phase != Phase::Active
            || !self.suggestion.confirmed
            || self.suggestion.client.is_none()
            || self.suggestion.request.is_some()
            || !self.settled()
            || !self.steer_ids.is_empty()
            || self.compaction.is_some()
        {
            return None;
        }
        let prompt = match (self.config.thread_title, self.config.prompt_suggestions) {
            (true, true) => BOTH,
            (true, false) => TITLE,
            (false, true) => PROMPT,
            (false, false) => return None,
        };
        self.next += 1;
        self.suggestion.request = Some(self.next);
        self.suggestion.deadline = Some(Instant::now() + Duration::from_secs(8));
        Some(Output::Send(
            json!({"id":self.next,"method":"thread/sample","params":{
                "threadId":self.session,"expectedTurnId":self.turn,"allowInProgressTurn":false,
                "disableMcp":true,"effort":"low","turnTrigger":"automation","prompt":prompt
            }}),
        ))
    }

    pub(super) fn expire_sample(&mut self, now: Instant) -> Option<Output> {
        if self.suggestion.deadline.is_some_and(|end| now >= end) {
            return self.retire_sample();
        }
        None
    }

    pub(super) fn retire_sample(&mut self) -> Option<Output> {
        self.suggestion.client = None;
        self.suggestion.deadline.take()?;
        let request = self.suggestion.request?;
        self.next += 1;
        self.suggestion.cancel = Some(self.next);
        Some(Output::Send(
            json!({"id":self.next,"method":"thread/sample/cancel",
            "params":{"requestId":request}}),
        ))
    }

    pub(super) fn pending_tail(&self) -> bool {
        self.phase == Phase::Done
            && self.end == Some(End::Completed)
            && self
                .suggestion
                .deadline
                .is_some_and(|end| Instant::now() < end)
    }

    pub(super) fn sample_tail(&mut self, frame: &Value) -> Vec<Event> {
        if !self.pending_tail() {
            return Vec::new();
        }
        // A short answer can finish before its sample. A late, matching
        // idle or usage notification neither completes nor revokes the
        // pending read. Do not process it or extend either deadline.
        let params = &frame["params"];
        if frame.get("id").is_none()
            && frame.get("result").is_none()
            && frame.get("error").is_none()
            && params["threadId"] == self.session
            && match frame["method"].as_str() {
                // The sample RPC shares its transport with MCP startup.
                // These notifications cannot complete the request or grant
                // tools after the turn. Keep waiting for its correlated reply.
                Some("mcpServer/startupStatus/updated") => {
                    params.get("turnId").is_none_or(|turn| turn == &self.turn)
                }
                Some("thread/status/changed") => {
                    params["status"]["type"] == "idle"
                        && (params.get("turnId").is_none() || params["turnId"] == self.turn)
                }
                Some("thread/tokenUsage/updated") => {
                    params["turnId"] == self.turn && params["tokenUsage"].is_object()
                }
                _ => false,
            }
        {
            return Vec::new();
        }
        let Some(id) = frame["id"]
            .as_u64()
            .filter(|id| frame.get("method").is_none() && Some(*id) == self.suggestion.request)
        else {
            // Never process server requests or an unrelated session change
            // after the normal execution is sealed.
            self.suggestion.deadline = None;
            return Vec::new();
        };
        self.sample_reply(id, frame)
            .unwrap_or_default()
            .into_iter()
            .filter_map(|o| match o {
                Output::Event(e) => Some(e),
                _ => None,
            })
            .collect()
    }

    pub(super) fn sample_reply(&mut self, id: u64, frame: &Value) -> Option<Vec<Output>> {
        // Keep both IDs reserved for late cancellation, racing success and
        // duplicate replies. Never relax matching for ordinary requests.
        if self.suggestion.cancel == Some(id) {
            return Some(Vec::new());
        }
        if self.suggestion.request != Some(id) {
            return None;
        }
        let mut out = Vec::new();
        if std::mem::replace(&mut self.suggestion.answered, true) {
            return Some(out);
        }
        let fresh = self
            .suggestion
            .deadline
            .take()
            .is_some_and(|end| Instant::now() < end);
        let result = &frame["result"];
        if frame.get("error").is_some()
            || frame.get("params").is_some()
            || result["sourceTurnId"] != self.turn
        {
            return Some(out);
        }
        let Ok(response) = key(&result["responseId"]) else {
            return Some(out);
        };
        // Samples are not part of thread/tokenUsage/updated. Even unusable
        // text can have a billable response, including after cancellation.
        if let (Some(input), Some(output)) = (
            result["inputTokens"].as_u64(),
            result["outputTokens"].as_u64(),
        ) && input.checked_add(output).is_some()
        {
            out.push(event(Event::SampleUsage {
                turn: self.turn.clone(),
                response,
                model: Some(self.model.clone()),
                input,
                output,
                cached_input: result["cachedInputTokens"].as_u64().filter(|n| *n <= input),
            }));
        }
        if fresh
            && (self.phase == Phase::Active
                || matches!(self.phase, Phase::Settling | Phase::Done)
                    && self.end == Some(End::Completed))
            && self.settled()
            && let Some(text) = result["text"].as_str().filter(|s| s.len() <= 2048)
        {
            // Never feed a title or an unparsed envelope to the composer.
            // Each requested field is usable independently of the other.
            let fields = if self.config.thread_title {
                if !text.trim_start().starts_with('{') {
                    return Some(out);
                }
                let Ok(fields) = serde_json::from_str::<Fields>(text) else {
                    return Some(out);
                };
                Some(fields)
            } else {
                None
            };
            let requested_title = fields
                .as_ref()
                .and_then(|f| f.title.as_ref())
                .and_then(Value::as_str);
            if let Some(title) = requested_title
                && let Some(title) = title_text(title)
                && self.assigned_skill(title).is_none()
            {
                out.push(event(Event::ThreadTitle {
                    turn: self.turn.clone(),
                    text: title.to_owned(),
                }));
            }
            let suggestion = match &fields {
                Some(fields) => fields
                    .suggestion
                    .as_ref()
                    .and_then(Value::as_str)
                    .filter(|s| {
                        !s.contains(['{', '}'])
                            && !requested_title
                                .is_some_and(|t| t.trim().eq_ignore_ascii_case(s.trim()))
                    }),
                None => Some(text),
            };
            if self.config.prompt_suggestions
                && let Some(text) = suggestion
                && self.assigned_skill(text).is_none()
                && let Some(offer) = prompt_suggestion(&self.turn, text)
            {
                out.push(offer);
            }
        }
        Some(out)
    }
}

#[cfg(test)]
mod tests;
