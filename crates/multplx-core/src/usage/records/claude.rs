use super::{Event, OffsetDateTime, Scan, Tokens, Value, count, measured_zero, short};
use crate::usage::Binding;

// Different streamed blocks can supply different high-water marks, including
// the cache TTL split. Keep only pricing metadata alongside the merged event.
#[derive(Default)]
pub(super) struct Stream {
    model: String,
    long: u64,
}

impl Scan {
    pub(super) fn claude(&mut self, at: OffsetDateTime, row: &Value) -> Option<()> {
        let msg = &row["message"];
        if msg["model"] == "<synthetic>" || row["isSynthetic"] == true {
            return Some(());
        }
        if at >= self.start {
            for block in msg["content"].as_array().into_iter().flatten() {
                if matches!(block["type"].as_str(), Some("tool_use" | "server_tool_use")) {
                    self.tool(at, short(&block["id"])?);
                }
            }
        }
        let usage = &msg["usage"];
        if !usage.is_object() {
            return Some(());
        }
        let message = short(&msg["id"]);
        let request = short(&row["requestId"]);
        if message.is_none() && request.is_none() {
            return None;
        }
        let key = format!("assistant:{message:?}:{request:?}");
        let session = short(&row["sessionId"]);
        let source = (self.workspace(session), self.binding(session, message));
        self.assistant(at, &key, source, &msg["model"], usage)?;
        // Only advisor messages add usage beyond the executor's top-level
        // counts. Keep their own model and ordinal across stream updates.
        if let Some(iterations) = usage["iterations"].as_array() {
            if iterations.len() > 1024 {
                return None;
            }
            for (i, item) in iterations.iter().enumerate() {
                if item["type"] == "advisor_message" && item["model"] != "<synthetic>" {
                    self.assistant(
                        at,
                        &format!("{key}:advisor:{i}"),
                        source,
                        &item["model"],
                        item,
                    )?;
                }
            }
        }
        Some(())
    }

    fn assistant(
        &mut self,
        at: OffsetDateTime,
        key: &str,
        (workspace, binding): (Option<bool>, Binding),
        model: &Value,
        usage: &Value,
    ) -> Option<()> {
        if !self.in_window(key, at) {
            return Some(());
        }
        let input = count(&usage["input_tokens"])?;
        let output = count(&usage["output_tokens"])?;
        let read = count(&usage["cache_read_input_tokens"])?;
        let write = count(&usage["cache_creation_input_tokens"])?;
        let long = count(&usage["cache_creation"]["ephemeral_1h_input_tokens"])?;
        let short_write = count(&usage["cache_creation"]["ephemeral_5m_input_tokens"])?;
        if !usage["cache_creation_input_tokens"].is_null() && short_write + long > write {
            return None;
        }
        let stream = self.records.streams.entry(key.to_owned()).or_default();
        if let Some(name) = short(model) {
            if stream.model.is_empty() {
                stream.model = name.to_owned();
            } else if stream.model != name {
                // Conflicting model hints cannot establish a single price.
                stream.model = "unknown".into();
                self.partial = true;
            }
        }
        stream.long = stream.long.max(long);
        let event = self.events.entry(key.to_owned()).or_insert(Event {
            at,
            workspace,
            binding,
            has_tokens: false,
            tokens: Tokens::default(),
            estimated: None,
            reported: None,
            tools: 0,
        });
        event.at = event.at.min(at);
        // A native session match in any copy avoids counting the same request
        // again via the workspace counters.
        event.workspace = event.workspace.max(workspace);
        event.binding = event.binding.max(binding);
        let t = &mut event.tokens;
        t.input = t.input.max(input);
        t.output = t.output.max(output);
        t.read = t.read.max(read);
        // The duration split is a subset of the creation total, not a
        // second charge when a later block refines an earlier split.
        t.write = t.write.max(write).max(short_write + long);
        event.has_tokens |=
            t.total() > 0 || measured_zero(usage, "input_tokens", "output_tokens", "total_tokens");
        event.estimated = t.estimate_at("claude", &stream.model, event.at, stream.long);
        Some(())
    }
}
